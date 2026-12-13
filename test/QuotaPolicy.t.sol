// SPDX-License-Identifier: MIT
pragma solidity ^0.8.30;

import {QuotaPolicy} from "../src/QuotaPolicy.sol";
import {DemoApp} from "../src/DemoApp.sol";
import {ISponsor} from "../src/ISponsor.sol";

/// @notice Minimal cheatcode interface (avoids a forge-std dependency so the
///         repo builds offline with nothing but a Foundry install).
interface Vm {
    function sign(uint256 privateKey, bytes32 digest) external returns (uint8 v, bytes32 r, bytes32 s);
    function addr(uint256 privateKey) external returns (address);
    function prank(address msgSender) external;
    function roll(uint256 newHeight) external;
    function etch(address target, bytes calldata newRuntimeBytecode) external;
}

/// @notice Faithful stand-in for the Atlantic Sponsor Registry (Atlantic
///         v0.19.0): lock/lockFor credit the locked balance, setMaxGasPrice
///         records the caller's cap, withdraw requires the full balance
///         and starts the exit delay, claim pays out after it.
contract MockRegistry {
    mapping(address => uint256) public lockedBalanceOf;
    mapping(address => uint256) public maxGasPriceOf;
    mapping(address => uint256) internal _withdrawAmount;
    mapping(address => uint256) internal _withdrawReadyBlock;

    function lock() external payable {
        lockedBalanceOf[msg.sender] += msg.value;
    }

    function lockFor(address sponsor) external payable {
        lockedBalanceOf[sponsor] += msg.value;
    }

    function setMaxGasPrice(uint256 maxGasPrice) external {
        maxGasPriceOf[msg.sender] = maxGasPrice;
    }

    function withdraw(uint256 amount) external {
        require(amount == lockedBalanceOf[msg.sender] && amount > 0, "full exit only");
        lockedBalanceOf[msg.sender] = 0;
        _withdrawAmount[msg.sender] = amount;
        _withdrawReadyBlock[msg.sender] = block.number + 256;
    }

    function claim() external {
        uint256 amount = _withdrawAmount[msg.sender];
        require(amount > 0 && block.number >= _withdrawReadyBlock[msg.sender], "not ready");
        _withdrawAmount[msg.sender] = 0;
        (bool ok,) = msg.sender.call{value: amount}("");
        require(ok, "claim payout failed");
    }

    function withdrawalOf(address sponsor) external view returns (uint256 amount, uint256 readyBlock) {
        return (_withdrawAmount[sponsor], _withdrawReadyBlock[sponsor]);
    }

    function getWithdrawDelayBlocks() external pure returns (uint256) {
        return 256;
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

    uint64 internal constant GAS_LIMIT = 120_000;
    uint256 internal constant GAS_PRICE = 1 gwei;
    uint256 internal constant COST = uint256(GAS_LIMIT) * GAS_PRICE; // 0.00012 PROS
    uint256 internal constant QUOTA = 0.01 ether;

    function setUp() public {
        registry = new MockRegistry();
        app = new DemoApp();
        otherApp = new DemoApp();
        signer = vm.addr(signerKey);
        // Constructor config: allowlist app accept+ping (setMessage NOT
        // allowlisted), caps 1,000,000 / 2 gwei, quotas for alice+bob,
        // vouchers off, registry cap 2 gwei registered at deploy.
        policy = new QuotaPolicy(
            address(registry), address(0), address(app), DemoApp.accept.selector, DemoApp.ping.selector, alice, bob, QUOTA, address(0)
        );
    }

    // ---------------------------------------------------------------
    // helpers — canonical 8-field context, single call
    // ---------------------------------------------------------------
    function _ctx(
        address sender,
        uint64 nonce,
        address target,
        bytes4 selector,
        uint256 value,
        uint64 gasLimit,
        uint256 gasPrice,
        bytes memory payerData
    ) internal pure returns (ISponsor.PaymentContext memory) {
        ISponsor.Call[] memory calls = new ISponsor.Call[](1);
        calls[0] = ISponsor.Call({to: target, value: value, data: abi.encodePacked(selector, uint256(7))});
        return ISponsor.PaymentContext({
            chainId: 688689,
            sender: sender,
            nonce: nonce,
            gasLimit: gasLimit,
            maxFeePerGas: gasPrice,
            effectivePriorityFeePerGas: 0,
            calls: calls,
            payerData: payerData
        });
    }

    function _okCtx(address sender) internal view returns (ISponsor.PaymentContext memory) {
        return _ctx(sender, 0, address(app), DemoApp.accept.selector, 0, GAS_LIMIT, GAS_PRICE, "");
    }

    function _voucher(address sender, address target, bytes4 selector, uint256 maxNonce, uint256 key)
        internal
        returns (bytes memory)
    {
        bytes32 inner = keccak256(abi.encode(sender, target, selector, maxNonce, address(policy), block.chainid));
        bytes32 digest = keccak256(abi.encodePacked("\x19Ethereum Signed Message:\n32", inner));
        (uint8 v, bytes32 r, bytes32 s) = vm.sign(key, digest);
        return abi.encode(maxNonce, abi.encodePacked(r, s, v));
    }

    function _willPayAs(address sender, ISponsor.PaymentContext memory ctx) internal returns (bool) {
        vm.prank(sender);
        return policy.willPay(ctx);
    }

    function _checkAs(address sender, ISponsor.PaymentContext memory ctx) internal returns (bool, uint8) {
        vm.prank(sender);
        return policy.checkWillPay(ctx);
    }

    function assertTrue(bool x, string memory m) internal pure {
        require(x, m);
    }

    function assertEq(uint256 a, uint256 b, string memory m) internal pure {
        require(a == b, m);
    }

    // ---------------------------------------------------------------
    // canonical interface + approvals
    // ---------------------------------------------------------------
    function testWillPaySelectorIsCanonical() public pure {
        // Atlantic v0.19.0 canonical selector for the 8-field context.
        assertTrue(ISponsor.willPay.selector == bytes4(0x1e0cf379), "willPay selector must be 0x1e0cf379");
    }

    function testApproveUnderQuota() public {
        (bool ok, uint8 reason) = _checkAs(alice, _okCtx(alice));
        assertTrue(ok, "preflight should approve");
        assertEq(reason, policy.REASON_NONE(), "reason none");
        assertTrue(_willPayAs(alice, _okCtx(alice)), "willPay should approve");
        assertEq(policy.quotaOf(alice), QUOTA - COST, "quota deducted at worst-case cost");
    }

    function testQuotaConsumedEvenWhenAppReverts() public {
        assertTrue(_willPayAs(bob, _okCtx(bob)), "approved");
        bool appReverted;
        try app.accept(0) {} catch {
            appReverted = true;
        }
        assertTrue(appReverted, "app must revert on 0");
        assertEq(policy.quotaOf(bob), QUOTA - COST, "revert still consumed quota");
    }

    function testDenyCallerMismatch() public {
        // Carol (or anyone) naming alice in ctx must not debit alice.
        ISponsor.PaymentContext memory ctx = _okCtx(alice);
        (bool ok, uint8 reason) = _checkAs(carol, ctx);
        assertTrue(!ok, "caller mismatch must be denied");
        assertEq(reason, policy.REASON_CALLER_MISMATCH(), "reason: caller mismatch");
        assertTrue(!_willPayAs(carol, ctx), "willPay denies spoofed sender");
        assertEq(policy.quotaOf(alice), QUOTA, "alice quota untouched by spoof attempt");
    }

    function testDenyMultipleCalls() public {
        ISponsor.PaymentContext memory ctx = _okCtx(alice);
        ISponsor.Call[] memory two = new ISponsor.Call[](2);
        two[0] = ctx.calls[0];
        two[1] = ctx.calls[0];
        ctx.calls = two;
        (bool ok, uint8 reason) = _checkAs(alice, ctx);
        assertTrue(!ok, "multi-call must be denied");
        assertEq(reason, policy.REASON_CALLS(), "reason: calls");
    }

    // ---------------------------------------------------------------
    // denials — none of them may touch any quota
    // ---------------------------------------------------------------
    function testDenyZeroQuotaAccount() public {
        (bool ok, uint8 reason) = _checkAs(carol, _okCtx(carol));
        assertTrue(!ok, "zero-quota account must be denied");
        assertEq(reason, policy.REASON_NO_QUOTA(), "reason: no quota");
        assertTrue(!_willPayAs(carol, _okCtx(carol)), "willPay denies");
        assertEq(policy.quotaOf(alice), QUOTA, "alice quota untouched");
        assertEq(policy.quotaOf(bob), QUOTA, "bob quota untouched");
    }

    function testDenyCostOverQuota() public {
        policy.setQuota(alice, COST - 1);
        (bool ok, uint8 reason) = _checkAs(alice, _okCtx(alice));
        assertTrue(!ok, "cost above remaining quota must be denied");
        assertEq(reason, policy.REASON_COST_OVER_QUOTA(), "reason: cost over quota");
        assertTrue(!_willPayAs(alice, _okCtx(alice)), "willPay denies");
        assertEq(policy.quotaOf(alice), COST - 1, "quota untouched by denial");
    }

    function testDenyNonAllowlistedTarget() public {
        ISponsor.PaymentContext memory ctx =
            _ctx(alice, 0, address(otherApp), DemoApp.accept.selector, 0, GAS_LIMIT, GAS_PRICE, "");
        (bool ok, uint8 reason) = _checkAs(alice, ctx);
        assertTrue(!ok, "non-allowlisted target must be denied");
        assertEq(reason, policy.REASON_TARGET_NOT_ALLOWED(), "reason: target");
        assertTrue(!_willPayAs(alice, ctx), "willPay denies");
    }

    function testDenyNonAllowlistedSelector() public {
        ISponsor.PaymentContext memory ctx =
            _ctx(alice, 0, address(app), DemoApp.setMessage.selector, 0, GAS_LIMIT, GAS_PRICE, "");
        (bool ok, uint8 reason) = _checkAs(alice, ctx);
        assertTrue(!ok, "non-allowlisted selector must be denied");
        assertEq(reason, policy.REASON_SELECTOR_NOT_ALLOWED(), "reason: selector");
        assertTrue(!_willPayAs(alice, ctx), "willPay denies");
    }

    function testDenyOverGasCap() public {
        ISponsor.PaymentContext memory ctx =
            _ctx(alice, 0, address(app), DemoApp.accept.selector, 0, 15_000_000, GAS_PRICE, "");
        (bool ok, uint8 reason) = _checkAs(alice, ctx);
        assertTrue(!ok, "gas limit above cap must be denied");
        assertEq(reason, policy.REASON_GAS_CAP(), "reason: gas cap (limit)");

        ISponsor.PaymentContext memory ctx2 =
            _ctx(alice, 0, address(app), DemoApp.accept.selector, 0, GAS_LIMIT, 3 gwei, "");
        (bool ok2, uint8 reason2) = _checkAs(alice, ctx2);
        assertTrue(!ok2, "gas price above cap must be denied");
        assertEq(reason2, policy.REASON_GAS_CAP(), "reason: gas cap (price)");
    }

    function testDenyNonzeroValue() public {
        ISponsor.PaymentContext memory ctx =
            _ctx(alice, 0, address(app), DemoApp.accept.selector, 1, GAS_LIMIT, GAS_PRICE, "");
        (bool ok, uint8 reason) = _checkAs(alice, ctx);
        assertTrue(!ok, "unauthorized nonzero value must be denied");
        assertEq(reason, policy.REASON_VALUE_NOT_ALLOWED(), "reason: value");
    }

    function testNonceGapCooldown() public {
        policy.setMinNonceGap(3);
        assertTrue(_willPayAs(alice, _ctx(alice, 10, address(app), DemoApp.accept.selector, 0, GAS_LIMIT, GAS_PRICE, "")), "first approved");
        // Next nonce 11 is only 1 past the approved nonce 10 (< gap 3).
        ISponsor.PaymentContext memory soon =
            _ctx(alice, 11, address(app), DemoApp.accept.selector, 0, GAS_LIMIT, GAS_PRICE, "");
        (bool ok, uint8 reason) = _checkAs(alice, soon);
        assertTrue(!ok, "inside nonce gap must be denied");
        assertEq(reason, policy.REASON_COOLDOWN(), "reason: cooldown");
        // Nonce 13 is 3 past 10: allowed again. No clock involved.
        assertTrue(
            _willPayAs(alice, _ctx(alice, 13, address(app), DemoApp.accept.selector, 0, GAS_LIMIT, GAS_PRICE, "")),
            "after nonce gap approved"
        );
        assertEq(policy.quotaOf(alice), QUOTA - 2 * COST, "two approvals deducted");
    }

    // ---------------------------------------------------------------
    // vouchers via payerData — maxNonce-bound, single-use
    // ---------------------------------------------------------------
    function testVoucherAcceptedAndSingleUse() public {
        policy.setVoucherConfig(signer, true);
        bytes memory voucher = _voucher(alice, address(app), DemoApp.accept.selector, 5, signerKey);
        ISponsor.PaymentContext memory ctx =
            _ctx(alice, 3, address(app), DemoApp.accept.selector, 0, GAS_LIMIT, GAS_PRICE, voucher);
        (bool ok,) = _checkAs(alice, ctx);
        assertTrue(ok, "valid voucher should pass preflight");
        assertTrue(_willPayAs(alice, ctx), "valid voucher approved");
        // Replay of the same voucher at a later nonce must fail.
        ISponsor.PaymentContext memory replay =
            _ctx(alice, 4, address(app), DemoApp.accept.selector, 0, GAS_LIMIT, GAS_PRICE, voucher);
        (bool ok2, uint8 reason2) = _checkAs(alice, replay);
        assertTrue(!ok2, "voucher replay must be denied");
        assertEq(reason2, policy.REASON_VOUCHER_INVALID(), "reason: voucher replay");
    }

    function testVoucherRejectedWrongSigner() public {
        policy.setVoucherConfig(signer, true);
        bytes memory voucher = _voucher(alice, address(app), DemoApp.accept.selector, 5, 0xBAD);
        ISponsor.PaymentContext memory ctx =
            _ctx(alice, 3, address(app), DemoApp.accept.selector, 0, GAS_LIMIT, GAS_PRICE, voucher);
        (bool ok, uint8 reason) = _checkAs(alice, ctx);
        assertTrue(!ok, "voucher from wrong signer must be denied");
        assertEq(reason, policy.REASON_VOUCHER_INVALID(), "reason: voucher");
    }

    function testVoucherRejectedPastMaxNonce() public {
        policy.setVoucherConfig(signer, true);
        bytes memory voucher = _voucher(alice, address(app), DemoApp.accept.selector, 5, signerKey);
        ISponsor.PaymentContext memory ctx =
            _ctx(alice, 6, address(app), DemoApp.accept.selector, 0, GAS_LIMIT, GAS_PRICE, voucher);
        (bool ok, uint8 reason) = _checkAs(alice, ctx);
        assertTrue(!ok, "voucher past maxNonce must be denied");
        assertEq(reason, policy.REASON_VOUCHER_INVALID(), "reason: voucher expired");
    }

    function testVoucherRejectedMissing() public {
        policy.setVoucherConfig(signer, true);
        (bool ok, uint8 reason) = _checkAs(alice, _okCtx(alice));
        assertTrue(!ok, "missing voucher must be denied when required");
        assertEq(reason, policy.REASON_VOUCHER_INVALID(), "reason: voucher missing");
    }

    function testVoucherRejectedForWrongTarget() public {
        policy.setVoucherConfig(signer, true);
        policy.setTargetAllowed(address(otherApp), true);
        policy.setSelectorAllowed(address(otherApp), DemoApp.accept.selector, true);
        bytes memory voucher = _voucher(alice, address(app), DemoApp.accept.selector, 5, signerKey);
        ISponsor.PaymentContext memory ctx =
            _ctx(alice, 3, address(otherApp), DemoApp.accept.selector, 0, GAS_LIMIT, GAS_PRICE, voucher);
        (bool ok, uint8 reason) = _checkAs(alice, ctx);
        assertTrue(!ok, "voucher replayed against another target must be denied");
        assertEq(reason, policy.REASON_VOUCHER_INVALID(), "reason: voucher binding");
    }

    // ---------------------------------------------------------------
    // Sponsor Registry integration + vault exit
    // ---------------------------------------------------------------
    function testConstructorRegistersCapAndLocks() public {
        assertEq(policy.registryMaxGasPrice(), 2 gwei, "cap registered at deploy");
        QuotaPolicy funded = new QuotaPolicy{value: 0.004 ether}(
            address(registry), address(0), address(app), DemoApp.accept.selector, DemoApp.ping.selector, alice, bob, QUOTA, address(0)
        );
        assertEq(registry.lockedBalanceOf(address(funded)), 0.004 ether, "deploy value locked in registry");
        assertEq(funded.lockedBalance(), 0.004 ether, "lockedBalance() mirrors the registry");
        assertEq(address(funded).balance, 0, "locked PROS lives in the registry, not the policy");
    }

    function testFundAndLockLocksInRegistry() public {
        policy.fundAndLock{value: 0.004 ether}();
        assertEq(policy.lockedBalance(), 0.004 ether, "lock credited to the policy");
        policy.fundAndLock{value: 0.001 ether}();
        assertEq(policy.lockedBalance(), 0.005 ether, "locks accumulate");
    }

    function testVaultExitWithdrawThenClaim() public {
        policy.fundAndLock{value: 0.005 ether}();
        // Partial exit must revert at the registry (full balance only).
        bool partialReverted;
        try policy.withdraw(0.001 ether) {} catch {
            partialReverted = true;
        }
        assertTrue(partialReverted, "partial withdraw must revert");
        assertEq(policy.lockedBalance(), 0.005 ether, "still locked after failed partial exit");

        policy.withdraw(0.005 ether);
        (uint256 amount, uint256 readyBlock) = policy.withdrawal();
        assertEq(amount, 0.005 ether, "exit amount recorded");
        assertTrue(readyBlock > block.number, "exit ready in the future");
        assertEq(policy.lockedBalance(), 0, "locked balance cleared at exit request");

        bool earlyReverted;
        try policy.claim() {} catch {
            earlyReverted = true;
        }
        assertTrue(earlyReverted, "claim before delay must revert");

        vm.roll(readyBlock);
        policy.claim();
        assertEq(address(policy).balance, 0.005 ether, "claimed PROS back in the policy");
        (uint256 amountAfter,) = policy.withdrawal();
        assertEq(amountAfter, 0, "exit cleared after claim");

        // Liquid recovery to the owner completes the exit path.
        uint256 before = address(this).balance;
        policy.withdraw(address(this), 0.005 ether);
        assertEq(address(this).balance, before + 0.005 ether, "owner recovered the funds");
    }

    function testRegistryIntegrationOnlyOwner() public {
        vm.prank(alice);
        bool lockReverted;
        try policy.fundAndLock{value: 0.001 ether}() {} catch {
            lockReverted = true;
        }
        assertTrue(lockReverted, "fundAndLock must be owner-only");

        policy.fundAndLock{value: 0.001 ether}();
        vm.prank(alice);
        bool withdrawReverted;
        try policy.withdraw(0.001 ether) {} catch {
            withdrawReverted = true;
        }
        assertTrue(withdrawReverted, "vault withdraw must be owner-only");
        vm.prank(alice);
        bool claimReverted;
        try policy.claim() {} catch {
            claimReverted = true;
        }
        assertTrue(claimReverted, "vault claim must be owner-only");
        assertEq(policy.lockedBalance(), 0.001 ether, "nothing moved by rejected calls");
    }

    function testDefaultRegistryWhenZeroAddress() public {
        // Etch the mock registry at the Atlantic default address so the
        // constructor's cap registration lands somewhere real locally.
        vm.etch(0x6971878D08a820dCd2ac83a879752788aDE4F6C5, address(registry).code);
        QuotaPolicy defaulted = new QuotaPolicy(
            address(0), address(0), address(app), DemoApp.accept.selector, DemoApp.ping.selector, alice, bob, QUOTA, address(0)
        );
        assertTrue(
            address(defaulted.registry()) == 0x6971878D08a820dCd2ac83a879752788aDE4F6C5,
            "zero registry address falls back to the Atlantic Sponsor Registry"
        );
    }

    receive() external payable {}
}
