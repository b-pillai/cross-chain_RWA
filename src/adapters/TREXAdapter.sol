// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {AccessControl} from "@openzeppelin/contracts/access/AccessControl.sol";
import {XTypes} from "../libraries/XTypes.sol";
import {Guards} from "../libraries/Guards.sol";
import {AttestationVerifier} from "../AttestationVerifier.sol";

/// @notice Minimal ERC-3643 (T-REX) Identity Registry interface.
interface IERC3643IdentityRegistry {
    function isVerified(address userAddress) external view returns (bool);
    function identity(address userAddress) external view returns (address);
}

/// @notice Minimal ERC-3643 (T-REX) Modular Compliance interface.
interface IERC3643Compliance {
    function canTransfer(address from, address to, uint256 amount) external view returns (bool);
    function transferred(address from, address to, uint256 amount) external;
    function created(address to, uint256 amount) external;
    function destroyed(address from, uint256 amount) external;
}

/// @notice Minimal ERC-3643 (T-REX) Token surface for external-validity validation.
interface IERC3643Token {
    function identityRegistry() external view returns (IERC3643IdentityRegistry);
    function compliance() external view returns (IERC3643Compliance);
    function isFrozen(address userAddress) external view returns (bool);
    function getFrozenTokens(address userAddress) external view returns (uint256);
    function setAddressFrozen(address userAddress, bool freeze) external;
    function freezePartialTokens(address userAddress, uint256 amount) external;
    function unfreezePartialTokens(address userAddress, uint256 amount) external;
    function forcedTransfer(address from, address to, uint256 amount) external returns (bool);
    function recoveryAddress(address lostWallet, address newWallet, address investorOnchainID) external returns (bool);
}

/// @title TREXIdentityRegistry
/// @notice Reference ERC-3643 Identity Registry mapping investor wallets to ONCHAINID addresses.
contract TREXIdentityRegistry is AccessControl, IERC3643IdentityRegistry {
    bytes32 public constant AGENT_ROLE = keccak256("AGENT_ROLE");

    mapping(address => address) private _identities;
    mapping(address => bool) private _verified;

    event IdentityRegistered(address indexed investor, address indexed onchainID);
    event IdentityRemoved(address indexed investor);

    constructor(address admin) {
        _grantRole(DEFAULT_ADMIN_ROLE, admin);
        _grantRole(AGENT_ROLE, admin);
    }

    function registerIdentity(address userAddress, address onchainID) external onlyRole(AGENT_ROLE) {
        require(userAddress != address(0) && onchainID != address(0), "zero");
        _identities[userAddress] = onchainID;
        _verified[userAddress] = true;
        emit IdentityRegistered(userAddress, onchainID);
    }

    function deleteIdentity(address userAddress) external onlyRole(AGENT_ROLE) {
        delete _identities[userAddress];
        _verified[userAddress] = false;
        emit IdentityRemoved(userAddress);
    }

    function isVerified(address userAddress) external view override returns (bool) {
        return _verified[userAddress];
    }

    function identity(address userAddress) external view override returns (address) {
        return _identities[userAddress];
    }
}

/// @title TREXBridgeIsolationCompliance
/// @notice T-REX Modular Compliance module enforcing Guard G5 (bridge-account isolation)
///         for user and administrative transfers while leaving BRIDGE_ROLE movements unaffected.
contract TREXBridgeIsolationCompliance is AccessControl, IERC3643Compliance {
    uint8 public immutable guards;
    address public bridgeAccount;

    error AlreadyBound();

    constructor(address admin, uint8 guards_) {
        _grantRole(DEFAULT_ADMIN_ROLE, admin);
        guards = guards_;
    }

    function bindBridge(address bridge) external onlyRole(DEFAULT_ADMIN_ROLE) {
        if (bridgeAccount != address(0)) revert AlreadyBound();
        bridgeAccount = bridge;
    }

    function canTransfer(address from, address to, uint256) external view override returns (bool) {
        if (Guards.on(guards, Guards.G5_BRIDGE_ISOLATION)) {
            address b = bridgeAccount;
            if (from == b || to == b || to == address(0)) return false;
        }
        return true;
    }

    function transferred(address, address, uint256) external override {}
    function created(address, uint256) external override {}
    function destroyed(address, uint256) external override {}
}

