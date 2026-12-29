// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Script, console2} from "forge-std/Script.sol";
import {IPoolManager} from "v4-core/src/interfaces/IPoolManager.sol";
import {Hooks} from "v4-core/src/libraries/Hooks.sol";
import {TickMath} from "v4-core/src/libraries/TickMath.sol";
import {LiquidityAmounts} from "v4-core/test/utils/LiquidityAmounts.sol";
import {CachalotToken} from "../src/CachalotToken.sol";
import {CachalotWhales} from "../src/CachalotWhales.sol";
import {CachalotArt} from "../src/CachalotArt.sol";
import {CachalotHook} from "../src/CachalotHook.sol";
import {ICachalotToken, ICachalotArt, IEntropyV2} from "../src/interfaces/ICachalot.sol";

/// @notice Ink mainnet addresses (chain 57073), read from the chain on 29 December 2026.
library Ink {
    address constant POOL_MANAGER = 0x360E68faCcca8cA495c1B759Fd9EEe466db9FB32;
    address constant POSITION_MANAGER = 0x1b35d13a2E2528f192637F14B05f0Dc0e7dEB566;
    address constant PERMIT2 = 0x000000000022D473030F116dDEE9F6B43aC78BA3;
    address constant ENTROPY = 0xD458261E832415CFd3BAE5E416FdF3230ce6F134;
    address constant CREATE2_DEPLOYER = 0x4e59b44847b379578588920cA78FbF26c0B4956C;
    address constant DEAD = 0x000000000000000000000000000000000000dEaD;
}

/// @notice Launch steps. Each step is its own script so each can be checked before the next.
///   1. Deploy     contracts, linked to each other
///   2. UploadArt  the 60 cards, then lock them forever
///   3. Seed       the token puts its whole supply into the official pool, as liquidity it owns
///                 and has no way to remove. The team never holds a token.
///   4. Open       trading
///   5. Wake       the whales, about 15 minutes later (the contract allows it from 10 minutes)
/// Rehearsal without sending anything:  forge script script/Deploy.s.sol:Rehearsal --fork-url ink
abstract contract Steps is Script {
    uint160 constant HOOK_FLAGS = Hooks.BEFORE_INITIALIZE_FLAG | Hooks.BEFORE_SWAP_FLAG | Hooks.AFTER_SWAP_FLAG
        | Hooks.BEFORE_SWAP_RETURNS_DELTA_FLAG | Hooks.AFTER_SWAP_RETURNS_DELTA_FLAG;
    int24 constant SPACING = 200;

    struct Deployed {
        CachalotToken token;
        CachalotArt art;
        CachalotWhales whales;
        CachalotHook hook;
    }

    /// @dev The mainnet rehearsal overrides these three to deploy copies with test names.
    function _newToken(address owner) internal virtual returns (CachalotToken) {
        return new CachalotToken(owner);
    }

    function _newArt(address owner) internal virtual returns (CachalotArt) {
        return new CachalotArt(owner);
    }

    function _newWhales(address owner, address treasury, CachalotToken token, CachalotArt art)
        internal
        virtual
        returns (CachalotWhales)
    {
        return new CachalotWhales(
            owner, treasury, ICachalotToken(address(token)), ICachalotArt(address(art)), IEntropyV2(Ink.ENTROPY)
        );
    }

    function _deploy(address owner, address treasury) internal returns (Deployed memory d) {
        d.token = _newToken(owner);
        d.art = _newArt(owner);
        d.whales = _newWhales(owner, treasury, d.token, d.art);
        bytes memory args = abi.encode(Ink.POOL_MANAGER, address(d.token), address(d.whales), owner);
        bytes memory initCode = abi.encodePacked(type(CachalotHook).creationCode, args);
        bytes32 salt = _mineHookSalt(keccak256(initCode));
        (bool ok, bytes memory ret) = Ink.CREATE2_DEPLOYER.call(abi.encodePacked(salt, initCode));
        require(ok && ret.length == 20, "hook deploy");
        d.hook = CachalotHook(address(bytes20(ret)));
        require(uint160(address(d.hook)) & Hooks.ALL_HOOK_MASK == HOOK_FLAGS, "hook address");
        d.token.setup(address(d.whales), address(d.hook), Ink.POOL_MANAGER);
        d.whales.setup(address(d.hook), Ink.POOL_MANAGER);
    }

    function _mineHookSalt(bytes32 initCodeHash) internal pure returns (bytes32) {
        for (uint256 i; i < 500_000; ++i) {
            bytes32 salt = bytes32(i);
            address a = address(
                uint160(uint256(keccak256(abi.encodePacked(bytes1(0xff), Ink.CREATE2_DEPLOYER, salt, initCodeHash))))
            );
            if (uint160(a) & Hooks.ALL_HOOK_MASK == HOOK_FLAGS) return salt;
        }
        revert("no salt found");
    }

    function _uploadArt(CachalotArt art) internal returns (uint256 bytesStored) {
        string[12] memory slug =
            ["ink", "ash", "tide", "barnacle", "tattooed", "bone", "rust", "storm", "lava", "robot", "ghost", "white"];
        for (uint8 b; b < 12; ++b) {
            for (uint8 f = 1; f <= 5; ++f) {
                bytes memory img =
                    vm.readFileBinary(string.concat("art/cards/", slug[b], "-", vm.toString(uint256(f - 1)), ".webp"));
                bytesStored += img.length;
                for (uint256 off; off < img.length; off += 24_000) {
                    uint256 len = off + 24_000 > img.length ? img.length - off : 24_000;
                    art.addChunk(b, f, _slice(img, off, len));
                }
            }
        }
        art.lock();
    }

    /// @param startTick price at launch, in tokens per ETH as a Uniswap tick. 184,200 is about
    /// 100,000,000 tokens per ETH, so 10 ETH for the whole supply.
    /// @return liq the liquidity put into the pool, owned by the token contract.
    function _seed(CachalotToken token, int24 startTick) internal returns (uint128 liq) {
        int24 lower = TickMath.minUsableTick(SPACING);
        // Keep 1 token back for rounding; the token burns what is left.
        uint256 amount = token.balanceOf(address(token)) - 1e18;
        liq = LiquidityAmounts.getLiquidityForAmount1(
            TickMath.getSqrtPriceAtTick(lower), TickMath.getSqrtPriceAtTick(startTick), amount
        );
        token.seed(TickMath.getSqrtPriceAtTick(startTick), lower, startTick, liq);
    }

    function _slice(bytes memory d, uint256 off, uint256 len) internal pure returns (bytes memory r) {
        r = new bytes(len);
        assembly {
            mcopy(add(r, 32), add(add(d, 32), off), len)
        }
    }

    function _log(Deployed memory d) internal pure {
        console2.log("token  ", address(d.token));
        console2.log("art    ", address(d.art));
        console2.log("whales ", address(d.whales));
        console2.log("hook   ", address(d.hook));
    }
}

