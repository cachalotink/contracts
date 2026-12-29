// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Base} from "./utils/Base.t.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {Currency} from "v4-core/src/types/Currency.sol";
import {PoolSwapTest} from "v4-core/src/test/PoolSwapTest.sol";
import {PoolModifyLiquidityTest} from "v4-core/src/test/PoolModifyLiquidityTest.sol";
import {LiquidityAmounts} from "v4-core/test/utils/LiquidityAmounts.sol";
import {IEntropyV2, WhaleView} from "../src/interfaces/ICachalot.sol";
import {Inspect} from "./utils/Inspect.sol";

interface IUniversalRouter {
    function execute(bytes calldata commands, bytes[] calldata inputs, uint256 deadline) external payable;
}

interface IPermit2 {
    function approve(address token, address spender, uint160 amount, uint48 expiration) external;
}

/// @dev v4-periphery 4.0, as deployed on Ink. Newer periphery added a field, so it is written out here.
struct ExactInputSingleParams {
    PoolKey poolKey;
    bool zeroForOne;
    uint128 amountIn;
    uint128 amountOutMinimum;
    bytes hookData;
}

/// @notice Runs the whole launch against a copy of Ink mainnet: the real Uniswap v4 PoolManager,
/// Universal Router and Permit2, the real Pyth Entropy, and the real 60 card images.
/// Run with: forge test --match-contract InkForkTest --fork-url ink   (or FOUNDRY_PROFILE default + rpc alias)
contract InkForkTest is Base {
    address constant PM = 0x360E68faCcca8cA495c1B759Fd9EEe466db9FB32;
    address constant UR = 0x112908daC86e20e7241B0927479Ea3Bf935d1fa0;
    address constant PERMIT2 = 0x000000000022D473030F116dDEE9F6B43aC78BA3;
    address constant ENTROPY = 0xD458261E832415CFd3BAE5E416FdF3230ce6F134;

    uint256 artGas;
    uint256 artBytes;

    function setUp() public override {
        vm.createSelectFork("ink");
        manager = IPoolManager(PM);
        router = new PoolSwapTest(manager);
        lpRouter = new PoolModifyLiquidityTest(manager);
        _deployCachalot(PM, IEntropyV2(ENTROPY));
        _uploadRealArt();
        _seedRealPool();
        vm.prank(owner);
        token.openTrading();
        _fund(alice);
        _fund(bob);
    }

    function _uploadRealArt() internal {
        string[12] memory slug =
            ["ink", "ash", "tide", "barnacle", "tattooed", "bone", "rust", "storm", "lava", "robot", "ghost", "white"];
        vm.startPrank(owner);
        for (uint8 b; b < 12; ++b) {
            for (uint8 f = 1; f <= 5; ++f) {
                bytes memory img =
                    vm.readFileBinary(string.concat("art/cards/", slug[b], "-", vm.toString(uint256(f - 1)), ".webp"));
                artBytes += img.length;
                for (uint256 off; off < img.length; off += 24_000) {
                    uint256 end = off + 24_000 > img.length ? img.length : off + 24_000;
                    bytes memory part = _slice(img, off, end - off);
                    uint256 g = gasleft();
                    art.addChunk(b, f, part);
                    artGas += g - gasleft();
                }
            }
        }
        art.lock();
        vm.stopPrank();
    }

    function _slice(bytes memory d, uint256 off, uint256 len) internal pure returns (bytes memory r) {
        r = new bytes(len);
        assembly {
            mcopy(add(r, 32), add(add(d, 32), off), len)
        }
    }

    /// @dev The same seed the launch uses: the token puts its supply into the real PoolManager.
    function _seedRealPool() internal {
        _createPoolAndLiquidity();
    }

    function _urBuy(address who, uint256 ethIn) internal returns (uint256 gasUsed) {
        bytes memory actions = abi.encodePacked(uint8(0x06), uint8(0x0c), uint8(0x0f));
        bytes[] memory params = new bytes[](3);
        params[0] = abi.encode(
            ExactInputSingleParams({poolKey: key, zeroForOne: true, amountIn: uint128(ethIn), amountOutMinimum: 0, hookData: ""})
        );
        params[1] = abi.encode(key.currency0, ethIn);
        params[2] = abi.encode(key.currency1, uint256(0));
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = abi.encode(actions, params);
        vm.prank(who);
        uint256 g = gasleft();
        IUniversalRouter(UR).execute{value: ethIn}(abi.encodePacked(uint8(0x10)), inputs, block.timestamp + 60);
        gasUsed = g - gasleft();
    }

    function _urSell(address who, uint256 tokensIn) internal {
        vm.startPrank(who);
        token.approve(PERMIT2, type(uint256).max);
        IPermit2(PERMIT2).approve(address(token), UR, type(uint160).max, type(uint48).max);
        bytes memory actions = abi.encodePacked(uint8(0x06), uint8(0x0c), uint8(0x0f));
        bytes[] memory params = new bytes[](3);
        params[0] = abi.encode(
            ExactInputSingleParams({poolKey: key, zeroForOne: false, amountIn: uint128(tokensIn), amountOutMinimum: 0, hookData: ""})
        );
        params[1] = abi.encode(key.currency1, tokensIn);
        params[2] = abi.encode(key.currency0, uint256(0));
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = abi.encode(actions, params);
        IUniversalRouter(UR).execute(abi.encodePacked(uint8(0x10)), inputs, block.timestamp + 60);
        vm.stopPrank();
    }

    function test_Fork_LaunchStateIsClean() public view {
        assertEq(token.balanceOf(owner), 0);
        assertEq(token.balanceOf(address(token)), 0);
        assertGt(IERC20(address(token)).balanceOf(PM), token.totalSupply() - 1);
        assertGt(token.seededLiquidity(), 0);
        assertTrue(art.locked());
    }

    function test_Fork_UniversalRouterBuyAndSell() public {
        _wake();
        uint256 feeBefore = address(whales).balance;
        uint256 gasBirth = _urBuy(alice, 0.01 ether);
        assertGt(token.balanceOf(alice), CALF);
        assertGt(whales.whaleOf(alice), 0, "router buy must give birth");
        assertTrue(whales.drawInFlight(), "real Pyth request must succeed");
        uint128 pythFee = IEntropyV2(ENTROPY).getFeeV2(500_000);
        assertEq(address(whales).balance + pythFee - feeBefore, 0.0003 ether);

        uint256 gasGrow = _urBuy(alice, 0.01 ether);
        emit log_named_uint("router buy that gives birth, gas", gasBirth);
        emit log_named_uint("router buy that only grows, gas", gasGrow);

        uint256 bal = token.balanceOf(alice);
        _urSell(alice, bal / 2);
        assertEq(token.krakenEaten(), (bal / 2) / 100);
        assertEq(_info(alice).balance, token.balanceOf(alice));

        // Pyth answers: simulated by calling as the Entropy contract
        uint64 seq = whales.drawSeq();
        vm.prank(ENTROPY);
        whales._entropyCallback(seq, address(0), keccak256("ink"));
        assertTrue(_info(alice).drawn);
    }

    function test_Fork_RealArtAndTokenUri() public {
        _wake();
        _urBuy(alice, 0.01 ether);
        uint64 seq = whales.drawSeq();
        vm.prank(ENTROPY);
        whales._entropyCallback(seq, address(0), keccak256("art"));
        uint256 g = gasleft();
        string memory uri = whales.tokenURI(whales.whaleOf(alice));
        uint256 uriGas = g - gasleft();
        emit log_named_uint("art bytes stored", artBytes);
        emit log_named_uint("art upload gas", artGas);
        emit log_named_uint("tokenURI length", bytes(uri).length);
        emit log_named_uint("tokenURI gas", uriGas);
        assertGt(bytes(uri).length, 50_000);
        Inspect.writeUri(vm, uri);
    }
}