/// @title TREXBondToken
/// @notice Production-patterned ERC-3643 (T-REX) token adapter integrating:
///         - IdentityRegistry (`isVerified` + ONCHAINID recovery verification)
///         - ModularCompliance (`canTransfer` enforcing G5 bridge isolation)
///         - Guard G6 (`AttestationVerifier` ATT_AUTH gating on home-chain issuance)
///         - Full-address + partial freezes + post-credit freeze hook
contract TREXBondToken is ERC20, AccessControl, IERC3643Token {
    bytes32 public constant AGENT_ROLE = keccak256("AGENT_ROLE");
    bytes32 public constant BRIDGE_ROLE = keccak256("BRIDGE_ROLE");

    uint8 public immutable guards;
    uint64 public immutable chainTag;
    bool public immutable isHome;
    bool public immutable extinctionEnabled;
    AttestationVerifier public immutable verifier;

    IERC3643IdentityRegistry public override identityRegistry;
    IERC3643Compliance public override compliance;
    address public bridgeAccount;
    uint64 public registryChain;
    address public registry;

    mapping(address => bool) private _frozenAddr;
    mapping(address => uint256) private _frozenTokens;
    mapping(bytes32 => bool) public usedAuth;
    uint64 public extNonce;
    mapping(bytes32 => bytes32) public extinctionHash;

    event BridgeBound(address indexed bridge);
    event RegistryBound(uint64 indexed chain, address indexed registry);
    event AddressFrozen(address indexed userAddress, bool indexed isFrozen, address indexed by);
    event TokensFrozen(address indexed userAddress, uint256 amount);
    event TokensUnfrozen(address indexed userAddress, uint256 amount);
    event RecoverySuccess(address indexed lostWallet, address indexed newWallet, address indexed onchainID);
    event AuthorisedMint(bytes32 indexed alpha, address indexed to, uint256 amount);
    event RoleOnlyMint(address indexed to, uint256 amount);
    event Extinction(
        bytes32 indexed rid, uint64 chain, uint64 nonce, address indexed holder, uint256 amount, uint8 kind
    );

    error NotHome();
    error G6Required();
    error AuthUsed();
    error RegistryNotSet();
    error WrongEvidence();
    error NotFinal();
    error NotVerified(address account);
    error ComplianceRejected();
    error AccountFrozen();
    error InsufficientFree();
    error ExtinctionDisabled();
    error AlreadySet();
    error ZeroAmount();

    constructor(
        string memory name_,
        string memory symbol_,
        address admin,
        uint8 guards_,
        uint64 chainTag_,
        bool isHome_,
        bool extinctionEnabled_,
        AttestationVerifier verifier_,
        IERC3643IdentityRegistry idReg_,
        IERC3643Compliance comp_
    ) ERC20(name_, symbol_) {
        _grantRole(DEFAULT_ADMIN_ROLE, admin);
        _grantRole(AGENT_ROLE, admin);
        guards = guards_;
        chainTag = chainTag_;
        isHome = isHome_;
        extinctionEnabled = extinctionEnabled_;
        verifier = verifier_;
        identityRegistry = idReg_;
        compliance = comp_;
    }

    function decimals() public pure override returns (uint8) {
        return 0;
    }

    function setBridge(address bridge) external onlyRole(DEFAULT_ADMIN_ROLE) {
        if (bridgeAccount != address(0)) revert AlreadySet();
        bridgeAccount = bridge;
        _grantRole(BRIDGE_ROLE, bridge);
        emit BridgeBound(bridge);
    }

    function setRegistry(uint64 registryChain_, address registry_) external onlyRole(DEFAULT_ADMIN_ROLE) {
        if (registry != address(0)) revert AlreadySet();
        registryChain = registryChain_;
        registry = registry_;
        emit RegistryBound(registryChain_, registry_);
    }

    // ---- ERC-3643 Views & Freeze Controls --------------------------------------------------

    function isFrozen(address userAddress) public view override returns (bool) {
        return _frozenAddr[userAddress];
    }

    function getFrozenTokens(address userAddress) public view override returns (uint256) {
        return _frozenTokens[userAddress];
    }

    function freeBalanceOf(address userAddress) public view returns (uint256) {
        if (_frozenAddr[userAddress]) return 0;
        uint256 b = balanceOf(userAddress);
        uint256 f = _frozenTokens[userAddress];
        return b > f ? b - f : 0;
    }

    function setAddressFrozen(address userAddress, bool freeze) external override onlyRole(AGENT_ROLE) {
        _frozenAddr[userAddress] = freeze;
        emit AddressFrozen(userAddress, freeze, msg.sender);
    }

    function freezePartialTokens(address userAddress, uint256 amount) external override onlyRole(AGENT_ROLE) {
        require(_frozenTokens[userAddress] + amount <= balanceOf(userAddress), "exceeds balance");
        _frozenTokens[userAddress] += amount;
        emit TokensFrozen(userAddress, amount);
    }

    function unfreezePartialTokens(address userAddress, uint256 amount) external override onlyRole(AGENT_ROLE) {
        require(amount <= _frozenTokens[userAddress], "exceeds frozen");
        _frozenTokens[userAddress] -= amount;
        emit TokensUnfrozen(userAddress, amount);
    }

    // ---- G6 Issuance -----------------------------------------------------------------------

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
        if (!identityRegistry.isVerified(to)) revert NotVerified(to);
        if (!compliance.canTransfer(address(0), to, amount)) revert ComplianceRejected();
        usedAuth[alpha] = true;
        _mint(to, amount);
        compliance.created(to, amount);
        emit AuthorisedMint(alpha, to, amount);
    }

    /// @notice Conventional T-REX role-only mint (enabled only when G6 is off).
    function mintByRole(address to, uint256 amount) external onlyRole(AGENT_ROLE) {
        if (!isHome) revert NotHome();
        if (Guards.on(guards, Guards.G6_ENTITLEMENT_MINT)) revert G6Required();
        if (amount == 0) revert ZeroAmount();
        if (!identityRegistry.isVerified(to)) revert NotVerified(to);
        _mint(to, amount);
        compliance.created(to, amount);
        emit RoleOnlyMint(to, amount);
    }

    // ---- ERC-3643 Transfers, Forced Transfer & Recovery (G5 via Compliance) ----------------

    function transfer(address to, uint256 value) public override returns (bool) {
        _checkTransfer(msg.sender, to, value);
        bool ok = super.transfer(to, value);
        compliance.transferred(msg.sender, to, value);
        return ok;
    }

    function transferFrom(address from, address to, uint256 value) public override returns (bool) {
        _checkTransfer(from, to, value);
        bool ok = super.transferFrom(from, to, value);
        compliance.transferred(from, to, value);
        return ok;
    }

    function _checkTransfer(address from, address to, uint256 value) internal view {
        if (_frozenAddr[from] || _frozenAddr[to]) revert AccountFrozen();
        if (!identityRegistry.isVerified(to)) revert NotVerified(to);
        if (!compliance.canTransfer(from, to, value)) revert ComplianceRejected();
        if (value > freeBalanceOf(from)) revert InsufficientFree();
    }

    function forcedTransfer(address from, address to, uint256 amount)
        external
        override
        onlyRole(AGENT_ROLE)
        returns (bool)
    {
        if (!identityRegistry.isVerified(to)) revert NotVerified(to);
        if (!compliance.canTransfer(from, to, amount)) revert ComplianceRejected();
        uint256 bal = balanceOf(from);
        require(amount <= bal, "insufficient");
        uint256 remaining = bal - amount;
        if (_frozenTokens[from] > remaining) _frozenTokens[from] = remaining;
        _transfer(from, to, amount);
        compliance.transferred(from, to, amount);
        return true;
    }

    function recoveryAddress(address lostWallet, address newWallet, address investorOnchainID)
        external
        override
        onlyRole(AGENT_ROLE)
        returns (bool)
    {
        if (!identityRegistry.isVerified(newWallet)) revert NotVerified(newWallet);
        if (!compliance.canTransfer(lostWallet, newWallet, balanceOf(lostWallet))) revert ComplianceRejected();
        uint256 bal = balanceOf(lostWallet);
        uint256 frz = _frozenTokens[lostWallet];
        bool addrFrz = _frozenAddr[lostWallet];
        _frozenTokens[lostWallet] = 0;
        _frozenAddr[lostWallet] = false;
        _frozenTokens[newWallet] += frz;
        if (addrFrz) _frozenAddr[newWallet] = true;
        if (bal > 0) {
            _transfer(lostWallet, newWallet, bal);
            compliance.transferred(lostWallet, newWallet, bal);
        }
        emit RecoverySuccess(lostWallet, newWallet, investorOnchainID);
        return true;
    }

    // ---- Extinctions (a11) -----------------------------------------------------------------

    function redeem(uint256 amount) external returns (bytes32 k) {
        if (!extinctionEnabled) revert ExtinctionDisabled();
        if (amount == 0) revert ZeroAmount();
        if (amount > freeBalanceOf(msg.sender)) revert InsufficientFree();
        XTypes.Extinction memory r = XTypes.Extinction(chainTag, extNonce++, msg.sender, amount, XTypes.EXT_REDEEM);
        k = XTypes.rid(r);
        extinctionHash[k] = XTypes.hash(r);
        _burn(msg.sender, amount);
        compliance.destroyed(msg.sender, amount);
        emit Extinction(k, r.chain, r.nonce, msg.sender, amount, XTypes.EXT_REDEEM);
    }

    // ---- Bridge Hooks (BRIDGE_ROLE) --------------------------------------------------------

    function bridgeDebit(address from, uint256 amount, bool lockMode) external onlyRole(BRIDGE_ROLE) {
        if (amount > freeBalanceOf(from)) revert InsufficientFree();
        if (lockMode) _transfer(from, bridgeAccount, amount);
        else _burn(from, amount);
    }

    function bridgeCredit(address to, uint256 amount, bool releaseMode) external onlyRole(BRIDGE_ROLE) {
        if (!identityRegistry.isVerified(to)) revert NotVerified(to);
        uint256 balBefore = balanceOf(to);
        bool fullFreeze = _frozenAddr[to] || (balBefore > 0 && _frozenTokens[to] == balBefore);
        if (releaseMode) _transfer(bridgeAccount, to, amount);
        else _mint(to, amount);
        if (fullFreeze && !_frozenAddr[to]) {
            _frozenTokens[to] += amount;
            emit TokensFrozen(to, amount);
        }
    }

    function bridgeRefund(address to, uint256 amount, bool releaseMode) external onlyRole(BRIDGE_ROLE) {
        if (releaseMode) _transfer(bridgeAccount, to, amount);
        else _mint(to, amount);
    }
}
