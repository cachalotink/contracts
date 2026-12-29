// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {Ownable, Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {IUnlockCallback} from "v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {Currency} from "v4-core/src/types/Currency.sol";
import {BalanceDelta} from "v4-core/src/types/BalanceDelta.sol";
import {ModifyLiquidityParams} from "v4-core/src/types/PoolOperation.sol";
import {ICachalotWhales, ICachalotHook} from "./interfaces/ICachalot.sol";

/// @title $CACHALOT
/// @notice Fixed supply token. Every balance change is reported to the whale contract, which grows,
/// shrinks, moves or burns the holder's whale. There is no mint function after construction.
/// @dev The whole supply is minted to this contract, never to the team. `seed` puts all of it into the
/// official Uniswap v4 pool as liquidity owned by this contract, which has no way to remove it. So the
/// team never holds a single token and the liquidity is locked for good.
/// Owner powers, all one time and all before trading: `setup`, `seed`, `openTrading`.
contract CachalotToken is ERC20, Ownable2Step, IUnlockCallback {
    uint256 public constant SUPPLY = 1_000_000_000e18;
    /// @notice Max per wallet until the whales wake: 0.5% of the starting supply.
    uint256 public constant EARLY_WALLET_CAP = 5_000_000e18;
    /// @notice The official pool: native ETH against $CACHALOT, LP fee 0, tick spacing 200.
    int24 public constant TICK_SPACING = 200;
    /// @dev Rounding left over after seeding is burned. More than this means the seed was set up wrong.
    uint256 public constant MAX_SEED_DUST = 1_000e18;

    address public whales;
    address public hook;
    address public poolManager;

    /// @notice Liquidity this contract put into the official pool. 0 before `seed`.
    uint128 public seededLiquidity;
    /// @notice Timestamp trading opened, 0 before.
    uint256 public tradingOpenedAt;
    /// @notice Total burned by the Kraken (1% of tokens sold in the official pool).
    uint256 public krakenEaten;

    /// @dev Tokens the official pool owes a buyer in the swap now running. Cleared on use.
    uint256 private transient _buyCredit;
    /// @dev True only while `seed` runs, so the unlock callback and the transfer into the pool can only
    /// happen from there.
    bool private transient _seeding;

    event Setup(address whales, address hook, address poolManager);
    event Seeded(uint160 sqrtPriceX96, int24 tickLower, int24 tickUpper, uint128 liquidity, uint256 tokens, uint256 dustBurned);
    event TradingOpened(uint256 timestamp);
    event KrakenAte(uint256 amount, uint256 totalEaten);

    error AlreadySet();
    error NotSet();
    error WrongSetup();
    error OnlyHook();
    error OnlyWhales();
    error OnlyPoolManager();
    error AlreadySeeded();
    error NotSeeded();
    error SeedNeedsEth();
    error SeedDustTooLarge(uint256 dust);
    error TradingAlreadyOpen();
    error ArtNotLocked();
    error EarlyWalletCap(address wallet, uint256 balance);
    error OnlyIntoPoolBeforeTrading();

    constructor(address owner_) ERC20("Cachalot", "CACHALOT") Ownable(owner_) {
        _mint(address(this), SUPPLY);
    }

    /// @notice Links the whale contract, the pool hook and the Uniswap v4 PoolManager. Works once, and
    /// only when the hook points back at this token, these whales and this PoolManager.
    function setup(address whales_, address hook_, address poolManager_) external onlyOwner {
        if (whales != address(0)) revert AlreadySet();
        if (whales_ == address(0) || hook_ == address(0) || poolManager_ == address(0)) revert NotSet();
        ICachalotHook h = ICachalotHook(hook_);
        if (h.token() != address(this) || h.whales() != whales_ || h.poolManager() != poolManager_) revert WrongSetup();
        whales = whales_;
        hook = hook_;
        poolManager = poolManager_;
        emit Setup(whales_, hook_, poolManager_);
    }

    /// @notice The key of the official pool.
    function poolKey() public view returns (PoolKey memory) {
        return PoolKey({
            currency0: Currency.wrap(address(0)),
            currency1: Currency.wrap(address(this)),
            fee: 0,
            tickSpacing: TICK_SPACING,
            hooks: IHooks(hook)
        });
    }

    /// @notice Creates the official pool and puts the whole supply into it as liquidity owned by this
    /// contract. Works once. The range must sit at or below the start price, so only tokens go in.
    /// Rounding left over (at most 1,000 tokens) is burned.
    function seed(uint160 sqrtPriceX96, int24 tickLower, int24 tickUpper, uint128 liquidity) external onlyOwner {
        if (whales == address(0)) revert NotSet();
        if (seededLiquidity != 0) revert AlreadySeeded();
        if (liquidity == 0) revert NotSeeded();
        uint256 before = balanceOf(address(this));
        _seeding = true;
        IPoolManager(poolManager).unlock(abi.encode(sqrtPriceX96, tickLower, tickUpper, liquidity));
        _seeding = false;
        seededLiquidity = liquidity;
        uint256 dust = balanceOf(address(this));
        if (dust > MAX_SEED_DUST) revert SeedDustTooLarge(dust);
        if (dust != 0) _burn(address(this), dust);
        emit Seeded(sqrtPriceX96, tickLower, tickUpper, liquidity, before - dust, dust);
    }

    /// @dev Runs only inside `seed`: create the pool, add the liquidity, pay for it in tokens.
    function unlockCallback(bytes calldata data) external returns (bytes memory) {
        if (msg.sender != poolManager || !_seeding) revert OnlyPoolManager();
        (uint160 sqrtPriceX96, int24 tickLower, int24 tickUpper, uint128 liquidity) =
            abi.decode(data, (uint160, int24, int24, uint128));
        IPoolManager pm = IPoolManager(poolManager);
        PoolKey memory key = poolKey();
        pm.initialize(key, sqrtPriceX96);
        (BalanceDelta delta,) = pm.modifyLiquidity(
            key,
            ModifyLiquidityParams({
                tickLower: tickLower,
                tickUpper: tickUpper,
                liquidityDelta: int256(uint256(liquidity)),
                salt: bytes32(0)
            }),
            ""
        );
        if (delta.amount0() != 0) revert SeedNeedsEth();
        uint256 owed = uint256(int256(-delta.amount1()));
        pm.sync(key.currency1);
        _transfer(address(this), poolManager, owed);
        pm.settle();
        return "";
    }

    /// @notice Opens the official pool. Works once, after the pool is seeded and the whale art is locked
    /// for good. By then this contract holds no tokens and the team never held any.
    function openTrading() external onlyOwner {
        if (tradingOpenedAt != 0) revert TradingAlreadyOpen();
        if (seededLiquidity == 0) revert NotSeeded();
        if (!ICachalotWhales(whales).artLocked()) revert ArtNotLocked();
        tradingOpenedAt = block.timestamp;
        emit TradingOpened(block.timestamp);
    }

    /// @notice Called by the hook after a buy in the official pool, with the tokens the buyer receives.
    function creditPoolBuy(uint256 amount) external {
        if (msg.sender != hook) revert OnlyHook();
        _buyCredit = amount;
    }

    /// @notice Burns tokens the hook took from a sale. This is the Kraken.
    function krakenEat(uint256 amount) external {
        if (msg.sender != hook) revert OnlyHook();
        _burn(msg.sender, amount);
        krakenEaten += amount;
        emit KrakenAte(amount, krakenEaten);
    }

    /// @notice Moves a whole balance when a whale NFT is transferred. Only the whale contract can call.
    function whaleMoveAll(address from, address to) external returns (uint256 moved) {
        if (msg.sender != whales) revert OnlyWhales();
        moved = balanceOf(from);
        _transfer(from, to, moved);
    }

    function _update(address from, address to, uint256 value) internal override {
        // Before trading opens, the only move allowed is this contract paying the pool inside `seed`.
        if (tradingOpenedAt == 0 && from != address(0) && to != address(0)) {
            if (!(_seeding && from == address(this) && to == poolManager)) revert OnlyIntoPoolBeforeTrading();
        }
        super._update(from, to, value);
        address w = whales;
        if (from == address(0) || to == address(0) || w == address(0) || from == to) return;

        bool poolBuy;
        if (from == poolManager) {
            uint256 credit = _buyCredit;
            if (credit != 0 && to != hook) {
                poolBuy = value <= credit;
                _buyCredit = 0;
            }
        }

        bool awake = ICachalotWhales(w).awake();
        if (!awake && tradingOpenedAt != 0 && to != poolManager && to != hook) {
            uint256 bal = balanceOf(to);
            if (bal > EARLY_WALLET_CAP) revert EarlyWalletCap(to, bal);
        }

        ICachalotWhales(w).onTransfer(from, to, value, poolBuy);
    }
}
