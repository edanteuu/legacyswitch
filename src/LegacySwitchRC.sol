// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

// LegacySwitchRC — reactive side of LegacySwitch (Reactive Lasna, chain 5318007).
//
// Watches LegacyVault (Base Sepolia) Heartbeat / Deposited / Withdrawn
// events and Lasna Cron ticks. Every owner activity resets the countdown;
// a tick that finds the owner silent past windowSeconds requests the
// release(address) callback exactly once (idempotent) and moves to
// Released. pause() unsubscribes everything (stops all reaction billing);
// resume() settles debt first, then re-subscribes. repokeRelease() lets
// the owner re-request the callback if a delivery is ever lost (the
// network does not retry callbacks; the vault release is idempotent).
//
// Verified against reactive-lib-omni v0.1.0 (3ade0dc) and Reactive MCP
// plan_rc outputs (1 Dec 2026):
//   - LogRecord fields: chainId, contractAddress, topic0..3, data,
//     blockNumber, opCode, blockHash, txHash, logIndex.
//   - Callback struct: ISystemContract.CallbackConfiguration_V_1_0.
//   - Cron100 topic0  = keccak256("Cron100(uint256)")
//     Cron1000 topic0 = keccak256("Cron1000(uint256)")
//     emitted by legacy system contract 0x0000...fffFfF.
//   - depositTo(address) exists on the system contract (MCP funding
//     commands) but is not part of the lib's IPayable interface, so it is
//     called through the minimal local interface below.
// Design rules: timestamps only, never block numbers; never revert in
// react() as a filter (reverted reactions are still charged); filter by
// subscription topics first (topic1 = owner), then re-check in react();
// callback payload's first argument is address(0), overwritten by the
// network with this contract's address.

import {AbstractReactive} from "@reactive/src/base/AbstractReactive.sol";
import {IReactive} from "@reactive/src/interfaces/IReactive.sol";
import {ISystemContract} from "@reactive/src/interfaces/ISystemContract.sol";

/// @notice Reserve funding entry point on the system contract / proxies.
/// @dev Not exposed by reactive-lib-omni's IPayable; confirmed via
///      Reactive MCP plan_rc funding commands.
interface IDepositTo {
    function depositTo(address contract_) external payable;
}

