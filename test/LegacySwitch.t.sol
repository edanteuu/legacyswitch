// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

// LegacySwitch tests — verified against reactive-lib-omni v0.1.0
// (3ade0dc) interfaces: LogRecord.contractAddress,
// CallbackConfiguration_V_1_0, AbstractCallback(IPayable, sender),
// AbstractPayer pay()/_coverDebt(). Cron topics are the real MCP
// plan_rc values (keccak256("Cron100(uint256)") / ("Cron1000(uint256)")).

import {Test} from "forge-std/Test.sol";
import {LegacyVault} from "../src/LegacyVault.sol";
import {LegacySwitchRC} from "../src/LegacySwitchRC.sol";
import {IReactive} from "@reactive/src/interfaces/IReactive.sol";
import {ISystemContract} from "@reactive/src/interfaces/ISystemContract.sol";

/// @notice Records system-contract calls; etched at the SYSTEM address.
contract MockSystem {
    uint256 public subscribeCount;
    uint256 public unsubscribeCount;
    uint256 public callbackCount;
    uint256 public lastCallbackChainId;
    address public lastCallbackRecipient;
    uint64 public lastCallbackGasLimit;
    bytes public lastCallbackPayload;
    uint256 public depositsTotal;
    uint256 public debtAmount;

    receive() external payable {
        // _coverDebt() pays the service provider directly.
        depositsTotal += msg.value;
        debtAmount = debtAmount > msg.value ? debtAmount - msg.value : 0;
    }

    function subscribe(uint256, address, uint256, uint256, uint256, uint256) external {
        subscribeCount++;
    }

    function unsubscribe(uint256, address, uint256, uint256, uint256, uint256) external {
        unsubscribeCount++;
    }

    function requestCallbackV_1_0(ISystemContract.CallbackConfiguration_V_1_0 calldata cb) external {
        callbackCount++;
        lastCallbackChainId = cb.chainId;
        lastCallbackRecipient = cb.recipient;
        lastCallbackGasLimit = cb.gasLimit;
        lastCallbackPayload = cb.payload;
    }

    function depositTo(address) external payable {
        depositsTotal += msg.value;
        debtAmount = debtAmount > msg.value ? debtAmount - msg.value : 0;
    }

    function debt(address) external view returns (uint256) {
        return debtAmount;
    }

    function setDebt(uint256 amount) external {
        debtAmount = amount;
    }
}

