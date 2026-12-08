// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

/// @title XTypes
/// @notice Shared data types for the cross-chain RWA prototype. Field names follow
///         the Stage 2 formal model (Section 4): a transfer descriptor
///         tau = <id, src, dst, from, to, amt, dl> with id = (src, n), and an
///         extinction request r = <rid, ch, hold, amt, kappa> with rid = (ch, n).
library XTypes {
    /// @dev Cross-chain transfer descriptor tau. `srcChain`/`dstChain` are logical chain
    ///      tags (see CrossChainBridge.chainTag), not necessarily block.chainid.
    struct Transfer {
        uint64 srcChain;
        uint64 nonce;
        uint64 dstChain;
        address from;
        address to;
        uint256 amount;
        uint64 deadline; // dl(tau), compared with the destination's block.timestamp for Abort
    }

    /// @dev Extinction request r. kind: 0 = redeem, 1 = cancel.
    struct Extinction {
        uint64 chain;
        uint64 nonce;
        address holder;
        uint256 amount;
        uint8 kind;
    }

    uint8 internal constant EXT_REDEEM = 0;
    uint8 internal constant EXT_CANCEL = 1;

    /// @dev Kinds of source-chain facts that a verifier can attest.
    uint8 internal constant ATT_DEBIT = 1;
    uint8 internal constant ATT_ABORT = 2;
    uint8 internal constant ATT_EXT = 3;
    uint8 internal constant ATT_AUTH = 4;
    uint8 internal constant ATT_AUTH_BATCH = 5;
    uint8 internal constant ATT_AUTH_MERKLE = 6;

    /// @dev Attestation of a fact on chain `srcChain`, emitted by contract `emitter`.
    ///      `finalised` is the verifier's statement that the fact lies in the finalised
    ///      prefix F_src (assumption T1). A verifier may also sign tentative facts
    ///      (finalised = false); guards G2/G3/G4 decide whether a consumer accepts them.
    struct Attestation {
        uint64 srcChain;
        address emitter;
        uint8 kind;
        bytes32 payloadHash;
        bool finalised;
    }

    /// @notice Transfer identifier id = (src, n), encoded as a single word.
    function transferId(uint64 srcChain, uint64 nonce) internal pure returns (bytes32) {
        return keccak256(abi.encode(srcChain, nonce));
    }

    function id(Transfer memory t) internal pure returns (bytes32) {
        return transferId(t.srcChain, t.nonce);
    }

    /// @notice Hash of the full descriptor; binds every field, so an attestation for one
    ///         descriptor cannot be reused for another with the same identifier.
    function hash(Transfer memory t) internal pure returns (bytes32) {
        return keccak256(abi.encode(t.srcChain, t.nonce, t.dstChain, t.from, t.to, t.amount, t.deadline));
    }

    function rid(Extinction memory r) internal pure returns (bytes32) {
        return keccak256(abi.encode(r.chain, r.nonce));
    }

    function hash(Extinction memory r) internal pure returns (bytes32) {
        return keccak256(abi.encode(r.chain, r.nonce, r.holder, r.amount, r.kind));
    }

    function authHash(bytes32 alpha, uint256 amount) internal pure returns (bytes32) {
        return keccak256(abi.encode(alpha, amount));
    }

    function authBatchHash(bytes32 batchId, bytes32[] memory alphas, uint256[] memory amounts)
        internal
        pure
        returns (bytes32)
    {
        return keccak256(abi.encode(batchId, alphas, amounts));
    }

    function authMerkleLeaf(bytes32 alpha, uint256 amount) internal pure returns (bytes32) {
        return keccak256(abi.encodePacked(alpha, amount));
    }

    function _hashPair(bytes32 a, bytes32 b) internal pure returns (bytes32) {
        return a < b ? keccak256(abi.encodePacked(a, b)) : keccak256(abi.encodePacked(b, a));
    }

    /// @notice Deterministic sorted-pair Merkle root over `leaves` (pads odd level by duplicating last node).
    function computeMerkleRoot(bytes32[] memory leaves) internal pure returns (bytes32) {
        uint256 n = leaves.length;
        require(n > 0, "empty");
        bytes32[] memory layer = leaves;
        while (n > 1) {
            uint256 nextN = (n + 1) / 2;
            bytes32[] memory next = new bytes32[](nextN);
            for (uint256 i = 0; i < nextN; i++) {
                uint256 left = 2 * i;
                bytes32 a = layer[left];
                bytes32 b = (left + 1 < n) ? layer[left + 1] : a;
                next[i] = _hashPair(a, b);
            }
            layer = next;
            n = nextN;
        }
        return layer[0];
    }

    function verifyMerkleProof(bytes32[] calldata proof, bytes32 root, bytes32 leaf) internal pure returns (bool) {
        bytes32 computed = leaf;
        for (uint256 i = 0; i < proof.length; i++) {
            computed = _hashPair(computed, proof[i]);
        }
        return computed == root;
    }
}
