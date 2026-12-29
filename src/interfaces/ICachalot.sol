// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

/// @notice The $CACHALOT token, as the whale contract and the pool hook see it.
interface ICachalotToken {
    function balanceOf(address account) external view returns (uint256);
    function totalSupply() external view returns (uint256);
    function tradingOpenedAt() external view returns (uint256);
    function krakenEaten() external view returns (uint256);
    function creditPoolBuy(uint256 amount) external;
    function krakenEat(uint256 amount) external;
    function whaleMoveAll(address from, address to) external returns (uint256 moved);
}

/// @notice The whale NFT contract, as the token and the pool hook see it.
interface ICachalotWhales {
    function onTransfer(address from, address to, uint256 amount, bool poolBuy) external;
    function awake() external view returns (bool);
    function artLocked() external view returns (bool);
}

/// @notice The pool hook, as the token and the whale contract check it during setup.
interface ICachalotHook {
    function token() external view returns (address);
    function whales() external view returns (address);
    function poolManager() external view returns (address);
}

/// @notice Everything the art contract needs to describe one whale.
struct WhaleView {
    uint256 id;
    address owner;
    uint256 balance;
    uint8 form; // 1 Calf, 2 Hunter, 3 Alpha, 4 Challenger, 5 Cachalot
    uint8 breed; // 0 to 11, only meaningful when drawn
    uint16 serial; // 1 based number within the breed
    uint16 breedCount; // how many slots the breed has
    bool drawn;
    bool formerCachalot;
    bool seated;
    uint64 bornAt;
}

interface ICachalotArt {
    function locked() external view returns (bool);
    function tokenURI(WhaleView calldata w, uint256 supply) external view returns (string memory);
    function contractURI() external view returns (string memory);
}

/// @notice The parts of Pyth Entropy V2 this project uses.
interface IEntropyV2 {
    function requestV2(uint32 gasLimit) external payable returns (uint64 assignedSequenceNumber);
    function getFeeV2(uint32 gasLimit) external view returns (uint128 feeAmount);
}

/// @notice Same shape as Pyth's IEntropyConsumer: Entropy calls _entropyCallback, which checks the caller.
abstract contract EntropyConsumer {
    function _entropyCallback(uint64 sequence, address provider, bytes32 randomNumber) external {
        address entropy = getEntropy();
        require(entropy != address(0), "Entropy address not set");
        require(msg.sender == entropy, "Only Entropy can call this function");
        entropyCallback(sequence, provider, randomNumber);
    }

    function getEntropy() internal view virtual returns (address);

    function entropyCallback(uint64 sequence, address provider, bytes32 randomNumber) internal virtual;
}