contract LegacySwitchRC is AbstractReactive {
    uint256 internal constant BASE_SEPOLIA = 84532;
    address internal constant LEGACY_SYSTEM = 0x0000000000000000000000000000000000fffFfF;
    uint64 internal constant CALLBACK_GAS_LIMIT = 1_000_000;

    uint256 internal constant HEARTBEAT_TOPIC = uint256(keccak256("Heartbeat(address,uint256)"));
    uint256 internal constant DEPOSITED_TOPIC = uint256(keccak256("Deposited(address,uint256,uint256)"));
    uint256 internal constant WITHDRAWN_TOPIC = uint256(keccak256("Withdrawn(address,uint256,uint256)"));

    // keccak256("Cron100(uint256)") — MCP plan-cron100, cross-checked with cast keccak.
    uint256 public constant CRON100_TOPIC = 0xb49937fb8970e19fd46d48f7e3fb00d659deac0347f79cd7cb542f0fc1503c70;
    // keccak256("Cron1000(uint256)") — MCP plan-cron1000, cross-checked with cast keccak.
    uint256 public constant CRON1000_TOPIC = 0xe20b31294d84c3661ddc8f423abb9c70310d0cf172aa2714ead78029b325e3f4;

    enum State {
        Armed,
        Paused,
        Released
    }

    address public immutable owner;
    address public vault;
    address public beneficiary; // informational mirror; the vault is authoritative
    uint256 public windowSeconds;
    uint256 public lastHeartbeat;
    uint256 public totalDepositedSeen;
    bool public demoMode; // true: Cron100 (~100s); false: Cron1000 (~1000s)
    State public state;

    event VaultSet(address indexed vault, uint256 armedAt);
    event HeartbeatSeen(uint256 at);
    event DepositSeen(uint256 amount, uint256 at);
    event WithdrawSeen(uint256 amount, uint256 at);
    event ReleaseRequested(uint256 at);
    event ReleaseRepoked(uint256 at);
    event Paused(uint256 at);
    event Resumed(uint256 at);
    event WindowUpdated(uint256 windowSeconds);
    event DemoModeUpdated(bool demoMode);

    error NotOwner();
    error InvalidState();
    error ZeroAddress();
    error ZeroWindow();

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    /// @dev Payable so reserves can be seeded at deployment. No cron
    ///      subscription yet: ticks are only billed after setVault arms
    ///      the switch, so an unwired RC costs nothing.
    constructor(address beneficiary_, uint256 windowSeconds_, bool demoMode_) payable {
        if (beneficiary_ == address(0)) revert ZeroAddress();
        if (windowSeconds_ == 0) revert ZeroWindow();
        owner = msg.sender;
        beneficiary = beneficiary_;
        windowSeconds = windowSeconds_;
        demoMode = demoMode_;
        state = State.Armed;
    }

    /// @notice Wire the Base Sepolia vault (deploy order: RC -> vault ->
    /// setVault -> fund both). Subscribes to vault activity + cron and
    /// starts the countdown. Re-wiring unsubscribes the previous vault.
    function setVault(address vault_) external onlyOwner {
        if (vault_ == address(0)) revert ZeroAddress();
        if (state == State.Released) revert InvalidState();
        if (vault != address(0) && state == State.Armed) {
            _unsubscribeVault(vault);
            _unsubscribeCron();
        }
        vault = vault_;
        if (state == State.Armed) {
            _subscribeVault(vault_);
            _subscribeCron();
        }
        lastHeartbeat = block.timestamp;
        emit VaultSet(vault_, block.timestamp);
    }

    function setWindow(uint256 windowSeconds_) external onlyOwner {
        if (windowSeconds_ == 0) revert ZeroWindow();
        if (state == State.Released) revert InvalidState();
        windowSeconds = windowSeconds_;
        emit WindowUpdated(windowSeconds_);
    }

    function setDemoMode(bool demoMode_) external onlyOwner {
        if (state == State.Released) revert InvalidState();
        bool active = state == State.Armed && vault != address(0);
        if (active) _unsubscribeCron();
        demoMode = demoMode_;
        if (active) _subscribeCron();
        emit DemoModeUpdated(demoMode_);
    }

    /// @notice Stop reacting and stop paying for reactions.
    function pause() external onlyOwner {
        if (state != State.Armed) revert InvalidState();
        state = State.Paused;
        if (vault != address(0)) {
            _unsubscribeVault(vault);
            _unsubscribeCron();
        }
        emit Paused(block.timestamp);
    }

    /// @notice Resume. Settles debt first: a contract in debt receives
    /// nothing. Payable so the owner can top up in the same transaction.
    function resume() external payable onlyOwner {
        if (state != State.Paused) revert InvalidState();
        _settleDebt();
        state = State.Armed;
        if (vault != address(0)) {
            _subscribeVault(vault);
            _subscribeCron();
        }
        emit Resumed(block.timestamp);
    }

    /// @notice Fund reserves / settle debt. Any debt > 0 halts execution.
    function coverDebt() external payable {
        IDepositTo(address(SYSTEM)).depositTo{value: msg.value}(address(this));
    }

    /// @notice Re-request the release callback after Released if a
    /// delivery was lost. Safe to repeat: the vault release is idempotent.
    function repokeRelease() external onlyOwner {
        if (state != State.Released) revert InvalidState();
        _requestRelease();
        emit ReleaseRepoked(block.timestamp);
    }

    function react(IReactive.LogRecord calldata log_) external onlySystem {
        if (log_.chainId == BASE_SEPOLIA && vault != address(0) && log_.contractAddress == vault) {
            if (log_.topic0 == HEARTBEAT_TOPIC) {
                _onHeartbeat(log_);
            } else if (log_.topic0 == DEPOSITED_TOPIC) {
                _onDeposited(log_);
            } else if (log_.topic0 == WITHDRAWN_TOPIC) {
                _onWithdrawn(log_);
            }
            return;
        }
        if (log_.chainId == block.chainid && log_.contractAddress == LEGACY_SYSTEM && log_.topic0 == _activeCronTopic()) {
            _onTick();
        }
        // Anything else: ignore silently (never revert as a filter).
    }

    function _onHeartbeat(IReactive.LogRecord calldata log_) internal {
        if (log_.opCode < 2 || log_.data.length < 32) return; // need topic1 + uint256
        if (address(uint160(log_.topic1)) != owner) return;
        uint256 at = abi.decode(log_.data, (uint256));
        if (at > lastHeartbeat) lastHeartbeat = at;
        emit HeartbeatSeen(at);
    }

    function _onDeposited(IReactive.LogRecord calldata log_) internal {
        if (log_.opCode < 2 || log_.data.length < 64) return; // need topic1 + (amount, at)
        if (address(uint160(log_.topic1)) != owner) return;
        (uint256 amount, uint256 at) = abi.decode(log_.data, (uint256, uint256));
        totalDepositedSeen += amount;
        if (at > lastHeartbeat) lastHeartbeat = at;
        emit DepositSeen(amount, at);
    }

    function _onWithdrawn(IReactive.LogRecord calldata log_) internal {
        if (log_.opCode < 2 || log_.data.length < 64) return; // need topic1 + (amount, at)
        if (address(uint160(log_.topic1)) != owner) return;
        (uint256 amount, uint256 at) = abi.decode(log_.data, (uint256, uint256));
        if (at > lastHeartbeat) lastHeartbeat = at;
        emit WithdrawSeen(amount, at);
    }

    function _onTick() internal {
        if (state != State.Armed) return;
        if (vault == address(0) || lastHeartbeat == 0) return;
        if (block.timestamp <= lastHeartbeat + windowSeconds) return;
        state = State.Released;
        emit ReleaseRequested(block.timestamp);
        _requestRelease();
    }

    function _requestRelease() internal {
        bytes memory payload = abi.encodeWithSignature("release(address)", address(0));
        SYSTEM.requestCallbackV_1_0(
            ISystemContract.CallbackConfiguration_V_1_0({
                chainId: BASE_SEPOLIA,
                recipient: vault,
                gasLimit: CALLBACK_GAS_LIMIT,
                payload: payload
            })
        );
    }

    function _activeCronTopic() internal view returns (uint256) {
        return demoMode ? CRON100_TOPIC : CRON1000_TOPIC;
    }

    function _ownerTopic() internal view returns (uint256) {
        return uint256(uint160(owner));
    }

    function _subscribeVault(address vault_) internal {
        // topic1 filtered to the owner: stranger activity never reaches
        // react(), so it is never charged (filter by topics first).
        SYSTEM.subscribe(BASE_SEPOLIA, vault_, HEARTBEAT_TOPIC, _ownerTopic(), REACTIVE_IGNORE, REACTIVE_IGNORE);
        SYSTEM.subscribe(BASE_SEPOLIA, vault_, DEPOSITED_TOPIC, _ownerTopic(), REACTIVE_IGNORE, REACTIVE_IGNORE);
        SYSTEM.subscribe(BASE_SEPOLIA, vault_, WITHDRAWN_TOPIC, _ownerTopic(), REACTIVE_IGNORE, REACTIVE_IGNORE);
    }

    function _unsubscribeVault(address vault_) internal {
        SYSTEM.unsubscribe(BASE_SEPOLIA, vault_, HEARTBEAT_TOPIC, _ownerTopic(), REACTIVE_IGNORE, REACTIVE_IGNORE);
        SYSTEM.unsubscribe(BASE_SEPOLIA, vault_, DEPOSITED_TOPIC, _ownerTopic(), REACTIVE_IGNORE, REACTIVE_IGNORE);
        SYSTEM.unsubscribe(BASE_SEPOLIA, vault_, WITHDRAWN_TOPIC, _ownerTopic(), REACTIVE_IGNORE, REACTIVE_IGNORE);
    }

    function _subscribeCron() internal {
        SYSTEM.subscribe(
            block.chainid, LEGACY_SYSTEM, _activeCronTopic(), REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE
        );
    }

    function _unsubscribeCron() internal {
        SYSTEM.unsubscribe(
            block.chainid, LEGACY_SYSTEM, _activeCronTopic(), REACTIVE_IGNORE, REACTIVE_IGNORE, REACTIVE_IGNORE
        );
    }

    function _settleDebt() internal {
        uint256 debt = SYSTEM.debt(address(this));
        if (debt == 0) return;
        if (address(this).balance >= debt) {
            _coverDebt();
        } else if (address(this).balance > 0) {
            IDepositTo(address(SYSTEM)).depositTo{value: address(this).balance}(address(this));
        }
    }
}
