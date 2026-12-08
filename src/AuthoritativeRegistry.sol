// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {AccessControl} from "@openzeppelin/contracts/access/AccessControl.sol";
import {XTypes} from "./libraries/XTypes.sol";
import {Guards} from "./libraries/Guards.sol";
import {AttestationVerifier} from "./AttestationVerifier.sol";

/// @title AuthoritativeRegistry
/// @notice Executable stand-in for the off-chain authoritative registry R of the Stage 2 model.
///         It stores the issuance authorisations Auth, the settled extinctions Set and the
///         informational holder view rho, and exposes the outstanding entitlement
///         E = sum(Auth) - sum(Set) (Definition 5).
/// @dev    In the experiments this contract is deployed on a separate ledger that is never
///         reorganised, which realises assumption T6 (single writer, atomic updates) and keeps
///         the registry outside the reorganisation domain of chains A and B. It is not a
///         claim that a real registry should be a smart contract.
contract AuthoritativeRegistry is AccessControl {
    using XTypes for XTypes.Extinction;

    bytes32 public constant ISSUER_ROLE = keccak256("ISSUER_ROLE"); // records authorisations (a1)
    bytes32 public constant SETTLER_ROLE = keccak256("SETTLER_ROLE"); // records settlement (a12)

    uint8 public immutable guards;
    AttestationVerifier public immutable verifier;

    // Auth: alpha -> n (0 means absent; authorisations of 0 units are rejected)
    mapping(bytes32 => uint256) public authAmount;
    bytes32[] public authIds;
    uint256 public totalAuthorised;

    // Set: hash(r) -> settled
    mapping(bytes32 => bool) public settled;
    uint256 public totalSettled;
    uint256 public settledCount;

    // Token contract that emits Ext events on each logical chain, used to check att.emitter.
    mapping(uint64 => address) public tokenOnChain;

    // rho: informational holder view. Never read by any guard (Stage 2, decision 3).
    mapping(address => uint256) public holderView;

    event IssuanceAuthorised(bytes32 indexed alpha, uint256 amount, int256 entitlementAfter);
    event IssuanceAuthorisedBatch(
        bytes32 indexed batchId, bytes32 indexed batchHash, uint256 totalAmount, uint256 count, int256 entitlementAfter
    );
    event IssuanceAuthorisedMerkleBatch(
        bytes32 indexed merkleRoot, uint256 totalAmount, uint256 count, int256 entitlementAfter
    );
    event ExtinctionSettled(
        bytes32 indexed rid,
        uint64 chain,
        address holder,
        uint256 amount,
        uint8 kind,
        bool finalisedEvidence,
        int256 entitlementAfter
    );
    event HolderViewUpdated(address indexed holder, uint256 amount);
    event TokenRegistered(uint64 indexed chain, address token);

    error AuthExists();
    error ZeroAmount();
    error AlreadySettled();
    error WrongEvidence();
    error NotFinal();
    error UnknownChain();
    error LengthMismatch();
    error EmptyBatch();

    constructor(address admin, uint8 guards_, AttestationVerifier verifier_) {
        _grantRole(DEFAULT_ADMIN_ROLE, admin);
        guards = guards_;
        verifier = verifier_;
    }

    function registerToken(uint64 chain, address token) external onlyRole(DEFAULT_ADMIN_ROLE) {
        tokenOnChain[chain] = token;
        emit TokenRegistered(chain, token);
    }

    /// @notice a1 IssueAuth(alpha, n): alpha fresh, issuer only. Increases E by n.
    function issueAuth(bytes32 alpha, uint256 n) external onlyRole(ISSUER_ROLE) {
        if (n == 0) revert ZeroAmount();
        if (authAmount[alpha] != 0) revert AuthExists();
        authAmount[alpha] = n;
        authIds.push(alpha);
        totalAuthorised += n;
        emit IssuanceAuthorised(alpha, n, entitlement());
    }

    /// @notice Batched issuance authorisation: records `alphas.length` authorisations atomically
    ///         under a single batch hash so downstream mints amortise T1 attestation overhead (RQ4).
    function issueAuthBatch(bytes32 batchId, bytes32[] calldata alphas, uint256[] calldata amounts)
        external
        onlyRole(ISSUER_ROLE)
    {
        uint256 len = alphas.length;
        if (len == 0) revert EmptyBatch();
        if (len != amounts.length) revert LengthMismatch();
        uint256 total = 0;
        for (uint256 i = 0; i < len; i++) {
            uint256 n = amounts[i];
            bytes32 alpha = alphas[i];
            if (n == 0) revert ZeroAmount();
            if (authAmount[alpha] != 0) revert AuthExists();
            authAmount[alpha] = n;
            authIds.push(alpha);
            total += n;
        }
        totalAuthorised += total;
        emit IssuanceAuthorisedBatch(
            batchId, XTypes.authBatchHash(batchId, alphas, amounts), total, len, entitlement()
        );
    }

    /// @notice Merkle-root batched issuance authorisation (RQ4): records `alphas.length` items in
    ///         Auth and emits a single Merkle root so each holder can mint individually via a proof.
    function issueAuthMerkleBatch(bytes32[] calldata alphas, uint256[] calldata amounts)
        external
        onlyRole(ISSUER_ROLE)
        returns (bytes32 merkleRoot)
    {
        uint256 len = alphas.length;
        if (len == 0) revert EmptyBatch();
        if (len != amounts.length) revert LengthMismatch();
        bytes32[] memory leaves = new bytes32[](len);
        uint256 total = 0;
        for (uint256 i = 0; i < len; i++) {
            uint256 n = amounts[i];
            bytes32 alpha = alphas[i];
            if (n == 0) revert ZeroAmount();
            if (authAmount[alpha] != 0) revert AuthExists();
            authAmount[alpha] = n;
            authIds.push(alpha);
            leaves[i] = XTypes.authMerkleLeaf(alpha, n);
            total += n;
        }
        totalAuthorised += total;
        merkleRoot = XTypes.computeMerkleRoot(leaves);
        emit IssuanceAuthorisedMerkleBatch(merkleRoot, total, len, entitlement());
    }

    /// @notice a12 Settle(r). Guard G4: the extinction must be attested as finalised on its chain.
    ///         Without G4 (baseline B), a tentative attestation suffices.
    function settle(XTypes.Extinction calldata r, XTypes.Attestation calldata att, bytes[] calldata sigs)
        external
        onlyRole(SETTLER_ROLE)
    {
        address emitter = tokenOnChain[r.chain];
        if (emitter == address(0)) revert UnknownChain();
        bytes32 reqHash = r.hash();
        if (
            att.kind != XTypes.ATT_EXT || att.srcChain != r.chain || att.emitter != emitter
                || att.payloadHash != reqHash
        ) {
            revert WrongEvidence();
        }
        if (Guards.on(guards, Guards.G4_FINAL_SETTLE) && !att.finalised) revert NotFinal();
        verifier.verify(att, sigs);

        if (settled[reqHash]) revert AlreadySettled(); // r notin Set
        settled[reqHash] = true;
        totalSettled += r.amount;
        settledCount++;
        emit ExtinctionSettled(r.rid(), r.chain, r.holder, r.amount, r.kind, att.finalised, entitlement());
    }

    /// @notice Informational only (rho). Deliberately not consulted by any guard.
    function setHolderView(address holder, uint256 amount) external onlyRole(ISSUER_ROLE) {
        holderView[holder] = amount;
        emit HolderViewUpdated(holder, amount);
    }

    /// @notice E(s) = sum_{(alpha,n) in Auth} n - sum_{r in Set} amt(r).
    /// @dev Signed so that a baseline run in which settlements exceed authorisations (possible
    ///      without G6) is recorded rather than reverting and hiding the violation.
    function entitlement() public view returns (int256) {
        return int256(totalAuthorised) - int256(totalSettled);
    }

    function authCount() external view returns (uint256) {
        return authIds.length;
    }
}
