// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Fixture} from "../utils/Fixture.sol";
import {XTypes} from "../../src/libraries/XTypes.sol";
import {Guards} from "../../src/libraries/Guards.sol";
import {AttestationVerifier} from "../../src/AttestationVerifier.sol";
import {BondToken} from "../../src/BondToken.sol";
import {CrossChainBridge} from "../../src/CrossChainBridge.sol";
import {AuthoritativeRegistry} from "../../src/AuthoritativeRegistry.sol";

/// @notice Replays the Stage 2/3 counterexamples CE1–CE6 and Propositions 2 and 4 against the
///         contracts. Each trace is run twice: once in the ablated configuration G\g (or the
///         baseline B), where it must reach the violating state, and once in G, where the
///         violating step must revert and integrity must hold.
///         Common prefix (Stage 2, Section 11): IssueAuth(a1, 100); Mint(a1, alice, 100).
abstract contract CounterexampleBase is Fixture {
    function _mode() internal pure virtual returns (bool);

    uint8 internal constant NOT_G1 = Guards.ALL & ~Guards.G1_REPLAY;
    uint8 internal constant NOT_G2 = Guards.ALL & ~Guards.G2_FINAL_CREDIT;
    uint8 internal constant NOT_G3 = Guards.ALL & ~Guards.G3_ABORT_BEFORE_REFUND;
    uint8 internal constant NOT_G4 = Guards.ALL & ~Guards.G4_FINAL_SETTLE;
    uint8 internal constant NOT_G5 = Guards.ALL & ~Guards.G5_BRIDGE_ISOLATION;
    uint8 internal constant NOT_G6 = Guards.ALL & ~Guards.G6_ENTITLEMENT_MINT;
    uint8 internal constant NOT_G7 = Guards.ALL & ~Guards.G7_SOURCE_NONCE;

    function _prefix(uint8 g) internal {
        _deploy(_mode(), g);
        _issue("a1", alice, 100);
        assertEq(_out(), 100);
        assertEq(_E(), 100);
    }

    // ---- CE1 replay ----------------------------------------------------------------------

    function _ce1(uint8 g) internal {
        _prefix(g);
        XTypes.Transfer memory t = _send(CH_A, alice, alice, 100);
        _credit(t, true);
        if (Guards.on(g, Guards.G1_REPLAY)) {
            (XTypes.Attestation memory a, bytes[] memory sigs) = _attDebit(t, true);
            vm.expectRevert(CrossChainBridge.AlreadyProcessed.selector);
            bridgeB.credit(t, a, sigs);
            _assertIntegrity();
        } else {
            _credit(t, true); // duplicated attestation delivered again
            assertEq(tokenB.balanceOf(alice), 200);
            assertEq(bridgeB.creditsPerId(XTypes.id(t)), 2); // I2 violated
            assertEq(_out(), 200);
            assertFalse(_I1(), "I1 must fail");
        }
    }

    function test_CE1_replay_violatesWithoutG1() public {
        _ce1(NOT_G1);
    }

    function test_CE1_replay_violatesInUnguardedBaseline() public {
        _ce1(Guards.UNGUARDED);
    }

    function test_CE1_replay_blockedInBaselineAndG() public {
        _ce1(Guards.BASELINE);
        _ce1(Guards.ALL);
    }

    // ---- CE2 premature credit (stale attestation after a reorganisation of A) ------------

    function _ce2(uint8 g) internal {
        _prefix(g);
        uint256 snap = vm.snapshotState();
        XTypes.Transfer memory t = _send(CH_A, alice, alice, 100); // tentative Debit on A
        (XTypes.Attestation memory a, bytes[] memory sigs) = _attDebit(t, false);
        vm.revertToState(snap); // Reorg_A drops the Debit
        if (Guards.on(g, Guards.G2_FINAL_CREDIT)) {
            vm.expectRevert(CrossChainBridge.NotFinal.selector);
            bridgeB.credit(t, a, sigs);
            _assertIntegrity();
        } else {
            bridgeB.credit(t, a, sigs); // stale tentative attestation delivered
            assertEq(tokenA.balanceOf(alice), 100);
            assertEq(tokenB.balanceOf(alice), 100);
            assertEq(_out(), 200);
            assertFalse(_I1(), "I1 must fail");
        }
    }

    function test_CE2_prematureCredit_violatesWithoutG2() public {
        _ce2(NOT_G2);
    }

    function test_CE2_prematureCredit_violatesInUnguardedBaseline() public {
        _ce2(Guards.UNGUARDED);
    }

    function test_CE2_prematureCredit_blockedInBaselineAndG() public {
        _ce2(Guards.BASELINE);
        _ce2(Guards.ALL);
    }

    // ---- CE3 redemption under reorganisation --------------------------------------------

    function _ce3(uint8 g) internal {
        _prefix(g);
        uint256 snap = vm.snapshotState();
        XTypes.Extinction memory r = _redeem(CH_A, alice, 100); // tentative Ext on A
        (XTypes.Attestation memory a, bytes[] memory sigs) = _attExt(r, false);
        vm.revertToState(snap); // Reorg_A drops the Ext
        if (Guards.on(g, Guards.G4_FINAL_SETTLE)) {
            vm.expectRevert(AuthoritativeRegistry.NotFinal.selector);
            registry.settle(r, a, sigs);
            _assertIntegrity();
        } else {
            registry.settle(r, a, sigs);
            assertEq(tokenA.balanceOf(alice), 100);
            assertEq(_E(), 0);
            assertEq(_out(), 100);
            assertFalse(_I1(), "I1 must fail");
            // No bridge event occurred and supply on A equals the issued amount: a supply or
            // bridge-balance monitor sees nothing unusual (Proposition 2, first case).
            assertEq(tokenA.totalSupply(), 100);
            assertEq(bridgeA.nextNonce(), 0);
            if (!_mode()) assertTrue(_J_burn(), "J_burn silent under CE3");
        }
    }

    function test_CE3_violatesWithoutG4() public {
        _ce3(NOT_G4);
    }

    function test_CE3_violatesInBaseline() public {
        _ce3(Guards.BASELINE);
    }

    function test_CE3_violatesInUnguardedBaseline() public {
        _ce3(Guards.UNGUARDED);
    }

    function test_CE3_blockedInG() public {
        _ce3(Guards.ALL);
    }

    // ---- CE5 recovery by re-issue / role-only mint --------------------------------------

    function test_CE5_shortest_violatesWithoutG6() public {
        _deploy(_mode(), NOT_G6);
        tokenA.mintByRole(alice, 1); // no authorisation at all
        assertEq(_out(), 1);
        assertEq(_E(), 0);
        assertFalse(_I1());
    }

    function test_CE5_shortest_violatesInUnguardedAndBaseline() public {
        _deploy(_mode(), Guards.UNGUARDED);
        tokenA.mintByRole(alice, 1);
        assertFalse(_I1());

        _deploy(_mode(), Guards.BASELINE);
        tokenA.mintByRole(alice, 1);
        assertFalse(_I1());
    }

    function test_CE5_blockedInG() public {
        _prefix(Guards.ALL);
        vm.expectRevert(BondToken.G6Required.selector);
        tokenA.mintByRole(dave, 100);
        (XTypes.Attestation memory a, bytes[] memory sigs) = _attAuth("a1", 100, true);
        vm.expectRevert(BondToken.AuthUsed.selector);
        tokenA.mintAuthorised("a1", dave, 100, a, sigs);
        _assertIntegrity();
    }

    /// @notice D1 counterexample: under T6' a rogue registrar signature for an authorisation never
    ///         recorded in registry.Auth would have minted unbacked units. With G6 unified under T1
    ///         AttestationVerifier attestations of IssuanceAuthorised, an unrecorded registrar
    ///         signature (or non-registry emitter / tentative attestation) is rejected and I1 holds.
    function test_CE5_unrecordedRegistrarSignature_blockedInG() public {
        _prefix(Guards.ALL);
        bytes32 alpha = "unrecorded";
        assertEq(registry.authAmount(alpha), 0);

        uint256 rogueRegistrarKey = 0xD44;
        address rogueRegistrar = vm.addr(rogueRegistrarKey);

        // 1. Rogue registrar signs an ATT_AUTH attestation for an unrecorded authorisation.
        XTypes.Attestation memory a =
            XTypes.Attestation(CH_R, address(registry), XTypes.ATT_AUTH, XTypes.authHash(alpha, 100), true);
        {
            (uint8 v, bytes32 r, bytes32 s) = vm.sign(rogueRegistrarKey, verifierA.digest(a));
            bytes[] memory singleSig = new bytes[](1);
            singleSig[0] = abi.encodePacked(r, s, v);
            vm.expectRevert(AttestationVerifier.NotEnoughSignatures.selector);
            tokenA.mintAuthorised(alpha, dave, 100, a, singleSig);

            // Even paired with a second non-committee key, AttestationVerifier rejects non-members.
            uint256 accompliceKey = 0xE55;
            address accomplice = vm.addr(accompliceKey);
            (uint8 v2, bytes32 r2, bytes32 s2) = vm.sign(accompliceKey, verifierA.digest(a));
            bytes[] memory twoNonMemberSigs = new bytes[](2);
            if (rogueRegistrar < accomplice) {
                twoNonMemberSigs[0] = abi.encodePacked(r, s, v);
                twoNonMemberSigs[1] = abi.encodePacked(r2, s2, v2);
            } else {
                twoNonMemberSigs[0] = abi.encodePacked(r2, s2, v2);
                twoNonMemberSigs[1] = abi.encodePacked(r, s, v);
            }
            vm.expectRevert(
                abi.encodeWithSelector(
                    AttestationVerifier.NotMember.selector, rogueRegistrar < accomplice ? rogueRegistrar : accomplice
                )
            );
            tokenA.mintAuthorised(alpha, dave, 100, a, twoNonMemberSigs);
        }

        // 2. An attestation claiming the rogue registrar as emitter is rejected by emitter binding.
        {
            XTypes.Attestation memory wrongEmitter =
                XTypes.Attestation(CH_R, rogueRegistrar, XTypes.ATT_AUTH, XTypes.authHash(alpha, 100), true);
            bytes[] memory wrongEmitterSigs = _sign(verifierA, wrongEmitter, THRESHOLD);
            vm.expectRevert(BondToken.WrongEvidence.selector);
            tokenA.mintAuthorised(alpha, dave, 100, wrongEmitter, wrongEmitterSigs);
        }

        // 3. A tentative attestation (finalised = false) is rejected.
        {
            (XTypes.Attestation memory tent, bytes[] memory tentSigs) = _attAuth(alpha, 100, false);
            vm.expectRevert(BondToken.NotFinal.selector);
            tokenA.mintAuthorised(alpha, dave, 100, tent, tentSigs);
        }

        assertEq(_out(), 100);
        assertEq(_E(), 100);
        _assertIntegrity();
    }

    // ---- CE6 timeout refund ------------------------------------------------------------

    function _ce6(uint8 g) internal {
        _prefix(g);
        XTypes.Transfer memory t = _send(CH_A, alice, alice, 100);
        vm.warp(t.deadline + 1);
        XTypes.Attestation memory none;
        if (Guards.on(g, Guards.G3_ABORT_BEFORE_REFUND)) {
            vm.expectRevert(CrossChainBridge.WrongEvidence.selector); // G3: no Abort(t) evidence
            bridgeA.refund(t, none, new bytes[](0));
            _credit(t, true);
            (XTypes.Attestation memory a, bytes[] memory sigs) = _attDebit(t, true);
            vm.expectRevert(CrossChainBridge.AlreadyProcessed.selector);
            bridgeB.abort(t, a, sigs);
            _assertIntegrity();
        } else {
            bridgeA.refund(t, none, new bytes[](0)); // source-side timeout refund
            _credit(t, true);
            assertEq(tokenA.balanceOf(alice), 100);
            assertEq(tokenB.balanceOf(alice), 100);
            assertEq(_out(), 200);
            assertFalse(_I1(), "I1 must fail");
        }
    }

    function test_CE6_timeoutRefund_violatesWithoutG3() public {
        _ce6(NOT_G3);
    }

    function test_CE6_timeoutRefund_violatesInUnguardedBaseline() public {
        _ce6(Guards.UNGUARDED);
    }

    function test_CE6_blockedInBaselineAndG() public {
        _ce6(Guards.BASELINE);
        _ce6(Guards.ALL);
    }

    // ---- Proposition 4: G7 -------------------------------------------------------------

    function _prop4NoLoss(uint8 g) internal {
        _prefix(g);
        _issue("a2", alice, 100);
        uint64 dl = uint64(block.timestamp) + DL;
        if (Guards.on(g, Guards.G7_SOURCE_NONCE)) {
            vm.prank(alice);
            vm.expectRevert(CrossChainBridge.G7Enabled.selector);
            bridgeA.debitWithNonce(0, CH_B, alice, 1, dl);
            _assertIntegrity();
        } else {
            _sendWithNonce(CH_A, 0, alice, alice, 100, dl);
            _sendWithNonce(CH_A, 0, alice, alice, 100, dl);
            assertEq(tokenA.balanceOf(alice), 0);
            assertEq(_inFlight(), 100);
            assertEq(_out(), 100);
            assertEq(_E(), 200);
            assertTrue(_I1(), "I1 still holds");
            assertFalse(_I1eq(), "I1= must fail");
        }
    }

    /// @notice Without G7 (including unguarded 0x00), two identical descriptors share an id.
    function test_Prop4_noLoss_violatesWithoutG7() public {
        _prop4NoLoss(NOT_G7);
    }

    function test_Prop4_noLoss_violatesInUnguardedBaseline() public {
        _prop4NoLoss(Guards.UNGUARDED);
    }

    /// @notice Without G7 (with G1+G3 intact), two different descriptors share an id; stuck.
    function test_Prop4_stuckTransfer_withoutG7() public {
        _prefix(NOT_G7);
        _issue("a2", alice, 100);
        uint64 dl = uint64(block.timestamp) + DL;
        XTypes.Transfer memory t1 = _sendWithNonce(CH_A, 7, alice, alice, 100, dl);
        XTypes.Transfer memory t2 = _sendWithNonce(CH_A, 7, alice, bob, 100, dl);
        _credit(t1, true);
        vm.warp(dl + 1);
        (XTypes.Attestation memory a, bytes[] memory sigs) = _attDebit(t2, true);
        vm.expectRevert(CrossChainBridge.AlreadyProcessed.selector);
        bridgeB.credit(t2, a, sigs);
        vm.expectRevert(CrossChainBridge.AlreadyProcessed.selector);
        bridgeB.abort(t2, a, sigs);
        vm.expectRevert(CrossChainBridge.WrongEvidence.selector);
        bridgeA.refund(t2, a, sigs);
        assertEq(uint8(bridgeB.processed(XTypes.id(t2))), uint8(CrossChainBridge.DstStatus.Credited));
        assertEq(_inFlight(), 100); // t2 remains in flight forever
        assertTrue(_I1());
    }

    function test_Prop4_blockedInBaselineAndG() public {
        _prop4NoLoss(Guards.BASELINE);
        _prop4NoLoss(Guards.ALL);
    }
}

