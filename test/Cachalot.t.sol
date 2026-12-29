// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Base} from "./utils/Base.t.sol";
import {IERC721Errors} from "@openzeppelin/contracts/interfaces/draft-IERC6093.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {IHooks} from "v4-core/src/interfaces/IHooks.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {PoolIdLibrary} from "v4-core/src/types/PoolId.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {StateLibrary} from "v4-core/src/libraries/StateLibrary.sol";
import {Currency} from "v4-core/src/types/Currency.sol";
import {BalanceDelta} from "v4-core/src/types/BalanceDelta.sol";
import {ModifyLiquidityParams, SwapParams} from "v4-core/src/types/PoolOperation.sol";
import {PoolSwapTest} from "v4-core/src/test/PoolSwapTest.sol";
import {LiquidityAmounts} from "v4-core/test/utils/LiquidityAmounts.sol";
import {CachalotToken} from "../src/CachalotToken.sol";
import {CachalotWhales} from "../src/CachalotWhales.sol";
import {CachalotHook} from "../src/CachalotHook.sol";
import {CachalotArt} from "../src/CachalotArt.sol";
import {ICachalotToken, ICachalotArt, IEntropyV2} from "../src/interfaces/ICachalot.sol";
import {WhaleView} from "../src/interfaces/ICachalot.sol";

/// @dev A contract that buys through the test router, to check contracts get no whale unless they opt in.
contract ContractBuyer {
    function buy(PoolSwapTest r, PoolKey calldata k) external payable {
        r.swap{value: msg.value}(
            k,
            SwapParams({zeroForOne: true, amountSpecified: -int256(msg.value), sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1}),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        );
    }

    function optIn(CachalotWhales w) external {
        w.optIn();
    }

    receive() external payable {}
}

