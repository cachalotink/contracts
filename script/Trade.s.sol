// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Script, console2} from "forge-std/Script.sol";
import {PoolKey} from "v4-core/src/types/PoolKey.sol";
import {CachalotToken} from "../src/CachalotToken.sol";

interface IUniversalRouter {
    function execute(bytes calldata commands, bytes[] calldata inputs, uint256 deadline) external payable;
}

interface IPermit2 {
    function approve(address token, address spender, uint160 amount, uint48 expiration) external;
}

/// @dev v4-periphery 4.0, as deployed on Ink.
struct ExactInputSingleParams {
    PoolKey poolKey;
    bool zeroForOne;
    uint128 amountIn;
    uint128 amountOutMinimum;
    bytes hookData;
}

/// @notice One buy or sell in the official pool through the Uniswap Universal Router on Ink,
/// the same path a wallet or aggregator uses. Used for the mainnet rehearsal.
abstract contract Trade is Script {
    address constant UR = 0x112908daC86e20e7241B0927479Ea3Bf935d1fa0;
    address constant PERMIT2 = 0x000000000022D473030F116dDEE9F6B43aC78BA3;

    function _swap(PoolKey memory key, bool buy, uint256 amountIn, uint256 minOut, uint256 value) internal {
        bytes memory actions = abi.encodePacked(uint8(0x06), uint8(0x0c), uint8(0x0f)); // swap, settle all, take all
        bytes[] memory params = new bytes[](3);
        params[0] = abi.encode(
            ExactInputSingleParams({
                poolKey: key,
                zeroForOne: buy,
                amountIn: uint128(amountIn),
                amountOutMinimum: uint128(minOut),
                hookData: ""
            })
        );
        params[1] = abi.encode(buy ? key.currency0 : key.currency1, amountIn);
        params[2] = abi.encode(buy ? key.currency1 : key.currency0, minOut);
        bytes[] memory inputs = new bytes[](1);
        inputs[0] = abi.encode(actions, params);
        IUniversalRouter(UR).execute{value: value}(abi.encodePacked(uint8(0x10)), inputs, block.timestamp + 300);
    }
}

/// @notice Env: TOKEN, ETH_IN (wei), MIN_OUT (tokens in wei, optional).
contract Buy is Trade {
    function run() external {
        CachalotToken token = CachalotToken(vm.envAddress("TOKEN"));
        uint256 ethIn = vm.envUint("ETH_IN");
        uint256 before = token.balanceOf(msg.sender);
        vm.startBroadcast();
        _swap(token.poolKey(), true, ethIn, vm.envOr("MIN_OUT", uint256(0)), ethIn);
        vm.stopBroadcast();
        console2.log("tokens received", token.balanceOf(msg.sender) - before);
    }
}

/// @notice Env: TOKEN, AMOUNT (tokens in wei), MIN_OUT (ETH in wei, optional).
contract Sell is Trade {
    function run() external {
        CachalotToken token = CachalotToken(vm.envAddress("TOKEN"));
        uint256 amount = vm.envUint("AMOUNT");
        uint256 before = msg.sender.balance;
        vm.startBroadcast();
        token.approve(PERMIT2, amount);
        IPermit2(PERMIT2).approve(address(token), UR, uint160(amount), uint48(block.timestamp + 3600));
        _swap(token.poolKey(), false, amount, vm.envOr("MIN_OUT", uint256(0)), 0);
        vm.stopBroadcast();
        console2.log("eth balance before", before);
    }
}
