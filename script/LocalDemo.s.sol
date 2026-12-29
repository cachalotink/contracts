// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {console2} from "forge-std/Script.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {SwapParams} from "v4-core/src/types/PoolOperation.sol";
import {PoolSwapTest} from "v4-core/src/test/PoolSwapTest.sol";
import {Steps, Ink} from "./Deploy.s.sol";
import {CachalotToken} from "../src/CachalotToken.sol";
import {CachalotWhales} from "../src/CachalotWhales.sol";

/// @notice LOCAL ONLY. Launches Cachalot on an anvil copy of Ink and has test wallets buy, so the website
/// can be checked against real contracts. Refuses to run anywhere but chain id 31337.
///   anvil --fork-url ink --chain-id 31337 --gas-limit 100000000
///   forge script script/LocalDemo.s.sol:LocalDemo --rpc-url http://127.0.0.1:8545 --broadcast --slow
///   cast rpc evm_increaseTime 900 && cast rpc evm_mine      (the whales can wake 10 minutes after opening)
///   TOKEN=<token> WHALES=<whales> forge script script/LocalDemo.s.sol:LocalDemoTrades \
///     --rpc-url http://127.0.0.1:8545 --broadcast --slow
abstract contract DemoKeys is Steps {
    /// @dev Throwaway keys for a local chain only. The well-known anvil keys cannot be used on an Ink copy:
    /// on Ink mainnet those addresses carry EIP-7702 sweepers that drain any ETH they receive.
    function _key(uint256 i) internal pure returns (uint256) {
        return uint256(keccak256(abi.encode("cachalot local demo key", i)));
    }
}

/// @notice Part 1: deploy, art, seed, open.
contract LocalDemo is DemoKeys {
    function run() external {
        require(block.chainid == 31337, "local anvil only");
        uint256 teamKey = _key(0);
        address team = vm.addr(teamKey);
        vm.startBroadcast(teamKey);
        Deployed memory d = _deploy(team, team);
        _uploadArt(d.art);
        _seed(d.token, 184_200);
        d.token.openTrading();
        vm.stopBroadcast();
        _log(d);
    }
}

/// @notice Part 2, at least 10 minutes later: wake, 16 wallets buy, one sells. Env: TOKEN, WHALES.
contract LocalDemoTrades is DemoKeys {
    function run() external {
        require(block.chainid == 31337, "local anvil only");
        CachalotToken token = CachalotToken(vm.envAddress("TOKEN"));
        CachalotWhales whales = CachalotWhales(payable(vm.envAddress("WHALES")));
        vm.startBroadcast(_key(0));
        whales.wake();
        PoolSwapTest router = new PoolSwapTest(IPoolManager(Ink.POOL_MANAGER));
        vm.stopBroadcast();

        PoolKey memory key = token.poolKey();
        // Wallets 1 to 10 reach 1% or more (8 seats and 2 Challengers), 11 to 16 are smaller whales.
        uint256[16] memory tokens = [
            uint256(14_000_000e18), 13_000_000e18, 12_500_000e18, 12_000_000e18, 11_500_000e18, 11_000_000e18,
            10_800_000e18, 10_500_000e18, 10_300_000e18, 10_100_000e18, 6_000_000e18, 2_500_000e18,
            800_000e18, 300_000e18, 150_000e18, 120_000e18
        ];
        for (uint32 i; i < 16; ++i) {
            vm.startBroadcast(_key(i + 1));
            router.swap{value: 5 ether}(
                key,
                SwapParams({zeroForOne: true, amountSpecified: int256(tokens[i]), sqrtPriceLimitX96: TickMath.MIN_SQRT_PRICE + 1}),
                PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
                ""
            );
            vm.stopBroadcast();
        }
        // One sale so the Kraken has eaten something, then hand out the seats.
        vm.startBroadcast(_key(12));
        token.approve(address(router), type(uint256).max);
        router.swap(
            key,
            SwapParams({zeroForOne: false, amountSpecified: -int256(1_000_000e18), sqrtPriceLimitX96: TickMath.MAX_SQRT_PRICE - 1}),
            PoolSwapTest.TestSettings({takeClaims: false, settleUsingBurn: false}),
            ""
        );
        whales.settleSeats();
        vm.stopBroadcast();
        console2.log("draw sequence waiting", whales.drawSeq());
    }
}
