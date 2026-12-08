// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Script, console2} from "forge-std/Script.sol";
import {Guards} from "../src/libraries/Guards.sol";
import {AttestationVerifier} from "../src/AttestationVerifier.sol";
import {AuthoritativeRegistry} from "../src/AuthoritativeRegistry.sol";
import {BondToken} from "../src/BondToken.sol";
import {CrossChainBridge} from "../src/CrossChainBridge.sol";

/// @notice Deploys the contracts of one domain. Run once per node:
///   ROLE=R  -> AttestationVerifier + AuthoritativeRegistry   (registry ledger)
///   ROLE=A  -> AttestationVerifier + BondToken(home) + CrossChainBridge
///   ROLE=B  -> AttestationVerifier + BondToken(secondary) + CrossChainBridge
/// Environment: ROLE, MODE (lock|burn), GUARDS (0..127, default 127 = G), DEPLOYER_PK,
///   COMMITTEE (comma-separated addresses), THRESHOLD, HOLDERS (comma-separated).
/// Output: deployments/<ROLE>.json. Cross-domain wiring is done by Wire.s.sol afterwards.
contract Deploy is Script {
    uint64 internal constant TAG_R = 1000;
    uint64 internal constant TAG_A = 1001;
    uint64 internal constant TAG_B = 1002;

    function run() external {
        string memory role = vm.envString("ROLE");
        uint8 g = uint8(vm.envOr("GUARDS", uint256(Guards.ALL)));
        bool lock = keccak256(bytes(vm.envOr("MODE", string("burn")))) == keccak256("lock");
        uint256 pk = vm.envUint("DEPLOYER_PK");
        address admin = vm.addr(pk);
        address[] memory committee = vm.envAddress("COMMITTEE", ",");
        uint256 threshold = vm.envOr("THRESHOLD", uint256(2));
        string memory out = string.concat("deployments/", role, ".json");
        string memory j = "deploy";

        vm.startBroadcast(pk);
        AttestationVerifier v = new AttestationVerifier(committee, threshold, admin);
        vm.serializeAddress(j, "verifier", address(v));
        vm.serializeUint(j, "guards", g);
        vm.serializeString(j, "mode", lock ? "lock" : "burn");

        if (keccak256(bytes(role)) == keccak256("R")) {
            AuthoritativeRegistry reg = new AuthoritativeRegistry(admin, g, v);
            reg.grantRole(reg.ISSUER_ROLE(), admin);
            reg.grantRole(reg.SETTLER_ROLE(), admin);
            vm.serializeUint(j, "chainTag", TAG_R);
            string memory json = vm.serializeAddress(j, "registry", address(reg));
            vm.stopBroadcast();
            vm.writeJson(json, out);
            console2.log("registry", address(reg));
            return;
        }

        bool home = keccak256(bytes(role)) == keccak256("A");
        uint64 tag = home ? TAG_A : TAG_B;
        BondToken token = new BondToken(
            string.concat("Gov Bond 2031 (", role, ")"),
            "GB31",
            admin,
            g,
            tag,
            home,
            home || !lock,
            v
        );
        bool lockHere = lock && home;
        CrossChainBridge bridge = new CrossChainBridge(admin, g, tag, token, v, lockHere, lockHere);
        token.setBridge(address(bridge));
        token.grantRole(token.AGENT_ROLE(), admin);
        address[] memory holders = vm.envOr("HOLDERS", ",", new address[](0));
        for (uint256 i = 0; i < holders.length; i++) {
            token.setEligible(holders[i], true);
        }
        vm.stopBroadcast();

        vm.serializeUint(j, "chainTag", tag);
        vm.serializeAddress(j, "token", address(token));
        string memory json2 = vm.serializeAddress(j, "bridge", address(bridge));
        vm.writeJson(json2, out);
        console2.log("token", address(token));
        console2.log("bridge", address(bridge));
    }
}
