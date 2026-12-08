// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {BondToken} from "../BondToken.sol";
import {CrossChainBridge} from "../CrossChainBridge.sol";
import {AuthoritativeRegistry} from "../AuthoritativeRegistry.sol";

/// @title ClaimLens
/// @notice Read-only monitoring helper for experiments. Returns, in one call, every per-chain
///         quantity the off-chain monitor needs to compute Out, E, U, InF, Pend, J and the
///         uniqueness clauses. It has no state and no privileges; it is not part of the protocol.
contract ClaimLens {
    struct ChainView {
        uint256[] bal;
        uint256[] frz;
        uint256 bridgeBal;
        uint256 totalSupply;
        uint256[] debitCount; // per descriptor hash (as source)
        bool[] refunded; // per descriptor hash (as source)
        bool[] creditedDesc; // per descriptor hash (as destination)
        uint256[] debitsPerId; // per id (as source)
        uint256[] creditsPerId; // per id (as destination)
        bytes32[] extHash; // per rid
        bool[] usedAuth; // per alpha (meaningful on the home chain)
        uint256 blockNumber;
        uint256 timestamp;
    }

    function chainView(
        BondToken token,
        CrossChainBridge bridge,
        address[] calldata holders,
        bytes32[] calldata descHashes,
        bytes32[] calldata ids,
        bytes32[] calldata rids,
        bytes32[] calldata alphas
    ) external view returns (ChainView memory v) {
        v.bal = new uint256[](holders.length);
        v.frz = new uint256[](holders.length);
        for (uint256 i = 0; i < holders.length; i++) {
            v.bal[i] = token.balanceOf(holders[i]);
            v.frz[i] = token.frozen(holders[i]);
        }
        v.bridgeBal = token.balanceOf(address(bridge));
        v.totalSupply = token.totalSupply();
        v.debitCount = new uint256[](descHashes.length);
        v.refunded = new bool[](descHashes.length);
        v.creditedDesc = new bool[](descHashes.length);
        for (uint256 i = 0; i < descHashes.length; i++) {
            v.debitCount[i] = bridge.debitCount(descHashes[i]);
            v.refunded[i] = bridge.refunded(descHashes[i]);
            v.creditedDesc[i] = bridge.creditedDesc(descHashes[i]);
        }
        v.debitsPerId = new uint256[](ids.length);
        v.creditsPerId = new uint256[](ids.length);
        for (uint256 i = 0; i < ids.length; i++) {
            v.debitsPerId[i] = bridge.debitsPerId(ids[i]);
            v.creditsPerId[i] = bridge.creditsPerId(ids[i]);
        }
        v.extHash = new bytes32[](rids.length);
        for (uint256 i = 0; i < rids.length; i++) {
            v.extHash[i] = token.extinctionHash(rids[i]);
        }
        v.usedAuth = new bool[](alphas.length);
        for (uint256 i = 0; i < alphas.length; i++) {
            v.usedAuth[i] = token.usedAuth(alphas[i]);
        }
        v.blockNumber = block.number;
        v.timestamp = block.timestamp;
    }

    function registryView(AuthoritativeRegistry reg, bytes32[] calldata extHashes)
        external
        view
        returns (int256 entitlement, bytes32[] memory alphas, uint256[] memory amounts, bool[] memory settled)
    {
        entitlement = reg.entitlement();
        uint256 n = reg.authCount();
        alphas = new bytes32[](n);
        amounts = new uint256[](n);
        for (uint256 i = 0; i < n; i++) {
            alphas[i] = reg.authIds(i);
            amounts[i] = reg.authAmount(alphas[i]);
        }
        settled = new bool[](extHashes.length);
        for (uint256 i = 0; i < extHashes.length; i++) {
            settled[i] = reg.settled(extHashes[i]);
        }
    }
}