contract CachalotTest is Base {
    using PoolIdLibrary for PoolKey;
    // ------------------------------------------------------------ launch

    function test_TeamHoldsNothingAndSupplyIsInPool() public view {
        assertEq(token.balanceOf(owner), 0);
        assertEq(token.balanceOf(address(token)), 0);
        assertEq(token.balanceOf(address(manager)), token.totalSupply());
        assertGt(token.totalSupply(), 999_999_998e18);
        assertGt(token.tradingOpenedAt(), 0);
        // The liquidity belongs to the token contract, which has no way to remove it.
        (uint128 liq,,) = StateLibrary.getPositionInfo(
            manager, key.toId(), address(token), TickMath.minUsableTick(SPACING), START_TICK, bytes32(0)
        );
        assertEq(liq, token.seededLiquidity());
        assertGt(liq, 0);
    }

    function test_SeedOnlyOnceAndCallbackIsClosed() public {
        vm.prank(owner);
        vm.expectRevert(CachalotToken.AlreadySeeded.selector);
        token.seed(TickMath.getSqrtPriceAtTick(START_TICK), TickMath.minUsableTick(SPACING), START_TICK, 1);
        vm.prank(address(manager));
        vm.expectRevert(CachalotToken.OnlyPoolManager.selector);
        token.unlockCallback("");
    }

    function test_SetupRejectsContractsThatDoNotMatch() public {
        CachalotToken t = new CachalotToken(owner);
        vm.prank(owner);
        vm.expectRevert(CachalotToken.WrongSetup.selector);
        t.setup(address(whales), address(hook), address(manager));
        CachalotWhales w = new CachalotWhales(
            owner, treasury, ICachalotToken(address(token)), ICachalotArt(address(art)), IEntropyV2(address(entropy))
        );
        vm.prank(owner);
        vm.expectRevert(CachalotWhales.WrongSetup.selector);
        w.setup(address(hook), address(manager));
    }

    function test_OpenTradingOnlyOnce() public {
        vm.prank(owner);
        vm.expectRevert(CachalotToken.TradingAlreadyOpen.selector);
        token.openTrading();
    }

    function test_SetupOnlyOnce() public {
        vm.startPrank(owner);
        vm.expectRevert(CachalotToken.AlreadySet.selector);
        token.setup(alice, alice, alice);
        vm.expectRevert(CachalotWhales.AlreadySet.selector);
        whales.setup(alice, alice);
        vm.stopPrank();
    }

    function test_ArtIsLockedForever() public {
        assertTrue(art.locked());
        vm.startPrank(owner);
        vm.expectRevert();
        art.addChunk(0, 1, "x");
        vm.expectRevert();
        art.clearCard(0, 1);
        vm.stopPrank();
    }

    function test_SecondPoolWithOurHookIsRejected() public {
        PoolKey memory k2 = key;
        k2.tickSpacing = 60;
        vm.prank(owner);
        vm.expectRevert();
        manager.initialize(k2, TickMath.getSqrtPriceAtTick(0));
    }

    // -------------------------------------------------------------- fees

    function test_BuyExactIn_TakesThreePercentInEth() public {
        _wake();
        uint256 before = address(whales).balance;
        BalanceDelta d = _buy(alice, 1 ether);
        assertEq(-d.amount0(), 1 ether);
        // the fee arrived, and the first breed draw was paid from it
        assertEq(address(whales).balance - before + entropy.fee(), 0.03 ether);
        assertGt(token.balanceOf(alice), 0);
    }

    function test_FeeBecomesAClaimWhenPoolManagerHasNoEth() public {
        _wake();
        vm.deal(address(manager), 0);
        uint256 before = address(whales).balance;
        _buy(alice, 1 ether);
        assertEq(address(whales).balance, before);
        assertEq(manager.balanceOf(address(hook), 0), 0.03 ether);
        hook.collectFees();
        assertEq(address(whales).balance - before, 0.03 ether);
        assertEq(manager.balanceOf(address(hook), 0), 0);
    }

    function test_BuyExactOut_FeeIsThreePercentOfPoolEth() public {
        uint256 before = address(whales).balance;
        BalanceDelta d = _buyExactTokens(alice, 2_000_000e18, 10 ether);
        uint256 paid = uint256(int256(-d.amount0()));
        uint256 fee = address(whales).balance - before;
        assertEq(token.balanceOf(alice), 2_000_000e18);
        assertApproxEqAbs(fee, ((paid - fee) * 300) / 10_000, 1);
    }

    function test_SellExactIn_FeeAndNoBurnBeforeWake() public {
        _buy(alice, 0.01 ether);
        uint256 bal = token.balanceOf(alice);
        uint256 before = address(whales).balance;
        BalanceDelta d = _sell(alice, bal);
        uint256 got = uint256(int256(d.amount0()));
        uint256 fee = address(whales).balance - before;
        assertApproxEqAbs(fee, ((got + fee) * 300) / 10_000, 1);
        assertEq(token.krakenEaten(), 0);
    }

    function test_SellExactIn_KrakenEatsOnePercentAfterWake() public {
        _wake();
        _buy(alice, 0.05 ether);
        uint256 sold = token.balanceOf(alice) / 2;
        uint256 supply = token.totalSupply();
        _sell(alice, sold);
        assertEq(token.krakenEaten(), sold / 100);
        assertEq(supply - token.totalSupply(), sold / 100);
    }

    function test_SellExactOut_FeeAndBurn() public {
        _wake();
        _buy(alice, 0.05 ether);
        uint256 balBefore = token.balanceOf(alice);
        uint256 ethBefore = alice.balance;
        uint256 feeBefore = address(whales).balance;
        _sellForExactEth(alice, 0.01 ether);
        uint256 tokensPaid = balBefore - token.balanceOf(alice);
        assertEq(alice.balance - ethBefore, 0.01 ether);
        uint256 fee = address(whales).balance - feeBefore;
        assertApproxEqAbs(fee, (0.01 ether * 300) / 10_000, 1);
        // the Kraken took 1% of what the pool received, on top of it
        assertApproxEqAbs(token.krakenEaten(), (tokensPaid * 100) / 10_100, 1);
    }

    function test_FeeCanOnlyGoDown() public {
        vm.startPrank(owner);
        hook.lowerFee(200);
        vm.expectRevert(CachalotHook.FeeCanOnlyGoDown.selector);
        hook.lowerFee(250);
        vm.expectRevert(CachalotHook.FeeCanOnlyGoDown.selector);
        hook.lowerFee(200);
        vm.stopPrank();
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(Ownable.OwnableUnauthorizedAccount.selector, alice));
        hook.lowerFee(100);

        _wake();
        uint256 before = address(whales).balance;
        _buy(alice, 1 ether);
        assertEq(address(whales).balance - before + entropy.fee(), 0.02 ether);
    }

    function test_EarlyWalletCapUntilWake() public {
        _buyUpTo(alice, 4_900_000e18);
        vm.expectRevert();
        _buyExactTokens(alice, 200_000e18, 10 ether);
        _wake();
        _buyExactTokens(alice, 200_000e18, 10 ether);
        assertEq(token.balanceOf(alice), 5_100_000e18);
    }

    // ------------------------------------------------------------- wake

    function test_WakeRules() public {
        vm.prank(owner);
        vm.expectRevert(CachalotWhales.TooEarly.selector);
        whales.wake();
        vm.warp(block.timestamp + 9 minutes);
        vm.prank(owner);
        vm.expectRevert(CachalotWhales.TooEarly.selector);
        whales.wake();
        vm.prank(alice);
        vm.expectRevert(CachalotWhales.TooEarly.selector);
        whales.wake();
        vm.warp(block.timestamp + 24 hours);
        vm.prank(alice);
        whales.wake();
        assertTrue(whales.awake());
        vm.prank(owner);
        vm.expectRevert(CachalotWhales.AlreadyAwake.selector);
        whales.wake();
    }

    // ------------------------------------------------------------ births

    function test_BuyAfterWake_BirthsCalfThenBreedIsDrawn() public {
        _wake();
        _buyUpTo(alice, 200_000e18);
        WhaleView memory w = _info(alice);
        assertEq(w.id, 1);
        assertEq(w.form, 1);
        assertFalse(w.drawn);
        assertTrue(whales.drawInFlight());
        assertEq(whales.ownerOf(1), alice);

        _deliverDraw(keccak256("one"));
        w = _info(alice);
        assertTrue(w.drawn);
        assertLt(w.breed, 12);
        assertGe(w.serial, 1);
        assertLe(w.serial, w.breedCount);
        assertEq(whales.freeSlots(), 9_999);
        assertFalse(whales.drawInFlight());
    }

    function test_BuyBelowCalf_NoWhale() public {
        _wake();
        _buyUpTo(alice, 50_000e18);
        assertEq(whales.whaleOf(alice), 0);
    }

    function test_SmallBuysOnTopOfABalanceGiveNoWhale() public {
        _wake();
        // Alice holds 0.006%, then buys 0.006% more: 0.012% in total, but no single buy reached 0.01%.
        _buyExactTokens(alice, 60_000e18, 1 ether);
        _buyExactTokens(alice, 60_000e18, 1 ether);
        assertGe(token.balanceOf(alice), CALF);
        assertEq(whales.whaleOf(alice), 0);
        // A dust buy by a wallet that was handed tokens gives nothing either, and costs no draw.
        _buyUpTo(bob, 300_000e18);
        uint256 bobAll = token.balanceOf(bob);
        vm.prank(bob);
        token.transfer(carol, bobAll - 1);
        _buy(carol, 30);
        assertEq(whales.whaleOf(carol), 0);
        // One buy of at least 0.01% does give birth.
        _buyExactTokens(alice, CALF, 1 ether);
        assertGt(whales.whaleOf(alice), 0);
    }

    function test_EarlyBuyersAreGivenWhalesAfterWake() public {
        _buyUpTo(alice, 300_000e18);
        _buyUpTo(bob, 2_000_000e18);
        assertTrue(whales.boughtEarly(alice));
        assertEq(whales.whaleOf(alice), 0);
        _wake();
        address[] memory list = new address[](3);
        list[0] = alice;
        list[1] = bob;
        list[2] = carol; // never bought, skipped
        whales.claimEarly(list);
        assertEq(_info(alice).form, 1);
        assertEq(_info(bob).form, 2);
        assertEq(whales.whaleOf(carol), 0);
        assertEq(whales.liveCount(), 2);
    }

    function test_PartialTransferToEmptyWallet_NoWhale() public {
        _wake();
        _buyUpTo(alice, 1_000_000e18);
        vm.prank(alice);
        token.transfer(carol, 500_000e18);
        assertEq(whales.whaleOf(carol), 0);
        assertEq(_info(alice).balance, 500_000e18);
    }

    function test_WholeBalanceTransferMovesTheSameWhale() public {
        _wake();
        _buyUpTo(alice, 1_000_000e18);
        _deliverDraw(bytes32(uint256(7)));
        WhaleView memory before = _info(alice);
        uint256 all = token.balanceOf(alice);
        vm.prank(alice);
        token.transfer(carol, all);
        WhaleView memory after_ = _info(carol);
        assertEq(after_.id, before.id);
        assertEq(after_.breed, before.breed);
        assertEq(after_.serial, before.serial);
        assertEq(whales.whaleOf(alice), 0);
        assertEq(whales.ownerOf(before.id), carol);
    }

    function test_TransferIntoWhaleGrowsIt() public {
        _wake();
        _buyUpTo(alice, 200_000e18);
        _buyUpTo(bob, 2_000_000e18);
        vm.prank(bob);
        token.transfer(alice, 1_000_000e18);
        assertEq(_info(alice).form, 2);
        assertEq(_info(bob).form, 2);
    }

    function test_WholeBalanceIntoBiggerWhale_SmallerIsAbsorbed() public {
        _wake();
        _buyUpTo(alice, 200_000e18);
        _buyUpTo(bob, 2_000_000e18);
        uint256 aliceId = whales.whaleOf(alice);
        uint256 bobId = whales.whaleOf(bob);
        uint256 all = token.balanceOf(alice);
        vm.prank(alice);
        token.transfer(bob, all);
        assertEq(whales.whaleOf(bob), bobId);
        assertEq(whales.whaleOf(alice), 0);
        vm.expectRevert();
        whales.ownerOf(aliceId);
        assertEq(whales.liveCount(), 1);
    }

    function test_WholeBalanceOfBiggerWhaleIntoSmaller_ReceiverStays() public {
        _wake();
        _buyUpTo(alice, 2_000_000e18);
        _buyUpTo(bob, 200_000e18);
        uint256 aliceId = whales.whaleOf(alice);
        uint256 bobId = whales.whaleOf(bob);
        uint8 bobBreed = _info(bob).breed;
        uint256 all = token.balanceOf(alice);
        vm.prank(alice);
        token.transfer(bob, all);
        // A bigger gift cannot erase the receiver's whale: it keeps its number and breed, and grows.
        assertEq(whales.whaleOf(bob), bobId);
        assertEq(_info(bob).breed, bobBreed);
        assertEq(_info(bob).balance, token.balanceOf(bob));
        assertEq(_info(bob).form, 2);
        vm.expectRevert();
        whales.ownerOf(aliceId);
        assertEq(whales.liveCount(), 1);
    }

    function test_SeatedWhaleGiftedAway_SeatPassesOn() public {
        _wake();
        _buyUpTo(alice, 12_000_000e18);
        _buyUpTo(bob, 200_000e18);
        _settle();
        assertTrue(_info(alice).seated);
        uint256 all = token.balanceOf(alice);
        vm.prank(alice);
        token.transfer(bob, all);
        // Bob's own whale stays, and from the next block it is big enough to take the free seat.
        _settle();
        assertTrue(_info(bob).seated);
        assertEq(whales.liveCount(), 1);
    }

    function test_BuyInAnotherPool_NoWhale() public {
        _wake();
        _buyUpTo(alice, 4_000_000e18);
        // Alice opens a second pool without our hook and puts tokens in it.
        PoolKey memory other = PoolKey({
            currency0: Currency.wrap(address(0)),
            currency1: Currency.wrap(address(token)),
            fee: 3000,
            tickSpacing: 60,
            hooks: IHooks(address(0))
        });
        int24 top = 184_200;
        manager.initialize(other, TickMath.getSqrtPriceAtTick(top));
        vm.startPrank(alice);
        token.approve(address(lpRouter), type(uint256).max);
        uint128 liq = LiquidityAmounts.getLiquidityForAmount1(
            TickMath.getSqrtPriceAtTick(top - 6000), TickMath.getSqrtPriceAtTick(top), 3_000_000e18
        );
        lpRouter.modifyLiquidity(
            other, ModifyLiquidityParams({tickLower: top - 6000, tickUpper: top, liquidityDelta: int256(uint256(liq)), salt: 0}), ""
        );
        vm.stopPrank();

        vm.prank(bob);
        router.swap{value: 0.01 ether}(
            other,
            SwapParams({zeroForOne: true, amountSpecified: -0.01 ether, sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1}),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        );
        assertGt(token.balanceOf(bob), CALF);
        assertEq(whales.whaleOf(bob), 0);
    }

    function test_ContractsGetNoWhaleUnlessTheyOptIn() public {
        _wake();
        ContractBuyer c = new ContractBuyer();
        vm.deal(address(c), 1 ether);
        c.buy{value: 0.01 ether}(router, key);
        assertGt(token.balanceOf(address(c)), CALF);
        assertEq(whales.whaleOf(address(c)), 0);

        ContractBuyer c2 = new ContractBuyer();
        c2.optIn(whales);
        c2.buy{value: 0.01 ether}(router, key);
        assertGt(whales.whaleOf(address(c2)), 0);
    }

    function test_Eip7702WalletGetsAWhale() public {
        _wake();
        vm.etch(carol, abi.encodePacked(hex"ef0100", address(0x1234)));
        _buy(carol, 0.01 ether);
        assertGt(whales.whaleOf(carol), 0);
    }

    function test_FormsFollowTheBalance() public {
        _wake();
        _buyUpTo(alice, 6_000_000e18);
        assertEq(_info(alice).form, 3);
        _sell(alice, 3_000_000e18);
        assertEq(_info(alice).form, 2);
        _sell(alice, 2_500_000e18);
        assertEq(_info(alice).form, 1);
        _sell(alice, token.balanceOf(alice));
        assertEq(whales.whaleOf(alice), 0);
        assertEq(whales.liveCount(), 0);
    }

    function test_DeadWhaleReturnsItsBreedSlot() public {
        _wake();
        _buyUpTo(alice, 200_000e18);
        _deliverDraw(bytes32(uint256(1)));
        assertEq(whales.freeSlots(), 9_999);
        _sell(alice, token.balanceOf(alice));
        assertEq(whales.freeSlots(), 10_000);
    }

}

