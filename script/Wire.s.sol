// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Script} from "forge-std/Script.sol";
import {AuthoritativeRegistry} from "../src/AuthoritativeRegistry.sol";
import {BondToken} from "../src/BondToken.sol";
import {CrossChainBridge} from "../src/CrossChainBridge.sol";

/// @notice Cross-domain wiring after Deploy.s.sol has run on all three nodes.
///   ROLE=A: bridgeA.setRemoteBridge(B) and tokenA.setRegistry(R)
///   ROLE=B: bridgeB.setRemoteBridge(A) and tokenB.setRegistry(R)
///   ROLE=R: registry.registerToken(A, tokenA) and registerToken(B, tokenB)
contract Wire is Script {
    function run() external {
        string memory role = vm.envString("ROLE");
        uint256 pk = vm.envUint("DEPLOYER_PK");
        string memory a = vm.readFile("deployments/A.json");
        string memory b = vm.readFile("deployments/B.json");

        vm.startBroadcast(pk);
        if (keccak256(bytes(role)) == keccak256("A")) {
            string memory r = vm.readFile("deployments/R.json");
            CrossChainBridge(vm.parseJsonAddress(a, ".bridge"))
                .setRemoteBridge(uint64(vm.parseJsonUint(b, ".chainTag")), vm.parseJsonAddress(b, ".bridge"));
            BondToken(vm.parseJsonAddress(a, ".token"))
                .setRegistry(uint64(vm.parseJsonUint(r, ".chainTag")), vm.parseJsonAddress(r, ".registry"));
        } else if (keccak256(bytes(role)) == keccak256("B")) {
            string memory r = vm.readFile("deployments/R.json");
            CrossChainBridge(vm.parseJsonAddress(b, ".bridge"))
                .setRemoteBridge(uint64(vm.parseJsonUint(a, ".chainTag")), vm.parseJsonAddress(a, ".bridge"));
            BondToken(vm.parseJsonAddress(b, ".token"))
                .setRegistry(uint64(vm.parseJsonUint(r, ".chainTag")), vm.parseJsonAddress(r, ".registry"));
        } else {
            AuthoritativeRegistry reg =
                AuthoritativeRegistry(vm.parseJsonAddress(vm.readFile("deployments/R.json"), ".registry"));
            reg.registerToken(uint64(vm.parseJsonUint(a, ".chainTag")), vm.parseJsonAddress(a, ".token"));
            reg.registerToken(uint64(vm.parseJsonUint(b, ".chainTag")), vm.parseJsonAddress(b, ".token"));
        }
        vm.stopBroadcast();
    }
}
