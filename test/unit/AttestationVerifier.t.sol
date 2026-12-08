// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Fixture} from "../utils/Fixture.sol";
import {XTypes} from "../../src/libraries/XTypes.sol";
import {Guards} from "../../src/libraries/Guards.sol";
import {AttestationVerifier} from "../../src/AttestationVerifier.sol";

contract AttestationVerifierTest is Fixture {
    XTypes.Attestation internal att;

    function setUp() public {
        _deploy(false, Guards.ALL);
        att = XTypes.Attestation(CH_A, address(bridgeA), XTypes.ATT_DEBIT, keccak256("payload"), true);
    }

    function test_acceptsThresholdSignatures() public view {
        verifierB.verify(att, _sign(verifierB, att, 2));
        verifierB.verify(att, _sign(verifierB, att, 3));
    }

    function test_rejectsBelowThreshold() public {
        bytes[] memory sigs = _sign(verifierB, att, 1);
        vm.expectRevert(AttestationVerifier.NotEnoughSignatures.selector);
        verifierB.verify(att, sigs);
    }

    function test_rejectsDuplicateSigner() public {
        bytes[] memory one = _sign(verifierB, att, 1);
        bytes[] memory sigs = new bytes[](2);
        sigs[0] = one[0];
        sigs[1] = one[0];
        vm.expectRevert(AttestationVerifier.UnorderedOrDuplicateSigner.selector);
        verifierB.verify(att, sigs);
    }

    function test_rejectsNonMember() public {
        bytes32 d = verifierB.digest(att);
        bytes[] memory sigs = new bytes[](2);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(committeeKeys[0], d);
        sigs[0] = abi.encodePacked(r, s, v);
        // A key whose address is larger than every committee member, so ordering passes.
        uint256 k = 1;
        while (vm.addr(k) <= committee[0]) k++;
        (v, r, s) = vm.sign(k, d);
        sigs[1] = abi.encodePacked(r, s, v);
        vm.expectRevert(abi.encodeWithSelector(AttestationVerifier.NotMember.selector, vm.addr(k)));
        verifierB.verify(att, sigs);
    }

    /// @notice Signatures are bound to one verifier (EIP-712 domain): a signature for chain B's
    ///         verifier is not valid on chain A's verifier.
    function test_domainSeparation() public {
        bytes[] memory sigs = _sign(verifierB, att, 2);
        vm.expectRevert();
        verifierA.verify(att, sigs);
    }

    /// @notice Changing any attested field (here: finality) invalidates the signatures.
    function test_finalityFlagIsSigned() public {
        bytes[] memory sigs = _sign(verifierB, att, 2);
        att.finalised = false;
        vm.expectRevert();
        verifierB.verify(att, sigs);
    }

    function test_committeeRotation() public {
        address[] memory m = new address[](1);
        m[0] = committee[2];
        verifierB.setCommittee(m, 1);
        assertFalse(verifierB.isMember(committee[0]));
        assertTrue(verifierB.isMember(committee[2]));
        vm.expectRevert(AttestationVerifier.BadThreshold.selector);
        verifierB.setCommittee(m, 2);
    }
}