contract CounterexamplesBurnTest is CounterexampleBase {
    function _mode() internal pure override returns (bool) {
        return false;
    }

    /// @notice Burn mode, G\G5: the bridge account never holds value, so escrow cannot be
    ///         drained (I1 holds), but a forced transfer into it destroys a claim (I1= fails).
    ///         Matches the Stage 3 finding that G5 is mode-specific.
    function test_CE4analogue_burn_withoutG5() public {
        _prefix(NOT_G5);
        tokenA.setEligible(address(bridgeA), true);
        vm.expectRevert(BondToken.InsufficientBalance.selector);
        tokenA.forcedTransfer(address(bridgeA), bob, 1);
        tokenA.forcedTransfer(alice, address(bridgeA), 100);
        assertEq(_out(), 0);
        assertTrue(_I1(), "I1 holds in burn mode");
        assertFalse(_I1eq(), "I1= fails");
    }

    /// @notice Proposition 2 in burn-and-mint: role-only mint while bridged units circulate leaves
    ///         J_burn intact while Out > E.
    function test_CE5_burn_silentUnderJ_burn() public {
        _prefix(NOT_G6);
        XTypes.Transfer memory t = _send(CH_A, alice, alice, 100);
        _credit(t, true);
        tokenA.mintByRole(dave, 100);
        assertTrue(_J_burn(), "J_burn holds");
        assertEq(_out(), 200);
        assertEq(_E(), 100);
        assertFalse(_I1(), "I1 fails although J_burn holds");
    }
}

