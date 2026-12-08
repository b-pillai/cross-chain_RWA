// SPDX-License-Identifier: MIT
pragma solidity 0.8.24;

import {Ownable} from "@openzeppelin/contracts/access/Ownable.sol";
import {XTypes} from "../libraries/XTypes.sol";
import {Guards} from "../libraries/Guards.sol";
import {TREXBondToken} from "./TREXAdapter.sol";

// ============================================================================================
// 1. Chainlink CCIP-Style Interface & Endpoint Adapter
// ============================================================================================

library CCIPClient {
    struct EVM2AnyMessage {
        bytes receiver;
        bytes data;
        bytes extraArgs;
    }

    struct Any2EVMMessage {
        bytes32 messageId;
        uint64 sourceChainSelector;
        bytes sender;
        bytes data;
    }
}

interface ICCIPRouter {
    function ccipSend(uint64 destinationChainSelector, CCIPClient.EVM2AnyMessage calldata message)
        external
        returns (bytes32 messageId);
}

interface ICCIPReceiver {
    function ccipReceive(CCIPClient.Any2EVMMessage calldata message) external;
}

/// @notice Mock CCIP Router supporting configurable finality gating (mirrors CCIP CommitStore/RMN)
///         and tentative-delivery simulations when G2 is ablated.
contract MockCCIPRouter is ICCIPRouter {
    uint64 public immutable chainSelector;
    uint256 public seq;

    struct Queued {
        uint64 srcSelector;
        uint64 dstSelector;
        address sender;
        address receiver;
        bytes data;
        bool exists;
    }

    mapping(bytes32 => Queued) public queued;
    mapping(bytes32 => bool) public isFinalised;

    event CCIPMessageSent(bytes32 indexed messageId, uint64 dstSelector, address receiver, bytes data);

    constructor(uint64 chainSelector_) {
        chainSelector = chainSelector_;
    }

    function ccipSend(uint64 destinationChainSelector, CCIPClient.EVM2AnyMessage calldata message)
        external
        override
        returns (bytes32 messageId)
    {
        address recv = abi.decode(message.receiver, (address));
        messageId = keccak256(abi.encode(chainSelector, destinationChainSelector, msg.sender, seq++));
        queued[messageId] = Queued(chainSelector, destinationChainSelector, msg.sender, recv, message.data, true);
        emit CCIPMessageSent(messageId, destinationChainSelector, recv, message.data);
    }

    function markFinalised(bytes32 messageId, bool final_) external {
        isFinalised[messageId] = final_;
    }

    function deliver(bytes32 messageId, address dstRouterOrReceiver, bool final_) external {
        Queued memory q = queued[messageId];
        require(q.exists, "unknown msg");
        isFinalised[messageId] = final_;
        CCIPClient.Any2EVMMessage memory msgIn = CCIPClient.Any2EVMMessage({
            messageId: messageId,
            sourceChainSelector: q.srcSelector,
            sender: abi.encode(q.sender),
            data: q.data
        });
        // dstRouterOrReceiver allows passing a separate destination adapter in single-EVM tests
        ICCIPReceiver(dstRouterOrReceiver == address(0) ? q.receiver : dstRouterOrReceiver).ccipReceive(msgIn);
    }
}

