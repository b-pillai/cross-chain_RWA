// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Fixture} from "../utils/Fixture.sol";
import {XTypes} from "../../src/libraries/XTypes.sol";
import {Guards} from "../../src/libraries/Guards.sol";
import {AttestationVerifier} from "../../src/AttestationVerifier.sol";
import {BondToken} from "../../src/BondToken.sol";

contract BondTokenTest is Fixture {
    function setUp() public {
        _deploy(true, Guards.ALL);
    }

    // ---- a2 Mint / G6 -------------------------------------------------------------------

    function test_mintAuthorised() public {
        _issue("a1", alice, 100);
        assertEq(tokenA.balanceOf(alice), 100);
        assertTrue(tokenA.usedAuth("a1"));
        assertEq(tokenA.decimals(), 0);
        _assertIntegrity();
    }

    function test_G6_authorisationIsSingleUse() public {
        _issue("a1", alice, 100);
        (XTypes.Attestation memory a, bytes[] memory sigs) = _attAuth("a1", 100, true);
        vm.expectRevert(BondToken.AuthUsed.selector);
        tokenA.mintAuthorised("a1", bob, 100, a, sigs);
    }

    function test_G6_rejectsWrongEvidenceAndSigners() public {
        registry.issueAuth("a1", 100);
        (XTypes.Attestation memory a, bytes[] memory sigs) = _attAuth("a1", 100, true);
        vm.expectRevert(BondToken.WrongEvidence.selector);
        tokenA.mintAuthorised("a1", alice, 101, a, sigs);

        (XTypes.Attestation memory tent, bytes[] memory tentSigs) = _attAuth("a1", 100, false);
        vm.expectRevert(BondToken.NotFinal.selector);
        tokenA.mintAuthorised("a1", alice, 100, tent, tentSigs);

        XTypes.Attestation memory wrongEmitter =
            XTypes.Attestation(CH_R, address(bridgeA), XTypes.ATT_AUTH, XTypes.authHash("a1", 100), true);
        bytes[] memory wrongEmitterSigs = _sign(verifierA, wrongEmitter, THRESHOLD);
        vm.expectRevert(BondToken.WrongEvidence.selector);
        tokenA.mintAuthorised("a1", alice, 100, wrongEmitter, wrongEmitterSigs);

        // Non-committee signer (rogue key) cannot pass AttestationVerifier.
        uint256 badKey = 0xBAD;
        bytes32 d = verifierA.digest(a);
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(badKey, d);
        bytes[] memory singleBad = new bytes[](1);
        singleBad[0] = abi.encodePacked(r, s, v);
        vm.expectRevert(AttestationVerifier.NotEnoughSignatures.selector);
        tokenA.mintAuthorised("a1", alice, 100, a, singleBad);
    }

    function test_G6_roleOnlyMintDisabled() public {
        vm.expectRevert(BondToken.G6Required.selector);
        tokenA.mintByRole(alice, 100);
    }

    function test_mintOnlyOnHomeChain() public {
        (XTypes.Attestation memory a, bytes[] memory sigs) = _attAuth("a1", 1, true);
        vm.expectRevert(BondToken.NotHome.selector);
        tokenB.mintAuthorised("a1", alice, 1, a, sigs);
    }

    function test_mintRequiresAgentAndEligibility() public {
        registry.issueAuth("a1", 100);
        (XTypes.Attestation memory a, bytes[] memory sigs) = _attAuth("a1", 100, true);
        address stranger = makeAddr("stranger");
        vm.expectRevert(abi.encodeWithSelector(BondToken.NotEligible.selector, stranger));
        tokenA.mintAuthorised("a1", stranger, 100, a, sigs);
        vm.prank(alice);
        vm.expectRevert();
        tokenA.mintAuthorised("a1", alice, 100, a, sigs);
    }

    // ---- a3 Xfer, a4 Freeze -------------------------------------------------------------

    function test_transferRespectsFreezeAndEligibility() public {
        _issue("a1", alice, 100);
        tokenA.freezePartial(alice, 70);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(BondToken.InsufficientFree.selector, 31, 30));
        tokenA.transfer(bob, 31);
        vm.prank(alice);
        tokenA.transfer(bob, 30);
        address stranger = makeAddr("stranger");
        vm.prank(bob);
        vm.expectRevert(abi.encodeWithSelector(BondToken.NotEligible.selector, stranger));
        tokenA.transfer(stranger, 1);
        _assertIntegrity();
    }

    function test_freezeBounds() public {
        _issue("a1", alice, 10);
        vm.expectRevert(BondToken.FreezeBounds.selector);
        tokenA.freezePartial(alice, 11);
        tokenA.freezePartial(alice, 10);
        vm.expectRevert(BondToken.FreezeBounds.selector);
        tokenA.unfreezePartial(alice, 11);
        tokenA.unfreezePartial(alice, 4);
        assertEq(tokenA.frozen(alice), 6);
    }

    /// @notice G5 forbids user transfers into the bridge account (needed for I1=).
    function test_G5_userCannotSendToBridge() public {
        _issue("a1", alice, 10);
        tokenA.setEligible(address(bridgeA), true); // even if (mis)configured as eligible
        vm.prank(alice);
        vm.expectRevert(BondToken.BridgeAccountTouched.selector);
        tokenA.transfer(address(bridgeA), 1);
    }

    // ---- a5 Force, a6 Recover -----------------------------------------------------------

    function test_forcedTransferClipsFrozen() public {
        _issue("a1", alice, 100);
        tokenA.freezePartial(alice, 80);
        tokenA.forcedTransfer(alice, bob, 50);
        assertEq(tokenA.balanceOf(alice), 50);
        assertEq(tokenA.frozen(alice), 50);
        assertEq(tokenA.balanceOf(bob), 50);
        _assertIntegrity();
    }

    function test_recoverMovesBalanceAndFreeze() public {
        _issue("a1", alice, 100);
        tokenA.freezePartial(alice, 30);
        tokenA.recoverWallet(alice, dave);
        assertEq(tokenA.balanceOf(dave), 100);
        assertEq(tokenA.frozen(dave), 30);
        assertEq(tokenA.frozen(alice), 0);
        _assertIntegrity();
    }

    /// @notice D12 / ERC-3643 parity: forcedTransfer and recoverWallet check recipient eligibility.
    function test_forcedTransferAndRecoverRequireEligibleRecipient() public {
        _issue("a1", alice, 100);
        address stranger = makeAddr("stranger");
        vm.expectRevert(abi.encodeWithSelector(BondToken.NotEligible.selector, stranger));
        tokenA.forcedTransfer(alice, stranger, 10);
        vm.expectRevert(abi.encodeWithSelector(BondToken.NotEligible.selector, stranger));
        tokenA.recoverWallet(alice, stranger);
        _assertIntegrity();
    }

    /// @notice G5: forced transfer and recovery cannot touch the escrow (CE4 is blocked).
    function test_G5_adminCannotTouchEscrow() public {
        _issue("a1", alice, 100);
        _send(CH_A, alice, alice, 100);
        assertEq(tokenA.balanceOf(address(bridgeA)), 100);
        vm.expectRevert(BondToken.BridgeAccountTouched.selector);
        tokenA.forcedTransfer(address(bridgeA), bob, 100);
        vm.expectRevert(BondToken.BridgeAccountTouched.selector);
        tokenA.recoverWallet(address(bridgeA), bob);
        vm.expectRevert(BondToken.BridgeAccountTouched.selector);
        tokenA.forcedTransfer(bob, address(bridgeA), 0);
        _assertIntegrity();
    }

    // ---- a11 Ext ------------------------------------------------------------------------

    function test_redeemBurnsFreeUnitsOnly() public {
        _issue("a1", alice, 100);
        tokenA.freezePartial(alice, 60);
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(BondToken.InsufficientFree.selector, 41, 40));
        tokenA.redeem(41);
        XTypes.Extinction memory r = _redeem(CH_A, alice, 40);
        assertEq(tokenA.balanceOf(alice), 60);
        assertEq(tokenA.extinctionHash(XTypes.rid(r)), XTypes.hash(r));
        // pending extinction keeps Out unchanged until settlement
        _assertIntegrity();
        _settle(r, true);
        _assertIntegrity();
    }

    function test_cancelMayBurnFrozenUnits() public {
        _issue("a1", alice, 100);
        tokenA.freezePartial(alice, 100);
        _cancel(CH_A, alice, 100);
        assertEq(tokenA.frozen(alice), 0);
        _assertIntegrity();
    }

    function test_wrappedTokenHasNoExtinctionInLockMode() public {
        _issue("a1", alice, 10);
        XTypes.Transfer memory t = _send(CH_A, alice, alice, 10);
        _credit(t, true);
        vm.prank(alice);
        vm.expectRevert(BondToken.ExtinctionDisabled.selector);
        tokenB.redeem(1);
    }

    function test_bridgeHooksRestricted() public {
        vm.expectRevert();
        tokenA.bridgeCredit(alice, 1, false);
        vm.expectRevert(BondToken.AlreadySet.selector);
        tokenA.setBridge(address(1));
    }

    /// @notice Post-credit freeze hook: arriving credits to a fully-frozen holder or a holder with
    ///         an active freezeIncoming order land frozen, whereas partial freezes do not lock arrivals.
    function test_postCreditFreezeHook() public {
        _issue("a1", alice, 100);
        // 1. Fully-frozen recipient on B (bal > 0 && frozen == bal)
        XTypes.Transfer memory t1 = _send(CH_A, alice, bob, 30);
        _credit(t1, true);
        tokenB.freezePartial(bob, 30);
        XTypes.Transfer memory t2 = _send(CH_A, alice, bob, 20);
        _credit(t2, true);
        assertEq(tokenB.balanceOf(bob), 50);
        assertEq(tokenB.frozen(bob), 50);
        assertEq(tokenB.freeBalanceOf(bob), 0);

        // 2. Recipient with zero balance on B and active freezeIncoming order
        tokenB.setFreezeIncoming(carol, true);
        XTypes.Transfer memory t3 = _send(CH_A, alice, carol, 25);
        _credit(t3, true);
        assertEq(tokenB.balanceOf(carol), 25);
        assertEq(tokenB.frozen(carol), 25);
        assertEq(tokenB.freeBalanceOf(carol), 0);

        // Clearing freezeIncoming + unfreezing allows subsequent credits to arrive free
        tokenB.setFreezeIncoming(carol, false);
        tokenB.unfreezePartial(carol, 10); // partial freeze: 15 of 25 frozen
        XTypes.Transfer memory t4 = _send(CH_A, alice, carol, 10);
        _credit(t4, true);
        assertEq(tokenB.balanceOf(carol), 35);
        assertEq(tokenB.frozen(carol), 15);
        assertEq(tokenB.freeBalanceOf(carol), 20);
        _assertIntegrity();
    }

    /// @notice RQ4: batched issuance amortises one AttestationVerifier call across multiple mints.
    function test_G6_mintAuthorisedBatch() public {
        bytes32[] memory alphas = new bytes32[](3);
        alphas[0] = "b1";
        alphas[1] = "b2";
        alphas[2] = "b3";
        address[] memory tos = new address[](3);
        tos[0] = alice;
        tos[1] = bob;
        tos[2] = carol;
        uint256[] memory amounts = new uint256[](3);
        amounts[0] = 100;
        amounts[1] = 200;
        amounts[2] = 300;

        registry.issueAuthBatch("batch-1", alphas, amounts);
        (XTypes.Attestation memory a, bytes[] memory sigs) = _attAuthBatch("batch-1", alphas, amounts, true);
        tokenA.mintAuthorisedBatch("batch-1", alphas, tos, amounts, a, sigs);

        assertEq(tokenA.balanceOf(alice), 100);
        assertEq(tokenA.balanceOf(bob), 200);
        assertEq(tokenA.balanceOf(carol), 300);
        _assertIntegrity();

        // Replay of the batch fails because alphas are single-use.
        vm.expectRevert(BondToken.AuthUsed.selector);
        tokenA.mintAuthorisedBatch("batch-1", alphas, tos, amounts, a, sigs);

        // Tampered batch fails WrongEvidence.
        amounts[0] = 101;
        vm.expectRevert(BondToken.WrongEvidence.selector);
        tokenA.mintAuthorisedBatch("batch-1", alphas, tos, amounts, a, sigs);
    }

    /// @notice RQ4: Merkle-root authorisation batches amortise one AttestationVerifier registration
    ///         across asynchronous per-holder mintAuthorisedWithProof transactions.
    function test_G6_mintAuthorisedWithMerkleProof() public {
        bytes32[] memory alphas = new bytes32[](4);
        alphas[0] = "mb1";
        alphas[1] = "mb2";
        alphas[2] = "mb3";
        alphas[3] = "mb4";
        uint256[] memory amounts = new uint256[](4);
        amounts[0] = 10;
        amounts[1] = 20;
        amounts[2] = 30;
        amounts[3] = 40;

        bytes32 root = registry.issueAuthMerkleBatch(alphas, amounts);
        (XTypes.Attestation memory a, bytes[] memory sigs) = _attAuthMerkle(root, true);

        bytes32[] memory leaves = new bytes32[](4);
        for (uint256 i = 0; i < 4; i++) {
            leaves[i] = XTypes.authMerkleLeaf(alphas[i], amounts[i]);
        }
        bytes32[] memory p0 = _merkleProof(leaves, 0);

        // Unapproved root is rejected.
        vm.expectRevert(BondToken.RootNotApproved.selector);
        tokenA.mintAuthorisedWithProof(alphas[0], alice, amounts[0], root, p0);

        // Register root once, then mint individually per holder.
        tokenA.registerAuthRoot(root, a, sigs);
        tokenA.mintAuthorisedWithProof(alphas[0], alice, amounts[0], root, p0);
        tokenA.mintAuthorisedWithProof(alphas[1], bob, amounts[1], root, _merkleProof(leaves, 1));
        tokenA.mintAuthorisedWithProof(alphas[2], carol, amounts[2], root, _merkleProof(leaves, 2));
        tokenA.mintAuthorisedWithProof(alphas[3], dave, amounts[3], root, _merkleProof(leaves, 3));

        assertEq(tokenA.balanceOf(alice), 10);
        assertEq(tokenA.balanceOf(bob), 20);
        assertEq(tokenA.balanceOf(carol), 30);
        assertEq(tokenA.balanceOf(dave), 40);
        _assertIntegrity();

        // Single-use alpha prevents replay.
        vm.expectRevert(BondToken.AuthUsed.selector);
        tokenA.mintAuthorisedWithProof(alphas[0], alice, amounts[0], root, p0);

        // Wrong amount / tampered proof fails BadMerkleProof (using fresh alpha not in root).
        vm.expectRevert(BondToken.BadMerkleProof.selector);
        tokenA.mintAuthorisedWithProof("rogue", alice, 10, root, p0);
    }
}
