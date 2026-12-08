// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {AccessControl} from "@openzeppelin/contracts/access/AccessControl.sol";
import {XTypes} from "./libraries/XTypes.sol";
import {Guards} from "./libraries/Guards.sol";
import {AttestationVerifier} from "./AttestationVerifier.sol";

/// @title BondToken
/// @notice Simplified tokenised government bond (one ISIN, integer units, decimals = 0) with an
///         ERC-3643-style administrative surface: eligibility list (identity-registry stand-in),
///         partial freezing, forced transfer, wallet recovery, cancellation and redemption.
///         One contract type serves the home chain A (issuer mints) and the secondary chain B
///         (units arrive only through the bridge), following Stage 2 decision 1.
/// @dev    Model correspondence (Stage 2, Section 6):
///         a2 Mint -> mintAuthorised / mintByRole;  a3 Xfer -> transfer / transferFrom;
///         a4 Freeze/Unfreeze -> freezePartial / unfreezePartial;  a5 Force -> forcedTransfer;
///         a6 Recover -> recoverWallet;  a11 Ext -> redeem / cancel;
///         bridge-side effects of a7, a8, a10 -> bridgeDebit / bridgeCredit / bridgeRefund.
///         This is a research prototype; it is not the ERC-3643 (T-REX) reference implementation
///         and omits its compliance modules, ONCHAINID claims and pause controls.
contract BondToken is ERC20, AccessControl {
    bytes32 public constant AGENT_ROLE = keccak256("AGENT_ROLE"); // issuer agent
    bytes32 public constant BRIDGE_ROLE = keccak256("BRIDGE_ROLE");

    uint8 public immutable guards;
    uint64 public immutable chainTag;
    bool public immutable isHome; // only the home chain admits issuer minting
    bool public immutable extinctionEnabled; // false for the wrapped token in lock-and-mint (Lemma 3)
    AttestationVerifier public immutable verifier;

    uint256 private constant FLAG_ELIGIBLE = 1 << 0;
    uint256 private constant FLAG_BRIDGE = 1 << 1;
    uint256 private constant FLAG_FREEZE_INCOMING = 1 << 2;
    uint256 private constant FLAGS_MASK = 0xFF;
    uint256 private constant FROZEN_SHIFT = 8;

    /// @notice beta_c: the bridge account on this chain (escrow in lock mode). Set once.
    address public bridgeAccount;
    /// @notice Authoritative registry ledger and contract attested under T1. Set once.
    uint64 public registryChain;
    address public registry;

    // Packed per-account state: bit 0 = eligible, bit 1 = bridge, bit 2 = freezeIncoming, bits 8..255 = frozen.
    // Checking both G5 bridge-isolation and eligibility/freeze in one SLOAD eliminates extra SLOADs (RQ4).
    mapping(address => uint256) private _holderState;
    mapping(bytes32 => bool) public usedAuth; // used_A
    mapping(bytes32 => bool) public approvedAuthRoots; // Merkle roots attested from R (RQ4 G6 optimisation)
    uint64 public extNonce;
    mapping(bytes32 => bytes32) public extinctionHash; // rid -> hash(r), for monitoring

    event AuthorisedMint(bytes32 indexed alpha, address indexed to, uint256 amount);
    event RoleOnlyMint(address indexed to, uint256 amount); // reachable only without G6
    event EligibilitySet(address indexed account, bool eligible);
    event TokensFrozen(address indexed holder, uint256 amount, uint256 frozenAfter);
    event TokensUnfrozen(address indexed holder, uint256 amount, uint256 frozenAfter);
    event FreezeIncomingSet(address indexed holder, bool active);
    event ForcedTransfer(address indexed from, address indexed to, uint256 amount);
    event WalletRecovered(address indexed lost, address indexed replacement, uint256 amount, uint256 frozenMoved);
    event Extinction(
        bytes32 indexed rid, uint64 chain, uint64 nonce, address indexed holder, uint256 amount, uint8 kind
    );
    event BridgeAccountSet(address bridge);
    event RegistrySet(uint64 indexed chain, address registry);
    event AuthRootApproved(bytes32 indexed merkleRoot);

    error NotHome();
    error G6Required();
    error AuthUsed();
    error RootNotApproved();
    error BadMerkleProof();
    error RegistryNotSet();
    error WrongEvidence();
    error NotFinal();
    error EmptyBatch();
    error LengthMismatch();
    error NotEligible(address account);
    error BridgeAccountTouched();
    error InsufficientFree(uint256 requested, uint256 free);
    error InsufficientBalance();
    error FreezeBounds();
    error ExtinctionDisabled();
    error ZeroAmount();
    error AlreadySet();

    constructor(
        string memory name_,
        string memory symbol_,
        address admin,
        uint8 guards_,
        uint64 chainTag_,
        bool isHome_,
        bool extinctionEnabled_,
        AttestationVerifier verifier_
    ) ERC20(name_, symbol_) {
        _grantRole(DEFAULT_ADMIN_ROLE, admin);
        guards = guards_;
        chainTag = chainTag_;
        isHome = isHome_;
        extinctionEnabled = extinctionEnabled_;
        verifier = verifier_;
    }

    function decimals() public pure override returns (uint8) {
        return 0;
    }

    /// @notice One-time wiring of beta_c and the BRIDGE_ROLE.
    function setBridge(address bridge) external onlyRole(DEFAULT_ADMIN_ROLE) {
        if (bridgeAccount != address(0)) revert AlreadySet();
        bridgeAccount = bridge;
        _holderState[bridge] |= FLAG_BRIDGE;
        _grantRole(BRIDGE_ROLE, bridge);
        emit BridgeAccountSet(bridge);
    }

    /// @notice One-time wiring of the authoritative registry ledger and contract (T1 emitter).
    function setRegistry(uint64 registryChain_, address registry_) external onlyRole(DEFAULT_ADMIN_ROLE) {
        if (registry != address(0)) revert AlreadySet();
        registryChain = registryChain_;
        registry = registry_;
        emit RegistrySet(registryChain_, registry_);
    }

    // ---------------------------------------------------------------------------------------
    // Eligibility (identity-registry stand-in; assumption L6, not used for safety)
    // ---------------------------------------------------------------------------------------

    function setEligible(address account, bool ok) external onlyRole(AGENT_ROLE) {
        if (ok) _holderState[account] |= FLAG_ELIGIBLE;
        else _holderState[account] &= ~FLAG_ELIGIBLE;
        emit EligibilitySet(account, ok);
    }

    function eligible(address account) public view returns (bool) {
        return (_holderState[account] & FLAG_ELIGIBLE) != 0;
    }

    function frozen(address account) public view returns (uint256) {
        return _holderState[account] >> FROZEN_SHIFT;
    }

    function freezeIncoming(address account) public view returns (bool) {
        return (_holderState[account] & FLAG_FREEZE_INCOMING) != 0;
    }

    // ---------------------------------------------------------------------------------------
    // a2 Mint (home chain only)
    // ---------------------------------------------------------------------------------------

    /// @notice Mint(alpha, h, n) under G6: (alpha, n) in Auth, evidenced by a finalised
    ///         AttestationVerifier attestation of IssuanceAuthorised emitted by the registry,
    ///         and alpha not in used_A. Unifies G6 evidence with the bridge's T1 model.
    function mintAuthorised(
        bytes32 alpha,
        address to,
        uint256 amount,
        XTypes.Attestation calldata att,
        bytes[] calldata sigs
    ) external onlyRole(AGENT_ROLE) {
        if (!isHome) revert NotHome();
        if (amount == 0) revert ZeroAmount();
        if (usedAuth[alpha]) revert AuthUsed();
        if (registry == address(0)) revert RegistryNotSet();
        if (
            att.kind != XTypes.ATT_AUTH || att.srcChain != registryChain || att.emitter != registry
                || att.payloadHash != XTypes.authHash(alpha, amount)
        ) {
            revert WrongEvidence();
        }
        if (!att.finalised) revert NotFinal();
        verifier.verify(att, sigs);
        if (!eligible(to)) revert NotEligible(to);
        _requireHolder(to);
        usedAuth[alpha] = true;
        _mint(to, amount);
        emit AuthorisedMint(alpha, to, amount);
    }

    /// @notice Register a Merkle root of IssuanceAuthorised leaves once per batch (RQ4 G6 optimisation).
    function registerAuthRoot(bytes32 merkleRoot, XTypes.Attestation calldata att, bytes[] calldata sigs)
        external
        onlyRole(AGENT_ROLE)
    {
        if (!isHome) revert NotHome();
        if (registry == address(0)) revert RegistryNotSet();
        if (
            att.kind != XTypes.ATT_AUTH_MERKLE || att.srcChain != registryChain || att.emitter != registry
                || att.payloadHash != merkleRoot
        ) {
            revert WrongEvidence();
        }
        if (!att.finalised) revert NotFinal();
        verifier.verify(att, sigs);
        approvedAuthRoots[merkleRoot] = true;
        emit AuthRootApproved(merkleRoot);
    }

    /// @notice Mint individually from an approved Merkle batch root without paying per-mint ECDSA
    ///         attestation verification (RQ4 G6 optimisation).
    function mintAuthorisedWithProof(
        bytes32 alpha,
        address to,
        uint256 amount,
        bytes32 merkleRoot,
        bytes32[] calldata proof
    ) external onlyRole(AGENT_ROLE) {
        if (!isHome) revert NotHome();
        if (amount == 0) revert ZeroAmount();
        if (usedAuth[alpha]) revert AuthUsed();
        if (!approvedAuthRoots[merkleRoot]) revert RootNotApproved();
        if (!XTypes.verifyMerkleProof(proof, merkleRoot, XTypes.authMerkleLeaf(alpha, amount))) {
            revert BadMerkleProof();
        }
        if (!eligible(to)) revert NotEligible(to);
        _requireHolder(to);
        usedAuth[alpha] = true;
        _mint(to, amount);
        emit AuthorisedMint(alpha, to, amount);
    }

    /// @notice Batched authorised mint under G6: amortises one AttestationVerifier call across
    ///         an entire issuance batch while preserving single-use `usedAuth[alpha]` per item (RQ4).
    function mintAuthorisedBatch(
        bytes32 batchId,
        bytes32[] calldata alphas,
        address[] calldata tos,
        uint256[] calldata amounts,
        XTypes.Attestation calldata att,
        bytes[] calldata sigs
    ) external onlyRole(AGENT_ROLE) {
        if (!isHome) revert NotHome();
        uint256 len = alphas.length;
        if (len == 0) revert EmptyBatch();
        if (len != tos.length || len != amounts.length) revert LengthMismatch();
        if (registry == address(0)) revert RegistryNotSet();
        if (
            att.kind != XTypes.ATT_AUTH_BATCH || att.srcChain != registryChain || att.emitter != registry
                || att.payloadHash != XTypes.authBatchHash(batchId, alphas, amounts)
        ) {
            revert WrongEvidence();
        }
        if (!att.finalised) revert NotFinal();
        verifier.verify(att, sigs);
        address bridge = bridgeAccount;
        for (uint256 i = 0; i < len; i++) {
            bytes32 alpha = alphas[i];
            address to = tos[i];
            uint256 amount = amounts[i];
            if (amount == 0) revert ZeroAmount();
            if (usedAuth[alpha]) revert AuthUsed();
            if (!eligible(to)) revert NotEligible(to);
            if (to == bridge || to == address(0)) revert BridgeAccountTouched();
            usedAuth[alpha] = true;
            _mint(to, amount);
            emit AuthorisedMint(alpha, to, amount);
        }
    }

    /// @notice Role-only mint, as in a conventional regulated token. Enabled only when G6 is
    ///         off (baseline B and G\G6); corresponds to the TLA+ "Mint with id 0".
    function mintByRole(address to, uint256 amount) external onlyRole(AGENT_ROLE) {
        if (!isHome) revert NotHome();
        if (Guards.on(guards, Guards.G6_ENTITLEMENT_MINT)) revert G6Required();
        if (amount == 0) revert ZeroAmount();
        if (!eligible(to)) revert NotEligible(to);
        _mint(to, amount);
        emit RoleOnlyMint(to, amount);
    }

    // ---------------------------------------------------------------------------------------
    // a3 Xfer
    // ---------------------------------------------------------------------------------------

    function transfer(address to, uint256 value) public override returns (bool) {
        _checkXfer(msg.sender, to, value);
        return super.transfer(to, value);
    }

    function transferFrom(address from, address to, uint256 value) public override returns (bool) {
        _checkXfer(from, to, value);
        return super.transferFrom(from, to, value);
    }

    function _checkXfer(address from, address to, uint256 value) internal view {
        uint256 fromState = _holderState[from];
        uint256 toState = _holderState[to];
        if (Guards.on(guards, Guards.G5_BRIDGE_ISOLATION)) {
            if (
                (fromState & FLAG_BRIDGE) != 0 || from == address(0) || (toState & FLAG_BRIDGE) != 0
                    || to == address(0)
            ) {
                revert BridgeAccountTouched();
            }
        }
        if ((toState & FLAG_ELIGIBLE) == 0) revert NotEligible(to);
        uint256 bal = balanceOf(from);
        uint256 frz = fromState >> FROZEN_SHIFT;
        uint256 free_ = bal > frz ? bal - frz : 0;
        if (value > free_) revert InsufficientFree(value, free_);
    }

    // ---------------------------------------------------------------------------------------
    // a4 Freeze / Unfreeze
    // ---------------------------------------------------------------------------------------

    function freezePartial(address holder, uint256 amount) external onlyRole(AGENT_ROLE) {
        uint256 newFrz = frozen(holder) + amount;
        if (newFrz > balanceOf(holder)) revert FreezeBounds();
        _setFrozen(holder, newFrz);
        emit TokensFrozen(holder, amount, newFrz);
    }

    function unfreezePartial(address holder, uint256 amount) external onlyRole(AGENT_ROLE) {
        uint256 cur = frozen(holder);
        if (amount > cur) revert FreezeBounds();
        uint256 newFrz = cur - amount;
        _setFrozen(holder, newFrz);
        emit TokensUnfrozen(holder, amount, newFrz);
    }

    /// @notice Enable or clear an incoming-credit freeze order so arriving cross-chain credits
    ///         to `holder` are frozen immediately (useful even when current balance on this chain is 0).
    function setFreezeIncoming(address holder, bool active) external onlyRole(AGENT_ROLE) {
        _requireHolder(holder);
        if (active) _holderState[holder] |= FLAG_FREEZE_INCOMING;
        else _holderState[holder] &= ~FLAG_FREEZE_INCOMING;
        emit FreezeIncomingSet(holder, active);
    }

    // ---------------------------------------------------------------------------------------
    // a5 Force, a6 Recover
    // ---------------------------------------------------------------------------------------

    /// @notice Force(h, h', a): a <= bal(h); frozen amount reduced as needed. G5 forbids either
    ///         endpoint being the bridge account; recipient eligibility follows ERC-3643.
    function forcedTransfer(address from, address to, uint256 amount) external onlyRole(AGENT_ROLE) {
        if (Guards.on(guards, Guards.G5_BRIDGE_ISOLATION)) {
            _requireHolder(from);
            _requireHolder(to);
        }
        if (to == address(0)) revert InsufficientBalance();
        if (!eligible(to)) revert NotEligible(to);
        uint256 bal = balanceOf(from);
        if (amount > bal) revert InsufficientBalance();
        _clipFrozen(from, bal - amount);
        _transfer(from, to, amount);
        emit ForcedTransfer(from, to, amount);
    }

    /// @notice Recover(h, h'): move the whole balance and the frozen amount from h to h'.
    ///         Recipient eligibility follows ERC-3643.
    function recoverWallet(address lost, address replacement) external onlyRole(AGENT_ROLE) {
        if (Guards.on(guards, Guards.G5_BRIDGE_ISOLATION)) {
            _requireHolder(lost);
            _requireHolder(replacement);
        }
        if (replacement == address(0)) revert InsufficientBalance();
        if (!eligible(replacement)) revert NotEligible(replacement);
        uint256 bal = balanceOf(lost);
        uint256 frz = frozen(lost);
        _setFrozen(lost, 0);
        _setFrozen(replacement, frozen(replacement) + frz);
        if (bal > 0) _transfer(lost, replacement, bal);
        emit WalletRecovered(lost, replacement, bal, frz);
    }

    // ---------------------------------------------------------------------------------------
    // a11 Ext (redeem / cancel)
    // ---------------------------------------------------------------------------------------

    /// @notice Holder-initiated redemption: burn `amount` free units and emit Ext(r, redeem).
    function redeem(uint256 amount) external returns (bytes32) {
        uint256 free_ = freeBalanceOf(msg.sender);
        if (amount > free_) revert InsufficientFree(amount, free_);
        return _extinguish(msg.sender, amount, XTypes.EXT_REDEEM);
    }

    /// @notice Issuer cancellation: burn up to the full balance, including frozen units.
    function cancel(address holder, uint256 amount) external onlyRole(AGENT_ROLE) returns (bytes32) {
        uint256 bal = balanceOf(holder);
        if (amount > bal) revert InsufficientBalance();
        _clipFrozen(holder, bal - amount);
        return _extinguish(holder, amount, XTypes.EXT_CANCEL);
    }

    function _extinguish(address holder, uint256 amount, uint8 kind) internal returns (bytes32 k) {
        if (!extinctionEnabled) revert ExtinctionDisabled();
        if (amount == 0) revert ZeroAmount();
        _requireHolder(holder); // hold in H (W5), unconditional
        XTypes.Extinction memory r = XTypes.Extinction(chainTag, extNonce++, holder, amount, kind);
        k = XTypes.rid(r);
        extinctionHash[k] = XTypes.hash(r);
        _burn(holder, amount);
        emit Extinction(k, r.chain, r.nonce, holder, amount, kind);
    }

    // ---------------------------------------------------------------------------------------
    // Bridge hooks (BRIDGE_ROLE only): effects of a7 Debit, a8 Credit, a10 Refund
    // ---------------------------------------------------------------------------------------

    /// @notice Debit: from in H, amount <= bal - frz. Lock moves value into beta_c; burn destroys it.
    function bridgeDebit(address from, uint256 amount, bool lockMode) external onlyRole(BRIDGE_ROLE) {
        _requireHolder(from);
        uint256 free_ = freeBalanceOf(from);
        if (amount > free_) revert InsufficientFree(amount, free_);
        if (lockMode) _transfer(from, bridgeAccount, amount);
        else _burn(from, amount);
    }

    /// @notice Credit: to must be eligible. Release from escrow or mint.
    ///         Post-credit freeze hook: if `to` has an active incoming-freeze order or its entire
    ///         pre-credit balance was frozen, the arriving units are frozen immediately.
    function bridgeCredit(address to, uint256 amount, bool releaseMode) external onlyRole(BRIDGE_ROLE) {
        _requireHolder(to);
        uint256 st = _holderState[to];
        if ((st & FLAG_ELIGIBLE) == 0) revert NotEligible(to);
        uint256 balBefore = balanceOf(to);
        uint256 curFrz = st >> FROZEN_SHIFT;
        bool shouldFreeze = (st & FLAG_FREEZE_INCOMING) != 0 || (balBefore > 0 && curFrz == balBefore);
        if (releaseMode) _transfer(bridgeAccount, to, amount);
        else _mint(to, amount);
        if (shouldFreeze) {
            uint256 newFrz = curFrz + amount;
            _setFrozen(to, newFrz);
            emit TokensFrozen(to, amount, newFrz);
        }
    }

    /// @notice Refund: return value to the original sender (no eligibility check, as in a10).
    function bridgeRefund(address to, uint256 amount, bool releaseMode) external onlyRole(BRIDGE_ROLE) {
        _requireHolder(to);
        if (releaseMode) _transfer(bridgeAccount, to, amount);
        else _mint(to, amount);
    }

    // ---------------------------------------------------------------------------------------
    // Views and helpers
    // ---------------------------------------------------------------------------------------

    function freeBalanceOf(address h) public view returns (uint256) {
        uint256 b = balanceOf(h);
        uint256 f = frozen(h);
        return b > f ? b - f : 0;
    }

    function _requireHolder(address a) internal view {
        if (a == bridgeAccount || a == address(0)) revert BridgeAccountTouched();
    }

    function _setFrozen(address h, uint256 newFrz) internal {
        if (newFrz > type(uint248).max) revert FreezeBounds();
        _holderState[h] = (_holderState[h] & FLAGS_MASK) | (newFrz << FROZEN_SHIFT);
    }

    function _clipFrozen(address h, uint256 newBalance) internal {
        if (frozen(h) > newBalance) _setFrozen(h, newBalance);
    }
}
