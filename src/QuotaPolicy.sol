// SPDX-License-Identifier: MIT
pragma solidity ^0.8.30;

import {PaymentContext, IWillPay} from "./IPaymentContext.sol";
import {ISponsorRegistry} from "./ISponsorRegistry.sol";

/// @title QuotaPolicy — a budget-protecting sponsor policy contract for Pharos
///        native sponsored transactions (type 0x53).
/// @author hawdiias
/// @notice Implements `willPay(PaymentContext)` with layered quota protection:
///         target + selector allowlists, a per-call gas cap, per-account quotas
///         charged at worst-case cost (gasLimit * maxFeePerGas), a per-account
///         cooldown, and optional off-chain voucher verification via payerData.
///         Every decision — approve or deny — emits an event, so boundary
///         behaviour is auditable from receipts alone.
///
///         Fee-rule mapping (per the challenge guide):
///         - approved          -> sponsor pays; the reserved worst-case cost is
///                                deducted from the sender's quota.
///         - application revert-> the sponsored call still ran, so the approval
///                                (and its quota deduction) stands: a reverting
///                                app call still consumes quota.
///         - rejected          -> `willPay` returns false; if the transaction
///                                is nevertheless included, the protocol charges
///                                the sender. A denial never touches any quota.
contract QuotaPolicy is IWillPay {
    // ------------------------------------------------------------------
    // Denial reason codes (emitted with every denial)
    // ------------------------------------------------------------------
    uint8 public constant REASON_NONE = 0;
    uint8 public constant REASON_NO_QUOTA = 1; // sender has no (or zero) quota allocation
    uint8 public constant REASON_TARGET_NOT_ALLOWED = 2;
    uint8 public constant REASON_SELECTOR_NOT_ALLOWED = 3;
    uint8 public constant REASON_VALUE_NOT_ALLOWED = 4;
    uint8 public constant REASON_GAS_CAP = 5; // gas limit or fee cap above the per-call cap
    uint8 public constant REASON_COST_OVER_QUOTA = 6; // worst-case cost exceeds remaining quota
    uint8 public constant REASON_COOLDOWN = 7;
    uint8 public constant REASON_VOUCHER_INVALID = 8;

    // ------------------------------------------------------------------
    // Events — the audit trail for every willPay decision
    // ------------------------------------------------------------------
    event SponsorshipApproved(
        address indexed sender, address indexed target, bytes4 indexed selector, uint256 reservedCost, uint256 remainingQuota
    );
    event SponsorshipDenied(address indexed sender, address indexed target, bytes4 indexed selector, uint8 reason);

    event QuotaSet(address indexed account, uint256 quota);
    event TargetAllowed(address indexed target, bool allowed);
    event SelectorAllowed(address indexed target, bytes4 indexed selector, bool allowed);
    event GasCapSet(uint256 maxGasLimit, uint256 maxGasPrice);
    event MaxValueSet(uint256 maxValue);
    event CooldownSet(uint256 cooldownSeconds);
    event VoucherConfigSet(address signer, bool required);
    event Funded(address indexed from, uint256 amount);
    event Withdrawn(address indexed to, uint256 amount);
    event FundsLockedInRegistry(uint256 amount, uint256 lockedBalance);
    event RegistryMaxGasPriceSet(uint256 maxGasPrice);

    // ------------------------------------------------------------------
    // State
    // ------------------------------------------------------------------
    address public owner;

    /// @notice The Pharos Atlantic Sponsor Registry this policy registers
    ///         with. The protocol only accepts this contract as a type-0x53
    ///         payer once it holds a locked balance and a gas-price cap in
    ///         the Registry — see `fundAndLock` / `setRegistryMaxGasPrice`.
    ISponsorRegistry public registry;

    /// @notice The Sponsor Registry on Pharos Atlantic Testnet.
    address public constant DEFAULT_REGISTRY = 0x6971878D08a820dCd2ac83a879752788aDE4F6C5;

    /// @notice Remaining sponsorship quota per account, in wei of PHRS.
    ///         Approvals deduct the worst-case cost of the call.
    mapping(address => uint256) public quotaOf;
    /// @notice Last approval timestamp per account (cooldown accounting).
    mapping(address => uint256) public lastCallAt;

    mapping(address => bool) public targetAllowed;
    mapping(address => mapping(bytes4 => bool)) public selectorAllowed;

    /// @notice Per-call caps: a request above either cap is denied, which is
    ///         what stops an inflated gas limit from locking up the budget.
    uint256 public maxGasLimit;
    uint256 public maxGasPrice;
    /// @notice Sponsored calls may carry at most this much native value.
    uint256 public maxValue;
    /// @notice Minimum seconds between two approved calls from one account.
    uint256 public cooldownSeconds;

    /// @notice Off-chain voucher verification (payerData). When required, the
    ///         sender must attach a voucher signed by `voucherSigner`:
    ///         payerData = abi.encode(uint256 expiry, bytes signature), where
    ///         signature is an EIP-191 signature over
    ///         keccak256(abi.encode(sender, target, selector, expiry,
    ///         address(this), block.chainid)).
    address public voucherSigner;
    bool public voucherRequired;

    modifier onlyOwner() {
        require(msg.sender == owner, "not owner");
        _;
    }

    /// @param registry_ The Sponsor Registry to integrate with; pass
    ///        address(0) to use the Atlantic default.
    constructor(address registry_) {
        owner = msg.sender;
        registry = ISponsorRegistry(registry_ == address(0) ? DEFAULT_REGISTRY : registry_);
    }

    // ------------------------------------------------------------------
    // Funding — the contract pays out of its own PHRS balance
    // ------------------------------------------------------------------
    receive() external payable {
        emit Funded(msg.sender, msg.value);
    }

    function fund() external payable {
        emit Funded(msg.sender, msg.value);
    }

    function withdraw(address to, uint256 amount) external onlyOwner {
        require(to != address(0), "zero recipient");
        (bool ok,) = to.call{value: amount}("");
        require(ok, "withdraw failed");
        emit Withdrawn(to, amount);
    }

    // ------------------------------------------------------------------
    // Sponsor Registry integration — what makes the protocol accept this
    // contract as a type-0x53 payer at all. Mirrors the reference
    // sponsors' setup flow (FaucetSponsor / TargetedSponsor, 2026-10-22):
    // they set a 20 gwei cap via `setRegistryMaxGasPrice`, then locked
    // 1,000 PHRS via `fundAndLock`. A payer with no Registry cap reads 0
    // and every sponsored transaction naming it is rejected at submission
    // with TX_SPONSOR_GASPRICE_TOO_HIGH (proven in the first rehearsal).
    // ------------------------------------------------------------------

    /// @notice Lock the PHRS sent with this call in the Sponsor Registry,
    ///         credited to this contract. The protocol pays the fees of
    ///         approved sponsored transactions out of this locked balance,
    ///         so the lock — not this contract's own balance — is the
    ///         sponsorship budget. Same name/semantics as the reference
    ///         sponsors' `fundAndLock()`.
    function fundAndLock() external payable onlyOwner {
        require(msg.value > 0, "nothing to lock");
        registry.lock{value: msg.value}();
        emit Funded(msg.sender, msg.value);
        emit FundsLockedInRegistry(msg.value, registry.lockedBalanceOf(address(this)));
    }

    /// @notice Set this contract's gas-price cap in the Sponsor Registry.
    ///         Sponsored transactions whose maxFeePerGas exceeds the cap
    ///         are rejected by the protocol before `willPay` is consulted.
    ///         Same name/semantics as the reference sponsors' wrapper
    ///         (theirs forwarded a 20 gwei cap at setup).
    function setRegistryMaxGasPrice(uint256 maxGasPrice) external onlyOwner {
        registry.setMaxGasPrice(maxGasPrice);
        emit RegistryMaxGasPriceSet(maxGasPrice);
    }

    /// @notice PHRS this contract currently has locked in the Registry —
    ///         the balance sponsored fees are actually paid from. Same
    ///         name/semantics as the reference sponsors' `lockedBalance()`.
    function lockedBalance() external view returns (uint256) {
        return registry.lockedBalanceOf(address(this));
    }

    /// @notice The gas-price cap the Registry currently holds for this
    ///         contract (0 until `setRegistryMaxGasPrice` is called).
    function registryMaxGasPrice() external view returns (uint256) {
        return registry.maxGasPriceOf(address(this));
    }

    // ------------------------------------------------------------------
    // Admin
    // ------------------------------------------------------------------
    function setQuota(address account, uint256 quota) external onlyOwner {
        quotaOf[account] = quota;
        emit QuotaSet(account, quota);
    }

    function addQuota(address account, uint256 amount) external onlyOwner {
        quotaOf[account] += amount;
        emit QuotaSet(account, quotaOf[account]);
    }

    function setTargetAllowed(address target, bool allowed) external onlyOwner {
        targetAllowed[target] = allowed;
        emit TargetAllowed(target, allowed);
    }

    function setSelectorAllowed(address target, bytes4 selector, bool allowed) external onlyOwner {
        selectorAllowed[target][selector] = allowed;
        emit SelectorAllowed(target, selector, allowed);
    }

    function setGasCap(uint256 maxGasLimit_, uint256 maxGasPrice_) external onlyOwner {
        maxGasLimit = maxGasLimit_;
        maxGasPrice = maxGasPrice_;
        emit GasCapSet(maxGasLimit_, maxGasPrice_);
    }

    function setMaxValue(uint256 maxValue_) external onlyOwner {
        maxValue = maxValue_;
        emit MaxValueSet(maxValue_);
    }

    function setCooldown(uint256 cooldownSeconds_) external onlyOwner {
        cooldownSeconds = cooldownSeconds_;
        emit CooldownSet(cooldownSeconds_);
    }

    function setVoucherConfig(address signer, bool required) external onlyOwner {
        voucherSigner = signer;
        voucherRequired = required;
        emit VoucherConfigSet(signer, required);
    }

    function transferOwnership(address newOwner) external onlyOwner {
        require(newOwner != address(0), "zero owner");
        owner = newOwner;
    }

    // ------------------------------------------------------------------
    // The policy hook
    // ------------------------------------------------------------------

    /// @notice Worst-case cost of a call, the amount reserved against quota.
    function worstCaseCost(PaymentContext calldata ctx) public pure returns (uint256) {
        return ctx.gasLimit * ctx.maxFeePerGas;
    }

    /// @notice Run every check without mutating state (preflight).
    /// @return ok True if `willPay` would approve this context right now.
    /// @return reason REASON_NONE on success, otherwise the denial code.
    function checkWillPay(PaymentContext calldata ctx) public view returns (bool ok, uint8 reason) {
        if (quotaOf[ctx.sender] == 0) return (false, REASON_NO_QUOTA);
        if (!targetAllowed[ctx.target]) return (false, REASON_TARGET_NOT_ALLOWED);
        if (!selectorAllowed[ctx.target][ctx.selector]) return (false, REASON_SELECTOR_NOT_ALLOWED);
        if (ctx.value > maxValue) return (false, REASON_VALUE_NOT_ALLOWED);
        if (ctx.gasLimit > maxGasLimit || ctx.maxFeePerGas > maxGasPrice) return (false, REASON_GAS_CAP);
        if (worstCaseCost(ctx) > quotaOf[ctx.sender]) return (false, REASON_COST_OVER_QUOTA);
        if (cooldownSeconds > 0 && lastCallAt[ctx.sender] != 0 && block.timestamp < lastCallAt[ctx.sender] + cooldownSeconds) {
            return (false, REASON_COOLDOWN);
        }
        if (voucherRequired && !_voucherValid(ctx)) return (false, REASON_VOUCHER_INVALID);
        return (true, REASON_NONE);
    }

    /// @inheritdoc IWillPay
    function willPay(PaymentContext calldata ctx) external override returns (bool approved) {
        (bool ok, uint8 reason) = checkWillPay(ctx);
        if (!ok) {
            // A denial is pure: it never touches any account's quota.
            emit SponsorshipDenied(ctx.sender, ctx.target, ctx.selector, reason);
            return false;
        }
        uint256 cost = worstCaseCost(ctx);
        quotaOf[ctx.sender] -= cost;
        lastCallAt[ctx.sender] = block.timestamp;
        emit SponsorshipApproved(ctx.sender, ctx.target, ctx.selector, cost, quotaOf[ctx.sender]);
        return true;
    }

    // ------------------------------------------------------------------
    // Voucher verification
    // ------------------------------------------------------------------
    function _voucherValid(PaymentContext calldata ctx) internal view returns (bool) {
        bytes calldata data = ctx.payerData;
        // abi.encode(uint256 expiry, bytes signature):
        // [0:32] expiry, [32:64] offset (must be 64), [64:96] length (65),
        // [96:161] signature r|s|v (padded to 192 bytes total).
        if (data.length != 192) return false;
        uint256 expiry;
        uint256 offset;
        uint256 sigLen;
        assembly {
            expiry := calldataload(data.offset)
            offset := calldataload(add(data.offset, 32))
            sigLen := calldataload(add(data.offset, 64))
        }
        if (offset != 64 || sigLen != 65) return false;
        if (block.timestamp > expiry) return false;

        bytes32 r;
        bytes32 s;
        uint8 v;
        assembly {
            r := calldataload(add(data.offset, 96))
            s := calldataload(add(data.offset, 128))
            v := byte(0, calldataload(add(data.offset, 160)))
        }
        if (v != 27 && v != 28) return false;

        bytes32 inner = keccak256(abi.encode(ctx.sender, ctx.target, ctx.selector, expiry, address(this), block.chainid));
        bytes32 digest = keccak256(abi.encodePacked("\x19Ethereum Signed Message:\n32", inner));
        return ecrecover(digest, v, r, s) == voucherSigner;
    }
}