/// @title CCIPBridgeAdapter
/// @notice Bridges a TREXBondToken over a Chainlink CCIP-style router while enforcing
///         G1 (replay), G2 (finalised source commit), G3 (abort before refund), and G7 (monotone nonce).
contract CCIPBridgeAdapter is Ownable, ICCIPReceiver {
    uint8 internal constant MSG_TRANSFER = 1;
    uint8 internal constant MSG_ABORT = 2;

    enum DstStatus {
        None,
        Credited,
        Aborted
    }

    uint8 public immutable guards;
    uint64 public immutable chainSelector;
    TREXBondToken public immutable token;
    MockCCIPRouter public immutable router;
    bool public immutable lockOnDebit;
    bool public immutable releaseOnCredit;

    mapping(uint64 => address) public remoteAdapter;
    mapping(uint64 => MockCCIPRouter) public remoteRouter;

    uint64 public nextNonce;
    mapping(bytes32 => uint256) public debitCount;
    mapping(bytes32 => uint256) public creditCount;
    mapping(bytes32 => bool) public refunded;
    mapping(bytes32 => DstStatus) public processed;

    event DebitSent(bytes32 indexed id, bytes32 indexed descHash, bytes32 indexed ccipMessageId);
    event CreditReceived(bytes32 indexed id, bytes32 indexed descHash);
    event AbortSent(bytes32 indexed id, bytes32 indexed ccipMessageId);
    event RefundExecuted(bytes32 indexed id, bytes32 indexed descHash);

    error OnlyRouter();
    error WrongRemote();
    error NotFinal();
    error AlreadyProcessed();
    error DeadlineNotPassed();
    error NotDebited();
    error NoAbortEvidence();
    error G7Enabled();

    constructor(
        address owner_,
        uint8 guards_,
        uint64 chainSelector_,
        TREXBondToken token_,
        MockCCIPRouter router_,
        bool lockOnDebit_,
        bool releaseOnCredit_
    ) Ownable(owner_) {
        guards = guards_;
        chainSelector = chainSelector_;
        token = token_;
        router = router_;
        lockOnDebit = lockOnDebit_;
        releaseOnCredit = releaseOnCredit_;
    }

    function setRemote(uint64 remoteSelector, address adapter, MockCCIPRouter srcRouter) external onlyOwner {
        remoteAdapter[remoteSelector] = adapter;
        remoteRouter[remoteSelector] = srcRouter;
    }

    function debit(uint64 dstSelector, address to, uint256 amount, uint64 deadline)
        external
        returns (bytes32 id, bytes32 msgId)
    {
        uint64 n = nextNonce++;
        return _debit(XTypes.Transfer(chainSelector, n, dstSelector, msg.sender, to, amount, deadline));
    }

    /// @notice Debit with a caller-chosen nonce. Enabled only when G7 is off (G\G7),
    ///         mirroring CrossChainBridge.debitWithNonce for Proposition 4 ablations.
    function debitWithNonce(uint64 nonce, uint64 dstSelector, address to, uint256 amount, uint64 deadline)
        external
        returns (bytes32 id, bytes32 msgId)
    {
        if (Guards.on(guards, Guards.G7_SOURCE_NONCE)) revert G7Enabled();
        return _debit(XTypes.Transfer(chainSelector, nonce, dstSelector, msg.sender, to, amount, deadline));
    }

    function _debit(XTypes.Transfer memory t) internal returns (bytes32 id, bytes32 msgId) {
        require(remoteAdapter[t.dstChain] != address(0) && t.amount > 0, "bad params");
        id = XTypes.id(t);
        bytes32 h = XTypes.hash(t);
        token.bridgeDebit(t.from, t.amount, lockOnDebit);
        debitCount[h]++;
        msgId = router.ccipSend(
            t.dstChain,
            CCIPClient.EVM2AnyMessage({
                receiver: abi.encode(remoteAdapter[t.dstChain]),
                data: abi.encode(MSG_TRANSFER, t),
                extraArgs: ""
            })
        );
        emit DebitSent(id, h, msgId);
    }

    function ccipReceive(CCIPClient.Any2EVMMessage calldata message) external override {
        // Under G2, destination verifies that the source CommitStore/RMN finalised the message.
        if (Guards.on(guards, Guards.G2_FINAL_CREDIT)) {
            if (!remoteRouter[message.sourceChainSelector].isFinalised(message.messageId)) revert NotFinal();
        }
        if (msg.sender != address(router) && msg.sender != address(remoteRouter[message.sourceChainSelector])) {
            revert OnlyRouter();
        }
        address sender = abi.decode(message.sender, (address));
        if (sender != remoteAdapter[message.sourceChainSelector]) revert WrongRemote();

        (uint8 kind, XTypes.Transfer memory t) = abi.decode(message.data, (uint8, XTypes.Transfer));
        bytes32 id = XTypes.id(t);
        bytes32 h = XTypes.hash(t);

        if (kind == MSG_TRANSFER) {
            if (Guards.on(guards, Guards.G1_REPLAY) && processed[id] != DstStatus.None) revert AlreadyProcessed();
            processed[id] = DstStatus.Credited;
            creditCount[h]++;
            token.bridgeCredit(t.to, t.amount, releaseOnCredit);
            emit CreditReceived(id, h);
        } else if (kind == MSG_ABORT) {
            if (debitCount[h] == 0 || refunded[h]) revert NotDebited();
            refunded[h] = true;
            token.bridgeRefund(t.from, t.amount, lockOnDebit);
            emit RefundExecuted(id, h);
        }
    }

    function abort(XTypes.Transfer calldata t) external returns (bytes32 abortMsgId) {
        require(t.dstChain == chainSelector && block.timestamp > t.deadline, "cannot abort");
        bytes32 id = XTypes.id(t);
        if (processed[id] != DstStatus.None) revert AlreadyProcessed();
        processed[id] = DstStatus.Aborted;
        abortMsgId = router.ccipSend(
            t.srcChain,
            CCIPClient.EVM2AnyMessage({
                receiver: abi.encode(remoteAdapter[t.srcChain]),
                data: abi.encode(MSG_ABORT, t),
                extraArgs: ""
            })
        );
        emit AbortSent(id, abortMsgId);
    }

    function refundOnTimeout(XTypes.Transfer calldata t) external {
        if (Guards.on(guards, Guards.G3_ABORT_BEFORE_REFUND)) revert NoAbortEvidence();
        bytes32 h = XTypes.hash(t);
        if (debitCount[h] == 0 || refunded[h]) revert NotDebited();
        if (block.timestamp <= t.deadline) revert DeadlineNotPassed();
        refunded[h] = true;
        token.bridgeRefund(t.from, t.amount, lockOnDebit);
        emit RefundExecuted(XTypes.id(t), h);
    }
}