contract LegacySwitchTest is Test {
    address internal constant SYSTEM_ADDR = 0x8888888888888888888888888888888888888888;
    address internal constant BASE_PROXY = 0x476F44b11F5C942c58f4c8E3d0300E5710743585;
    address internal constant LEGACY_SYSTEM = 0x0000000000000000000000000000000000fffFfF;
    uint256 internal constant BASE_SEPOLIA = 84532;
    uint256 internal constant WINDOW = 180;

    MockSystem internal mock;
    LegacySwitchRC internal rc;
    LegacyVault internal vault;
    address internal owner = makeAddr("owner");
    address internal beneficiary = makeAddr("beneficiary");
    address internal stranger = makeAddr("stranger");

    function setUp() public {
        vm.chainId(5318007);
        vm.warp(1_000_000);
        MockSystem impl = new MockSystem();
        vm.etch(SYSTEM_ADDR, address(impl).code);
        mock = MockSystem(payable(SYSTEM_ADDR));

        vm.deal(owner, 10 ether);
        vm.deal(stranger, 2 ether);
        vm.startPrank(owner);
        rc = new LegacySwitchRC{value: 1 ether}(beneficiary, WINDOW, true);
        vault = new LegacyVault(BASE_PROXY, address(rc), owner, beneficiary);
        rc.setVault(address(vault));
        vm.stopPrank();
    }

    // ---------- helpers ----------

    function _log(uint256 chainId, address contract_, uint256 topic0, uint256 topic1, bytes memory data, uint256 opCode)
        internal
        pure
        returns (IReactive.LogRecord memory)
    {
        return IReactive.LogRecord({
            chainId: chainId,
            contractAddress: contract_,
            topic0: topic0,
            topic1: topic1,
            topic2: 0,
            topic3: 0,
            data: data,
            blockNumber: 1,
            opCode: opCode,
            blockHash: 0,
            txHash: 0,
            logIndex: 0
        });
    }

    function _heartbeatLog(address from, uint256 at) internal view returns (IReactive.LogRecord memory) {
        return _log(
            BASE_SEPOLIA,
            address(vault),
            uint256(keccak256("Heartbeat(address,uint256)")),
            uint256(uint160(from)),
            abi.encode(at),
            2
        );
    }

    function _depositLog(address from, uint256 amount, uint256 at) internal view returns (IReactive.LogRecord memory) {
        return _log(
            BASE_SEPOLIA,
            address(vault),
            uint256(keccak256("Deposited(address,uint256,uint256)")),
            uint256(uint160(from)),
            abi.encode(amount, at),
            2
        );
    }

    function _withdrawLog(address from, uint256 amount, uint256 at) internal view returns (IReactive.LogRecord memory) {
        return _log(
            BASE_SEPOLIA,
            address(vault),
            uint256(keccak256("Withdrawn(address,uint256,uint256)")),
            uint256(uint160(from)),
            abi.encode(amount, at),
            2
        );
    }

    function _tickLog() internal view returns (IReactive.LogRecord memory) {
        return _log(5318007, LEGACY_SYSTEM, rc.CRON100_TOPIC(), 0, abi.encode(uint256(1)), 1);
    }

    function _react(IReactive.LogRecord memory log) internal {
        vm.prank(SYSTEM_ADDR);
        rc.react(log);
    }

    // ---------- vault tests ----------

    function test_VaultDepositHeartbeatWithdraw() public {
        vm.startPrank(owner);
        vault.deposit{value: 2 ether}();
        assertEq(vault.savingsBalance(), 2 ether);
        vault.heartbeat();
        uint256 before = owner.balance;
        vault.withdraw();
        assertEq(vault.savingsBalance(), 0);
        assertEq(owner.balance, before + 2 ether);
        vm.stopPrank();

        vm.prank(stranger);
        vm.expectRevert(LegacyVault.NotOwner.selector);
        vault.deposit{value: 1 ether}();

        vm.prank(stranger);
        vm.expectRevert(LegacyVault.NotOwner.selector);
        vault.heartbeat();

        vm.prank(stranger);
        vm.expectRevert(LegacyVault.NotOwner.selector);
        vault.withdraw();
    }

    function test_VaultReleaseGuardsAndIdempotency() public {
        vm.prank(owner);
        vault.deposit{value: 3 ether}();
        uint256 before = beneficiary.balance;

        // Direct call (not via proxy) must revert.
        vm.expectRevert();
        vault.release(address(rc));

        // Via proxy but wrong sender (not the RC) must revert.
        vm.prank(BASE_PROXY);
        vm.expectRevert();
        vault.release(stranger);

        // Correct path: proxy + RC sender.
        vm.prank(BASE_PROXY);
        vault.release(address(rc));
        assertTrue(vault.released());
        assertEq(beneficiary.balance, before + 3 ether);
        assertEq(vault.savingsBalance(), 0);

        // Duplicate delivery is a safe no-op (no revert, no double pay).
        vm.prank(BASE_PROXY);
        vault.release(address(rc));
        assertEq(beneficiary.balance, before + 3 ether);

        // Owner actions are closed after release.
        vm.prank(owner);
        vm.expectRevert(LegacyVault.AlreadyReleased.selector);
        vault.deposit{value: 1 ether}();
    }

    function test_VaultFeeBufferExcludesSavings() public {
        vm.deal(address(vault), 0.05 ether); // fee buffer
        vm.prank(owner);
        vault.deposit{value: 1 ether}();
        assertEq(vault.feeBuffer(), 0.05 ether);
    }

    // ---------- RC tests ----------

    function test_SetVaultSubscribesVaultAndCron() public {
        // 3 vault subscriptions (Heartbeat/Deposited/Withdrawn) + 1 cron.
        assertEq(mock.subscribeCount(), 4);
    }

    function test_HeartbeatResetsCountdown() public {
        uint256 t0 = rc.lastHeartbeat();
        vm.warp(t0 + WINDOW - 10);
        _react(_heartbeatLog(owner, block.timestamp));
        assertEq(rc.lastHeartbeat(), block.timestamp);

        // Tick inside the new window: no callback.
        vm.warp(block.timestamp + WINDOW - 10);
        _react(_tickLog());
        assertEq(mock.callbackCount(), 0);
    }

    function test_StrangerHeartbeatIgnored() public {
        uint256 t0 = rc.lastHeartbeat();
        vm.warp(t0 + 60);
        _react(_heartbeatLog(stranger, block.timestamp));
        assertEq(rc.lastHeartbeat(), t0);
    }

    function test_DepositAndWithdrawCountAsActivity() public {
        uint256 t0 = rc.lastHeartbeat();
        vm.warp(t0 + 60);
        _react(_depositLog(owner, 1 ether, block.timestamp));
        assertEq(rc.lastHeartbeat(), block.timestamp);
        assertEq(rc.totalDepositedSeen(), 1 ether);

        vm.warp(block.timestamp + 60);
        _react(_withdrawLog(owner, 1 ether, block.timestamp));
        assertEq(rc.lastHeartbeat(), block.timestamp);
    }

    function test_TickAfterWindowRequestsCallbackOnce() public {
        vm.warp(rc.lastHeartbeat() + WINDOW + 1);
        _react(_tickLog());
        assertEq(mock.callbackCount(), 1);
        assertEq(mock.lastCallbackChainId(), BASE_SEPOLIA);
        assertEq(mock.lastCallbackRecipient(), address(vault));
        assertEq(mock.lastCallbackGasLimit(), 1_000_000);

        bytes memory payload = mock.lastCallbackPayload();
        assertEq(payload.length, 36); // 4-byte selector + 32-byte address
        bytes4 selector;
        address firstArg;
        assembly {
            selector := mload(add(payload, 32))
            firstArg := mload(add(payload, 36))
        }
        assertEq(selector, bytes4(keccak256("release(address)")));
        assertEq(firstArg, address(0)); // placeholder overwritten by network

        // Idempotent: further ticks do nothing.
        _react(_tickLog());
        assertEq(mock.callbackCount(), 1);
        assertEq(uint256(rc.state()), uint256(LegacySwitchRC.State.Released));

        // Owner can re-poke if a delivery is lost.
        vm.prank(owner);
        rc.repokeRelease();
        assertEq(mock.callbackCount(), 2);
    }

    function test_PausedIgnoresTicksThenResumeReleases() public {
        vm.prank(owner);
        rc.pause();
        assertEq(mock.unsubscribeCount(), 4); // 3 vault + 1 cron
        vm.warp(rc.lastHeartbeat() + WINDOW + 100);
        _react(_tickLog());
        assertEq(mock.callbackCount(), 0);

        vm.prank(owner);
        rc.resume();
        _react(_tickLog());
        assertEq(mock.callbackCount(), 1);
    }

    function test_ReactOnlySystem() public {
        IReactive.LogRecord memory log = _tickLog();
        vm.prank(stranger);
        vm.expectRevert();
        rc.react(log);
    }

    function test_MalformedLogsDoNotRevert() public {
        // Short data / missing topics must be ignored, never revert
        // (a reverted reaction is still charged).
        _react(_log(BASE_SEPOLIA, address(vault), uint256(keccak256("Heartbeat(address,uint256)")), uint256(uint160(owner)), bytes(""), 2));
        _react(_log(BASE_SEPOLIA, address(vault), uint256(keccak256("Deposited(address,uint256,uint256)")), uint256(uint160(owner)), abi.encode(uint256(1)), 2));
        _react(_log(BASE_SEPOLIA, address(vault), uint256(keccak256("Heartbeat(address,uint256)")), 0, abi.encode(block.timestamp), 1));
        assertEq(mock.callbackCount(), 0);
    }

    function test_ResumeCoversDebt() public {
        mock.setDebt(0.5 ether);
        vm.prank(owner);
        rc.pause();
        vm.prank(owner);
        rc.resume();
        assertEq(mock.debtAmount(), 0);
        assertEq(mock.depositsTotal(), 0.5 ether);
    }

    function test_CoverDebtFundsReserves() public {
        mock.setDebt(0.3 ether);
        rc.coverDebt{value: 0.3 ether}();
        assertEq(mock.debtAmount(), 0);
        assertEq(mock.depositsTotal(), 0.3 ether);
    }

    function test_CronTopicsAreReal() public view {
        assertEq(rc.CRON100_TOPIC(), uint256(keccak256("Cron100(uint256)")));
        assertEq(rc.CRON1000_TOPIC(), uint256(keccak256("Cron1000(uint256)")));
    }
}