contract CounterexamplesLockTest is CounterexampleBase {
    function _mode() internal pure override returns (bool) {
        return true;
    }

    /// @notice CE4: forced transfer out of the escrow while units circulate on B.
    function _ce4(uint8 g) internal {
        _prefix(g);
        XTypes.Transfer memory t = _send(CH_A, alice, alice, 100);
        _credit(t, true);
        uint256 supA = tokenA.totalSupply();
        uint256 supB = tokenB.totalSupply();
        if (Guards.on(g, Guards.G5_BRIDGE_ISOLATION)) {
            vm.expectRevert(BondToken.BridgeAccountTouched.selector);
            tokenA.forcedTransfer(address(bridgeA), bob, 100);
            _assertIntegrity();
        } else {
            tokenA.forcedTransfer(address(bridgeA), bob, 100);
            assertEq(tokenA.totalSupply(), supA); // per-chain supply unchanged
            assertEq(tokenB.totalSupply(), supB);
            assertEq(_out(), 200);
            assertFalse(_I1(), "I1 must fail");
            assertFalse(_J(), "J fails: detectable by a J monitor");
        }
    }

    function test_CE4_violatesWithoutG5() public {
        _ce4(NOT_G5);
    }

    function test_CE4_violatesInBaseline() public {
        _ce4(Guards.BASELINE);
    }

    function test_CE4_violatesInUnguardedBaseline() public {
        _ce4(Guards.UNGUARDED);
    }

    function test_CE4_blockedInG() public {
        _ce4(Guards.ALL);
    }

    /// @notice CE4 shorter form found by TLC: escrow drained while the transfer is in flight.
    function test_CE4_inFlight_withoutG5() public {
        _prefix(NOT_G5);
        _send(CH_A, alice, alice, 100);
        tokenA.forcedTransfer(address(bridgeA), alice, 100);
        assertEq(_out(), 200);
        assertFalse(_I1());
    }

    /// @notice CE5 full shape and Proposition 2: genuine issuance fully minted, bridged units
    ///         present, J intact, only issuer-role supply increases, and still Out > E.
    function _ce5(uint8 g) internal {
        _prefix(g);
        XTypes.Transfer memory t = _send(CH_A, alice, alice, 100);
        _credit(t, true);
        // Alice reports key loss; the stale holder view still shows 100 on A.
        registry.setHolderView(alice, 100);
        assertEq(tokenA.balanceOf(alice), 0);
        if (Guards.on(g, Guards.G6_ENTITLEMENT_MINT)) {
            vm.expectRevert(BondToken.G6Required.selector);
            tokenA.mintByRole(dave, 100);
            _assertIntegrity();
        } else {
            tokenA.mintByRole(dave, 100); // "recovery" by re-issue, no new authorisation
            assertEq(_U(), 0);
            assertEq(_E(), 100);
            assertEq(_wrappedB(), 100);
            assertEq(tokenA.balanceOf(address(bridgeA)), 100);
            assertTrue(_J(), "J holds");
            assertEq(_out(), 200);
            assertFalse(_I1(), "I1 fails although J holds (Proposition 2)");
        }
    }

    function test_CE5_violatesWithoutG6() public {
        _ce5(NOT_G6);
    }

    function test_CE5_violatesInBaseline() public {
        _ce5(Guards.BASELINE);
    }

    function test_CE5_violatesInUnguardedBaseline() public {
        _ce5(Guards.UNGUARDED);
    }

    function test_CE5_fullShape_blockedInG() public {
        _ce5(Guards.ALL);
    }
}
