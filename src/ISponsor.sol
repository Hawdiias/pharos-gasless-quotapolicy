// SPDX-License-Identifier: MIT
pragma solidity ^0.8.30;

/// @notice Pharos Atlantic v0.19.0 canonical native-sponsorship interface.
/// @dev The 8-field PaymentContext below is Atlantic's canonical layout:
///      `willPay((uint256,address,uint64,uint64,uint256,uint256,
///      (address,uint256,bytes)[],bytes))`, selector 0x1e0cf379.
///      The node builds the context from the signed type-0x53 transaction
///      and calls `willPay` as the recovered sender, so `msg.sender`
///      inside `willPay` is the real sender and must equal `ctx.sender`.
///      Returning canonical `true` approves (writes persist even if the
///      target call later reverts); `false`, a revert, or out-of-gas
///      declines and rolls the frame back.
interface ISponsor {
    struct Call {
        address to;
        uint256 value;
        bytes data;
    }

    struct PaymentContext {
        uint256 chainId;
        address sender;
        uint64 nonce;
        uint64 gasLimit;
        uint256 maxFeePerGas;
        uint256 effectivePriorityFeePerGas;
        Call[] calls;
        bytes payerData;
    }

    /// @notice Decide whether the sponsor pays for the described transaction.
    /// @dev Must stay deterministic: no block.timestamp / block.number /
    ///      blockhash reads and no external calls, so every node reaches
    ///      the same decision. Approvals reserve quota at worst-case cost
    ///      (gasLimit * maxFeePerGas).
    function willPay(PaymentContext calldata ctx) external returns (bool);
}