/// @dev NFT moves, seats, draws and the fuzz run. Split from CachalotTest to keep each test contract small.
contract CachalotMoreTest is Base {
    // --------------------------------------------------------------- NFT

    function test_NftTransferMovesWholeBalance() public {
        _wake();
        _buyUpTo(alice, 1_500_000e18);
        uint256 id = whales.whaleOf(alice);
        uint256 bal = token.balanceOf(alice);
        vm.prank(alice);
        whales.transferFrom(alice, carol, id);
        assertEq(token.balanceOf(alice), 0);
        assertEq(token.balanceOf(carol), bal);
        assertEq(whales.ownerOf(id), carol);
        assertEq(_info(carol).balance, bal);
    }

    function test_NftCannotGoToAWalletThatHasAWhale() public {
        _wake();
        _buyUpTo(alice, 3_000_000e18);
        _buyUpTo(bob, 200_000e18);
        uint256 aId = whales.whaleOf(alice);
        vm.startPrank(alice);
        vm.expectRevert(abi.encodeWithSelector(CachalotWhales.ReceiverHasWhale.selector, bob));
        whales.safeTransferFrom(alice, bob, aId);
        vm.expectRevert(abi.encodeWithSelector(CachalotWhales.ReceiverHasWhale.selector, bob));
        whales.transferFrom(alice, bob, aId);
        vm.stopPrank();
        assertEq(whales.ownerOf(aId), alice);
        assertEq(whales.liveCount(), 2);
    }

    function test_ApprovalsStopWorkingWhenBalanceDrops() public {
        _wake();
        _buyUpTo(alice, 3_000_000e18);
        uint256 id = whales.whaleOf(alice);
        vm.prank(alice);
        whales.setApprovalForAll(bob, true);
        assertTrue(whales.isApprovedForAll(alice, bob));

        _sell(alice, 1_000_000e18);
        assertFalse(whales.isApprovedForAll(alice, bob));
        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(IERC721Errors.ERC721InsufficientApproval.selector, bob, id));
        whales.transferFrom(alice, bob, id);

        vm.prank(alice);
        whales.approve(carol, id);
        assertEq(whales.getApproved(id), carol);
        vm.prank(alice);
        token.transfer(bob, 1e18);
        assertEq(whales.getApproved(id), address(0));

        // Approving again works, at the new balance.
        vm.prank(alice);
        whales.setApprovalForAll(bob, true);
        vm.prank(bob);
        whales.transferFrom(alice, bob, id);
        assertEq(whales.ownerOf(id), bob);
    }

    function test_NftCannotGoToThePool() public {
        _wake();
        _buyUpTo(alice, 200_000e18);
        uint256 id = whales.whaleOf(alice);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(CachalotWhales.CannotHoldWhale.selector, address(manager)));
        whales.transferFrom(alice, address(manager), id);
    }

    function test_RoyaltyMetadataAndInterfaces() public {
        _wake();
        _buyUpTo(alice, 200_000e18);
        (address to, uint256 amount) = whales.royaltyInfo(1, 1 ether);
        assertEq(to, treasury);
        assertEq(amount, 0.03 ether);
        assertTrue(whales.supportsInterface(0x49064906));
        assertTrue(whales.supportsInterface(0x2a55205a));
        assertTrue(whales.supportsInterface(0x80ac58cd));

        string memory pending = whales.tokenURI(1);
        _deliverDraw(bytes32(uint256(3)));
        string memory drawn = whales.tokenURI(1);
        assertTrue(bytes(pending).length > 30 && bytes(drawn).length > 30);
        assertTrue(keccak256(bytes(pending)) != keccak256(bytes(drawn)));

        vm.startPrank(owner);
        whales.lowerRoyalty(100);
        vm.expectRevert(CachalotWhales.RoyaltyCanOnlyGoDown.selector);
        whales.lowerRoyalty(200);
        vm.stopPrank();
    }

    // ------------------------------------------------------------- seats

    function _bigWallets(uint256 n) internal returns (address[] memory ws) {
        ws = new address[](n);
        for (uint256 i; i < n; ++i) {
            ws[i] = makeAddr(string.concat("w", vm.toString(i)));
            _fund(ws[i]);
        }
    }

    function test_EightSeatsThenChallengers() public {
        _wake();
        address[] memory ws = _bigWallets(9);
        for (uint256 i; i < 8; ++i) _buyUpTo(ws[i], SEAT_MIN + i * 10_000e18);
        _settle();
        _buyUpTo(ws[8], SEAT_MIN + 8 * 10_000e18);
        _settle();
        assertEq(whales.seats().length, 8);
        for (uint256 i; i < 8; ++i) assertEq(_info(ws[i]).form, 5);
        // 9th holds only 0.08% more than the smallest seat: not enough to take it
        assertEq(_info(ws[8]).form, 4);
        assertEq(whales.challengers().length, 1);
    }

    function test_OvertakeNeedsPointOnePercentMore() public {
        _wake();
        address[] memory ws = _bigWallets(9);
        for (uint256 i; i < 8; ++i) _buyUpTo(ws[i], SEAT_MIN + i * 100_000e18);
        _settle();
        // smallest seat: ws[0] at exactly 1%
        _buyUpTo(ws[8], SEAT_MIN + 999_999e18);
        _settle();
        assertEq(_info(ws[8]).form, 4);
        _buyUpTo(ws[8], SEAT_MIN + 1_000_000e18);
        assertEq(_info(ws[8]).form, 4); // a balance raised in this block waits
        _settle();
        assertEq(_info(ws[8]).form, 5);
        WhaleView memory lost = _info(ws[0]);
        assertEq(lost.form, 4);
        assertTrue(lost.formerCachalot);
        assertEq(token.balanceOf(ws[0]), SEAT_MIN);
    }

    function test_SeatsGoToTheEightLargestWhenTheyArriveTogether() public {
        _wake();
        address[] memory ws = _bigWallets(9);
        for (uint256 i; i < 9; ++i) _buyUpTo(ws[i], SEAT_MIN + i * 10_000e18);
        _settle();
        assertEq(_info(ws[0]).form, 4);
        for (uint256 i = 1; i < 9; ++i) assertEq(_info(ws[i]).form, 5);
    }

    function test_SeatGoesToLargestChallengerWhenACachalotSells() public {
        _wake();
        address[] memory ws = _bigWallets(10);
        for (uint256 i; i < 8; ++i) _buyUpTo(ws[i], SEAT_MIN + 500_000e18 + i * 100_000e18);
        _buyUpTo(ws[8], SEAT_MIN + 100_000e18);
        _buyUpTo(ws[9], SEAT_MIN + 200_000e18);
        _settle();
        assertEq(_info(ws[9]).form, 4);
        _sell(ws[3], 2_000_000e18);
        assertEq(_info(ws[3]).form, 3);
        assertEq(_info(ws[9]).form, 5);
        assertEq(_info(ws[8]).form, 4);
        assertEq(whales.seats().length, 8);
    }

    function test_FreeSeatWhenCachalotDies() public {
        _wake();
        address[] memory ws = _bigWallets(3);
        _buyUpTo(ws[0], SEAT_MIN);
        _settle();
        assertEq(_info(ws[0]).form, 5);
        _sell(ws[0], token.balanceOf(ws[0]));
        assertEq(whales.seats().length, 0);
        _buyUpTo(ws[1], SEAT_MIN);
        _settle();
        assertEq(_info(ws[1]).form, 5);
    }

    // ------------------------------------------------------------- draws

    function test_DrawsAreBatched() public {
        _wake();
        address[] memory ws = _bigWallets(15);
        for (uint256 i; i < 15; ++i) _buyUpTo(ws[i], 200_000e18);
        assertEq(whales.drawEnd(), 1); // first request covered the first whale only
        _deliverDraw(bytes32(uint256(11)));
        whales.requestDraw();
        assertEq(whales.drawEnd(), 1 + whales.DRAW_BATCH());
        uint256 gasUsed = _deliverDraw(bytes32(uint256(12)));
        assertLt(gasUsed, 400_000);
        emit log_named_uint("callback gas for a full batch", gasUsed);
        whales.requestDraw();
        _deliverDraw(bytes32(uint256(13)));
        for (uint256 i; i < 15; ++i) assertTrue(_info(ws[i]).drawn);
        assertEq(whales.freeSlots(), 10_000 - 15);
    }

    function test_DrawWaitsForFundsWithoutBlockingBuys() public {
        _wake();
        entropy.setFee(100 ether);
        _buyUpTo(alice, 200_000e18);
        assertFalse(whales.drawInFlight());
        assertGt(whales.whaleOf(alice), 0);
        entropy.setFee(1e13);
        whales.requestDraw();
        assertTrue(whales.drawInFlight());
    }

    function test_BrokenEntropyNeverBlocksTrading() public {
        _wake();
        entropy.setBroken(true);
        _buyUpTo(alice, 200_000e18);
        _sell(alice, 50_000e18);
        assertGt(whales.whaleOf(alice), 0);
        assertFalse(whales.drawInFlight());
    }

    function test_StuckDrawCanBeResetAfterADay() public {
        _wake();
        _buyUpTo(alice, 200_000e18);
        uint64 oldSeq = whales.drawSeq();
        vm.expectRevert(CachalotWhales.NoStuckDraw.selector);
        whales.resetStuckDraw();
        vm.warp(block.timestamp + 1 days + 1);
        whales.resetStuckDraw();
        assertTrue(whales.drawSeq() != oldSeq);
        // a late answer to the old request is ignored
        entropy.fulfill(oldSeq, bytes32(uint256(5)));
        assertFalse(_info(alice).drawn);
        _deliverDraw(bytes32(uint256(6)));
        assertTrue(_info(alice).drawn);
    }

    function test_OnlyEntropyCanDeliver() public {
        _wake();
        _buyUpTo(alice, 200_000e18);
        uint64 seq = whales.drawSeq();
        vm.expectRevert(bytes("Only Entropy can call this function"));
        whales._entropyCallback(seq, address(0), bytes32(0));
    }

    function test_DeadWhaleIsSkippedInDraw() public {
        _wake();
        _buyUpTo(alice, 200_000e18);
        _sell(alice, token.balanceOf(alice));
        _deliverDraw(bytes32(uint256(9)));
        assertEq(whales.freeSlots(), 10_000);
    }

    function test_SweepKeepsTheDrawReserve() public {
        _wake();
        _buy(alice, 2 ether);
        uint256 bal = address(whales).balance;
        whales.sweep();
        assertEq(address(whales).balance, whales.drawReserve());
        assertEq(treasury.balance, bal - whales.drawReserve());
        vm.prank(owner);
        vm.expectRevert(CachalotWhales.ReserveTooHigh.selector);
        whales.setDrawReserve(2 ether);
    }

    function test_OwnerCannotTouchWhalesOrTokens() public {
        _wake();
        _buyUpTo(alice, 200_000e18);
        uint256 id = whales.whaleOf(alice);
        vm.startPrank(owner);
        vm.expectRevert();
        whales.transferFrom(alice, owner, id);
        vm.expectRevert(CachalotToken.OnlyWhales.selector);
        token.whaleMoveAll(alice, owner);
        vm.expectRevert(CachalotToken.OnlyHook.selector);
        token.krakenEat(1);
        vm.expectRevert(CachalotWhales.OnlyToken.selector);
        whales.onTransfer(alice, owner, 1, true);
        vm.stopPrank();
    }

    // -------------------------------------------------------------- fuzz

    /// @dev Random buys, sells and transfers between five wallets, then every rule is checked.
    function testFuzz_RulesHoldAfterRandomTrading(uint256 seed) public {
        _wake();
        address[] memory ws = _bigWallets(5);
        for (uint256 step; step < 30; ++step) {
            seed = uint256(keccak256(abi.encode(seed, step)));
            address who = ws[seed % 5];
            uint256 action = (seed >> 8) % 4;
            uint256 bal = token.balanceOf(who);
            if (action == 0) {
                _buyExactTokens(who, 50_000e18 + ((seed >> 16) % 15_000_000e18), 100 ether);
            } else if (action == 1 && bal > 0) {
                _sell(who, 1 + ((seed >> 16) % bal));
            } else if (action == 2 && bal > 0) {
                address to = ws[(seed >> 24) % 5];
                uint256 amt = (seed >> 32) % 3 == 0 ? bal : 1 + ((seed >> 40) % bal);
                vm.prank(who);
                token.transfer(to, amt);
            } else if (whales.drawInFlight()) {
                _deliverDraw(bytes32(seed));
            } else {
                whales.requestDraw();
            }
            _settle();
            _checkRules(ws);
        }
    }

    function _checkRules(address[] memory ws) internal view {
        uint256 live;
        uint256 seated;
        uint256 unseatedBig;
        uint256 drawn;
        uint256 smallestSeat = type(uint256).max;
        uint256 largestChallenger;
        for (uint256 i; i < ws.length; ++i) {
            uint256 id = whales.whaleOf(ws[i]);
            uint256 bal = token.balanceOf(ws[i]);
            if (id == 0) continue;
            WhaleView memory w = whales.whaleInfo(id);
            ++live;
            assertEq(w.owner, ws[i]);
            assertEq(w.balance, bal, "cached balance");
            assertGe(bal, CALF, "whale below calf");
            if (w.drawn) ++drawn;
            if (w.seated) {
                ++seated;
                assertGe(bal, SEAT_MIN, "seat below 1%");
                if (bal < smallestSeat) smallestSeat = bal;
            } else if (bal >= SEAT_MIN) {
                ++unseatedBig;
                if (bal > largestChallenger) largestChallenger = bal;
            }
        }
        assertEq(live, whales.liveCount(), "live count");
        assertEq(seated, whales.seats().length, "seat count");
        if (seated < 8) assertEq(unseatedBig, 0, "free seat left empty");
        if (unseatedBig > 0) assertLt(largestChallenger, smallestSeat + 1_000_000e18, "missed overtake");
        if (!whales.drawInFlight()) assertEq(whales.freeSlots() + drawn, 10_000, "slots");
    }
}