// ============================================================================================
// 2. LayerZero V2-Style (OApp) Endpoint & Adapter
// ============================================================================================

struct LZOrigin {
    uint32 srcEid;
    bytes32 sender;
    uint64 nonce;
}

interface ILZEndpointV2 {
    function send(uint32 dstEid, bytes calldata message, bytes calldata options) external returns (bytes32 guid);
}

interface ILZReceiver {
    function lzReceive(
        LZOrigin calldata origin,
        bytes32 guid,
        bytes calldata message,
        address executor,
        bytes calldata extraData
    ) external;
}

contract MockLZEndpointV2 is ILZEndpointV2 {
    uint32 public immutable eid;
    uint64 public nonce;

    struct Packet {
        LZOrigin origin;
        uint32 dstEid;
        bytes message;
        bool exists;
    }

    mapping(bytes32 => Packet) public packets;
    mapping(bytes32 => bool) public dvnFinalised;

    constructor(uint32 eid_) {
        eid = eid_;
    }

    function send(uint32 dstEid, bytes calldata message, bytes calldata) external override returns (bytes32 guid) {
        uint64 n = ++nonce;
        LZOrigin memory o = LZOrigin(eid, bytes32(uint256(uint160(msg.sender))), n);
        guid = keccak256(abi.encode(o, dstEid, message));
        packets[guid] = Packet(o, dstEid, message, true);
    }

    function deliver(bytes32 guid, address receiver, bool final_) external {
        Packet memory p = packets[guid];
        require(p.exists, "unknown guid");
        dvnFinalised[guid] = final_;
        ILZReceiver(receiver).lzReceive(p.origin, guid, p.message, msg.sender, "");
    }
}

