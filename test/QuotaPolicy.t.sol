// SPDX-License-Identifier: MIT
pragma solidity ^0.8.30;

import {QuotaPolicy} from "../src/QuotaPolicy.sol";
import {DemoApp} from "../src/DemoApp.sol";
import {PaymentContext} from "../src/IPaymentContext.sol";

/// @notice Minimal cheatcode interface (avoids a forge-std dependency so the
///         repo builds offline with nothing but a Foundry install).
interface Vm {
    function warp(uint256 newTimestamp) external;
    function sign(uint256 privateKey, bytes32 digest) external returns (uint8 v, bytes32 r, bytes32 s);
    function addr(uint256 privateKey) external returns (address);
    function prank(address msgSender) external;
}

/// @notice Faithful stand-in for the Atlantic Sponsor Registry's sponsor
///         surface (see src/ISponsorRegistry.sol): `lock`/`lockFor` credit
///         the locked balance, `setMaxGasPrice` records the caller's cap —
///         exactly the semantics probed live on Atlantic.
contract MockRegistry {
    mapping(address => uint256) public lockedBalanceOf;
    mapping(address => uint256) public maxGasPriceOf;

    function lock() external payable {
        lockedBalanceOf[msg.sender] += msg.value;
    }

    function lockFor(address sponsor) external payable {
        lockedBalanceOf[sponsor] += msg.value;
    }

    function setMaxGasPrice(uint256 maxGasPrice) external {
        maxGasPriceOf[msg.sender] = maxGasPrice;
    }
}