/// @dev The state before trading opens.
contract PreTradingTest is Base {
    function _openAtSetup() internal pure override returns (bool) {
        return false;
    }

    function test_NoSwapsBeforeTradingOpens() public {
        vm.expectRevert();
        _buy(alice, 0.01 ether);
    }

    function test_CannotWakeBeforeTrading() public {
        vm.prank(owner);
        vm.expectRevert(CachalotWhales.TradingNotOpen.selector);
        whales.wake();
    }

    function test_TeamNeverHoldsTokens() public {
        CachalotToken t = new CachalotToken(owner);
        assertEq(t.balanceOf(owner), 0);
        assertEq(t.balanceOf(address(t)), t.SUPPLY());
        vm.prank(owner);
        vm.expectRevert(CachalotToken.NotSeeded.selector);
        t.openTrading();
        // The seeded pool holds everything, and nobody can move tokens before trading opens.
        assertEq(token.balanceOf(address(manager)), token.totalSupply());
        assertEq(token.balanceOf(owner), 0);
    }

    function test_TradingCannotOpenBeforeArtIsLocked() public {
        CachalotToken t = new CachalotToken(owner);
        CachalotArt a = new CachalotArt(owner);
        CachalotWhales w = new CachalotWhales(
            owner, treasury, ICachalotToken(address(t)), ICachalotArt(address(a)), IEntropyV2(address(entropy))
        );
        address h = address(uint160(0x5555 << 144) | HOOK_FLAGS);
        deployCodeTo("CachalotHook.sol:CachalotHook", abi.encode(address(manager), address(t), address(w), owner), h);
        vm.startPrank(owner);
        t.setup(address(w), h, address(manager));
        w.setup(h, address(manager));
        int24 lower = TickMath.minUsableTick(SPACING);
        // A range above the start price would need ETH: refused.
        vm.expectRevert();
        t.seed(TickMath.getSqrtPriceAtTick(START_TICK), START_TICK, START_TICK + 2 * SPACING, 1e18);
        uint128 liq = LiquidityAmounts.getLiquidityForAmount1(
            TickMath.getSqrtPriceAtTick(lower), TickMath.getSqrtPriceAtTick(START_TICK), t.balanceOf(address(t)) - 1e18
        );
        t.seed(TickMath.getSqrtPriceAtTick(START_TICK), lower, START_TICK, liq);
        assertEq(t.balanceOf(address(t)), 0);
        vm.expectRevert(CachalotToken.ArtNotLocked.selector);
        t.openTrading();
        vm.expectRevert(abi.encodeWithSelector(CachalotArt.MissingCard.selector, 0, 1));
        a.lock();
        vm.stopPrank();
    }
}

