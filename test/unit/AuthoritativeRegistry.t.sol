// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Fixture} from "../utils/Fixture.sol";
import {XTypes} from "../../src/libraries/XTypes.sol";
import {Guards} from "../../src/libraries/Guards.sol";
import {AuthoritativeRegistry} from "../../src/AuthoritativeRegistry.sol";

contract AuthoritativeRegistryTest is Fixture {
    function setUp() public {
        _deploy(false, Guards.ALL);
    }

    function test_issueAuthIncreasesEntitlement() public {
        registry.issueAuth("a1", 100);
        registry.issueAuth("a2", 50);
        assertEq(registry.entitlement(), 150);
        assertEq(registry.authCount(), 2);
    }

    function test_issueAuthRequiresFreshAlpha() public {
        registry.issueAuth("a1", 100);
        vm.expectRevert(AuthoritativeRegistry.AuthExists.selector);
        registry.issueAuth("a1", 1);
    }

    function test_issueAuthRequiresIssuerRole() public {
        vm.prank(alice);
        vm.expectRevert();
        registry.issueAuth("a1", 100);
    }

    function test_settleFinalisedExtinction() public {
        _issue("a1", alice, 100);
        XTypes.Extinction memory r = _redeem(CH_A, alice, 40);
        _settle(r, true);
        assertEq(registry.entitlement(), 60);
        assertTrue(registry.settled(XTypes.hash(r)));
        _assertIntegrity();
    }

    /// @notice G4: tentative evidence is refused.
    function test_G4_rejectsTentativeEvidence() public {
        _issue("a1", alice, 100);
        XTypes.Extinction memory r = _redeem(CH_A, alice, 40);
        (XTypes.Attestation memory a, bytes[] memory sigs) = _attExt(r, false);
        vm.expectRevert(AuthoritativeRegistry.NotFinal.selector);
        registry.settle(r, a, sigs);
    }

    function test_settleOnceOnly() public {
        _issue("a1", alice, 100);
        XTypes.Extinction memory r = _redeem(CH_A, alice, 40);
        _settle(r, true);
        (XTypes.Attestation memory a, bytes[] memory sigs) = _attExt(r, true);
        vm.expectRevert(AuthoritativeRegistry.AlreadySettled.selector);
        registry.settle(r, a, sigs);
    }

    function test_settleRejectsMismatchedRequest() public {
        _issue("a1", alice, 100);
        XTypes.Extinction memory r = _redeem(CH_A, alice, 40);
        (XTypes.Attestation memory a, bytes[] memory sigs) = _attExt(r, true);
        r.amount = 100; // inflate the claimed amount
        vm.expectRevert(AuthoritativeRegistry.WrongEvidence.selector);
        registry.settle(r, a, sigs);
    }

    function test_settleRejectsWrongEmitter() public {
        _issue("a1", alice, 100);
        XTypes.Extinction memory r = _redeem(CH_A, alice, 40);
        XTypes.Attestation memory a = XTypes.Attestation(CH_A, address(bridgeA), XTypes.ATT_EXT, XTypes.hash(r), true);
        bytes[] memory sigs = _sign(verifierR, a, THRESHOLD);
        vm.expectRevert(AuthoritativeRegistry.WrongEvidence.selector);
        registry.settle(r, a, sigs);
    }

    /// @notice The holder view rho is informational: changing it alters no guard outcome.
    function test_holderViewIsNotConsulted() public {
        _issue("a1", alice, 100);
        registry.setHolderView(alice, 0);
        XTypes.Extinction memory r = _redeem(CH_A, alice, 100);
        _settle(r, true);
        assertEq(registry.entitlement(), 0);
    }

    /// @notice Without G4 (baseline flag set) the registry accepts tentative evidence.
    function test_withoutG4_acceptsTentativeEvidence() public {
        _deploy(false, Guards.BASELINE);
        _issue("a1", alice, 100);
        XTypes.Extinction memory r = _redeem(CH_A, alice, 40);
        _settle(r, false);
        assertEq(registry.entitlement(), 60);
    }

    /// @notice D20 regression: after a reorg rolls back extNonce, a distinct extinction sharing
    ///         the same rid must still be settleable because settled is keyed by full request hash.
    function test_reorgNonceRollbackAllowsDistinctRequestWithSameRid() public {
        _deploy(false, Guards.ALL & ~Guards.G4_FINAL_SETTLE);
        _issue("a1", alice, 100);

        uint256 snap = vm.snapshotState();
        XTypes.Extinction memory r1 = _redeem(CH_A, alice, 40);
        (XTypes.Attestation memory a1, bytes[] memory sigs1) = _attExt(r1, false);
        vm.revertToState(snap); // Reorg_A drops r1 and rolls tokenA.extNonce back to 0

        // Registry settles the tentative pre-reorg request r1.
        registry.settle(r1, a1, sigs1);
        assertTrue(registry.settled(XTypes.hash(r1)));

        // A new canonical redemption reuses (CH_A, nonce = 0), so rid matches r1 but tuple hash differs.
        XTypes.Extinction memory r2 = _redeem(CH_A, alice, 60);
        assertEq(XTypes.rid(r1), XTypes.rid(r2));
        assertTrue(XTypes.hash(r1) != XTypes.hash(r2));

        // Previously reverted with AlreadySettled (D20); now succeeds.
        _settle(r2, true);
        assertTrue(registry.settled(XTypes.hash(r2)));
        assertEq(registry.settledCount(), 2);
        assertEq(registry.entitlement(), 0);

        // Settling the exact same request r2 a second time still reverts.
        (XTypes.Attestation memory a2, bytes[] memory sigs2) = _attExt(r2, true);
        vm.expectRevert(AuthoritativeRegistry.AlreadySettled.selector);
        registry.settle(r2, a2, sigs2);
    }

    function test_issueAuthBatchRecordsEntitlement() public {
        bytes32[] memory alphas = new bytes32[](3);
        alphas[0] = "b1";
        alphas[1] = "b2";
        alphas[2] = "b3";
        uint256[] memory amounts = new uint256[](3);
        amounts[0] = 10;
        amounts[1] = 20;
        amounts[2] = 30;
        registry.issueAuthBatch("batch-1", alphas, amounts);
        assertEq(registry.entitlement(), 60);
        assertEq(registry.authCount(), 3);
        assertEq(registry.authAmount("b2"), 20);
    }

    function test_issueAuthMerkleBatchComputesRoot() public {
        bytes32[] memory alphas = new bytes32[](4);
        alphas[0] = "m1";
        alphas[1] = "m2";
        alphas[2] = "m3";
        alphas[3] = "m4";
        uint256[] memory amounts = new uint256[](4);
        amounts[0] = 25;
        amounts[1] = 50;
        amounts[2] = 75;
        amounts[3] = 100;
        bytes32 root = registry.issueAuthMerkleBatch(alphas, amounts);

        bytes32[] memory leaves = new bytes32[](4);
        for (uint256 i = 0; i < 4; i++) {
            leaves[i] = XTypes.authMerkleLeaf(alphas[i], amounts[i]);
        }
        assertEq(root, XTypes.computeMerkleRoot(leaves));
        assertEq(registry.entitlement(), 250);
        assertEq(registry.authCount(), 4);
    }
}
