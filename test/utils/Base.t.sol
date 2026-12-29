// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Test} from "forge-std/Test.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {Hooks} from "v4-core/src/libraries/Hooks.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {Currency} from "v4-core/src/types/Currency.sol";
import {BalanceDelta} from "v4-core/src/types/BalanceDelta.sol";
import {ModifyLiquidityParams, SwapParams} from "v4-core/src/types/PoolOperation.sol";
import {PoolSwapTest} from "v4-core/src/test/PoolSwapTest.sol";
import {PoolModifyLiquidityTest} from "v4-core/src/test/PoolModifyLiquidityTest.sol";
import {LiquidityAmounts} from "v4-core/test/utils/LiquidityAmounts.sol";

import {CachalotToken} from "../../src/CachalotToken.sol";
import {CachalotWhales} from "../../src/CachalotWhales.sol";
import {CachalotArt} from "../../src/CachalotArt.sol";
import {CachalotHook} from "../../src/CachalotHook.sol";
import {ICachalotToken, ICachalotArt, IEntropyV2, WhaleView} from "../../src/interfaces/ICachalot.sol";
import {MockEntropy} from "./MockEntropy.sol";

abstract contract Base is Test {
    uint160 constant HOOK_FLAGS = Hooks.BEFORE_INITIALIZE_FLAG | Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_SWAP_FLAG
        | Hooks.BEFORE_SWAP_RETURNS_DELTA_FLAG | Hooks.AFTER_SWAP_RETURNS_DELTA_FLAG;
    int24 constant SPACING = 200;
    /// @dev Start price: 100,000,000 tokens per ETH, so the whole supply is worth 10 ETH at the start.
    int24 constant START_TICK = 184_200;

    uint256 constant CALF = 100_000e18;
    uint256 constant HUNTER = 1_000_000e18;
    uint256 constant ALPHA = 5_000_000e18;
    uint256 constant SEAT_MIN = 10_000_000e18;

    address owner = makeAddr("owner");
    address treasury = makeAddr("treasury");
    address alice = makeAddr("alice");
    address bob = makeAddr("bob");
    address carol = makeAddr("carol");

    IPoolManager manager;
    PoolSwapTest router;
    PoolModifyLiquidityTest lpRouter;
    MockEntropy entropy;
    CachalotToken token;
    CachalotArt art;
    CachalotWhales whales;
    CachalotHook hook;
    PoolKey key;

    function setUp() public virtual {
        manager = IPoolManager(deployCode("PoolManager.sol:PoolManager", abi.encode(address(this))));
        // The real PoolManager on Ink holds ETH from every v4 pool (about 537 ETH on 29 Dec 2026).
        vm.deal(address(manager), 100 ether);
        router = new PoolSwapTest(manager);
        lpRouter = new PoolModifyLiquidityTest(manager);
        entropy = new MockEntropy();
        _deployCachalot(address(manager), _entropyToUse());
        _uploadTinyArt();
        _createPoolAndLiquidity();
        if (_openAtSetup()) {
            vm.prank(owner);
            token.openTrading();
        }
        _fund(alice);
        _fund(bob);
        _fund(carol);
    }

    function _openAtSetup() internal pure virtual returns (bool) {
        return true;
    }

    function _entropyToUse() internal virtual returns (IEntropyV2) {
        return IEntropyV2(address(entropy));
    }

    function _deployCachalot(address pm, IEntropyV2 entropy_) internal {
        token = new CachalotToken(owner);
        art = new CachalotArt(owner);
        whales = new CachalotWhales(owner, treasury, ICachalotToken(address(token)), ICachalotArt(address(art)), entropy_);
        address hookAddr = address(uint160(0x4444 << 144) | HOOK_FLAGS);
        deployCodeTo(
            "CachalotHook.sol:CachalotHook",
            abi.encode(pm, address(token), address(whales), owner),
            hookAddr
        );
        hook = CachalotHook(hookAddr);
        vm.startPrank(owner);
        token.setup(address(whales), address(hook), pm);
        whales.setup(address(hook), pm);
        vm.stopPrank();
        key = PoolKey({
            currency0: Currency.wrap(address(0)),
            currency1: Currency.wrap(address(token)),
            fee: 0,
            tickSpacing: SPACING,
            hooks: IHooks(address(hook))
        });
    }

    function _uploadTinyArt() internal {
        vm.startPrank(owner);
        for (uint8 b; b < 12; ++b) {
            for (uint8 f = 1; f <= 5; ++f) {
                art.addChunk(b, f, abi.encodePacked("RIFF", b, f));
            }
        }
        art.lock();
        vm.stopPrank();
    }

    function _createPoolAndLiquidity() internal {
        int24 lower = TickMath.minUsableTick(SPACING);
        uint128 liq = LiquidityAmounts.getLiquidityForAmount1(
            TickMath.getSqrtPriceAtTick(lower), TickMath.getSqrtPriceAtTick(START_TICK), token.balanceOf(address(token)) - 1e18
        );
        vm.prank(owner);
        token.seed(TickMath.getSqrtPriceAtTick(START_TICK), lower, START_TICK, liq);
    }

    function _fund(address who) internal {
        vm.deal(who, 1_000 ether);
    }

    // ---------------------------------------------------------- swap helpers

    function _buy(address who, uint256 ethIn) internal returns (BalanceDelta d) {
        vm.prank(who);
        d = router.swap{value: ethIn}(
            key,
            SwapParams({zeroForOne: true, amountSpecified: -int256(ethIn), sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1}),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        );
    }

    function _buyExactTokens(address who, uint256 tokensOut, uint256 maxEth) internal returns (BalanceDelta d) {
        vm.prank(who);
        d = router.swap{value: maxEth}(
            key,
            SwapParams({zeroForOne: true, amountSpecified: int256(tokensOut), sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1}),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        );
    }

    function _sell(address who, uint256 tokensIn) internal returns (BalanceDelta d) {
        vm.startPrank(who);
        token.approve(address(router), type(uint256).max);
        d = router.swap(
            key,
            SwapParams({zeroForOne: false, amountSpecified: -int256(tokensIn), sqrtPriceLimitX96: TickMath.MAX_SQRT_PRICE - 1}),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        );
        vm.stopPrank();
    }

    function _sellForExactEth(address who, uint256 ethOut) internal returns (BalanceDelta d) {
        vm.startPrank(who);
        token.approve(address(router), type(uint256).max);
        d = router.swap(
            key,
            SwapParams({zeroForOne: false, amountSpecified: int256(ethOut), sqrtPriceLimitX96: TickMath.MAX_SQRT_PRICE - 1}),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        );
        vm.stopPrank();
    }

    /// @dev Buys until `who` holds at least `target` tokens, in steps small enough for the early cap.
    function _buyUpTo(address who, uint256 target) internal {
        for (uint256 i; i < 60 && token.balanceOf(who) < target; ++i) {
            uint256 missing = target - token.balanceOf(who);
            _buyExactTokens(who, missing, 50 ether);
        }
    }

    function _wake() internal {
        vm.warp(token.tradingOpenedAt() + 10 minutes);
        vm.prank(owner);
        whales.wake();
    }

    /// @dev Seats are handed out from the next block on, so a flash loan cannot take one.
    function _settle() internal {
        vm.roll(block.number + 1);
        whales.settleSeats();
    }

    function _deliverDraw(bytes32 rnd) internal returns (uint256 gasUsed) {
        uint64 seq = whales.drawSeq();
        gasUsed = entropy.fulfill(seq, rnd);
    }

    function _info(address who) internal view returns (WhaleView memory) {
        return whales.whaleOfWallet(who);
    }
}
