// SPDX-License-Identifier: MIT
pragma solidity ^0.8.28;

import {Vm} from "forge-std/Vm.sol";

library Inspect {
    /// @dev Saves a tokenURI so it can be opened and checked by eye.
    function writeUri(Vm vm, string memory uri) internal {
        vm.createDir("out-inspect", true);
        vm.writeFile("out-inspect/token-uri.txt", uri);
    }
}
