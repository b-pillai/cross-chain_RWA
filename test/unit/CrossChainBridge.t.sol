// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Fixture} from "../utils/Fixture.sol";
import {XTypes} from "../../src/libraries/XTypes.sol";
import {Guards} from "../../src/libraries/Guards.sol";
import {CrossChainBridge} from "../../src/CrossChainBridge.sol";
import {BondToken} from "../../src/BondToken.sol";

contract CrossChainBridgeTest is Fixture {
    function setUp() public {
        _deploy(false, Guards.ALL);
        _issue("a1", alice, 100);
    }

    function test_G7_nonceAssignedBySource() public {
        XTypes.Transfer memory t0 = _send(CH_A, alice, bob, 10);
        XTypes.Transfer memory t1 = _send(CH_A, alice, bob, 10);
        assertEq(t0.nonce, 0);
        assertEq(t1.nonce, 1);
        assertTrue(XTypes.id(t0) != XTypes.id(t1));
        vm.prank(alice);
        vm.expectRevert(CrossChainBridge.G7Enabled.selector);
        bridgeA.debitWithNonce(0, CH_B, bob, 1, uint64(block.timestamp + 1));
    }

    function test_debitRespectsFreeze() public {
        tokenA.freezePartial(alice, 95);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(BondToken.InsufficientFree.selector, 6, 5));
        bridgeA.debit(CH_B, bob, 6, uint64(block.timestamp + DL));
    }

    function test_debitRejectsUnknownOrSameChain() public {
        vm.startPrank(alice);
        vm.expectRevert(CrossChainBridge.WrongChain.selector);
        bridgeA.debit(CH_A, bob, 1, uint64(block.timestamp + DL));
        vm.expectRevert(CrossChainBridge.WrongChain.selector);
        bridgeA.debit(4242, bob, 1, uint64(block.timestamp + DL));
        vm.stopPrank();
    }

    function test_creditHappyPath() public {
        XTypes.Transfer memory t = _send(CH_A, alice, bob, 30);
        _assertIntegrity(); // in flight counted once
        _credit(t, true);
        assertEq(tokenB.balanceOf(bob), 30);
        assertEq(uint8(bridgeB.processed(XTypes.id(t))), uint8(CrossChainBridge.DstStatus.Credited));
        _assertIntegrity();
    }

    /// @notice G1: a duplicated attestation is refused (CE1 blocked).
    function test_G1_replayRejected() public {
        XTypes.Transfer memory t = _send(CH_A, alice, bob, 30);
        _credit(t, true);
        (XTypes.Attestation memory a, bytes[] memory sigs) = _attDebit(t, true);
        vm.expectRevert(CrossChainBridge.AlreadyProcessed.selector);
        bridgeB.credit(t, a, sigs);
        _assertIntegrity();
    }

    /// @notice G2: a tentative attestation is refused (CE2 blocked).
    function test_G2_tentativeRejected() public {
        XTypes.Transfer memory t = _send(CH_A, alice, bob, 30);
        (XTypes.Attestation memory a, bytes[] memory sigs) = _attDebit(t, false);
        vm.expectRevert(CrossChainBridge.NotFinal.selector);
        bridgeB.credit(t, a, sigs);
    }

    function test_creditRejectsTamperedDescriptor() public {
        XTypes.Transfer memory t = _send(CH_A, alice, bob, 30);
        (XTypes.Attestation memory a, bytes[] memory sigs) = _attDebit(t, true);
        t.amount = 31;
        vm.expectRevert(CrossChainBridge.WrongEvidence.selector);
        bridgeB.credit(t, a, sigs);
        t.amount = 30;
        t.to = carol;
        vm.expectRevert(CrossChainBridge.WrongEvidence.selector);
        bridgeB.credit(t, a, sigs);
    }

    function test_creditRejectsWrongDestination() public {
        XTypes.Transfer memory t = _send(CH_A, alice, bob, 30);
        (XTypes.Attestation memory a, bytes[] memory sigs) = _attDebit(t, true);
        vm.expectRevert(CrossChainBridge.WrongChain.selector);
        bridgeA.credit(t, a, sigs);
    }

    function test_creditToIneligibleRecipientReverts() public {
        tokenB.setEligible(bob, false);
        XTypes.Transfer memory t = _send(CH_A, alice, bob, 30);
        (XTypes.Attestation memory a, bytes[] memory sigs) = _attDebit(t, true);
        vm.expectRevert(abi.encodeWithSelector(BondToken.NotEligible.selector, bob));
        bridgeB.credit(t, a, sigs);
    }

    function test_abortRequiresDeadline() public {
        XTypes.Transfer memory t = _send(CH_A, alice, bob, 30);
        (XTypes.Attestation memory a, bytes[] memory sigs) = _attDebit(t, true);
        vm.expectRevert(CrossChainBridge.DeadlineNotPassed.selector);
        bridgeB.abort(t, a, sigs);
        vm.warp(t.deadline + 1);
        bridgeB.abort(t, a, sigs);
        assertEq(uint8(bridgeB.processed(XTypes.id(t))), uint8(CrossChainBridge.DstStatus.Aborted));
        // An aborted id can no longer be credited.
        vm.expectRevert(CrossChainBridge.AlreadyProcessed.selector);
        bridgeB.credit(t, a, sigs);
    }

    function test_abortRequiresFinalisedDebit() public {
        XTypes.Transfer memory t = _send(CH_A, alice, bob, 30);
        vm.warp(t.deadline + 1);
        (XTypes.Attestation memory a, bytes[] memory sigs) = _attDebit(t, false);
        vm.expectRevert(CrossChainBridge.NotFinal.selector);
        bridgeB.abort(t, a, sigs);
    }

    function test_abortThenRefund() public {
        XTypes.Transfer memory t = _send(CH_A, alice, bob, 30);
        vm.warp(t.deadline + 1);
        _abort(t);
        _assertIntegrity();
        _refund(t);
        assertEq(tokenA.balanceOf(alice), 100);
        _assertIntegrity();
        (XTypes.Attestation memory a, bytes[] memory sigs) = _attAbort(t, true);
        vm.expectRevert(CrossChainBridge.NotDebited.selector);
        bridgeA.refund(t, a, sigs);
    }

    /// @notice G3: a source-side timeout alone does not permit a refund.
    function test_G3_refundNeedsAbortEvidence() public {
        XTypes.Transfer memory t = _send(CH_A, alice, bob, 30);
        vm.warp(t.deadline + 1);
        // Forged "abort" evidence that is actually a debit attestation.
        (XTypes.Attestation memory a, bytes[] memory sigs) = _attDebit(t, true);
        vm.expectRevert(CrossChainBridge.WrongEvidence.selector);
        bridgeA.refund(t, a, sigs);
        // Tentative abort evidence.
        _abort(t);
        (a, sigs) = _attAbort(t, false);
        vm.expectRevert(CrossChainBridge.NotFinal.selector);
        bridgeA.refund(t, a, sigs);
    }

    function test_reverseDirectionBurnMode() public {
        XTypes.Transfer memory t = _send(CH_A, alice, bob, 40);
        _credit(t, true);
        XTypes.Transfer memory u = _send(CH_B, bob, carol, 15);
        _credit(u, true);
        assertEq(tokenA.balanceOf(carol), 15);
        assertEq(tokenB.balanceOf(bob), 25);
        _assertIntegrity();
    }
}
