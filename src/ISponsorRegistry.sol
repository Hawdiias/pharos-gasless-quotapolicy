// SPDX-License-Identifier: MIT
pragma solidity ^0.8.30;

/// @notice Interface for the Pharos Atlantic Sponsor Registry
///         (0x6971878D08a820dCd2ac83a879752788aDE4F6C5), Atlantic v0.19.0.
///
/// @dev How a sponsor becomes an accepted type-0x53 payer:
///        1. The sponsor contract calls `setMaxGasPrice(cap)` — the
///           Registry records the cap for `msg.sender`. Call this BEFORE
///           locking: raising the cap also raises the registry water
///           level the locked balance must clear. An unregistered payer
///           reads cap 0 and sponsored transactions naming it are
///           rejected with `TX_SPONSOR_GASPRICE_TOO_HIGH`.
///        2. Funds are locked with payable `lock()` (crediting
///           `msg.sender`) or `lockFor(address)` (crediting the given
///           sponsor). The protocol pays sponsored fees out of this
///           locked balance.
///        3. Exit is two-phase: `withdraw(amount)` where amount must
///           equal the FULL locked balance (sponsorship stops while the
///           exit is pending), then `claim()` once
///           `getWithdrawDelayBlocks()` blocks (256 on Atlantic) have
///           passed. A policy without these wrappers traps its locked
///           PROS permanently.
interface ISponsorRegistry {
    /// @notice Lock `msg.value` of PROS in the Registry, credited to the caller.
    function lock() external payable;

    /// @notice Lock `msg.value` of PROS in the Registry, credited to `sponsor`.
    function lockFor(address sponsor) external payable;

    /// @notice Set the caller's gas-price cap for sponsored transactions.
    function setMaxGasPrice(uint256 maxGasPrice) external;

    /// @notice PROS currently locked in the Registry for `sponsor`.
    function lockedBalanceOf(address sponsor) external view returns (uint256);

    /// @notice The gas-price cap the Registry holds for `sponsor` (0 if unset).
    function maxGasPriceOf(address sponsor) external view returns (uint256);

    /// @notice Request full exit. `amount` must equal the whole locked
    ///         balance; sponsorship stops while the exit is pending.
    function withdraw(uint256 amount) external;

    /// @notice Collect the exited balance after the withdraw delay.
    function claim() external;

    /// @notice Pending exit for `sponsor`: (amount, readyBlock).
    ///         A non-zero amount means the payer is exiting.
    function withdrawalOf(address sponsor) external view returns (uint256 amount, uint256 readyBlock);

    /// @notice Exit delay in blocks (256 on Atlantic).
    function getWithdrawDelayBlocks() external view returns (uint256);
}
