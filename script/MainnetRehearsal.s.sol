// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {console2} from "forge-std/Script.sol";
import {Steps, Ink} from "./Deploy.s.sol";
import {CachalotToken} from "../src/CachalotToken.sol";
import {CachalotWhales} from "../src/CachalotWhales.sol";
import {CachalotArt} from "../src/CachalotArt.sol";
import {ICachalotToken, ICachalotArt, IEntropyV2} from "../src/interfaces/ICachalot.sol";

/// @notice The rehearsal on Ink mainnet runs the real contracts, unchanged, under test names, so
/// nobody can mistake them for the launch. Only name, symbol and the collection title differ.
/// Steps: RehearsalDeploy, then UploadArt and Seed from Deploy.s.sol with the printed addresses,
/// then openTrading, a few buys and sells, and wake.

contract CachalotTokenRehearsal is CachalotToken {
    constructor(address owner_) CachalotToken(owner_) {}

    function name() public pure override returns (string memory) {
        return "Cachalot Rehearsal (worthless test)";
    }

    function symbol() public pure override returns (string memory) {
        return "CACHTEST";
    }
}

contract CachalotWhalesRehearsal is CachalotWhales {
    constructor(address owner_, address treasury_, ICachalotToken token_, ICachalotArt art_, IEntropyV2 entropy_)
        CachalotWhales(owner_, treasury_, token_, art_, entropy_)
    {}

    function name() public pure override returns (string memory) {
        return "Cachalot Rehearsal Whales (worthless test)";
    }

    function symbol() public pure override returns (string memory) {
        return "TESTWHALE";
    }
}

contract CachalotArtRehearsal is CachalotArt {
    constructor(address owner_) CachalotArt(owner_) {}

    function contractURI() external pure override returns (string memory) {
        return string.concat(
            "data:application/json;utf8,",
            '{"name":"Cachalot Rehearsal Whales (worthless test)","description":"A test run of the Cachalot contracts on Ink. These whales and the CACHTEST token have no value. Do not buy."}'
        );
    }
}

abstract contract RehearsalNames is Steps {
    function _newToken(address owner) internal override returns (CachalotToken) {
        return new CachalotTokenRehearsal(owner);
    }

    function _newArt(address owner) internal override returns (CachalotArt) {
        return new CachalotArtRehearsal(owner);
    }

    function _newWhales(address owner, address treasury, CachalotToken token, CachalotArt art)
        internal
        override
        returns (CachalotWhales)
    {
        return new CachalotWhalesRehearsal(
            owner, treasury, ICachalotToken(address(token)), ICachalotArt(address(art)), IEntropyV2(Ink.ENTROPY)
        );
    }
}

/// @notice Rehearsal step 1, broadcast for real. Env: TREASURY.
contract RehearsalDeploy is RehearsalNames {
    function run() external {
        vm.startBroadcast();
        Deployed memory d = _deploy(msg.sender, vm.envAddress("TREASURY"));
        vm.stopBroadcast();
        _log(d);
    }
}

/// @notice The whole rehearsal on a fork, nothing sent:
///   forge script script/MainnetRehearsal.s.sol:RehearsalDryRun --fork-url ink
contract RehearsalDryRun is RehearsalNames {
    function run() external {
        address team = makeAddr("rehearsal");
        vm.startPrank(team, team);
        Deployed memory d = _deploy(team, team);
        _uploadArt(d.art);
        _seed(d.token, int24(vm.envOr("START_TICK", int256(170_400))));
        d.token.openTrading();
        vm.warp(block.timestamp + 15 minutes);
        d.whales.wake();
        vm.stopPrank();
        _log(d);
        console2.log(d.token.name(), d.token.symbol());
        console2.log(d.whales.name(), d.whales.symbol());
        console2.log("team balance", d.token.balanceOf(team));
        console2.log("tokens in PoolManager", d.token.balanceOf(Ink.POOL_MANAGER));
    }
}
