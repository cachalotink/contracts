// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {EntropyConsumer} from "../../src/interfaces/ICachalot.sol";

/// @notice Stand-in for Pyth Entropy V2: takes the fee, hands out sequence numbers, and lets the test
/// deliver the random number.
contract MockEntropy {
    uint128 public fee = 29_217_281_800_000;
    uint64 public nextSeq = 1;
    bool public broken;
    mapping(uint64 => address) public requester;
    mapping(uint64 => uint32) public gasLimitOf;

    function setFee(uint128 f) external { fee = f; }
    function setBroken(bool b) external { broken = b; }

    function getFeeV2(uint32) external view returns (uint128) {
        require(!broken, "broken");
        return fee;
    }

    function requestV2(uint32 gasLimit) external payable returns (uint64 seq) {
        require(!broken, "broken");
        require(msg.value >= fee, "fee");
        seq = nextSeq++;
        requester[seq] = msg.sender;
        gasLimitOf[seq] = gasLimit;
    }

    function fulfill(uint64 seq, bytes32 rnd) external returns (uint256 gasUsed) {
        uint256 g = gasleft();
        EntropyConsumer(requester[seq])._entropyCallback{gas: gasLimitOf[seq]}(seq, address(0xBEEF), rnd);
        gasUsed = g - gasleft();
    }
}
