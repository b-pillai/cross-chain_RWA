// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Test} from "forge-std/Test.sol";
import {XTypes} from "../../src/libraries/XTypes.sol";
import {Guards} from "../../src/libraries/Guards.sol";
import {AttestationVerifier} from "../../src/AttestationVerifier.sol";
import {AuthoritativeRegistry} from "../../src/AuthoritativeRegistry.sol";
import {
    TREXIdentityRegistry,
    TREXBridgeIsolationCompliance,
    TREXBondToken
} from "../../src/adapters/TREXAdapter.sol";
import {
    MockCCIPRouter,
    CCIPBridgeAdapter,
    MockLZEndpointV2,
    LayerZeroBridgeAdapter
} from "../../src/adapters/MessagingAdapters.sol";

/// @notice External-validity integration tests validating our guarded claim-integrity model
///         over ERC-3643 (T-REX) token/compliance adapters and Chainlink CCIP / LayerZero V2
///         messaging endpoints.
contract AdaptersTest is Test {
    struct TREXEnv {
        AttestationVerifier vA;
        AttestationVerifier vR;
        AuthoritativeRegistry reg;
        TREXIdentityRegistry idA;
        TREXIdentityRegistry idB;
        TREXBridgeIsolationCompliance compA;
        TREXBridgeIsolationCompliance compB;
        TREXBondToken tA;
        TREXBondToken tB;
    }

    uint64 internal constant CH_R = 1000;
    uint64 internal constant CH_A = 1001;
    uint64 internal constant CH_B = 1002;

    uint256[] internal committeeKeys;
    address[] internal committee;

    address internal alice = makeAddr("alice");
    address internal bob = makeAddr("bob");
    address internal dave = makeAddr("dave");
    address internal onchainAlice = makeAddr("onchainAlice");
    address internal onchainBob = makeAddr("onchainBob");
    address internal onchainDave = makeAddr("onchainDave");

    function _initCommittee() internal {
        uint256[3] memory ks = [uint256(0xA11), uint256(0xB22), uint256(0xC33)];
        for (uint256 i = 0; i < 3; i++) {
            for (uint256 j = i + 1; j < 3; j++) {
                if (vm.addr(ks[j]) < vm.addr(ks[i])) (ks[i], ks[j]) = (ks[j], ks[i]);
            }
        }
        delete committeeKeys;
        delete committee;
        for (uint256 i = 0; i < 3; i++) {
            committeeKeys.push(ks[i]);
            committee.push(vm.addr(ks[i]));
        }
    }

    function _sign(AttestationVerifier v, XTypes.Attestation memory a) internal view returns (bytes[] memory sigs) {
        bytes32 d = v.digest(a);
        sigs = new bytes[](2);
        for (uint256 i = 0; i < 2; i++) {
            (uint8 vv, bytes32 r, bytes32 s) = vm.sign(committeeKeys[i], d);
            sigs[i] = abi.encodePacked(r, s, vv);
        }
    }

    function _deployTREX(uint8 guards_, bool lockMode) internal returns (TREXEnv memory e) {
        _initCommittee();
        vm.warp(1_700_000_000);
        e.vA = new AttestationVerifier(committee, 2, address(this));
        AttestationVerifier vB = new AttestationVerifier(committee, 2, address(this));
        e.vR = new AttestationVerifier(committee, 2, address(this));

        e.reg = new AuthoritativeRegistry(address(this), guards_, e.vR);
        e.reg.grantRole(e.reg.ISSUER_ROLE(), address(this));
        e.reg.grantRole(e.reg.SETTLER_ROLE(), address(this));

        e.idA = new TREXIdentityRegistry(address(this));
        e.idB = new TREXIdentityRegistry(address(this));
        e.idA.registerIdentity(alice, onchainAlice);
        e.idA.registerIdentity(bob, onchainBob);
        e.idA.registerIdentity(dave, onchainDave);
        e.idB.registerIdentity(alice, onchainAlice);
        e.idB.registerIdentity(bob, onchainBob);
        e.idB.registerIdentity(dave, onchainDave);

        e.compA = new TREXBridgeIsolationCompliance(address(this), guards_);
        e.compB = new TREXBridgeIsolationCompliance(address(this), guards_);

        e.tA = new TREXBondToken(
            "T-REX Bond A", "TRXB", address(this), guards_, CH_A, true, true, e.vA, e.idA, e.compA
        );
        e.tB = new TREXBondToken(
            "T-REX Bond B", "TRXB", address(this), guards_, CH_B, false, !lockMode, vB, e.idB, e.compB
        );
        e.tA.setRegistry(CH_R, address(e.reg));
        e.tB.setRegistry(CH_R, address(e.reg));
        e.reg.registerToken(CH_A, address(e.tA));
        e.reg.registerToken(CH_B, address(e.tB));
    }

    function _wireCCIP(TREXEnv memory e, uint8 guards_, bool lockMode)
        internal
        returns (MockCCIPRouter rA, MockCCIPRouter rB, CCIPBridgeAdapter bA, CCIPBridgeAdapter bB)
    {
        rA = new MockCCIPRouter(CH_A);
        rB = new MockCCIPRouter(CH_B);
        bA = new CCIPBridgeAdapter(address(this), guards_, CH_A, e.tA, rA, lockMode, lockMode);
        bB = new CCIPBridgeAdapter(address(this), guards_, CH_B, e.tB, rB, false, false);
        e.tA.setBridge(address(bA));
        e.tB.setBridge(address(bB));
        e.compA.bindBridge(address(bA));
        e.compB.bindBridge(address(bB));
        bA.setRemote(CH_B, address(bB), rB);
        bB.setRemote(CH_A, address(bA), rA);
    }

    function _wireLZ(TREXEnv memory e, uint8 guards_, bool lockMode)
        internal
        returns (MockLZEndpointV2 epA, MockLZEndpointV2 epB, LayerZeroBridgeAdapter lzA, LayerZeroBridgeAdapter lzB)
    {
        epA = new MockLZEndpointV2(uint32(CH_A));
        epB = new MockLZEndpointV2(uint32(CH_B));
        lzA = new LayerZeroBridgeAdapter(address(this), guards_, uint32(CH_A), e.tA, epA, lockMode, lockMode);
        lzB = new LayerZeroBridgeAdapter(address(this), guards_, uint32(CH_B), e.tB, epB, false, false);
        e.tA.setBridge(address(lzA));
        e.tB.setBridge(address(lzB));
        e.compA.bindBridge(address(lzA));
        e.compB.bindBridge(address(lzB));
        lzA.setPeer(uint32(CH_B), address(lzB), epB);
        lzB.setPeer(uint32(CH_A), address(lzA), epA);
    }

    function test_TREX_CCIP_fullLifecycle_and_G5_G6_guards() public {
        TREXEnv memory e = _deployTREX(Guards.ALL, true);
        (MockCCIPRouter rA,, CCIPBridgeAdapter bA, CCIPBridgeAdapter bB) = _wireCCIP(e, Guards.ALL, true);

        // 1. G6: T-REX role-only mint is blocked; attested registry issuance succeeds.
        vm.expectRevert(TREXBondToken.G6Required.selector);
        e.tA.mintByRole(alice, 100);

        e.reg.issueAuth("trex-1", 100);
        XTypes.Attestation memory authAtt =
            XTypes.Attestation(CH_R, address(e.reg), XTypes.ATT_AUTH, XTypes.authHash("trex-1", 100), true);
        e.tA.mintAuthorised("trex-1", alice, 100, authAtt, _sign(e.vA, authAtt));
        assertEq(e.tA.balanceOf(alice), 100);

        // 2. CCIP lock-and-mint debit -> tentative delivery rejected (G2) -> finalised delivery succeeds.
        vm.prank(alice);
        (, bytes32 msgId) = bA.debit(CH_B, bob, 60, uint64(block.timestamp + 1 hours));
        assertEq(e.tA.balanceOf(address(bA)), 60);

        vm.expectRevert(CCIPBridgeAdapter.NotFinal.selector);
        rA.deliver(msgId, address(bB), false);

        rA.deliver(msgId, address(bB), true);
        assertEq(e.tB.balanceOf(bob), 60);

        // 3. G1: CCIP replay is blocked.
        vm.expectRevert(CCIPBridgeAdapter.AlreadyProcessed.selector);
        rA.deliver(msgId, address(bB), true);

        // 4. G5 via T-REX ModularCompliance: forcedTransfer & recovery touching CCIP escrow revert.
        vm.expectRevert(TREXBondToken.ComplianceRejected.selector);
        e.tA.forcedTransfer(address(bA), dave, 60);
        vm.expectRevert(TREXBondToken.ComplianceRejected.selector);
        e.tA.recoveryAddress(address(bA), dave, onchainDave);

        // 5. Redeem remaining 40 on A & settle on R -> Out == 100 - 40 = 60 == E.
        vm.prank(alice);
        e.tA.redeem(40);
        XTypes.Extinction memory extReq = XTypes.Extinction(CH_A, 0, alice, 40, XTypes.EXT_REDEEM);
        XTypes.Attestation memory extAtt =
            XTypes.Attestation(CH_A, address(e.tA), XTypes.ATT_EXT, XTypes.hash(extReq), true);
        e.reg.settle(extReq, extAtt, _sign(e.vR, extAtt));
        assertEq(e.reg.entitlement(), 60);
        assertEq(e.tA.balanceOf(address(bA)), e.tB.balanceOf(bob)); // J holds
    }

    function test_TREX_CCIP_ablations_reproduce_CE4_and_CE5() public {
        // Without G5, T-REX forcedTransfer drains CCIP escrow (CE4).
        uint8 noG5 = Guards.ALL & ~Guards.G5_BRIDGE_ISOLATION;
        TREXEnv memory e = _deployTREX(noG5, true);
        (MockCCIPRouter rA,, CCIPBridgeAdapter bA, CCIPBridgeAdapter bB) = _wireCCIP(e, noG5, true);
        e.idA.registerIdentity(address(bA), makeAddr("idBridge"));

        e.reg.issueAuth("trex-ce4", 100);
        XTypes.Attestation memory authAtt =
            XTypes.Attestation(CH_R, address(e.reg), XTypes.ATT_AUTH, XTypes.authHash("trex-ce4", 100), true);
        e.tA.mintAuthorised("trex-ce4", alice, 100, authAtt, _sign(e.vA, authAtt));

        vm.prank(alice);
        (, bytes32 msgId) = bA.debit(CH_B, bob, 100, uint64(block.timestamp + 1 hours));
        rA.deliver(msgId, address(bB), true);

        e.tA.forcedTransfer(address(bA), dave, 100);
        assertEq(e.tA.balanceOf(dave) + e.tB.balanceOf(bob), 200);
        assertEq(e.reg.entitlement(), 100); // Out = 200 > E = 100

        // Without G6, T-REX role-only mint also bypasses registry entitlement (CE5).
        uint8 noG6 = Guards.ALL & ~Guards.G6_ENTITLEMENT_MINT;
        TREXEnv memory e2 = _deployTREX(noG6, false);
        e2.tA.mintByRole(alice, 100);
        assertEq(e2.tA.balanceOf(alice), 100);
        assertEq(e2.reg.entitlement(), 0); // Out = 100 > E = 0
    }

    function test_TREX_LayerZero_fullLifecycle_and_G1_G2_G3() public {
        TREXEnv memory e = _deployTREX(Guards.ALL, false);

        MockLZEndpointV2 epA = new MockLZEndpointV2(uint32(CH_A));
        MockLZEndpointV2 epB = new MockLZEndpointV2(uint32(CH_B));
        LayerZeroBridgeAdapter lzA =
            new LayerZeroBridgeAdapter(address(this), Guards.ALL, uint32(CH_A), e.tA, epA, false, false);
        LayerZeroBridgeAdapter lzB =
            new LayerZeroBridgeAdapter(address(this), Guards.ALL, uint32(CH_B), e.tB, epB, false, false);
        e.tA.setBridge(address(lzA));
        e.tB.setBridge(address(lzB));
        e.compA.bindBridge(address(lzA));
        e.compB.bindBridge(address(lzB));
        lzA.setPeer(uint32(CH_B), address(lzB), epB);
        lzB.setPeer(uint32(CH_A), address(lzA), epA);

        e.reg.issueAuth("lz-1", 100);
        XTypes.Attestation memory authAtt =
            XTypes.Attestation(CH_R, address(e.reg), XTypes.ATT_AUTH, XTypes.authHash("lz-1", 100), true);
        e.tA.mintAuthorised("lz-1", alice, 100, authAtt, _sign(e.vA, authAtt));

        // 1. Transfer 1: tentative DVN blocked (G2), finalised succeeds, replay blocked (G1).
        uint64 dl = uint64(block.timestamp + 1 hours);
        vm.prank(alice);
        (, bytes32 guid1) = lzA.debit(uint32(CH_B), bob, 40, dl);
        vm.expectRevert(LayerZeroBridgeAdapter.NotFinal.selector);
        epA.deliver(guid1, address(lzB), false);
        epA.deliver(guid1, address(lzB), true);
        assertEq(e.tB.balanceOf(bob), 40);

        vm.expectRevert(LayerZeroBridgeAdapter.AlreadyProcessed.selector);
        epA.deliver(guid1, address(lzB), true);

        // 2. Transfer 2: timeout refund blocked by G3; abort on B -> refund on A succeeds.
        vm.prank(alice);
        (bytes32 id2,) = lzA.debit(uint32(CH_B), dave, 60, dl);
        XTypes.Transfer memory t2 = XTypes.Transfer(CH_A, 1, CH_B, alice, dave, 60, dl);
        assertEq(id2, XTypes.id(t2));
        vm.warp(dl + 1);
        vm.expectRevert(LayerZeroBridgeAdapter.NoAbortEvidence.selector);
        lzA.refundOnTimeout(t2);

        bytes32 abortGuid = lzB.abort(t2);
        epB.deliver(abortGuid, address(lzA), true);
        assertEq(e.tA.balanceOf(alice), 60);
        assertEq(e.tA.balanceOf(alice) + e.tB.balanceOf(bob), 100);
    }

    /// @notice H1 witness on ERC-3643 (T-REX) + CCIP in lock-and-mint: CE5 (role-only mint)
    ///         satisfies per-chain supply conservation and J while violating I1.
    function test_H1_TREX_CCIP_lockAndMint_CE5_J_holds_I1_violates() public {
        uint8 noG6 = Guards.ALL & ~Guards.G6_ENTITLEMENT_MINT;
        TREXEnv memory e = _deployTREX(noG6, true);
        (MockCCIPRouter rA,, CCIPBridgeAdapter bA, CCIPBridgeAdapter bB) = _wireCCIP(e, noG6, true);

        e.reg.issueAuth("h1-lock-1", 100);
        XTypes.Attestation memory authAtt =
            XTypes.Attestation(CH_R, address(e.reg), XTypes.ATT_AUTH, XTypes.authHash("h1-lock-1", 100), true);
        e.tA.mintAuthorised("h1-lock-1", alice, 100, authAtt, _sign(e.vA, authAtt));

        uint64 dl = uint64(block.timestamp + 1 hours);
        vm.prank(alice);
        (, bytes32 msgId) = bA.debit(CH_B, bob, 100, dl);
        rA.deliver(msgId, address(bB), true);

        e.tA.mintByRole(dave, 100);

        XTypes.Transfer memory t = XTypes.Transfer(CH_A, 0, CH_B, alice, bob, 100, dl);
        assertEq(e.tA.totalSupply(), 200);
        assertEq(e.tB.totalSupply(), 100);
        assertEq(bA.debitCount(XTypes.hash(t)), 1);
        assertEq(bB.creditCount(XTypes.hash(t)), 1);
        assertEq(e.tA.balanceOf(address(bA)), e.tB.balanceOf(bob)); // J holds
        assertEq(e.tB.balanceOf(address(bB)), 0);
        uint256 out = e.tA.balanceOf(dave) + e.tB.balanceOf(bob);
        assertEq(out, 200);
        assertEq(e.reg.entitlement(), 100);
        assertGt(int256(out), e.reg.entitlement());
    }

    /// @notice H1 witness on ERC-3643 (T-REX) + CCIP in lock-and-mint: CE3 (tentative redemption
    ///         settled before reorg) satisfies per-chain supply conservation and J while violating I1.
    function test_H1_TREX_CCIP_lockAndMint_CE3_J_holds_I1_violates() public {
        uint8 noG4 = Guards.ALL & ~Guards.G4_FINAL_SETTLE;
        TREXEnv memory e = _deployTREX(noG4, true);
        (MockCCIPRouter rA,, CCIPBridgeAdapter bA, CCIPBridgeAdapter bB) = _wireCCIP(e, noG4, true);

        e.reg.issueAuth("h1-lock-2", 100);
        XTypes.Attestation memory authAtt =
            XTypes.Attestation(CH_R, address(e.reg), XTypes.ATT_AUTH, XTypes.authHash("h1-lock-2", 100), true);
        e.tA.mintAuthorised("h1-lock-2", alice, 100, authAtt, _sign(e.vA, authAtt));

        vm.prank(alice);
        (, bytes32 msgId) = bA.debit(CH_B, bob, 60, uint64(block.timestamp + 1 hours));
        rA.deliver(msgId, address(bB), true);

        uint256 snap = vm.snapshotState();
        vm.prank(alice);
        e.tA.redeem(40);
        XTypes.Extinction memory extReq = XTypes.Extinction(CH_A, 0, alice, 40, XTypes.EXT_REDEEM);
        XTypes.Attestation memory extAtt =
            XTypes.Attestation(CH_A, address(e.tA), XTypes.ATT_EXT, XTypes.hash(extReq), false);
        bytes[] memory extSigs = _sign(e.vR, extAtt);
        vm.revertToState(snap);

        e.reg.settle(extReq, extAtt, extSigs);
        assertEq(e.tA.totalSupply(), 100);
        assertEq(e.tB.totalSupply(), 60);
        assertEq(e.tA.balanceOf(address(bA)), e.tB.balanceOf(bob)); // J holds
        assertEq(e.tB.balanceOf(address(bB)), 0);
        uint256 out = e.tA.balanceOf(alice) + e.tB.balanceOf(bob);
        assertEq(out, 100);
        assertEq(e.reg.entitlement(), 60);
        assertGt(int256(out), e.reg.entitlement());
    }

    /// @notice H1 witness on ERC-3643 (T-REX) + LayerZero V2 in burn-and-mint: CE5 (role-only mint)
    ///         satisfies per-chain supply conservation and J_burn while violating I1.
    function test_H1_TREX_LayerZero_burnAndMint_CE5_Jburn_holds_I1_violates() public {
        TREXEnv memory e = _deployTREX(Guards.BASELINE, false);
        (MockLZEndpointV2 epA,, LayerZeroBridgeAdapter lzA, LayerZeroBridgeAdapter lzB) =
            _wireLZ(e, Guards.BASELINE, false);

        e.reg.issueAuth("h1-burn-1", 100);
        XTypes.Attestation memory authAtt =
            XTypes.Attestation(CH_R, address(e.reg), XTypes.ATT_AUTH, XTypes.authHash("h1-burn-1", 100), true);
        e.tA.mintAuthorised("h1-burn-1", alice, 100, authAtt, _sign(e.vA, authAtt));

        uint64 dl = uint64(block.timestamp + 1 hours);
        vm.prank(alice);
        (, bytes32 guid) = lzA.debit(uint32(CH_B), bob, 60, dl);
        epA.deliver(guid, address(lzB), true);

        e.tA.mintByRole(dave, 100);

        bytes32 h = XTypes.hash(XTypes.Transfer(CH_A, 0, CH_B, alice, bob, 60, dl));
        assertEq(e.tA.totalSupply(), 140);
        assertEq(e.tB.totalSupply(), 60);
        assertEq(lzA.debitCount(h), 1);
        assertEq(lzB.creditCount(h), 1);
        assertEq(e.tA.balanceOf(address(lzA)), 0);
        assertEq(e.tB.balanceOf(address(lzB)), 0);
        uint256 out = e.tA.balanceOf(alice) + e.tA.balanceOf(dave) + e.tB.balanceOf(bob);
        assertEq(out, 200);
        assertEq(e.reg.entitlement(), 100);
        assertGt(int256(out), e.reg.entitlement());
    }

    /// @notice H1 witness on ERC-3643 (T-REX) + LayerZero V2 in burn-and-mint: CE3 (tentative
    ///         redemption settled before reorg) satisfies supply conservation and J_burn while violating I1.
    function test_H1_TREX_LayerZero_burnAndMint_CE3_Jburn_holds_I1_violates() public {
        TREXEnv memory e = _deployTREX(Guards.BASELINE, false);
        (MockLZEndpointV2 epA,, LayerZeroBridgeAdapter lzA, LayerZeroBridgeAdapter lzB) =
            _wireLZ(e, Guards.BASELINE, false);

        e.reg.issueAuth("h1-burn-2", 100);
        XTypes.Attestation memory authAtt =
            XTypes.Attestation(CH_R, address(e.reg), XTypes.ATT_AUTH, XTypes.authHash("h1-burn-2", 100), true);
        e.tA.mintAuthorised("h1-burn-2", alice, 100, authAtt, _sign(e.vA, authAtt));

        uint64 dl = uint64(block.timestamp + 1 hours);
        vm.prank(alice);
        (, bytes32 guid) = lzA.debit(uint32(CH_B), bob, 60, dl);
        epA.deliver(guid, address(lzB), true);

        uint256 snap = vm.snapshotState();
        vm.prank(alice);
        e.tA.redeem(40);
        XTypes.Extinction memory extReq = XTypes.Extinction(CH_A, 0, alice, 40, XTypes.EXT_REDEEM);
        XTypes.Attestation memory extAtt =
            XTypes.Attestation(CH_A, address(e.tA), XTypes.ATT_EXT, XTypes.hash(extReq), false);
        bytes[] memory extSigs = _sign(e.vR, extAtt);
        vm.revertToState(snap);

        e.reg.settle(extReq, extAtt, extSigs);
        bytes32 h = XTypes.hash(XTypes.Transfer(CH_A, 0, CH_B, alice, bob, 60, dl));
        assertEq(e.tA.totalSupply(), 40);
        assertEq(e.tB.totalSupply(), 60);
        assertEq(lzA.debitCount(h), 1);
        assertEq(lzB.creditCount(h), 1);
        assertEq(e.tA.balanceOf(address(lzA)), 0);
        assertEq(e.tB.balanceOf(address(lzB)), 0);
        uint256 out = e.tA.balanceOf(alice) + e.tB.balanceOf(bob);
        assertEq(out, 100);
        assertEq(e.reg.entitlement(), 60);
        assertGt(int256(out), e.reg.entitlement());
    }

    // ---- Proposition 4 (G7 source-nonce uniqueness) on T-REX + Messaging Adapters --------

    /// @notice Guard G7 blocks caller-chosen nonces in G on both CCIP and LayerZero adapters.
    function test_TREX_Adapters_Prop4_debitWithNonce_blockedInG() public {
        TREXEnv memory eCCIP = _deployTREX(Guards.ALL, true);
        (,, CCIPBridgeAdapter bA,) = _wireCCIP(eCCIP, Guards.ALL, true);
        vm.prank(alice);
        vm.expectRevert(CCIPBridgeAdapter.G7Enabled.selector);
        bA.debitWithNonce(0, CH_B, bob, 1, uint64(block.timestamp + 1 hours));

        TREXEnv memory eLZ = _deployTREX(Guards.ALL, false);
        (,, LayerZeroBridgeAdapter lzA,) = _wireLZ(eLZ, Guards.ALL, false);
        vm.prank(alice);
        vm.expectRevert(LayerZeroBridgeAdapter.G7Enabled.selector);
        lzA.debitWithNonce(0, uint32(CH_B), bob, 1, uint64(block.timestamp + 1 hours));
    }

    /// @notice Removing G7 on T-REX + CCIP (lock-and-mint) admits colliding transfer ids:
    ///         after the first transfer credits, the second can neither credit, abort, nor refund.
    function test_TREX_CCIP_Prop4_NOT_G7_stuckTransfer() public {
        uint8 noG7 = Guards.ALL & ~Guards.G7_SOURCE_NONCE;
        TREXEnv memory e = _deployTREX(noG7, true);
        (MockCCIPRouter rA,, CCIPBridgeAdapter bA, CCIPBridgeAdapter bB) = _wireCCIP(e, noG7, true);

        e.reg.issueAuth("prop4-ccip", 200);
        XTypes.Attestation memory authAtt =
            XTypes.Attestation(CH_R, address(e.reg), XTypes.ATT_AUTH, XTypes.authHash("prop4-ccip", 200), true);
        e.tA.mintAuthorised("prop4-ccip", alice, 200, authAtt, _sign(e.vA, authAtt));

        uint64 dl = uint64(block.timestamp + 1 hours);
        vm.prank(alice);
        (bytes32 id1, bytes32 msg1) = bA.debitWithNonce(7, CH_B, alice, 100, dl);
        vm.prank(alice);
        (bytes32 id2, bytes32 msg2) = bA.debitWithNonce(7, CH_B, bob, 100, dl);
        assertEq(id1, id2);

        rA.deliver(msg1, address(bB), true);
        vm.warp(dl + 1);

        vm.expectRevert(CCIPBridgeAdapter.AlreadyProcessed.selector);
        rA.deliver(msg2, address(bB), true);

        XTypes.Transfer memory t2 = XTypes.Transfer(CH_A, 7, CH_B, alice, bob, 100, dl);
        vm.expectRevert(CCIPBridgeAdapter.AlreadyProcessed.selector);
        bB.abort(t2);
        vm.expectRevert(CCIPBridgeAdapter.NoAbortEvidence.selector);
        bA.refundOnTimeout(t2);

        assertEq(uint8(bB.processed(id2)), uint8(CCIPBridgeAdapter.DstStatus.Credited));
        assertEq(e.tA.balanceOf(alice), 0);
        assertEq(e.tA.balanceOf(address(bA)), 200);
        assertEq(e.tB.balanceOf(alice), 100);
        assertEq(e.tB.balanceOf(bob), 0);
    }

    /// @notice Removing G7 on T-REX + LayerZero V2 (burn-and-mint) admits colliding transfer ids:
    ///         after the first transfer credits, the second is permanently stuck in flight.
    function test_TREX_LayerZero_Prop4_NOT_G7_stuckTransfer() public {
        uint8 noG7 = Guards.ALL & ~Guards.G7_SOURCE_NONCE;
        TREXEnv memory e = _deployTREX(noG7, false);
        (MockLZEndpointV2 epA,, LayerZeroBridgeAdapter lzA, LayerZeroBridgeAdapter lzB) = _wireLZ(e, noG7, false);

        e.reg.issueAuth("prop4-lz", 200);
        XTypes.Attestation memory authAtt =
            XTypes.Attestation(CH_R, address(e.reg), XTypes.ATT_AUTH, XTypes.authHash("prop4-lz", 200), true);
        e.tA.mintAuthorised("prop4-lz", alice, 200, authAtt, _sign(e.vA, authAtt));

        uint64 dl = uint64(block.timestamp + 1 hours);
        vm.prank(alice);
        (bytes32 id1, bytes32 guid1) = lzA.debitWithNonce(7, uint32(CH_B), alice, 100, dl);
        vm.prank(alice);
        (bytes32 id2, bytes32 guid2) = lzA.debitWithNonce(7, uint32(CH_B), bob, 100, dl);
        assertEq(id1, id2);

        epA.deliver(guid1, address(lzB), true);
        vm.warp(dl + 1);

        vm.expectRevert(LayerZeroBridgeAdapter.AlreadyProcessed.selector);
        epA.deliver(guid2, address(lzB), true);

        XTypes.Transfer memory t2 = XTypes.Transfer(CH_A, 7, CH_B, alice, bob, 100, dl);
        vm.expectRevert(LayerZeroBridgeAdapter.AlreadyProcessed.selector);
        lzB.abort(t2);
        vm.expectRevert(LayerZeroBridgeAdapter.NoAbortEvidence.selector);
        lzA.refundOnTimeout(t2);

        assertEq(uint8(lzB.processed(id2)), uint8(LayerZeroBridgeAdapter.DstStatus.Credited));
        assertEq(e.tA.balanceOf(alice), 0);
        assertEq(e.tA.totalSupply(), 0);
        assertEq(e.tB.balanceOf(alice), 100);
        assertEq(e.tB.balanceOf(bob), 0);
    }
}

