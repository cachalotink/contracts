// SPDX-License-Identifier: MIT
pragma solidity 0.8.26;

// Makes Foundry compile the real Uniswap v4 PoolManager (exact pragma 0.8.26) so tests can deploy it
// with deployCode. Nothing else imports this file.
import {PoolManager} from "v4-core/src/PoolManager.sol";