/// @title LayerZeroBridgeAdapter
/// @notice LayerZero V2 OApp-style bridge adapter enforcing G1, G2, G3, G7 over TREXBondToken.
contract LayerZeroBridgeAdapter is Ownable, ILZReceiver {
    uint8 internal constant PKT_TRANSFER = 1;
    uint8 internal constant PKT_ABORT = 2;

    enum DstStatus {
        None,
        Credited,
        Aborted
    }

    uint8 public immutable guards;
    uint32 public immutable eid;
    TREXBondToken public immutable token;
    MockLZEndpointV2 public immutable endpoint;
    bool public immutable lockOnDebit;
    bool public immutable releaseOnCredit;

    mapping(uint32 => bytes32) public peers;
    mapping(uint32 => MockLZEndpointV2) public remoteEndpoints;

    uint64 public nextNonce;
    mapping(bytes32 => uint256) public debitCount;
    mapping(bytes32 => uint256) public creditCount;
    mapping(bytes32 => bool) public refunded;
    mapping(bytes32 => DstStatus) public processed;

    error BadPeer();
    error OnlyEndpoint();
    error NotFinal();
    error AlreadyProcessed();
    error DeadlineNotPassed();
    error NotDebited();
    error NoAbortEvidence();
    error G7Enabled();

    constructor(
        address owner_,
        uint8 guards_,
        uint32 eid_,
        TREXBondToken token_,
        MockLZEndpointV2 endpoint_,
        bool lockOnDebit_,
        bool releaseOnCredit_
    ) Ownable(owner_) {
        guards = guards_;
        eid = eid_;
        token = token_;
        endpoint = endpoint_;
        lockOnDebit = lockOnDebit_;
        releaseOnCredit = releaseOnCredit_;
    }

    function setPeer(uint32 remoteEid, address peer, MockLZEndpointV2 remoteEp) external onlyOwner {
        peers[remoteEid] = bytes32(uint256(uint160(peer)));
        remoteEndpoints[remoteEid] = remoteEp;
    }

    function debit(uint32 dstEid, address to, uint256 amount, uint64 deadline)
        external
        returns (bytes32 id, bytes32 guid)
    {
        uint64 n = nextNonce++;
        return _debit(XTypes.Transfer(eid, n, dstEid, msg.sender, to, amount, deadline));
    }

    /// @notice Debit with a caller-chosen nonce. Enabled only when G7 is off (G\G7),
    ///         mirroring CrossChainBridge.debitWithNonce for Proposition 4 ablations.
    function debitWithNonce(uint64 nonce, uint32 dstEid, address to, uint256 amount, uint64 deadline)
        external
        returns (bytes32 id, bytes32 guid)
    {
        if (Guards.on(guards, Guards.G7_SOURCE_NONCE)) revert G7Enabled();
        return _debit(XTypes.Transfer(eid, nonce, dstEid, msg.sender, to, amount, deadline));
    }

    function _debit(XTypes.Transfer memory t) internal returns (bytes32 id, bytes32 guid) {
        uint32 dstEid = uint32(t.dstChain);
        require(peers[dstEid] != bytes32(0) && dstEid != eid && t.amount > 0, "bad params");
        id = XTypes.id(t);
        bytes32 h = XTypes.hash(t);
        token.bridgeDebit(t.from, t.amount, lockOnDebit);
        debitCount[h]++;
        guid = endpoint.send(dstEid, abi.encode(PKT_TRANSFER, t), "");
    }

    function lzReceive(LZOrigin calldata origin, bytes32 guid, bytes calldata message, address, bytes calldata)
        external
        override
    {
        if (msg.sender != address(endpoint) && msg.sender != address(remoteEndpoints[origin.srcEid])) {
            revert OnlyEndpoint();
        }
        if (peers[origin.srcEid] != origin.sender) revert BadPeer();
        if (Guards.on(guards, Guards.G2_FINAL_CREDIT)) {
            if (!remoteEndpoints[origin.srcEid].dvnFinalised(guid)) revert NotFinal();
        }
        (uint8 kind, XTypes.Transfer memory t) = abi.decode(message, (uint8, XTypes.Transfer));
        bytes32 id = XTypes.id(t);
        bytes32 h = XTypes.hash(t);
        if (kind == PKT_TRANSFER) {
            if (Guards.on(guards, Guards.G1_REPLAY) && processed[id] != DstStatus.None) revert AlreadyProcessed();
            processed[id] = DstStatus.Credited;
            creditCount[h]++;
            token.bridgeCredit(t.to, t.amount, releaseOnCredit);
        } else if (kind == PKT_ABORT) {
            if (debitCount[h] == 0 || refunded[h]) revert NotDebited();
            refunded[h] = true;
            token.bridgeRefund(t.from, t.amount, lockOnDebit);
        }
    }

    function abort(XTypes.Transfer calldata t) external returns (bytes32 guid) {
        require(t.dstChain == eid && block.timestamp > t.deadline, "cannot abort");
        bytes32 id = XTypes.id(t);
        if (processed[id] != DstStatus.None) revert AlreadyProcessed();
        processed[id] = DstStatus.Aborted;
        guid = endpoint.send(uint32(t.srcChain), abi.encode(PKT_ABORT, t), "");
    }

    function refundOnTimeout(XTypes.Transfer calldata t) external {
        if (Guards.on(guards, Guards.G3_ABORT_BEFORE_REFUND)) revert NoAbortEvidence();
        bytes32 h = XTypes.hash(t);
        if (debitCount[h] == 0 || refunded[h]) revert NotDebited();
        if (block.timestamp <= t.deadline) revert DeadlineNotPassed();
        refunded[h] = true;
        token.bridgeRefund(t.from, t.amount, lockOnDebit);
    }
}
