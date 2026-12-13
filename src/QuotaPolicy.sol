// SPDX-License-Identifier: MIT
pragma solidity ^0.8.30;

import {ISponsor} from "./ISponsor.sol";
import {ISponsorRegistry} from "./ISponsorRegistry.sol";

/// @title QuotaPolicy v3 — a budget-protecting sponsor policy contract for
///        Pharos native sponsored transactions (type 0x53), Atlantic v0.19.0.
/// @author hawdiias
/// @notice Implements the canonical `willPay(PaymentContext)` hook
///         (selector 0x1e0cf379) with layered quota protection: caller
///         binding, single-call target + selector allowlists, per-call gas
///         caps, per-account quotas charged at worst-case cost
///         (gasLimit * maxFeePerGas), a deterministic nonce-gap cooldown,
///         and optional off-chain voucher verification via payerData.
///         Every decision — approve or deny — emits an event, so boundary
///         behaviour is auditable from receipts alone.
///
///         v3 fixes vs v2 (0x8086d0e3570bf8bde9191b6d26b5e2df64b22bab),
///         per organizer review:
///         1. Canonical ABI: the 8-field Atlantic PaymentContext replaces
///            v2's custom struct, so the node actually calls this hook
///            (selector 0x1e0cf379) instead of declining every 0x53 tx.
///         2. Caller binding: `ctx.sender == msg.sender` is required, so
///            a direct caller can only ever debit its own quota.
///         3. Determinism: `willPay` reads no block.timestamp /
///            block.number / blockhash and makes no external calls. The
///            old time-based cooldown is now a nonce-gap rule and voucher
///            expiry is a max-nonce bound, both derived from the signed
///            context itself.
///         4. Vault exit: owner-only `withdraw(uint256)` / `claim()`
///            wrappers around the Sponsor Registry two-phase exit, so
///            locked PROS can always be recovered.
///
///         Fee-rule mapping (per the challenge guide):
///         - approved          -> sponsor pays; the reserved worst-case
///                                cost is deducted from the sender's quota.
///         - application revert-> the sponsored call still ran, so the
///                                approval (and its quota deduction)
///                                stands: a reverting app call still
///                                consumes quota.
///         - rejected          -> `willPay` returns false; if the
///                                transaction is nevertheless included,
///                                the protocol charges the sender. A
///                                denial never touches any quota.
contract QuotaPolicy is ISponsor {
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
    uint8 public constant REASON_COOLDOWN = 7; // nonce gap since last approval too small
    uint8 public constant REASON_VOUCHER_INVALID = 8;
    uint8 public constant REASON_CALLER_MISMATCH = 9; // ctx.sender != msg.sender
    uint8 public constant REASON_CALLS = 10; // not exactly one call / calldata too short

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
    event MinNonceGapSet(uint256 minNonceGap);
    event VoucherConfigSet(address signer, bool required);
    event Funded(address indexed from, uint256 amount);
    event Withdrawn(address indexed to, uint256 amount);
    event FundsLockedInRegistry(uint256 amount, uint256 lockedBalance);
    event RegistryMaxGasPriceSet(uint256 maxGasPrice);
    event VaultWithdrawRequested(uint256 amount);
    event VaultClaimed();

    // ------------------------------------------------------------------
    // State — willPay writes only per-sender slots, so one sender's
    // approvals never serialise another sender's transactions.
    // ------------------------------------------------------------------
    address public owner;

    /// @notice The Pharos Atlantic Sponsor Registry this policy registers
    ///         with. The protocol only accepts this contract as a type-0x53
    ///         payer once it holds a locked balance above the water level
    ///         and a gas-price cap in the Registry.
    ISponsorRegistry public immutable registry;

    /// @notice The Sponsor Registry on Pharos Atlantic Testnet.
    address public constant DEFAULT_REGISTRY = 0x6971878D08a820dCd2ac83a879752788aDE4F6C5;

    /// @notice Remaining sponsorship quota per account, in wei of PROS.
    ///         Approvals deduct the worst-case cost of the call.
    mapping(address => uint256) public quotaOf;
    /// @notice Last approved nonce + 1 per account (0 = never approved);
    ///         drives the deterministic nonce-gap cooldown.
    mapping(address => uint256) public lastNoncePlusOne;
    /// @notice Single-use voucher digests already consumed by an approval.
    mapping(bytes32 => bool) public voucherUsed;

    mapping(address => bool) public targetAllowed;
    mapping(address => mapping(bytes4 => bool)) public selectorAllowed;

    /// @notice Per-call caps: a request above either cap is denied, which
    ///         is what stops an inflated gas limit from locking up the
    ///         budget.
    uint256 public maxGasLimit;
    uint256 public maxGasPrice;
    /// @notice Sponsored calls may carry at most this much native value.
    uint256 public maxValue;
    /// @notice Minimum nonce distance between two approved calls from one
    ///         account (0 = no cooldown). Deterministic replacement for
    ///         v2's block.timestamp cooldown: the sender must have sent
    ///         at least this many transactions since the last approval.
    uint256 public minNonceGap;

    /// @notice Off-chain voucher verification (payerData). When required,
    ///         the sender must attach a voucher signed by `voucherSigner`:
    ///         payerData = abi.encode(uint256 maxNonce, bytes signature),
    ///         where signature is an EIP-191 signature over
    ///         keccak256(abi.encode(sender, target, selector, maxNonce,
    ///         address(this), block.chainid)). The voucher is valid while
    ///         ctx.nonce <= maxNonce (deterministic; no timestamp read)
    ///         and each voucher can be consumed by at most one approval.
    address public voucherSigner;
    bool public voucherRequired;

    modifier onlyOwner() {
        require(msg.sender == owner, "not owner");
        _;
    }

    /// @notice Deploys and configures the policy in one transaction:
    ///         allowlists one target with two selectors, sets the per-call
    ///         caps (1,000,000 gas / 2 gwei, value 0), grants `quotaWei`
    ///         to two accounts, optionally requires vouchers, registers
    ///         the 2 gwei cap in the Sponsor Registry, and locks any PROS
    ///         sent with the deployment. Every value stays adjustable via
    ///         the admin setters afterwards.
    /// @param registry_ Sponsor Registry; address(0) = Atlantic default.
    /// @param owner_ Policy owner; address(0) = deployer. Explicit so the
    ///        policy can also be deployed through a CREATE2 factory
    ///        without the factory becoming owner.
    /// @param voucherSigner_ Voucher signer; address(0) = vouchers off.
    constructor(
        address registry_,
        address owner_,
        address target,
        bytes4 selector1,
        bytes4 selector2,
        address quotaAccountA,
        address quotaAccountB,
        uint256 quotaWei,
        address voucherSigner_
    ) payable {
        owner = owner_ == address(0) ? msg.sender : owner_;
        registry = ISponsorRegistry(registry_ == address(0) ? DEFAULT_REGISTRY : registry_);
        if (target != address(0)) {
            targetAllowed[target] = true;
            if (selector1 != bytes4(0)) selectorAllowed[target][selector1] = true;
            if (selector2 != bytes4(0)) selectorAllowed[target][selector2] = true;
        }
        maxGasLimit = 1_000_000;
        maxGasPrice = 2 gwei;
        if (quotaAccountA != address(0)) quotaOf[quotaAccountA] = quotaWei;
        if (quotaAccountB != address(0)) quotaOf[quotaAccountB] = quotaWei;
        if (voucherSigner_ != address(0)) {
            voucherSigner = voucherSigner_;
            voucherRequired = true;
        }
        // Registry registration: cap first (it sets the water level),
        // then lock whatever funding arrived with the deployment.
        registry.setMaxGasPrice(2 gwei);
        emit RegistryMaxGasPriceSet(2 gwei);
        if (msg.value > 0) {
            registry.lock{value: msg.value}();
            emit FundsLockedInRegistry(msg.value, registry.lockedBalanceOf(address(this)));
        }
    }

    // ------------------------------------------------------------------
    // Funding — liquid balance held by the contract itself
    // ------------------------------------------------------------------
    receive() external payable {
        emit Funded(msg.sender, msg.value);
    }

    function fund() external payable {
        emit Funded(msg.sender, msg.value);
    }

    /// @notice Recover liquid (unlocked) PROS held by this contract.
    ///         For Registry-locked PROS use withdraw(uint256) + claim().
    function withdraw(address to, uint256 amount) external onlyOwner {
        require(to != address(0), "zero recipient");
        (bool ok,) = to.call{value: amount}("");
        require(ok, "withdraw failed");
        emit Withdrawn(to, amount);
    }

    // ------------------------------------------------------------------
    // Sponsor Registry integration — what makes the protocol accept this
    // contract as a type-0x53 payer at all, and how funds exit again.
    // ------------------------------------------------------------------

    /// @notice Lock the PROS sent with this call in the Sponsor Registry,
    ///         credited to this contract. The protocol pays the fees of
    ///         approved sponsored transactions out of this locked balance,
    ///         so the lock — not this contract's own balance — is the
    ///         sponsorship budget.
    function fundAndLock() external payable onlyOwner {
        require(msg.value > 0, "nothing to lock");
        registry.lock{value: msg.value}();
        emit Funded(msg.sender, msg.value);
        emit FundsLockedInRegistry(msg.value, registry.lockedBalanceOf(address(this)));
    }

    /// @notice Set this contract's gas-price cap in the Sponsor Registry.
    ///         Sponsored transactions whose maxFeePerGas exceeds the cap
    ///         are rejected by the protocol before `willPay` is consulted.
    ///         Raising the cap also raises the water level.
    function setRegistryMaxGasPrice(uint256 maxGasPrice_) external onlyOwner {
        registry.setMaxGasPrice(maxGasPrice_);
        emit RegistryMaxGasPriceSet(maxGasPrice_);
    }

    /// @notice Begin the two-phase vault exit: `amount` must equal the
    ///         full locked balance. Sponsorship stops while the exit is
    ///         pending; call `claim()` after the Registry's withdraw
    ///         delay (256 blocks on Atlantic) to collect.
    function withdraw(uint256 amount) external onlyOwner {
        registry.withdraw(amount);
        emit VaultWithdrawRequested(amount);
    }

    /// @notice Collect the exited balance once the withdraw delay has
    ///         passed. The Registry pays this contract; recover the
    ///         liquid balance afterwards with withdraw(address,uint256).
    function claim() external onlyOwner {
        registry.claim();
        emit VaultClaimed();
    }

    /// @notice Pending vault exit: (amount, readyBlock); amount 0 = none.
    function withdrawal() external view returns (uint256 amount, uint256 readyBlock) {
        return registry.withdrawalOf(address(this));
    }

    /// @notice PROS this contract currently has locked in the Registry —
    ///         the balance sponsored fees are actually paid from.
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

    function setMinNonceGap(uint256 minNonceGap_) external onlyOwner {
        minNonceGap = minNonceGap_;
        emit MinNonceGapSet(minNonceGap_);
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
        return uint256(ctx.gasLimit) * ctx.maxFeePerGas;
    }

    /// @notice Run every check without mutating state (preflight). Call it
    ///         as the real sender (eth_call `from` = ctx.sender): the
    ///         caller-binding check compares ctx.sender to msg.sender,
    ///         exactly as in `willPay`.
    /// @return ok True if `willPay` would approve this context right now.
    /// @return reason REASON_NONE on success, otherwise the denial code.
    function checkWillPay(PaymentContext calldata ctx) public view returns (bool ok, uint8 reason) {
        // Caller binding first: a direct caller may only describe itself,
        // so nobody can drain another account's quota by naming it here.
        if (ctx.sender != msg.sender) return (false, REASON_CALLER_MISMATCH);
        if (ctx.calls.length != 1 || ctx.calls[0].data.length < 4) return (false, REASON_CALLS);
        Call calldata c = ctx.calls[0];
        bytes4 selector = bytes4(c.data[:4]);
        if (quotaOf[ctx.sender] == 0) return (false, REASON_NO_QUOTA);
        if (!targetAllowed[c.to]) return (false, REASON_TARGET_NOT_ALLOWED);
        if (!selectorAllowed[c.to][selector]) return (false, REASON_SELECTOR_NOT_ALLOWED);
        if (c.value > maxValue) return (false, REASON_VALUE_NOT_ALLOWED);
        if (ctx.gasLimit > maxGasLimit || ctx.maxFeePerGas > maxGasPrice) return (false, REASON_GAS_CAP);
        if (worstCaseCost(ctx) > quotaOf[ctx.sender]) return (false, REASON_COST_OVER_QUOTA);
        uint256 last = lastNoncePlusOne[ctx.sender];
        if (minNonceGap > 0 && last != 0 && uint256(ctx.nonce) < last - 1 + minNonceGap) {
            return (false, REASON_COOLDOWN);
        }
        if (voucherRequired && !_voucherValid(ctx, c.to, selector)) return (false, REASON_VOUCHER_INVALID);
        return (true, REASON_NONE);
    }

    /// @inheritdoc ISponsor
    function willPay(PaymentContext calldata ctx) external override returns (bool approved) {
        (bool ok, uint8 reason) = checkWillPay(ctx);
        if (!ok) {
            // A denial is pure: it never touches any account's quota.
            address target = ctx.calls.length == 1 ? ctx.calls[0].to : address(0);
            bytes4 selector =
                ctx.calls.length == 1 && ctx.calls[0].data.length >= 4 ? bytes4(ctx.calls[0].data[:4]) : bytes4(0);
            emit SponsorshipDenied(ctx.sender, target, selector, reason);
            return false;
        }
        Call calldata c = ctx.calls[0];
        uint256 cost = worstCaseCost(ctx);
        quotaOf[ctx.sender] -= cost;
        lastNoncePlusOne[ctx.sender] = uint256(ctx.nonce) + 1;
        if (voucherRequired) voucherUsed[keccak256(ctx.payerData)] = true;
        emit SponsorshipApproved(ctx.sender, c.to, bytes4(c.data[:4]), cost, quotaOf[ctx.sender]);
        return true;
    }

    // ------------------------------------------------------------------
    // Voucher verification — deterministic: validity is bounded by the
    // signed maxNonce and single-use consumption, never by wall-clock.
    // ------------------------------------------------------------------
    function _voucherValid(PaymentContext calldata ctx, address target, bytes4 selector) internal view returns (bool) {
        bytes calldata data = ctx.payerData;
        // abi.encode(uint256 maxNonce, bytes signature):
        // [0:32] maxNonce, [32:64] offset (must be 64), [64:96] length
        // (65), [96:161] signature r|s|v (padded to 192 bytes total).
        if (data.length != 192) return false;
        if (voucherUsed[keccak256(data)]) return false;
        uint256 maxNonce;
        uint256 offset;
        uint256 sigLen;
        assembly {
            maxNonce := calldataload(data.offset)
            offset := calldataload(add(data.offset, 32))
            sigLen := calldataload(add(data.offset, 64))
        }
        if (offset != 64 || sigLen != 65) return false;
        if (uint256(ctx.nonce) > maxNonce) return false;

        bytes32 r;
        bytes32 s;
        uint8 v;
        assembly {
            r := calldataload(add(data.offset, 96))
            s := calldataload(add(data.offset, 128))
            v := byte(0, calldataload(add(data.offset, 160)))
        }
        if (v != 27 && v != 28) return false;

        bytes32 inner = keccak256(abi.encode(ctx.sender, target, selector, maxNonce, address(this), block.chainid));
        bytes32 digest = keccak256(abi.encodePacked("\x19Ethereum Signed Message:\n32", inner));
        return ecrecover(digest, v, r, s) == voucherSigner;
    }
}
