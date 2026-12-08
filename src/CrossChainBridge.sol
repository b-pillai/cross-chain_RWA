// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {XTypes} from "./libraries/XTypes.sol";
import {Guards} from "./libraries/Guards.sol";
import {AttestationVerifier} from "./AttestationVerifier.sol";
import {BondToken} from "./BondToken.sol";

/// @title CrossChainBridge
/// @notice One bridge endpoint per chain. Implements the four bridge events of the Stage 2
///         model with a shared vocabulary for both modes:
///           a7  Debit(tau)  -> debit / debitWithNonce   (source)
///           a8  Credit(tau) -> credit                   (destination)
///           a9  Abort(tau)  -> abort                    (destination)
///           a10 Refund(tau) -> refund                   (source)
///         Lock-and-mint: chain A locks into its bridge account and releases on credit; chain B
///         burns on debit and mints on credit. Burn-and-mint: both chains burn and mint.
/// @dev    Guards realised here: G1 (credit), G2 (credit), G3 (refund), G7 (debit).
///         Cross-chain facts arrive only as AttestationVerifier attestations (assumption T1).
contract CrossChainBridge is Ownable {
    using XTypes for XTypes.Transfer;

    enum DstStatus {
        None,
        Credited,
        Aborted
    }

    uint8 public immutable guards;
    uint64 public immutable chainTag;
    BondToken public immutable token;
    AttestationVerifier public immutable verifier;
    /// @notice true: debit locks into escrow (chain A in lock-and-mint). false: debit burns.
    bool public immutable lockOnDebit;
    /// @notice true: credit releases from escrow (chain A in lock-and-mint). false: credit mints.
    bool public immutable releaseOnCredit;

    mapping(uint64 => address) public remoteBridge; // emitter check for attestations

    // Source side
    uint64 public nextNonce; // nonce_src (G7)
    mapping(bytes32 => uint256) public debitCount; // Debit events per descriptor hash
    mapping(bytes32 => bool) public refunded; // Refund(tau) in L_src, per descriptor hash
    mapping(bytes32 => uint256) public debitsPerId; // Debit events per id (W0 monitor)

    // Destination side: proc_dst
    mapping(bytes32 => DstStatus) public processed; // keyed by id
    mapping(bytes32 => uint256) public creditsPerId; // Credit events per id (I2 monitor)
    mapping(bytes32 => bool) public creditedDesc; // Credit(tau) in L_dst, per descriptor hash

    event Debit(bytes32 indexed id, bytes32 indexed descHash, XTypes.Transfer t);
    event Credit(bytes32 indexed id, bytes32 indexed descHash, XTypes.Transfer t, bool finalisedEvidence);
    event Abort(bytes32 indexed id, bytes32 indexed descHash, XTypes.Transfer t);
    event Refund(bytes32 indexed id, bytes32 indexed descHash, XTypes.Transfer t, bool viaAbortEvidence);
    event RemoteBridgeSet(uint64 indexed chain, address bridge);

    error WrongChain();
    error WrongEvidence();
    error NotFinal();
    error AlreadyProcessed();
    error DeadlineNotPassed();
    error NotDebited();
    error G7Enabled();
    error ZeroAmount();
    error UnknownRemote();

    constructor(
        address owner_,
        uint8 guards_,
        uint64 chainTag_,
        BondToken token_,
        AttestationVerifier verifier_,
        bool lockOnDebit_,
        bool releaseOnCredit_
    ) Ownable(owner_) {
        guards = guards_;
        chainTag = chainTag_;
        token = token_;
        verifier = verifier_;
        lockOnDebit = lockOnDebit_;
        releaseOnCredit = releaseOnCredit_;
    }

    function setRemoteBridge(uint64 chain, address bridge) external onlyOwner {
        remoteBridge[chain] = bridge;
        emit RemoteBridgeSet(chain, bridge);
    }

    // ---------------------------------------------------------------------------------------
    // a7 Debit
    // ---------------------------------------------------------------------------------------

    /// @notice Debit(tau) with G7: id = (chainTag, nextNonce), then nextNonce += 1.
    function debit(uint64 dstChain, address to, uint256 amount, uint64 deadline) external returns (bytes32) {
        uint64 n = nextNonce++;
        return _debit(XTypes.Transfer(chainTag, n, dstChain, msg.sender, to, amount, deadline));
    }

    /// @notice Debit with a caller-chosen nonce. Enabled only when G7 is off (G\G7), mirroring
    ///         the TLA+ ablation in which identifiers are not source-assigned.
    function debitWithNonce(uint64 nonce, uint64 dstChain, address to, uint256 amount, uint64 deadline)
        external
        returns (bytes32)
    {
        if (Guards.on(guards, Guards.G7_SOURCE_NONCE)) revert G7Enabled();
        return _debit(XTypes.Transfer(chainTag, nonce, dstChain, msg.sender, to, amount, deadline));
    }

    function _debit(XTypes.Transfer memory t) internal returns (bytes32 id) {
        if (t.dstChain == chainTag || remoteBridge[t.dstChain] == address(0)) revert WrongChain();
        if (t.amount == 0) revert ZeroAmount();
        bytes32 h = t.hash();
        id = t.id();
        // No per-descriptor uniqueness check here: with G7 on, identifiers are unique by
        // construction; with G7 off, the model admits repeated identical descriptors (Prop. 4).
        token.bridgeDebit(t.from, t.amount, lockOnDebit); // from in H, amt <= bal - frz
        debitCount[h]++;
        debitsPerId[id]++;
        emit Debit(id, h, t);
    }

    // ---------------------------------------------------------------------------------------
    // a8 Credit
    // ---------------------------------------------------------------------------------------

    /// @notice Credit(tau). G1: id not yet processed. G2: the debit attestation is finalised.
    function credit(XTypes.Transfer calldata t, XTypes.Attestation calldata att, bytes[] calldata sigs) external {
        if (t.dstChain != chainTag) revert WrongChain();
        bytes32 h = _checkRemote(t, att, XTypes.ATT_DEBIT, t.srcChain);
        if (Guards.on(guards, Guards.G2_FINAL_CREDIT) && !att.finalised) revert NotFinal();
        verifier.verify(att, sigs);
        bytes32 id = t.id();
        if (Guards.on(guards, Guards.G1_REPLAY) && processed[id] != DstStatus.None) revert AlreadyProcessed();
        processed[id] = DstStatus.Credited;
        creditsPerId[id]++;
        creditedDesc[h] = true;
        token.bridgeCredit(t.to, t.amount, releaseOnCredit);
        emit Credit(id, h, t, att.finalised);
    }

    // ---------------------------------------------------------------------------------------
    // a9 Abort
    // ---------------------------------------------------------------------------------------

    /// @notice Abort(tau): id unprocessed, destination clock past the deadline, and the debit
    ///         attested as finalised. These conditions belong to a9 itself and are not ablated.
    function abort(XTypes.Transfer calldata t, XTypes.Attestation calldata att, bytes[] calldata sigs) external {
        if (t.dstChain != chainTag) revert WrongChain();
        bytes32 h = _checkRemote(t, att, XTypes.ATT_DEBIT, t.srcChain);
        if (!att.finalised) revert NotFinal();
        verifier.verify(att, sigs);
        if (block.timestamp <= t.deadline) revert DeadlineNotPassed();
        bytes32 id = t.id();
        if (processed[id] != DstStatus.None) revert AlreadyProcessed();
        processed[id] = DstStatus.Aborted;
        emit Abort(id, h, t);
    }

    // ---------------------------------------------------------------------------------------
    // a10 Refund
    // ---------------------------------------------------------------------------------------

    /// @notice Refund(tau). G3: requires a finalised attestation of Abort(tau) on the destination.
    ///         Without G3 the source refunds on its own clock once the deadline has passed.
    function refund(XTypes.Transfer calldata t, XTypes.Attestation calldata att, bytes[] calldata sigs) external {
        if (t.srcChain != chainTag) revert WrongChain();
        bytes32 h = t.hash();
        if (debitCount[h] == 0 || refunded[h]) revert NotDebited(); // Debit in L_src, Refund notin L_src
        bool viaAbort = Guards.on(guards, Guards.G3_ABORT_BEFORE_REFUND);
        if (viaAbort) {
            _checkRemote(t, att, XTypes.ATT_ABORT, t.dstChain);
            if (!att.finalised) revert NotFinal();
            verifier.verify(att, sigs);
        } else {
            if (block.timestamp <= t.deadline) revert DeadlineNotPassed();
        }
        refunded[h] = true;
        token.bridgeRefund(t.from, t.amount, lockOnDebit);
        emit Refund(t.id(), h, t, viaAbort);
    }

    // ---------------------------------------------------------------------------------------

    function _checkRemote(XTypes.Transfer calldata t, XTypes.Attestation calldata att, uint8 kind, uint64 factChain)
        internal
        view
        returns (bytes32 h)
    {
        address emitter = remoteBridge[factChain];
        if (emitter == address(0)) revert UnknownRemote();
        h = XTypes.hash(t);
        if (att.kind != kind || att.srcChain != factChain || att.emitter != emitter || att.payloadHash != h) {
            revert WrongEvidence();
        }
    }
}