/// @dev Takes tokens out of the PoolManager and pays them back in one unlock: a flash loan.
contract FlashBorrower {
    IPoolManager immutable pm;
    CachalotToken immutable token;
    CachalotWhales immutable whales;
    address immutable to;
    uint256 immutable amount;

    constructor(IPoolManager pm_, CachalotToken token_, CachalotWhales whales_, address to_, uint256 amount_) {
        pm = pm_;
        token = token_;
        whales = whales_;
        to = to_;
        amount = amount_;
    }

    function go() external {
        pm.unlock("");
    }

    function unlockCallback(bytes calldata) external returns (bytes memory) {
        Currency c = Currency.wrap(address(token));
        pm.take(c, to, amount);
        whales.settleSeats(); // try to grab a seat while holding the borrowed tokens
        pm.sync(c);
        token.transferFrom(to, address(pm), amount);
        pm.settle();
        return "";
    }
}

contract AttackTest is Base {
    function test_FlashLoanCannotTakeASeat() public {
        _wake();
        address[] memory ws = new address[](9);
        for (uint256 i; i < 9; ++i) {
            ws[i] = makeAddr(string(abi.encode("seat", i)));
            _fund(ws[i]);
            _buyUpTo(ws[i], i < 8 ? 12_000_000e18 : 11_500_000e18);
        }
        _settle();
        assertEq(whales.seats().length, 8);
        assertEq(_info(ws[8]).form, 4);

        FlashBorrower fb = new FlashBorrower(manager, token, whales, ws[8], 300_000_000e18);
        vm.prank(ws[8]);
        token.approve(address(fb), type(uint256).max);
        fb.go();

        WhaleView memory w = _info(ws[8]);
        assertFalse(w.seated);
        assertFalse(w.formerCachalot);
        assertEq(w.balance, 11_500_000e18);
        for (uint256 i; i < 8; ++i) assertTrue(_info(ws[i]).seated);
        _settle();
        assertFalse(_info(ws[8]).seated);
    }

    function test_KillingWhalesCannotSteerADraw() public {
        _wake();
        _buyUpTo(alice, 200_000e18); // whale 1, its draw is requested at once
        _buyUpTo(bob, 200_000e18); // whale 2, waits
        _buyUpTo(carol, 200_000e18); // whale 3, waits
        _deliverDraw(bytes32(uint256(1)));
        whales.requestDraw(); // one request for whales 2 and 3
        bytes32 rnd = keccak256("the answer");

        uint256 snap = vm.snapshotState();
        _deliverDraw(rnd);
        WhaleView memory honest = _info(carol);
        vm.revertToState(snap);

        // Alice (drawn) and Bob (waiting) die before Pyth answers. Carol's breed must not change.
        _sell(alice, token.balanceOf(alice));
        _sell(bob, token.balanceOf(bob));
        uint256 freeBefore = whales.freeSlots();
        _deliverDraw(rnd);
        WhaleView memory after_ = _info(carol);
        assertEq(after_.breed, honest.breed);
        assertEq(after_.serial, honest.serial);
        // Alice's slot and Bob's pick went back after the draw.
        assertEq(freeBefore, 9_999);
        assertEq(whales.freeSlots(), 9_999);
    }
}

/// @dev Entropy points at an address with no code: buys and sells must still work.
contract NoEntropyTest is Base {
    function _entropyToUse() internal override returns (IEntropyV2) {
        return IEntropyV2(makeAddr("not a contract"));
    }

    function test_WrongEntropyAddressNeverBlocksTrading() public {
        _wake();
        _buyUpTo(alice, 300_000e18);
        WhaleView memory w = _info(alice);
        assertFalse(w.drawn);
        assertFalse(whales.drawInFlight());
        _sell(alice, 100_000e18);
        assertEq(_info(alice).balance, token.balanceOf(alice));
        assertEq(makeAddr("not a contract").balance, 0);
    }
}
