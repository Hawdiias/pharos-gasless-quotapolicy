// SPDX-License-Identifier: MIT
pragma solidity ^0.8.30;

/// @notice Minimal interface for the Pharos Atlantic Sponsor Registry
///         (0x6971878D08a820dCd2ac83a879752788aDE4F6C5), reverse-engineered
///         from the reference sponsors (FaucetSponsor / TargetedSponsor):
///         neither contract is source-verified, so every signature below was
///         recovered from bytecode selectors and confirmed against the
///         reference setup transactions and live `eth_call` probes.
///
/// @dev How a sponsor becomes an accepted type-0x53 payer (the reference
///      flow, executed by the reference operator on 2026-10-22):
///        1. The sponsor contract calls `setMaxGasPrice(cap)` — the Registry
///           records the cap for `msg.sender` and emits
///           `MaxGasPriceSet(address,uint256)`. The reference sponsors set
///           20 gwei through their own `setRegistryMaxGasPrice(uint256)`
///           wrapper. An unregistered payer reads cap 0, and the protocol
///           rejects every sponsored transaction naming it with
///           `TX_SPONSOR_GASPRICE_TOO_HIGH`.
///        2. Funds are locked with a payable `lock()` (crediting
///           `msg.sender`) or `lockFor(address)` (crediting the given
///           sponsor; callable by anyone). The Registry emits
///           `Locked(address,uint256,uint256)` (sponsor, amount, new total)
///           and `lockedBalanceOf(sponsor)` mirrors the balance. The
///           protocol pays sponsored fees out of this locked balance —
///           FaucetSponsor's locked balance fell by exactly the fees of the
///           sponsored transactions it paid for.
///      Both entry points are permissionless (verified by simulation from
///      arbitrary accounts): locking and capping ARE the registration —
///      there is no separate allowlist or approval step.
interface ISponsorRegistry {
    /// @notice Lock `msg.value` of PHRS in the Registry, credited to the caller.
    function lock() external payable;

    /// @notice Lock `msg.value` of PHRS in the Registry, credited to `sponsor`.
    function lockFor(address sponsor) external payable;

    /// @notice Set the caller's gas-price cap for sponsored transactions.
    function setMaxGasPrice(uint256 maxGasPrice) external;

    /// @notice PHRS currently locked in the Registry for `sponsor`.
    function lockedBalanceOf(address sponsor) external view returns (uint256);

    /// @notice The gas-price cap the Registry holds for `sponsor` (0 if unset).
    function maxGasPriceOf(address sponsor) external view returns (uint256);
}
