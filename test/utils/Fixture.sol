// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Test} from "forge-std/Test.sol";
import {XTypes} from "../../src/libraries/XTypes.sol";
import {Guards} from "../../src/libraries/Guards.sol";
import {AttestationVerifier} from "../../src/AttestationVerifier.sol";
import {AuthoritativeRegistry} from "../../src/AuthoritativeRegistry.sol";
import {BondToken} from "../../src/BondToken.sol";
import {CrossChainBridge} from "../../src/CrossChainBridge.sol";

/// @notice Single-EVM fixture: chain A, chain B and the registry ledger R are separate
///         contract sets distinguished by logical chain tags. The test contract plays the
///         issuer (registry ISSUER/SETTLER, token AGENT) and the honest relayer. Committee
///         keys sign attestations; `finalised` is set by the test according to the scenario.
/// @dev    Reorganisations are represented in this fixture by vm.snapshotState/revertToState:
///         an attestation obtained before the revert survives in memory and is delivered
///         afterwards, which is the "stale attestation" form found by TLC for CE2 and CE3.
///         True per-chain reorganisations are exercised by the multi-node harness (harness/).
abstract contract Fixture is Test {
    using XTypes for XTypes.Transfer;
    using XTypes for XTypes.Extinction;

    uint64 internal constant CH_R = 1000;
    uint64 internal constant CH_A = 1001;
    uint64 internal constant CH_B = 1002;

    uint256 internal constant THRESHOLD = 2;
    uint256[] internal committeeKeys; // sorted by address
    address[] internal committee;

    address internal alice;
    address internal bob;
    address internal carol;
    address internal dave;
    address[] internal holders;

    bool internal lockMode;
    uint8 internal guards;

    AttestationVerifier internal verifierA;
    AttestationVerifier internal verifierB;
    AttestationVerifier internal verifierR;
    AuthoritativeRegistry internal registry;
    BondToken internal tokenA;
    BondToken internal tokenB;
    CrossChainBridge internal bridgeA;
    CrossChainBridge internal bridgeB;

    // Bookkeeping of canonical events for accounting (reverted together with chain state).
    XTypes.Transfer[] internal transfers;
    XTypes.Extinction[] internal extinctions;

    uint64 internal constant DL = 1 hours;

    function _deploy(bool lockMode_, uint8 guards_) internal {
        lockMode = lockMode_;
        guards = guards_;
        vm.warp(1_700_000_000);

        // Committee of three, threshold two; sorted by address for signature ordering.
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

        alice = makeAddr("alice");
        bob = makeAddr("bob");
        carol = makeAddr("carol");
        dave = makeAddr("dave");
        delete holders;
        holders.push(alice);
        holders.push(bob);
        holders.push(carol);
        holders.push(dave);

        verifierA = new AttestationVerifier(committee, THRESHOLD, address(this));
        verifierB = new AttestationVerifier(committee, THRESHOLD, address(this));
        verifierR = new AttestationVerifier(committee, THRESHOLD, address(this));

        registry = new AuthoritativeRegistry(address(this), guards_, verifierR);
        registry.grantRole(registry.ISSUER_ROLE(), address(this));
        registry.grantRole(registry.SETTLER_ROLE(), address(this));

        tokenA = new BondToken("Gov Bond 2031 (A)", "GB31", address(this), guards_, CH_A, true, true, verifierA);
        // In lock-and-mint the wrapped token on B has no extinction (Stage 2, Lemma 3).
        tokenB = new BondToken("Gov Bond 2031 (B)", "GB31", address(this), guards_, CH_B, false, !lockMode_, verifierB);

        bridgeA = new CrossChainBridge(address(this), guards_, CH_A, tokenA, verifierA, lockMode_, lockMode_);
        bridgeB = new CrossChainBridge(address(this), guards_, CH_B, tokenB, verifierB, false, false);

        tokenA.setBridge(address(bridgeA));
        tokenB.setBridge(address(bridgeB));
        tokenA.setRegistry(CH_R, address(registry));
        tokenB.setRegistry(CH_R, address(registry));
        bridgeA.setRemoteBridge(CH_B, address(bridgeB));
        bridgeB.setRemoteBridge(CH_A, address(bridgeA));
        registry.registerToken(CH_A, address(tokenA));
        registry.registerToken(CH_B, address(tokenB));

        tokenA.grantRole(tokenA.AGENT_ROLE(), address(this));
        tokenB.grantRole(tokenB.AGENT_ROLE(), address(this));
        for (uint256 i = 0; i < holders.length; i++) {
            tokenA.setEligible(holders[i], true);
            tokenB.setEligible(holders[i], true);
        }

        vm.label(address(bridgeA), "bridgeA(beta_A)");
        vm.label(address(bridgeB), "bridgeB(beta_B)");
        vm.label(address(tokenA), "tokenA");
        vm.label(address(tokenB), "tokenB");
        vm.label(address(registry), "registry");
    }

    // -----------------------------------------------------------------------------------
    // Chain-tag helpers
    // -----------------------------------------------------------------------------------

    function _bridge(uint64 ch) internal view returns (CrossChainBridge) {
        return ch == CH_A ? bridgeA : bridgeB;
    }

    function _token(uint64 ch) internal view returns (BondToken) {
        return ch == CH_A ? tokenA : tokenB;
    }

    function _verifier(uint64 ch) internal view returns (AttestationVerifier) {
        if (ch == CH_A) return verifierA;
        if (ch == CH_B) return verifierB;
        return verifierR;
    }

    // -----------------------------------------------------------------------------------
    // Signing
    // -----------------------------------------------------------------------------------

    function _sign(AttestationVerifier v, XTypes.Attestation memory a, uint256 nSigners)
        internal
        view
        returns (bytes[] memory sigs)
    {
        bytes32 d = v.digest(a);
        sigs = new bytes[](nSigners);
        for (uint256 i = 0; i < nSigners; i++) {
            (uint8 vv, bytes32 r, bytes32 s) = vm.sign(committeeKeys[i], d);
            sigs[i] = abi.encodePacked(r, s, vv);
        }
    }

    /// @notice Attestation of Debit(t) for delivery on t.dstChain.
    function _attDebit(XTypes.Transfer memory t, bool finalised)
        internal
        view
        returns (XTypes.Attestation memory a, bytes[] memory sigs)
    {
        a = XTypes.Attestation(t.srcChain, address(_bridge(t.srcChain)), XTypes.ATT_DEBIT, t.hash(), finalised);
        sigs = _sign(_verifier(t.dstChain), a, THRESHOLD);
    }

    /// @notice Attestation of Abort(t) for delivery on t.srcChain.
    function _attAbort(XTypes.Transfer memory t, bool finalised)
        internal
        view
        returns (XTypes.Attestation memory a, bytes[] memory sigs)
    {
        a = XTypes.Attestation(t.dstChain, address(_bridge(t.dstChain)), XTypes.ATT_ABORT, t.hash(), finalised);
        sigs = _sign(_verifier(t.srcChain), a, THRESHOLD);
    }

    /// @notice Attestation of Ext(r) for delivery to the registry ledger.
    function _attExt(XTypes.Extinction memory r, bool finalised)
        internal
        view
        returns (XTypes.Attestation memory a, bytes[] memory sigs)
    {
        a = XTypes.Attestation(r.chain, address(_token(r.chain)), XTypes.ATT_EXT, r.hash(), finalised);
        sigs = _sign(verifierR, a, THRESHOLD);
    }

    /// @notice Attestation of IssuanceAuthorised(alpha, n) on R for delivery to tokenA.
    function _attAuth(bytes32 alpha, uint256 n, bool finalised)
        internal
        view
        returns (XTypes.Attestation memory a, bytes[] memory sigs)
    {
        a = XTypes.Attestation(CH_R, address(registry), XTypes.ATT_AUTH, XTypes.authHash(alpha, n), finalised);
        sigs = _sign(verifierA, a, THRESHOLD);
    }

    /// @notice Attestation of IssuanceAuthorisedBatch on R for delivery to tokenA.
    function _attAuthBatch(bytes32 batchId, bytes32[] memory alphas, uint256[] memory amounts, bool finalised)
        internal
        view
        returns (XTypes.Attestation memory a, bytes[] memory sigs)
    {
        a = XTypes.Attestation(
            CH_R, address(registry), XTypes.ATT_AUTH_BATCH, XTypes.authBatchHash(batchId, alphas, amounts), finalised
        );
        sigs = _sign(verifierA, a, THRESHOLD);
    }

    /// @notice Attestation of IssuanceAuthorisedMerkleBatch on R for delivery to tokenA.
    function _attAuthMerkle(bytes32 merkleRoot, bool finalised)
        internal
        view
        returns (XTypes.Attestation memory a, bytes[] memory sigs)
    {
        a = XTypes.Attestation(CH_R, address(registry), XTypes.ATT_AUTH_MERKLE, merkleRoot, finalised);
        sigs = _sign(verifierA, a, THRESHOLD);
    }

    /// @notice Build a sorted-pair Merkle proof for leaf index `idx` (matching XTypes.computeMerkleRoot).
    function _merkleProof(bytes32[] memory leaves, uint256 idx) internal pure returns (bytes32[] memory proof) {
        uint256 n = leaves.length;
        uint256 depth = 0;
        uint256 tmp = n;
        while (tmp > 1) {
            depth++;
            tmp = (tmp + 1) / 2;
        }
        proof = new bytes32[](depth);
        bytes32[] memory layer = leaves;
        uint256 cur = idx;
        for (uint256 d = 0; d < depth; d++) {
            uint256 sib = (cur % 2 == 0) ? (cur + 1 < n ? cur + 1 : cur) : cur - 1;
            proof[d] = layer[sib];
            uint256 nextN = (n + 1) / 2;
            bytes32[] memory next = new bytes32[](nextN);
            for (uint256 i = 0; i < nextN; i++) {
                bytes32 l = layer[2 * i];
                bytes32 r = (2 * i + 1 < n) ? layer[2 * i + 1] : l;
                next[i] = l < r ? keccak256(abi.encodePacked(l, r)) : keccak256(abi.encodePacked(r, l));
            }
            layer = next;
            n = nextN;
            cur /= 2;
        }
    }

    // -----------------------------------------------------------------------------------
    // Model actions
    // -----------------------------------------------------------------------------------

    /// @notice a1 IssueAuth followed by a2 Mint on A.
    function _issue(bytes32 alpha, address to, uint256 n) internal {
        registry.issueAuth(alpha, n);
        _mintWithAuth(alpha, to, n);
    }

    function _mintWithAuth(bytes32 alpha, address to, uint256 n) internal {
        (XTypes.Attestation memory a, bytes[] memory sigs) = _attAuth(alpha, n, true);
        tokenA.mintAuthorised(alpha, to, n, a, sigs);
    }

    /// @notice a7 Debit on `src` by `from` towards the other chain.
    function _send(uint64 src, address from, address to, uint256 amt) internal returns (XTypes.Transfer memory t) {
        uint64 dst = src == CH_A ? CH_B : CH_A;
        CrossChainBridge b = _bridge(src);
        uint64 dl = uint64(block.timestamp) + DL;
        vm.prank(from);
        b.debit(dst, to, amt, dl);
        t = XTypes.Transfer(src, b.nextNonce() - 1, dst, from, to, amt, dl);
        transfers.push(t);
    }

    function _sendWithNonce(uint64 src, uint64 nonce, address from, address to, uint256 amt, uint64 dl)
        internal
        returns (XTypes.Transfer memory t)
    {
        uint64 dst = src == CH_A ? CH_B : CH_A;
        vm.prank(from);
        _bridge(src).debitWithNonce(nonce, dst, to, amt, dl);
        t = XTypes.Transfer(src, nonce, dst, from, to, amt, dl);
        transfers.push(t);
    }

    /// @notice a8 Credit on the destination with an attestation of the given finality.
    function _credit(XTypes.Transfer memory t, bool finalised) internal {
        (XTypes.Attestation memory a, bytes[] memory sigs) = _attDebit(t, finalised);
        _bridge(t.dstChain).credit(t, a, sigs);
    }

    function _abort(XTypes.Transfer memory t) internal {
        (XTypes.Attestation memory a, bytes[] memory sigs) = _attDebit(t, true);
        _bridge(t.dstChain).abort(t, a, sigs);
    }

    function _refund(XTypes.Transfer memory t) internal {
        (XTypes.Attestation memory a, bytes[] memory sigs) = _attAbort(t, true);
        _bridge(t.srcChain).refund(t, a, sigs);
    }

    /// @notice a11 Ext(redeem) by the holder on `ch`.
    function _redeem(uint64 ch, address h, uint256 amt) internal returns (XTypes.Extinction memory r) {
        BondToken tk = _token(ch);
        uint64 n = tk.extNonce();
        vm.prank(h);
        tk.redeem(amt);
        r = XTypes.Extinction(ch, n, h, amt, XTypes.EXT_REDEEM);
        extinctions.push(r);
    }

    function _cancel(uint64 ch, address h, uint256 amt) internal returns (XTypes.Extinction memory r) {
        BondToken tk = _token(ch);
        uint64 n = tk.extNonce();
        tk.cancel(h, amt);
        r = XTypes.Extinction(ch, n, h, amt, XTypes.EXT_CANCEL);
        extinctions.push(r);
    }

    /// @notice a12 Settle on the registry.
    function _settle(XTypes.Extinction memory r, bool finalised) internal {
        (XTypes.Attestation memory a, bytes[] memory sigs) = _attExt(r, finalised);
        registry.settle(r, a, sigs);
    }

    // -----------------------------------------------------------------------------------
    // Accounting (Stage 2, Definitions 2-7 and identity J)
    // -----------------------------------------------------------------------------------

    function _holderSum() internal view returns (uint256 s) {
        for (uint256 i = 0; i < holders.length; i++) {
            s += tokenA.balanceOf(holders[i]) + tokenB.balanceOf(holders[i]);
        }
    }

    function _wrappedB() internal view returns (uint256 s) {
        for (uint256 i = 0; i < holders.length; i++) {
            s += tokenB.balanceOf(holders[i]);
        }
    }

    /// @notice Sum of amt over InF, with set semantics on descriptors (as in the model).
    function _inFlight() internal view returns (uint256 s) {
        for (uint256 i = 0; i < transfers.length; i++) {
            XTypes.Transfer memory t = transfers[i];
            bytes32 h = t.hash();
            bool dup = false;
            for (uint256 j = 0; j < i; j++) {
                if (transfers[j].hash() == h) {
                    dup = true;
                    break;
                }
            }
            if (dup) continue;
            CrossChainBridge src = _bridge(t.srcChain);
            CrossChainBridge dst = _bridge(t.dstChain);
            if (src.debitCount(h) > 0 && !dst.creditedDesc(h) && !src.refunded(h)) s += t.amount;
        }
    }

    function _pending() internal view returns (uint256 s) {
        for (uint256 i = 0; i < extinctions.length; i++) {
            XTypes.Extinction memory r = extinctions[i];
            bytes32 rh = r.hash();
            if (_token(r.chain).extinctionHash(r.rid()) == rh && !registry.settled(rh)) s += r.amount;
        }
    }

    /// @notice Out(s), Definition 4.
    function _out() internal view returns (int256) {
        return int256(_holderSum() + _inFlight() + _pending());
    }

    /// @notice E(s), Definition 5.
    function _E() internal view returns (int256) {
        return registry.entitlement();
    }

    /// @notice U(s), Definition 6.
    function _U() internal view returns (int256 u) {
        uint256 n = registry.authCount();
        for (uint256 i = 0; i < n; i++) {
            bytes32 alpha = registry.authIds(i);
            if (!tokenA.usedAuth(alpha)) u += int256(registry.authAmount(alpha));
        }
    }

    function _I1() internal view returns (bool) {
        return _out() <= _E();
    }

    function _I1eq() internal view returns (bool) {
        return _out() + _U() == _E();
    }

    /// @notice J (lock-and-mint): bal_A(beta_A) = W_B + sum InF  and  bal_B(beta_B) = 0.
    function _J() internal view returns (bool) {
        return
            tokenA.balanceOf(address(bridgeA)) == _wrappedB() + _inFlight() && tokenB.balanceOf(address(bridgeB)) == 0;
    }

    /// @notice J_burn (burn-and-mint): net cross-chain credits + refunds - debits + InF = 0
    ///         and both bridge accounts hold zero balance.
    function _J_burn() internal view returns (bool) {
        uint256 bDebits = 0;
        uint256 bCredits = 0;
        uint256 bRefunds = 0;
        for (uint256 i = 0; i < transfers.length; i++) {
            XTypes.Transfer memory t = transfers[i];
            bytes32 h = t.hash();
            bool dup = false;
            for (uint256 j = 0; j < i; j++) {
                if (transfers[j].hash() == h) {
                    dup = true;
                    break;
                }
            }
            if (dup) continue;
            CrossChainBridge src = _bridge(t.srcChain);
            CrossChainBridge dst = _bridge(t.dstChain);
            bDebits += src.debitCount(h) * t.amount;
            if (src.refunded(h)) bRefunds += t.amount;
            // Credit count per id (captures G1 replay)
            bCredits += dst.creditsPerId(t.id()) * t.amount;
        }
        return int256(bCredits) + int256(bRefunds) - int256(bDebits) + int256(_inFlight()) == 0
            && tokenA.balanceOf(address(bridgeA)) == 0 && tokenB.balanceOf(address(bridgeB)) == 0;
    }

    function _assertIntegrity() internal view {
        assertTrue(_I1(), "I1: Out <= E");
        assertTrue(_I1eq(), "I1=: Out + U == E");
        if (lockMode) {
            assertTrue(_J(), "J: bridge identity");
        } else {
            assertEq(tokenA.balanceOf(address(bridgeA)), 0, "burn mode: beta_A empty");
            assertEq(tokenB.balanceOf(address(bridgeB)), 0, "burn mode: beta_B empty");
        }
    }
}
