// SPDX-License-Identifier: MIT
pragma solidity ^0.8.30;

/// @notice The 8-field payment context the Pharos protocol passes to a sponsor
///         policy contract when a native sponsored transaction (type 0x53) is
///         validated, as described in the official "Build Gasless" guide.
///
/// @dev The guide names the interface (`willPay(PaymentContext)`, 8 fields) but
///      does not publish the field-level layout, and the reference sponsor
///      contracts (FaucetSponsor / TargetedSponsor) are not source-verified on
///      the Atlantic explorer. The layout below mirrors exactly the values a
///      policy needs and that are observable in a type-0x53 transaction
///      (sender, target, calldata selector, value, gas limit, fee cap, payer,
///      payerData). It is isolated in this single file so the canonical layout
///      can be dropped in here if/when Pharos publishes it, without touching
///      the policy logic.
struct PaymentContext {
    /// @dev The sponsor (payer) contract being asked to pay — for a
    ///      self-contained policy contract this is the contract itself.
    address payer;
    /// @dev Original transaction sender. The protocol preserves the sender's
    ///      identity (`msg.sender` inside the sponsored call is the sender).
    address sender;
    /// @dev Target contract of the sponsored call.
    address target;
    /// @dev Function selector of the sponsored call (first 4 bytes of calldata).
    bytes4 selector;
    /// @dev Native value carried by the sponsored call.
    uint256 value;
    /// @dev Gas limit requested by the sender.
    uint256 gasLimit;
    /// @dev Fee cap (maxFeePerGas) requested by the sender.
    uint256 maxFeePerGas;
    /// @dev Opaque data supplied with the transaction; used here to carry
    ///      off-chain authorization vouchers.
    bytes payerData;
}

/// @notice Interface a Track 1 policy contract implements.
interface IWillPay {
    /// @notice Decide whether the sponsor pays for the described transaction.
    /// @dev Implementations may keep accounting state: an approval reserves /
    ///      consumes quota at the worst-case cost (gasLimit * maxFeePerGas),
    ///      the same rule the reference FaucetSponsor applies on Atlantic.
    /// @return approved True if the sponsor agrees to pay.
    function willPay(PaymentContext calldata ctx) external returns (bool approved);
}