/// @notice Step 1. Env: TREASURY.
contract Deploy is Steps {
    function run() external {
        vm.startBroadcast();
        Deployed memory d = _deploy(msg.sender, vm.envAddress("TREASURY"));
        vm.stopBroadcast();
        _log(d);
    }
}

/// @notice Step 2. Env: ART.
contract UploadArt is Steps {
    function run() external {
        vm.startBroadcast();
        uint256 n = _uploadArt(CachalotArt(vm.envAddress("ART")));
        vm.stopBroadcast();
        console2.log("bytes stored", n);
    }
}

/// @notice Step 2, resumed after an interrupted upload. Compares each card on chain with its file and
/// uploads only what is missing; a card that does not match its file is cleared and uploaded again.
/// Then locks. Env: ART.
contract ResumeArt is Steps {
    function run() external {
        CachalotArt art = CachalotArt(vm.envAddress("ART"));
        string[12] memory slug =
            ["ink", "ash", "tide", "barnacle", "tattooed", "bone", "rust", "storm", "lava", "robot", "ghost", "white"];
        uint256 sent;
        vm.startBroadcast();
        for (uint8 b; b < 12; ++b) {
            for (uint8 f = 1; f <= 5; ++f) {
                bytes memory img =
                    vm.readFileBinary(string.concat("art/cards/", slug[b], "-", vm.toString(uint256(f - 1)), ".webp"));
                bytes memory onChain = art.card(b, f);
                uint256 start = onChain.length;
                if (start > img.length || keccak256(onChain) != keccak256(_slice(img, 0, start))) {
                    art.clearCard(b, f);
                    start = 0;
                }
                for (uint256 off = start; off < img.length; off += 24_000) {
                    uint256 len = off + 24_000 > img.length ? img.length - off : 24_000;
                    art.addChunk(b, f, _slice(img, off, len));
                    sent += len;
                }
            }
        }
        art.lock();
        vm.stopBroadcast();
        console2.log("bytes sent now", sent);
        console2.logBytes32(art.artHash());
    }
}

/// @notice Step 3. Env: TOKEN, START_TICK.
contract Seed is Steps {
    function run() external {
        vm.startBroadcast();
        uint128 liq = _seed(CachalotToken(vm.envAddress("TOKEN")), int24(vm.envInt("START_TICK")));
        vm.stopBroadcast();
        console2.log("liquidity owned by the token contract", liq);
    }
}

/// @notice Steps 1 to 5 on a fork of Ink mainnet, without broadcasting. Run:
///   forge script script/Deploy.s.sol:Rehearsal --fork-url ink
contract Rehearsal is Steps {
    function run() external {
        address team = makeAddr("team");
        address treasury = makeAddr("treasury");
        vm.startPrank(team, team);
        Deployed memory d = _deploy(team, treasury);
        uint256 stored = _uploadArt(d.art);
        uint128 liq = _seed(d.token, 184_200);
        d.token.openTrading();
        vm.warp(block.timestamp + 15 minutes);
        d.whales.wake();
        vm.stopPrank();
        _log(d);
        console2.log("art bytes", stored);
        console2.log("liquidity", liq);
        console2.log("team balance", d.token.balanceOf(team));
        console2.log("token contract balance", d.token.balanceOf(address(d.token)));
        console2.log("tokens in PoolManager", d.token.balanceOf(Ink.POOL_MANAGER));
        console2.logBytes32(d.art.artHash());
    }
}
