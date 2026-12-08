// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {EIP712} from "@openzeppelin/contracts/utils/cryptography/EIP712.sol";
import {ECDSA} from "@openzeppelin/contracts/utils/cryptography/ECDSA.sol";
import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {XTypes} from "./libraries/XTypes.sol";

/// @title AttestationVerifier
/// @notice Mock of the verifier set V (Stage 2, assumption T1): an m-of-n committee of ECDSA
///         keys that attests source-chain facts to this chain. Soundness of T1 is therefore a
///         threshold-honesty assumption and can be violated in experiments by giving the
///         adversary >= threshold keys. A light client or ZK verifier would replace this
///         contract without changing any consumer.
/// @dev    Signatures must be ordered by strictly increasing signer address, which rules out
///         counting one member twice.
contract AttestationVerifier is EIP712, Ownable {
    bytes32 public constant ATTESTATION_TYPEHASH =
        keccak256("Attestation(uint64 srcChain,address emitter,uint8 kind,bytes32 payloadHash,bool finalised)");

    mapping(address => bool) public isMember;
    uint256 public memberCount;
    uint256 public threshold;

    event CommitteeUpdated(address[] members, uint256 threshold);

    error BadThreshold();
    error NotEnoughSignatures();
    error UnorderedOrDuplicateSigner();
    error NotMember(address signer);

    constructor(address[] memory members, uint256 threshold_, address owner_)
        EIP712("RWA-XChain-Verifier", "1")
        Ownable(owner_)
    {
        _setCommittee(members, threshold_);
    }

    address[] private _members;

    function setCommittee(address[] calldata members, uint256 threshold_) external onlyOwner {
        for (uint256 i = 0; i < _members.length; i++) {
            isMember[_members[i]] = false;
        }
        _setCommittee(members, threshold_);
    }

    function _setCommittee(address[] memory members, uint256 threshold_) internal {
        if (threshold_ == 0 || threshold_ > members.length) revert BadThreshold();
        delete _members;
        for (uint256 i = 0; i < members.length; i++) {
            isMember[members[i]] = true;
            _members.push(members[i]);
        }
        memberCount = members.length;
        threshold = threshold_;
        emit CommitteeUpdated(members, threshold_);
    }

    function committee() external view returns (address[] memory) {
        return _members;
    }

    /// @notice EIP-712 digest that committee members sign.
    function digest(XTypes.Attestation memory a) public view returns (bytes32) {
        return _hashTypedDataV4(
            keccak256(abi.encode(ATTESTATION_TYPEHASH, a.srcChain, a.emitter, a.kind, a.payloadHash, a.finalised))
        );
    }

    /// @notice Reverts unless at least `threshold` distinct members signed `a`.
    function verify(XTypes.Attestation memory a, bytes[] memory sigs) public view {
        if (sigs.length < threshold) revert NotEnoughSignatures();
        bytes32 d = digest(a);
        address last = address(0);
        uint256 valid = 0;
        for (uint256 i = 0; i < sigs.length; i++) {
            address s = ECDSA.recover(d, sigs[i]);
            if (s <= last) revert UnorderedOrDuplicateSigner();
            if (!isMember[s]) revert NotMember(s);
            last = s;
            valid++;
        }
        if (valid < threshold) revert NotEnoughSignatures();
    }
}