contract QuotaPolicyTest {
    Vm internal constant vm = Vm(0x7109709ECfa91a80626fF3989D68f67F5b1DD12D);

    QuotaPolicy internal policy;
    MockRegistry internal registry;
    DemoApp internal app;
    DemoApp internal otherApp;

    address internal alice = address(0xA11CE); // role A-equivalent (funded quota)
    address internal bob = address(0xB0B); // role B-equivalent (control account)
    address internal carol = address(0xCA401); // role C-equivalent (zero quota)

    uint256 internal signerKey = 0xA11CE5;
    address internal signer;

    uint256 internal constant GAS_LIMIT = 120_000;
    uint256 internal constant GAS_PRICE = 1 gwei;
    uint256 internal constant COST = GAS_LIMIT * GAS_PRICE; // 0.00012 PHRS
    uint256 internal constant QUOTA = 0.01 ether; // mirrors FaucetSponsor's period limit

    function setUp() public {
        registry = new MockRegistry();
        policy = new QuotaPolicy(address(registry));
        app = new DemoApp();
        otherApp = new DemoApp();
        signer = vm.addr(signerKey);

        policy.setTargetAllowed(address(app), true);
        policy.setSelectorAllowed(address(app), DemoApp.accept.selector, true);
        policy.setSelectorAllowed(address(app), DemoApp.ping.selector, true);
        // DemoApp.setMessage deliberately NOT allowlisted.
        policy.setGasCap(1_000_000, 2 gwei);
        policy.setMaxValue(0);
        policy.setCooldown(0);
        policy.setQuota(alice, QUOTA);
        policy.setQuota(bob, QUOTA);
        // carol: zero quota, like challenge Account C.
    }

    // ---------------------------------------------------------------
    // helpers
    // ---------------------------------------------------------------
    function _ctx(address sender, address target, bytes4 selector, uint256 value, uint256 gasLimit, uint256 gasPrice, bytes memory payerData)
        internal
        view
        returns (PaymentContext memory)
    {
        return PaymentContext({
            payer: address(policy),
            sender: sender,
            target: target,
            selector: selector,
            value: value,
            gasLimit: gasLimit,
            maxFeePerGas: gasPrice,
            payerData: payerData
        });
    }

    function _okCtx(address sender) internal view returns (PaymentContext memory) {
        return _ctx(sender, address(app), DemoApp.accept.selector, 0, GAS_LIMIT, GAS_PRICE, "");
    }

    function _voucher(address sender, address target, bytes4 selector, uint256 expiry, uint256 key) internal returns (bytes memory) {
        bytes32 inner = keccak256(abi.encode(sender, target, selector, expiry, address(policy), block.chainid));
        bytes32 digest = keccak256(abi.encodePacked("\x19Ethereum Signed Message:\n32", inner));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(key, digest);
        return abi.encode(expiry, abi.encodePacked(r, s, v));
    }

    function assertTrue(bool x, string memory m) internal pure {
        require(x, m);
    }

    function assertEq(uint256 a, uint256 b, string memory m) internal pure {
        require(a == b, m);
    }

    // ---------------------------------------------------------------
    // approvals
    // ---------------------------------------------------------------
    function testApproveUnderQuota() public {
        (bool ok, uint8 reason) = policy.checkWillPay(_okCtx(alice));
        assertTrue(ok, "preflight should approve");
        assertEq(reason, policy.REASON_NONE(), "reason none");

        bool approved = policy.willPay(_okCtx(alice));
        assertTrue(approved, "willPay should approve");
        assertEq(policy.quotaOf(alice), QUOTA - COST, "quota deducted at worst-case cost");
    }

    function testQuotaConsumedEvenWhenAppReverts() public {
        // Policy approves and deducts; the app call then reverts (accept(0)).
        // Per the fee rules, the deduction stands: a revert consumes quota.
        bool approved = policy.willPay(_okCtx(bob));
        assertTrue(approved, "approved");
        bool appReverted;
        try app.accept(0) {} catch {
            appReverted = true;
        }
        assertTrue(appReverted, "app must revert on 0");
        assertEq(policy.quotaOf(bob), QUOTA - COST, "revert still consumed quota");
    }

    // ---------------------------------------------------------------
    // denials — none of them may touch any quota
    // ---------------------------------------------------------------
    function testDenyZeroQuotaAccount() public {
        PaymentContext memory ctx = _okCtx(carol);
        (bool ok, uint8 reason) = policy.checkWillPay(ctx);
        assertTrue(!ok, "zero-quota account must be denied");
        assertEq(reason, policy.REASON_NO_QUOTA(), "reason: no quota");
        assertTrue(!policy.willPay(ctx), "willPay denies");
        assertEq(policy.quotaOf(alice), QUOTA, "alice quota untouched");
        assertEq(policy.quotaOf(bob), QUOTA, "bob quota untouched");
    }

    function testDenyCostOverQuota() public {
        policy.setQuota(alice, COST - 1);
        (bool ok, uint8 reason) = policy.checkWillPay(_okCtx(alice));
        assertTrue(!ok, "cost above remaining quota must be denied");
        assertEq(reason, policy.REASON_COST_OVER_QUOTA(), "reason: cost over quota");
        assertTrue(!policy.willPay(_okCtx(alice)), "willPay denies");
        assertEq(policy.quotaOf(alice), COST - 1, "quota untouched by denial");
    }

    function testDenyNonAllowlistedTarget() public {
        PaymentContext memory ctx = _ctx(alice, address(otherApp), DemoApp.accept.selector, 0, GAS_LIMIT, GAS_PRICE, "");
        (bool ok, uint8 reason) = policy.checkWillPay(ctx);
        assertTrue(!ok, "non-allowlisted target must be denied");
        assertEq(reason, policy.REASON_TARGET_NOT_ALLOWED(), "reason: target");
        assertTrue(!policy.willPay(ctx), "willPay denies");
    }

    function testDenyNonAllowlistedSelector() public {
        PaymentContext memory ctx = _ctx(alice, address(app), DemoApp.setMessage.selector, 0, GAS_LIMIT, GAS_PRICE, "");
        (bool ok, uint8 reason) = policy.checkWillPay(ctx);
        assertTrue(!ok, "non-allowlisted selector must be denied");
        assertEq(reason, policy.REASON_SELECTOR_NOT_ALLOWED(), "reason: selector");
        assertTrue(!policy.willPay(ctx), "willPay denies");
    }

    function testDenyOverGasCap() public {
        // Inflated gas limit — the exact rejection lever observed on the
        // reference FaucetSponsor (15,000,000 gas was rejected on-chain).
        PaymentContext memory ctx = _ctx(alice, address(app), DemoApp.accept.selector, 0, 15_000_000, GAS_PRICE, "");
        (bool ok, uint8 reason) = policy.checkWillPay(ctx);
        assertTrue(!ok, "gas limit above cap must be denied");
        assertEq(reason, policy.REASON_GAS_CAP(), "reason: gas cap (limit)");

        PaymentContext memory ctx2 = _ctx(alice, address(app), DemoApp.accept.selector, 0, GAS_LIMIT, 3 gwei, "");
        (bool ok2, uint8 reason2) = policy.checkWillPay(ctx2);
        assertTrue(!ok2, "gas price above cap must be denied");
        assertEq(reason2, policy.REASON_GAS_CAP(), "reason: gas cap (price)");
    }

    function testDenyNonzeroValue() public {
        PaymentContext memory ctx = _ctx(alice, address(app), DemoApp.accept.selector, 1, GAS_LIMIT, GAS_PRICE, "");
        (bool ok, uint8 reason) = policy.checkWillPay(ctx);
        assertTrue(!ok, "unauthorized nonzero value must be denied");
        assertEq(reason, policy.REASON_VALUE_NOT_ALLOWED(), "reason: value");
    }

    function testDenyCooldownThenApproveAfter() public {
        policy.setCooldown(60);
        assertTrue(policy.willPay(_okCtx(alice)), "first call approved");
        (bool ok, uint8 reason) = policy.checkWillPay(_okCtx(alice));
        assertTrue(!ok, "second call inside cooldown must be denied");
        assertEq(reason, policy.REASON_COOLDOWN(), "reason: cooldown");
        vm.warp(block.timestamp + 61);
        assertTrue(policy.willPay(_okCtx(alice)), "call after cooldown approved");
        assertEq(policy.quotaOf(alice), QUOTA - 2 * COST, "two approvals deducted");
    }

    // ---------------------------------------------------------------
    // vouchers via payerData
    // ---------------------------------------------------------------
    function testVoucherAccepted() public {
        policy.setVoucherConfig(signer, true);
        uint256 expiry = block.timestamp + 1 hours;
        bytes memory voucher = _voucher(alice, address(app), DemoApp.accept.selector, expiry, signerKey);
        PaymentContext memory ctx = _ctx(alice, address(app), DemoApp.accept.selector, 0, GAS_LIMIT, GAS_PRICE, voucher);
        (bool ok,) = policy.checkWillPay(ctx);
        assertTrue(ok, "valid voucher should pass preflight");
        assertTrue(policy.willPay(ctx), "valid voucher approved");
    }

    function testVoucherRejectedWrongSigner() public {
        policy.setVoucherConfig(signer, true);
        uint256 expiry = block.timestamp + 1 hours;
        bytes memory voucher = _voucher(alice, address(app), DemoApp.accept.selector, expiry, 0xBAD);
        PaymentContext memory ctx = _ctx(alice, address(app), DemoApp.accept.selector, 0, GAS_LIMIT, GAS_PRICE, voucher);
        (bool ok, uint8 reason) = policy.checkWillPay(ctx);
        assertTrue(!ok, "voucher from wrong signer must be denied");
        assertEq(reason, policy.REASON_VOUCHER_INVALID(), "reason: voucher");
    }

    function testVoucherRejectedExpired() public {
        policy.setVoucherConfig(signer, true);
        uint256 expiry = block.timestamp - 1;
        bytes memory voucher = _voucher(alice, address(app), DemoApp.accept.selector, expiry, signerKey);
        PaymentContext memory ctx = _ctx(alice, address(app), DemoApp.accept.selector, 0, GAS_LIMIT, GAS_PRICE, voucher);
        (bool ok, uint8 reason) = policy.checkWillPay(ctx);
        assertTrue(!ok, "expired voucher must be denied");
        assertEq(reason, policy.REASON_VOUCHER_INVALID(), "reason: voucher expired");
    }

    function testVoucherRejectedMissing() public {
        policy.setVoucherConfig(signer, true);
        (bool ok, uint8 reason) = policy.checkWillPay(_okCtx(alice));
        assertTrue(!ok, "missing voucher must be denied when required");
        assertEq(reason, policy.REASON_VOUCHER_INVALID(), "reason: voucher missing");
    }

    // ---------------------------------------------------------------
    // Sponsor Registry integration — the payer-acceptance layer
    // ---------------------------------------------------------------
    function testFundAndLockLocksInRegistry() public {
        policy.fundAndLock{value: 0.004 ether}();
        assertEq(registry.lockedBalanceOf(address(policy)), 0.004 ether, "lock credited to the policy in the registry");
        assertEq(policy.lockedBalance(), 0.004 ether, "lockedBalance() mirrors the registry");
        assertEq(address(policy).balance, 0, "locked PHRS lives in the registry, not the policy");

        policy.fundAndLock{value: 0.001 ether}();
        assertEq(policy.lockedBalance(), 0.005 ether, "locks accumulate");
    }

    function testSetRegistryMaxGasPrice() public {
        assertEq(policy.registryMaxGasPrice(), 0, "cap starts at 0 (the rehearsal blocker)");
        policy.setRegistryMaxGasPrice(2 gwei);
        assertEq(registry.maxGasPriceOf(address(policy)), 2 gwei, "cap recorded for the policy");
        assertEq(policy.registryMaxGasPrice(), 2 gwei, "registryMaxGasPrice() mirrors the registry");
    }

    function testRegistryIntegrationOnlyOwner() public {
        vm.prank(alice);
        bool lockReverted;
        try policy.fundAndLock{value: 0.001 ether}() {} catch {
            lockReverted = true;
        }
        assertTrue(lockReverted, "fundAndLock must be owner-only");
        assertEq(policy.lockedBalance(), 0, "nothing locked by the rejected call");

        vm.prank(alice);
        bool capReverted;
        try policy.setRegistryMaxGasPrice(2 gwei) {} catch {
            capReverted = true;
        }
        assertTrue(capReverted, "setRegistryMaxGasPrice must be owner-only");
        assertEq(policy.registryMaxGasPrice(), 0, "cap untouched by the rejected call");
    }

    function testDefaultRegistryWhenZeroAddress() public {
        QuotaPolicy defaulted = new QuotaPolicy(address(0));
        assertTrue(
            address(defaulted.registry()) == 0x6971878D08a820dCd2ac83a879752788aDE4F6C5,
            "zero registry address falls back to the Atlantic Sponsor Registry"
        );
    }

    function testVoucherRejectedForWrongTarget() public {
        policy.setVoucherConfig(signer, true);
        policy.setTargetAllowed(address(otherApp), true);
        policy.setSelectorAllowed(address(otherApp), DemoApp.accept.selector, true);
        uint256 expiry = block.timestamp + 1 hours;
        // Voucher issued for `app`, presented for `otherApp` — the C-claims-A
        // style spoof: credentials bound to one context must not replay in another.
        bytes memory voucher = _voucher(alice, address(app), DemoApp.accept.selector, expiry, signerKey);
        PaymentContext memory ctx = _ctx(alice, address(otherApp), DemoApp.accept.selector, 0, GAS_LIMIT, GAS_PRICE, voucher);
        (bool ok, uint8 reason) = policy.checkWillPay(ctx);
        assertTrue(!ok, "voucher replayed against another target must be denied");
        assertEq(reason, policy.REASON_VOUCHER_INVALID(), "reason: voucher binding");
    }
}
