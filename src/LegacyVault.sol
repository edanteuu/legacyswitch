// SPDX-License-Identifier: MIT
pragma solidity ^0.8.29;

// LegacyVault — callback side of LegacySwitch (Base Sepolia, chain 84532).
//
// A dead-man's-switch savings vault. The owner deposits ETH and proves
// liveness with heartbeat() (deposits and withdrawals also count as
// activity on the reactive side). If the owner goes silent past the
// window configured on LegacySwitchRC (Lasna), the reactive contract
// requests a callback and this vault releases the savings to the
// beneficiary. While alive, the owner can withdraw at any time.
//
// Callback fees are billed to this contract by the Base Sepolia proxy.
// Fund proxy reserves via depositTo() on the proxy so fees draw on
// reserves first and savingsBalance is never consumed by fees; the
// contract balance above savingsBalance is the fee buffer (feeBuffer()).

import {AbstractCallback} from "@reactive/src/base/AbstractCallback.sol";
import {IPayable} from "@reactive/src/interfaces/IPayable.sol";

contract LegacyVault is AbstractCallback {
    address public immutable owner;
    // Immutable by design: the payout destination is fixed at creation,
    // so a later-compromised owner key cannot redirect the savings.
    address public immutable beneficiary;
    bool public released;
    uint256 public savingsBalance;

    event Deposited(address indexed from, uint256 amount, uint256 at);
    event Withdrawn(address indexed to, uint256 amount, uint256 at);
    event Heartbeat(address indexed owner, uint256 at);
    event Released(address indexed beneficiary, uint256 amount, uint256 at);

    error NotOwner();
    error AlreadyReleased();
    error ZeroBeneficiary();
    error ZeroDeposit();
    error NothingToWithdraw();
    // TransferFailed is inherited from AbstractPayer.

    modifier onlyOwner() {
        if (msg.sender != owner) revert NotOwner();
        _;
    }

    /// @param callbackProxy Base Sepolia callback proxy
    ///        (0x476F44b11F5C942c58f4c8E3d0300E5710743585).
    /// @param rcAddress LegacySwitchRC address on Lasna. The network
    ///        injects it as the first payload argument; checked by
    ///        onlyCallbackSender. Immutable: a wrong address means redeploy.
    /// @dev Payable so the fee buffer can be funded at deployment.
    ///      Deployment value is fee buffer, not savings.
    constructor(address callbackProxy, address rcAddress, address owner_, address beneficiary_)
        payable
        AbstractCallback(IPayable(payable(callbackProxy)), rcAddress)
    {
        if (beneficiary_ == address(0)) revert ZeroBeneficiary();
        owner = owner_;
        beneficiary = beneficiary_;
    }

    function deposit() external payable onlyOwner {
        if (released) revert AlreadyReleased();
        if (msg.value == 0) revert ZeroDeposit();
        savingsBalance += msg.value;
        emit Deposited(msg.sender, msg.value, block.timestamp);
    }

    /// @notice The owner is never locked in while alive.
    function withdraw() external onlyOwner {
        if (released) revert AlreadyReleased();
        uint256 amount = savingsBalance;
        if (amount == 0) revert NothingToWithdraw();
        savingsBalance = 0;
        emit Withdrawn(owner, amount, block.timestamp);
        (bool ok,) = owner.call{value: amount}("");
        if (!ok) revert TransferFailed();
    }

    function heartbeat() external onlyOwner {
        if (released) revert AlreadyReleased();
        emit Heartbeat(owner, block.timestamp);
    }

    /// @notice Balance available for callback fees without touching savings.
    function feeBuffer() external view returns (uint256) {
        return address(this).balance - savingsBalance;
    }

    /// @notice Called by the Reactive callback proxy when the RC requests it.
    /// @param sender Placeholder overwritten by the network with the RC
    ///        address; authenticated by onlyCallbackSender.
    /// @dev Idempotent: the network does not dedup origin logs and does not
    ///      retry callbacks, so a duplicate delivery must be a safe no-op
    ///      rather than a revert (a reverted callback is still charged).
    function release(address sender) external onlyServiceProvider onlyCallbackSender(sender) {
        if (released) return;
        released = true;
        uint256 amount = savingsBalance;
        savingsBalance = 0;
        emit Released(beneficiary, amount, block.timestamp);
        if (amount > 0) {
            (bool ok,) = beneficiary.call{value: amount}("");
            if (!ok) revert TransferFailed();
        }
    }
}
