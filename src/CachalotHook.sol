// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Ownable, Ownable2Step} from "@openzeppelin/contracts/access/Ownable2Step.sol";
import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {Hooks} from "v4-core/src/libraries/Hooks.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {PoolId, PoolIdLibrary} from "v4-core/src/types/PoolId.sol";
import {Currency, CurrencyLibrary} from "v4-core/src/types/Currency.sol";
import {BalanceDelta} from "v4-core/src/types/BalanceDelta.sol";
import {BeforeSwapDelta, BeforeSwapDeltaLibrary, toBeforeSwapDelta} from "v4-core/src/types/BeforeSwapDelta.sol";
import {ModifyLiquidityParams, SwapParams} from "v4-core/src/types/PoolOperation.sol";
import {IUnlockCallback} from "v4-core/src/interfaces/callback/IUnlockCallback.sol";
import {ICachalotToken, ICachalotWhales} from "./interfaces/ICachalot.sol";

/// @title Cachalot pool hook
/// @notice Runs the official ETH/$CACHALOT Uniswap v4 pool:
///  - 3% team fee on every buy and sell, always taken in ETH, sent to the whale contract
///    (which pays the breed draws and forwards the rest to the treasury).
///  - 1% of the tokens sold is burned (the Kraken), once the whales are awake.
///  - Tells the token which transfer is a buy in this pool, so only those buys give birth to whales.
/// @dev Owner power: lower the team fee. It can never go up. Nothing else.
contract CachalotHook is IHooks, IUnlockCallback, Ownable2Step {
    using PoolIdLibrary for PoolKey;

    uint256 public constant BPS = 10_000;
    uint256 public constant KRAKEN_BPS = 100; // 1% of tokens sold
    uint256 public constant MAX_FEE_BPS = 300; // 3%
    uint256 private constant ETH_ID = 0; // ERC-6909 id of native ETH in the PoolManager

    IPoolManager public immutable poolManager;
    ICachalotToken public immutable token;
    address public immutable whales;

    /// @notice Team fee in basis points. Starts at 3%, can only be lowered.
    uint256 public feeBps = MAX_FEE_BPS;
    /// @notice The one pool this hook serves. Zero until initialized.
    PoolId public poolId;
    bool public poolCreated;

    event FeeLowered(uint256 oldBps, uint256 newBps);
    event FeeTaken(bool buy, uint256 ethFee);
    event KrakenBite(uint256 tokens);
    event FeesCollected(uint256 eth);

    error OnlyPoolManager();
    error WrongPool();
    error PoolAlreadyCreated();
    error TradingNotOpen();
    error FeeCanOnlyGoDown();
    error HookNotImplemented();

    constructor(IPoolManager poolManager_, ICachalotToken token_, address whales_, address owner_) Ownable(owner_) {
        poolManager = poolManager_;
        token = token_;
        whales = whales_;
        Hooks.validateHookPermissions(IHooks(address(this)), getHookPermissions());
    }

    function getHookPermissions() public pure returns (Hooks.Permissions memory) {
        return Hooks.Permissions({
            beforeInitialize: true,
            afterInitialize: false,
            beforeAddLiquidity: false,
            afterAddLiquidity: false,
            beforeRemoveLiquidity: false,
            afterRemoveLiquidity: false,
            beforeSwap: true,
            afterSwap: true,
            beforeDonate: false,
            afterDonate: false,
            beforeSwapReturnDelta: true,
            afterSwapReturnDelta: true,
            afterAddLiquidityReturnDelta: false,
            afterRemoveLiquidityReturnDelta: false
        });
    }

    modifier onlyPoolManager() {
        if (msg.sender != address(poolManager)) revert OnlyPoolManager();
        _;
    }

    /// @notice Lowers the team fee. Reverts if the new fee is not lower.
    function lowerFee(uint256 newBps) external onlyOwner {
        if (newBps >= feeBps) revert FeeCanOnlyGoDown();
        emit FeeLowered(feeBps, newBps);
        feeBps = newBps;
    }

    // ------------------------------------------------------------------ hooks

    /// @dev Only one pool, created by the token itself inside `seed`: native ETH against $CACHALOT, LP fee 0.
    function beforeInitialize(address sender, PoolKey calldata key, uint160)
        external
        onlyPoolManager
        returns (bytes4)
    {
        if (poolCreated) revert PoolAlreadyCreated();
        if (
            sender != address(token) || !key.currency0.isAddressZero() || Currency.unwrap(key.currency1) != address(token)
                || address(key.hooks) != address(this) || key.fee != 0 || key.tickSpacing != 200
        ) revert WrongPool();
        poolCreated = true;
        poolId = key.toId();
        return IHooks.beforeInitialize.selector;
    }

    function beforeSwap(address, PoolKey calldata key, SwapParams calldata params, bytes calldata)
        external
        onlyPoolManager
        returns (bytes4, BeforeSwapDelta, uint24)
    {
        _checkPool(key);
        if (token.tradingOpenedAt() == 0) revert TradingNotOpen();

        bool buy = params.zeroForOne; // ETH in, tokens out
        bool exactIn = params.amountSpecified < 0;
        uint256 specified = exactIn ? uint256(-params.amountSpecified) : uint256(params.amountSpecified);
        int128 hookDelta;

        if (buy == exactIn) {
            // The specified side is ETH (ETH paid on an exact-in buy, ETH received on an exact-out sell).
            hookDelta = _takeFee(buy, (specified * feeBps) / BPS);
        } else if (!buy && _awake()) {
            // Exact-in sell: the specified side is the tokens sold. The Kraken takes 1%.
            hookDelta = int128(int256(_bite(specified)));
        }
        return (IHooks.beforeSwap.selector, toBeforeSwapDelta(hookDelta, 0), 0);
    }

    function afterSwap(address, PoolKey calldata key, SwapParams calldata params, BalanceDelta delta, bytes calldata)
        external
        onlyPoolManager
        returns (bytes4, int128)
    {
        _checkPool(key);
        bool buy = params.zeroForOne;
        bool exactIn = params.amountSpecified < 0;
        int128 hookDelta;

        if (buy != exactIn) {
            // The unspecified side is ETH (ETH paid on an exact-out buy, ETH received on an exact-in sell).
            int128 eth = delta.amount0();
            uint256 ethAmount = uint256(int256(eth < 0 ? -eth : eth));
            hookDelta = _takeFee(buy, (ethAmount * feeBps) / BPS);
        } else if (!buy && _awake()) {
            // Exact-out sell: the unspecified side is the tokens sold. The Kraken takes 1%.
            int128 sold = delta.amount1();
            hookDelta = int128(int256(_bite(uint256(int256(sold < 0 ? -sold : sold)))));
        }

        if (buy) {
            int128 out = delta.amount1();
            if (out > 0) token.creditPoolBuy(uint256(int256(out)));
        }
        return (IHooks.afterSwap.selector, hookDelta);
    }

    // ------------------------------------------------------------ fee claims

    /// @notice Turns fees the hook holds as PoolManager claims into ETH for the whale contract.
    /// Claims only appear when the PoolManager had too little ETH at the moment of a swap. Anyone can call.
    function collectFees() external {
        if (poolManager.balanceOf(address(this), ETH_ID) == 0) return;
        poolManager.unlock("");
    }

    function unlockCallback(bytes calldata) external onlyPoolManager returns (bytes memory) {
        uint256 amount = poolManager.balanceOf(address(this), ETH_ID);
        poolManager.burn(address(this), ETH_ID, amount);
        poolManager.take(CurrencyLibrary.ADDRESS_ZERO, whales, amount);
        emit FeesCollected(amount);
        return "";
    }

    // ---------------------------------------------------------------- helpers

    /// @dev Sends the fee in ETH to the whale contract. If the PoolManager holds too little ETH right now
    /// (possible only on a fresh PoolManager), the fee is kept as a claim and collected later.
    function _takeFee(bool buy, uint256 fee) private returns (int128) {
        if (fee == 0) return 0;
        if (address(poolManager).balance >= fee) {
            poolManager.take(CurrencyLibrary.ADDRESS_ZERO, whales, fee);
        } else {
            poolManager.mint(address(this), ETH_ID, fee);
        }
        emit FeeTaken(buy, fee);
        return int128(int256(fee));
    }

    function _bite(uint256 tokensSold) private returns (uint256 eaten) {
        eaten = (tokensSold * KRAKEN_BPS) / BPS;
        if (eaten == 0) return 0;
        poolManager.take(Currency.wrap(address(token)), address(this), eaten);
        token.krakenEat(eaten);
        emit KrakenBite(eaten);
    }

    function _awake() private view returns (bool) {
        return ICachalotWhales(whales).awake();
    }

    function _checkPool(PoolKey calldata key) private view {
        if (PoolId.unwrap(key.toId()) != PoolId.unwrap(poolId)) revert WrongPool();
    }

    // -------------------------------------------------- unused hook functions

    function afterInitialize(address, PoolKey calldata, uint160, int24) external pure returns (bytes4) {
        revert HookNotImplemented();
    }

    function beforeAddLiquidity(address, PoolKey calldata, ModifyLiquidityParams calldata, bytes calldata)
        external
        pure
        returns (bytes4)
    {
        revert HookNotImplemented();
    }

    function afterAddLiquidity(
        address,
        PoolKey calldata,
        ModifyLiquidityParams calldata,
        BalanceDelta,
        BalanceDelta,
        bytes calldata
    ) external pure returns (bytes4, BalanceDelta) {
        revert HookNotImplemented();
    }

    function beforeRemoveLiquidity(address, PoolKey calldata, ModifyLiquidityParams calldata, bytes calldata)
        external
        pure
        returns (bytes4)
    {
        revert HookNotImplemented();
    }

    function afterRemoveLiquidity(
        address,
        PoolKey calldata,
        ModifyLiquidityParams calldata,
        BalanceDelta,
        BalanceDelta,
        bytes calldata
    ) external pure returns (bytes4, BalanceDelta) {
        revert HookNotImplemented();
    }

    function beforeDonate(address, PoolKey calldata, uint256, uint256, bytes calldata)
        external
        pure
        returns (bytes4)
    {
        revert HookNotImplemented();
    }

    function afterDonate(address, PoolKey calldata, uint256, uint256, bytes calldata)
        external
        pure
        returns (bytes4)
    {
        revert HookNotImplemented();
    }
}
