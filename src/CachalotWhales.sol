// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {ERC721} from "@openzeppelin/contracts/token/ERC721/ERC721.sol";
import {ERC2981} from "@openzeppelin/contracts/token/common/ERC2981.sol";
import {IERC4906} from "@openzeppelin/contracts/interfaces/IERC4906.sol";
import {IERC165} from "@openzeppelin/contracts/utils/introspection/IERC165.sol";
import {IERC721} from "@openzeppelin/contracts/token/ERC721/IERC721.sol";
import {Ownable, Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {
    ICachalotToken, ICachalotArt, ICachalotHook, IEntropyV2, EntropyConsumer, WhaleView
} from "./interfaces/ICachalot.sol";

/// @title Cachalot whales
/// @notice One whale per wallet. Its form follows the wallet's $CACHALOT balance:
///   Calf 0.01%, Hunter 0.1%, Alpha 0.5%, Challenger 1% while all 8 seats are taken,
///   Cachalot 1% and holding one of the 8 seats.
/// A whale is born only from a buy of at least 0.01% in the official pool. Its breed is drawn with Pyth Entropy.
/// Selling the NFT moves the whole token balance with it. A wallet that already has a whale keeps it: a
/// whole balance sent to it is absorbed, and a whale NFT cannot be sent to it.
/// A balance raised in the current block cannot take a seat, so a flash loan cannot win one.
/// @dev Owner powers: `setup` once, `wake` (from 10 minutes after trading opens; anyone after 24 hours),
/// set the treasury, set the ETH
/// kept for breed draws (at most 1 ETH), lower the royalty. The owner cannot mint, burn or move whales,
/// change forms, seats or breeds, or touch anyone's tokens.
contract CachalotWhales is ERC721, ERC2981, IERC4906, EntropyConsumer, Ownable2Step {
    // ------------------------------------------------------------ constants

    /// @dev Percentages are of the starting supply of 1,000,000,000, so these amounts never change.
    uint256 public constant CALF = 100_000e18; // 0.01%
    uint256 public constant HUNTER = 1_000_000e18; // 0.1%
    uint256 public constant ALPHA = 5_000_000e18; // 0.5%
    uint256 public constant SEAT_MIN = 10_000_000e18; // 1%
    uint256 public constant OVERTAKE_MARGIN = 1_000_000e18; // 0.1% more than the smallest Cachalot
    uint256 public constant SEATS = 8;
    uint256 public constant MAX_WHALES = 10_000;

    uint32 public constant DRAW_GAS = 500_000;
    uint256 public constant DRAW_BATCH = 8;
    uint256 public constant WAKE_DELAY = 24 hours;
    uint256 public constant OWNER_WAKE_DELAY = 10 minutes;
    uint256 public constant DRAW_TIMEOUT = 1 days;
    uint256 public constant MAX_DRAW_RESERVE = 1 ether;
    address public constant DEAD = 0x000000000000000000000000000000000000dEaD;

    ICachalotToken public immutable token;
    ICachalotArt public immutable art;
    IEntropyV2 public immutable entropy;

    address public hook;
    address public poolManager;
    address public treasury;
    /// @notice ETH kept in this contract to pay breed draws. The rest of the fee can be swept to the treasury.
    uint256 public drawReserve = 0.02 ether;

    // ---------------------------------------------------------------- state

    struct Whale {
        uint96 balance; // cached token balance of the holder
        uint16 slot; // breed slot 0 to 9,999, valid once drawn
        uint8 breed;
        bool drawn;
        bool formerCachalot;
        bool seated;
        uint64 bornAt; // 0 means no such whale
        uint48 raisedBlock; // block of the last balance increase
    }

    bool public awake;
    uint64 public awokeAt;
    uint256 public totalBorn;
    uint256 public liveCount;

    mapping(uint256 => Whale) private _whales;
    mapping(address => uint256) public whaleOf;
    /// @notice Wallets that bought in the official pool before the whales woke. They can be given a whale.
    mapping(address => bool) public boughtEarly;
    /// @notice Smart contract wallets that asked to hold a whale.
    mapping(address => bool) public optedIn;

    uint256[] private _seats; // whale ids holding a seat, at most 8
    uint256[] private _big; // whale ids with at least 1%, at most 100
    mapping(uint256 => uint256) private _bigIndex; // index + 1

    // Breed draws: whales wait in a queue, one Pyth request covers up to DRAW_BATCH of them.
    uint256[] private _queue;
    uint256 public queueHead;
    bool public drawInFlight;
    uint64 public drawSeq;
    uint256 public drawEnd;
    uint256 public drawRequestedAt;

    // The 10,000 breed slots, kept as a lazy Fisher-Yates set of free slots.
    uint256 public freeSlots = MAX_WHALES;
    mapping(uint256 => uint256) private _slotSwap; // index => slot + 1
    // Slots of whales that die while a draw is waiting for Pyth. They go back after the answer, so
    // killing a whale cannot change the outcome of a draw already requested.
    uint256[] private _pendingRelease;

    // Approvals stop working when the holder's balance goes down, so an old listing cannot sell a
    // smaller whale at a bigger whale's price.
    mapping(address => uint64) public approvalEpoch;
    mapping(address => mapping(address => uint64)) private _operatorEpoch;
    mapping(uint256 => uint64) private _tokenApprovalEpoch;

    bool private transient _moving;

    // --------------------------------------------------------------- events

    event Setup(address hook, address poolManager);
    event Awake(address by);
    event Born(uint256 indexed id, address indexed wallet, uint256 balance);
    event Died(uint256 indexed id, address indexed wallet);
    event Moved(uint256 indexed id, address indexed from, address indexed to);
    event Absorbed(uint256 indexed winner, uint256 indexed absorbed);
    event SeatTaken(uint256 indexed id);
    event SeatLost(uint256 indexed id);
    event BreedDrawn(uint256 indexed id, uint8 breed, uint16 serial);
    event DrawRequested(uint64 sequence, uint256 fromIndex, uint256 toIndex, uint256 fee);
    event DrawWaitingForFunds(uint256 fee, uint256 balance);
    event DrawFailed();
    event DrawReset(uint64 sequence);
    event ApprovalsReset(address indexed wallet, uint64 epoch);
    event OptedIn(address indexed wallet);
    event TreasuryChanged(address treasury);
    event DrawReserveChanged(uint256 reserve);
    event RoyaltyLowered(uint96 bps);
    event Swept(uint256 amount);

    error OnlyToken();
    error AlreadySet();
    error NotSet();
    error AlreadyAwake();
    error Asleep();
    error TradingNotOpen();
    error TooEarly();
    error CannotHoldWhale(address wallet);
    error NoStuckDraw();
    error ReserveTooHigh();
    error RoyaltyCanOnlyGoDown();
    error SweepFailed();
    error NoWhale();
    error WrongSetup();
    error ReceiverHasWhale(address wallet);

    constructor(address owner_, address treasury_, ICachalotToken token_, ICachalotArt art_, IEntropyV2 entropy_)
        ERC721("Cachalot Whales", "WHALE")
        Ownable(owner_)
    {
        if (treasury_ == address(0)) revert NotSet();
        token = token_;
        art = art_;
        entropy = entropy_;
        treasury = treasury_;
        _setDefaultRoyalty(treasury_, 300);
    }

    receive() external payable {}

    // ---------------------------------------------------------- owner, once

    function setup(address hook_, address poolManager_) external onlyOwner {
        if (hook != address(0)) revert AlreadySet();
        if (hook_ == address(0) || poolManager_ == address(0)) revert NotSet();
        ICachalotHook h = ICachalotHook(hook_);
        if (h.whales() != address(this) || h.token() != address(token) || h.poolManager() != poolManager_) {
            revert WrongSetup();
        }
        hook = hook_;
        poolManager = poolManager_;
        emit Setup(hook_, poolManager_);
    }

    /// @notice Turns the whales on. Works once and cannot be undone. The owner can call it from 10 minutes
    /// after trading opens; anyone can call it 24 hours after trading opens.
    function wake() external {
        if (awake) revert AlreadyAwake();
        uint256 opened = token.tradingOpenedAt();
        if (opened == 0) revert TradingNotOpen();
        uint256 delay = msg.sender == owner() ? OWNER_WAKE_DELAY : WAKE_DELAY;
        if (block.timestamp < opened + delay) revert TooEarly();
        awake = true;
        awokeAt = uint64(block.timestamp);
        emit Awake(msg.sender);
    }

    // ------------------------------------------------------- owner, limited

    function setTreasury(address treasury_) external onlyOwner {
        if (treasury_ == address(0)) revert NotSet();
        treasury = treasury_;
        (, uint256 bps) = royaltyInfo(0, 10_000);
        _setDefaultRoyalty(treasury_, uint96(bps));
        emit TreasuryChanged(treasury_);
    }

    function setDrawReserve(uint256 reserve) external onlyOwner {
        if (reserve > MAX_DRAW_RESERVE) revert ReserveTooHigh();
        drawReserve = reserve;
        emit DrawReserveChanged(reserve);
    }

    function lowerRoyalty(uint96 bps) external onlyOwner {
        (, uint256 current) = royaltyInfo(0, 10_000);
        if (bps >= current) revert RoyaltyCanOnlyGoDown();
        _setDefaultRoyalty(treasury, bps);
        emit RoyaltyLowered(bps);
    }

    // ------------------------------------------------------------- anyone

    /// @notice Sends fee income above the draw reserve to the treasury. Anyone can call.
    function sweep() external {
        uint256 bal = address(this).balance;
        if (bal <= drawReserve) return;
        uint256 amount = bal - drawReserve;
        (bool ok,) = treasury.call{value: amount}("");
        if (!ok) revert SweepFailed();
        emit Swept(amount);
    }

    /// @notice Gives whales to wallets that bought in the official pool before the whales woke.
    /// Anyone can call, for any list of wallets. Wallets that do not qualify are skipped.
    function claimEarly(address[] calldata wallets) external {
        if (!awake) revert Asleep();
        bool born;
        bool settle;
        for (uint256 i; i < wallets.length; ++i) {
            address w = wallets[i];
            if (!boughtEarly[w] || whaleOf[w] != 0 || !_eligible(w)) continue;
            uint256 bal = token.balanceOf(w);
            if (bal < CALF) continue;
            _birth(w, bal);
            born = true;
            if (bal >= SEAT_MIN) settle = true;
        }
        if (settle) _settleSeats();
        if (born) _maybeRequestDraw();
    }

    /// @notice Asks Pyth for the next breed draw if whales are waiting. Anyone can call, and may send ETH
    /// to pay for it.
    function requestDraw() external payable {
        _maybeRequestDraw();
    }

    /// @notice Hands out seats from the balances as they are now. Anyone can call. Balances raised in this
    /// block wait for the next one.
    function settleSeats() external {
        _settleSeats();
    }

    /// @notice Clears a draw Pyth never answered, after a day, and asks again.
    function resetStuckDraw() external {
        if (!drawInFlight || block.timestamp < drawRequestedAt + DRAW_TIMEOUT) revert NoStuckDraw();
        drawInFlight = false;
        _flushPendingReleases();
        emit DrawReset(drawSeq);
        _maybeRequestDraw();
    }

    /// @notice A smart contract wallet calls this to be able to hold a whale.
    function optIn() external {
        if (_isSystem(msg.sender)) revert CannotHoldWhale(msg.sender);
        optedIn[msg.sender] = true;
        emit OptedIn(msg.sender);
    }

    // ------------------------------------------------------- token callback

    /// @notice Called by the token on every transfer, after balances change.
    function onTransfer(address from, address to, uint256 amount, bool poolBuy) external {
        if (msg.sender != address(token)) revert OnlyToken();
        bool explicitMove = _moving;
        // A buy only counts when it is at least 0.01% by itself, so dust buys cannot give birth.
        bool realBuy = poolBuy && amount >= CALF;
        if (!awake) {
            if (realBuy) boughtEarly[to] = true;
            return;
        }

        bool settle;
        bool born;
        uint256 fid = whaleOf[from];
        uint256 tid = whaleOf[to];
        uint256 toBal = token.balanceOf(to);

        if (fid != 0) {
            _resetApprovals(from);
            uint256 fromBal = token.balanceOf(from);
            if (fromBal == 0 && (explicitMove || tid != 0 || _eligible(to))) {
                // The whole balance left: the whale goes with it. If the receiver already has a whale, the
                // receiver's whale always stays and the sender's is absorbed, so nobody can erase someone
                // else's whale by sending them more tokens.
                if (tid == 0) {
                    _move(fid, from, to);
                    tid = fid;
                } else {
                    settle = _kill(fid) || settle;
                    emit Absorbed(tid, fid);
                }
            } else if (fromBal < CALF) {
                settle = _kill(fid) || settle;
            } else {
                settle = _setBalance(fid, fromBal) || settle;
            }
        }

        if (tid != 0) {
            settle = _setBalance(tid, toBal) || settle;
        } else if (realBuy && _eligible(to)) {
            _birth(to, toBal);
            born = true;
            if (toBal >= SEAT_MIN) settle = true;
        }

        if (settle) _settleSeats();
        if (born) _maybeRequestDraw();
    }

    // ------------------------------------------------------------ NFT moves

    /// @notice Moving the NFT moves the holder's whole $CACHALOT balance with it.
    function transferFrom(address from, address to, uint256 id) public override(ERC721, IERC721) {
        if (to == address(0)) revert ERC721InvalidReceiver(address(0));
        address holder = _requireOwned(id);
        if (holder != from) revert ERC721IncorrectOwner(from, id, holder);
        _checkAuthorized(holder, _msgSender(), id);
        if (_isSystem(to)) revert CannotHoldWhale(to);
        if (from == to) return;
        if (whaleOf[to] != 0) revert ReceiverHasWhale(to);
        _moving = true;
        token.whaleMoveAll(from, to);
        _moving = false;
    }

    function isApprovedForAll(address holder, address operator) public view override(ERC721, IERC721) returns (bool) {
        return super.isApprovedForAll(holder, operator) && _operatorEpoch[holder][operator] == approvalEpoch[holder] + 1;
    }

    function _setApprovalForAll(address holder, address operator, bool approved) internal override {
        super._setApprovalForAll(holder, operator, approved);
        _operatorEpoch[holder][operator] = approved ? approvalEpoch[holder] + 1 : 0;
    }

    function _getApproved(uint256 id) internal view override returns (address) {
        address a = super._getApproved(id);
        if (a == address(0)) return a;
        return _tokenApprovalEpoch[id] == approvalEpoch[_ownerOf(id)] + 1 ? a : address(0);
    }

    function _approve(address to, uint256 id, address auth, bool emitEvent) internal override {
        super._approve(to, id, auth, emitEvent);
        _tokenApprovalEpoch[id] = approvalEpoch[_ownerOf(id)] + 1;
    }

    // ---------------------------------------------------------------- views

    function tokenURI(uint256 id) public view override returns (string memory) {
        _requireOwned(id);
        return art.tokenURI(whaleInfo(id), token.totalSupply());
    }

    function contractURI() external view returns (string memory) {
        return art.contractURI();
    }

    function artLocked() external view returns (bool) {
        return art.locked();
    }

    function whaleInfo(uint256 id) public view returns (WhaleView memory v) {
        Whale storage w = _whales[id];
        if (w.bornAt == 0) revert NoWhale();
        v.id = id;
        v.owner = _ownerOf(id);
        v.balance = w.balance;
        v.form = _form(w);
        v.drawn = w.drawn;
        v.formerCachalot = w.formerCachalot;
        v.seated = w.seated;
        v.bornAt = w.bornAt;
        if (w.drawn) {
            v.breed = w.breed;
            (, v.serial, v.breedCount) = breedOfSlot(w.slot);
        }
    }

    /// @notice The whale of a wallet. Reverts with NoWhale if it has none.
    function whaleOfWallet(address wallet) external view returns (WhaleView memory) {
        return whaleInfo(whaleOf[wallet]);
    }

    function seats() external view returns (uint256[] memory) {
        return _seats;
    }

    /// @notice Whales with at least 1% that do not hold a seat.
    function challengers() external view returns (uint256[] memory out) {
        uint256 n = _big.length;
        uint256 k;
        out = new uint256[](n);
        for (uint256 i; i < n; ++i) {
            if (!_whales[_big[i]].seated) out[k++] = _big[i];
        }
        assembly {
            mstore(out, k)
        }
    }

    function stats()
        external
        view
        returns (
            uint256 live,
            uint256 born,
            uint256 seatsTaken,
            uint256 eaten,
            uint256 supply,
            bool isAwake,
            uint256 openedAt,
            uint256 waitingForBreed
        )
    {
        return (
            liveCount,
            totalBorn,
            _seats.length,
            token.krakenEaten(),
            token.totalSupply(),
            awake,
            token.tradingOpenedAt(),
            _queue.length - queueHead
        );
    }

    /// @notice How many slots each breed has, in breed order. The 10,000 slots are numbered in this order.
    function breedCounts() public pure returns (uint16[12] memory c) {
        c = [uint16(2400), 2000, 1600, 1200, 900, 700, 500, 330, 200, 110, 45, 15];
    }

    function breedOfSlot(uint256 slot) public pure returns (uint8 breed, uint16 serial, uint16 count) {
        uint16[12] memory c = breedCounts();
        uint256 start;
        for (uint8 i; i < 12; ++i) {
            if (slot < start + c[i]) return (i, uint16(slot - start + 1), c[i]);
            start += c[i];
        }
        revert NoWhale();
    }

    function supportsInterface(bytes4 interfaceId) public view override(ERC721, ERC2981, IERC165) returns (bool) {
        return interfaceId == bytes4(0x49064906) || ERC721.supportsInterface(interfaceId)
            || ERC2981.supportsInterface(interfaceId);
    }

    // ------------------------------------------------------------ internals

    function _form(Whale storage w) private view returns (uint8) {
        if (w.seated) return 5;
        uint256 b = w.balance;
        if (b >= SEAT_MIN) return 4;
        if (b >= ALPHA) return 3;
        if (b >= HUNTER) return 2;
        return 1;
    }

    function _birth(address to, uint256 bal) private {
        uint256 id = ++totalBorn;
        ++liveCount;
        whaleOf[to] = id;
        boughtEarly[to] = false;
        _whales[id].bornAt = uint64(block.timestamp);
        _mint(to, id);
        _queue.push(id);
        emit Born(id, to, bal);
        _setBalance(id, bal);
    }

    /// @return involved true when the seat list may need to change.
    function _kill(uint256 id) private returns (bool involved) {
        Whale storage w = _whales[id];
        address holder = _ownerOf(id);
        involved = _bigIndex[id] != 0;
        if (involved) _bigRemove(id);
        if (w.seated) {
            _unseat(id);
            involved = true;
        }
        if (w.drawn) _releaseSlot(w.slot);
        delete _whales[id];
        whaleOf[holder] = 0;
        --liveCount;
        _burn(id);
        emit Died(id, holder);
    }

    function _move(uint256 id, address from, address to) private {
        whaleOf[from] = 0;
        whaleOf[to] = id;
        _update(to, id, address(0));
        emit Moved(id, from, to);
    }

    /// @return involved true when the seat list may need to change.
    function _setBalance(uint256 id, uint256 bal) private returns (bool involved) {
        Whale storage w = _whales[id];
        if (bal > w.balance) w.raisedBlock = uint48(block.number);
        w.balance = uint96(bal);
        bool big = bal >= SEAT_MIN;
        bool wasBig = _bigIndex[id] != 0;
        if (big && !wasBig) {
            _big.push(id);
            _bigIndex[id] = _big.length;
        } else if (!big && wasBig) {
            _bigRemove(id);
            if (w.seated) _unseat(id);
        }
        emit MetadataUpdate(id);
        return big || wasBig;
    }

    function _bigRemove(uint256 id) private {
        uint256 i = _bigIndex[id] - 1;
        uint256 last = _big[_big.length - 1];
        _big[i] = last;
        _bigIndex[last] = i + 1;
        _big.pop();
        delete _bigIndex[id];
    }

    function _seat(uint256 id) private {
        _seats.push(id);
        Whale storage w = _whales[id];
        w.seated = true;
        w.formerCachalot = true;
        emit SeatTaken(id);
        emit MetadataUpdate(id);
    }

    function _unseat(uint256 id) private {
        uint256 n = _seats.length;
        for (uint256 i; i < n; ++i) {
            if (_seats[i] == id) {
                _seats[i] = _seats[n - 1];
                _seats.pop();
                break;
            }
        }
        _whales[id].seated = false;
        emit SeatLost(id);
        emit MetadataUpdate(id);
    }

    /// @dev Fills free seats with the largest Challengers, then lets a Challenger take the smallest seat
    /// when it holds at least 0.1% more. Ties keep the whale already seated. A Challenger whose balance went
    /// up in this block waits for the next block, so tokens borrowed and repaid in one transaction
    /// (a flash loan) can never take a seat.
    function _settleSeats() private {
        for (uint256 round; round <= SEATS; ++round) {
            uint256 c;
            uint256 cBal;
            uint256 n = _big.length;
            for (uint256 i; i < n; ++i) {
                uint256 id = _big[i];
                Whale storage w = _whales[id];
                if (!w.seated && w.balance > cBal && w.raisedBlock != block.number) {
                    c = id;
                    cBal = w.balance;
                }
            }
            if (c == 0) return;
            if (_seats.length < SEATS) {
                _seat(c);
                continue;
            }
            uint256 s;
            uint256 sBal = type(uint256).max;
            for (uint256 j; j < SEATS; ++j) {
                uint256 id = _seats[j];
                uint256 b = _whales[id].balance;
                if (b < sBal) {
                    s = id;
                    sBal = b;
                }
            }
            if (cBal < sBal + OVERTAKE_MARGIN) return;
            _unseat(s);
            _seat(c);
        }
    }

    function _resetApprovals(address holder) private {
        uint64 e = ++approvalEpoch[holder];
        emit ApprovalsReset(holder, e);
    }

    function _isSystem(address a) private view returns (bool) {
        return a == address(token) || a == address(this) || a == hook || a == poolManager || a == DEAD;
    }

    /// @dev Plain wallets, EIP-7702 wallets, and contracts that opted in.
    function _eligible(address a) private view returns (bool) {
        if (a == address(0) || _isSystem(a)) return false;
        if (optedIn[a]) return true;
        uint256 size;
        assembly {
            size := extcodesize(a)
        }
        if (size == 0) return true;
        if (size != 23) return false;
        bytes memory code = a.code;
        return code[0] == 0xef && code[1] == 0x01 && code[2] == 0x00;
    }

    // ---------------------------------------------------------- breed draws

    function _maybeRequestDraw() private {
        if (drawInFlight) return;
        uint256 head = queueHead;
        uint256 len = _queue.length;
        if (head >= len) return;
        // Low level calls, so a wrong Entropy address or a broken answer can never block a buy.
        (bool ok, bytes memory ret) =
            address(entropy).staticcall(abi.encodeCall(IEntropyV2.getFeeV2, (DRAW_GAS)));
        if (!ok || ret.length < 32) {
            emit DrawFailed();
            return;
        }
        uint256 fee = abi.decode(ret, (uint256));
        if (address(this).balance < fee) {
            emit DrawWaitingForFunds(fee, address(this).balance);
            return;
        }
        uint256 end = head + DRAW_BATCH;
        if (end > len) end = len;
        (ok, ret) = address(entropy).call{value: fee}(abi.encodeCall(IEntropyV2.requestV2, (DRAW_GAS)));
        if (!ok || ret.length < 32) {
            emit DrawFailed();
            return;
        }
        uint256 seq = abi.decode(ret, (uint256));
        if (seq > type(uint64).max) {
            emit DrawFailed();
            return;
        }
        drawInFlight = true;
        drawSeq = uint64(seq);
        drawEnd = end;
        drawRequestedAt = block.timestamp;
        emit DrawRequested(uint64(seq), head, end, fee);
    }

    function getEntropy() internal view override returns (address) {
        return address(entropy);
    }

    function entropyCallback(uint64 sequence, address, bytes32 randomNumber) internal override {
        if (!drawInFlight || sequence != drawSeq) return;
        uint256 end = drawEnd;
        for (uint256 i = queueHead; i < end; ++i) {
            uint256 id = _queue[i];
            Whale storage w = _whales[id];
            if (w.drawn) continue;
            if (w.bornAt == 0) {
                // A whale that died while waiting still uses up its pick, so that killing it cannot shift
                // the picks of the whales after it. The slot goes back after the draw.
                if (freeSlots != 0) {
                    _pendingRelease.push(_takeSlot(uint256(keccak256(abi.encode(randomNumber, id))) % freeSlots));
                }
                continue;
            }
            if (freeSlots == 0) _flushPendingReleases();
            if (freeSlots == 0) continue;
            uint256 slot = _takeSlot(uint256(keccak256(abi.encode(randomNumber, id))) % freeSlots);
            (uint8 breed, uint16 serial,) = breedOfSlot(slot);
            w.slot = uint16(slot);
            w.breed = breed;
            w.drawn = true;
            emit BreedDrawn(id, breed, serial);
            emit MetadataUpdate(id);
        }
        queueHead = end;
        drawInFlight = false;
        _flushPendingReleases();
    }

    function _slotAt(uint256 i) private view returns (uint256) {
        uint256 v = _slotSwap[i];
        return v == 0 ? i : v - 1;
    }

    function _takeSlot(uint256 i) private returns (uint256 slot) {
        uint256 last = freeSlots - 1;
        slot = _slotAt(i);
        if (i != last) _slotSwap[i] = _slotAt(last) + 1;
        delete _slotSwap[last];
        freeSlots = last;
    }

    function _releaseSlot(uint256 slot) private {
        if (drawInFlight) {
            _pendingRelease.push(slot);
            return;
        }
        _slotSwap[freeSlots] = slot + 1;
        ++freeSlots;
    }

    function _flushPendingReleases() private {
        uint256 n = _pendingRelease.length;
        for (uint256 i; i < n; ++i) {
            _slotSwap[freeSlots] = _pendingRelease[i] + 1;
            ++freeSlots;
        }
        delete _pendingRelease;
    }
}
