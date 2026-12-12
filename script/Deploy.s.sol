// SPDX-License-Identifier: MIT
pragma solidity ^0.8.30;

import {QuotaPolicy} from "../src/QuotaPolicy.sol";
import {DemoApp} from "../src/DemoApp.sol";

/// @notice Minimal cheatcode surface (env + broadcast) so this repo needs no
///         forge-std dependency.
interface Vm {
    function envAddress(string calldata name) external returns (address);
    function envUint(string calldata name) external returns (uint256);
    function envOr(string calldata name, uint256 defaultValue) external returns (uint256);
    function envOr(string calldata name, address defaultValue) external returns (address);
    function addr(uint256 privateKey) external returns (address);
    function startBroadcast(uint256 privateKey) external;
    function stopBroadcast() external;
}

/// @notice Deploys DemoApp + QuotaPolicy to Pharos Atlantic and applies the
///         rehearsal configuration:
///         - DemoApp allowlisted (accept + ping selectors; setMessage is not)
///         - per-call gas cap 1,000,000 gas / 2 gwei, max value 0, no cooldown
///         - ROLE_A and ROLE_B receive fixed quotas; ROLE_C gets none
///         - vouchers required, signed by VOUCHER_SIGNER (default: deployer)
///         - Sponsor Registry integration (the step that makes the protocol
///           accept the policy as a type-0x53 payer at all): the gas-price
///           cap is set in the Registry (REGISTRY_CAP_WEI, default 2 gwei)
///           and FUND_WEI is locked there via fundAndLock — mirroring the
///           reference sponsors' setup (theirs: 20 gwei cap, 1,000 PHRS).
///         Run via tools/rehearse.py, or manually:
///           DEPLOYER_PRIVATE_KEY=... ROLE_A=... ROLE_B=... ROLE_C=... \
///           forge script script/Deploy.s.sol --rpc-url atlantic --broadcast
contract Deploy {
    Vm internal constant vm = Vm(0x7109709ECfa91a80626fF3989D68f67F5b1DD12D);

    event Deployed(address policy, address app);

    function run() external {
        uint256 pk = vm.envUint("DEPLOYER_PRIVATE_KEY");
        address deployer = vm.addr(pk);
        address roleA = vm.envAddress("ROLE_A");
        address roleB = vm.envAddress("ROLE_B");
        // ROLE_C is read for completeness; it intentionally receives no quota.
        vm.envAddress("ROLE_C");
        uint256 quotaA = vm.envOr("QUOTA_A_WEI", uint256(0.01 ether));
        uint256 quotaB = vm.envOr("QUOTA_B_WEI", uint256(0.01 ether));
        uint256 fundAmount = vm.envOr("FUND_WEI", uint256(0.03 ether));
        address voucherSigner = vm.envOr("VOUCHER_SIGNER", deployer);
        address registry = vm.envOr("REGISTRY", address(0x6971878D08a820dCd2ac83a879752788aDE4F6C5));
        uint256 registryCap = vm.envOr("REGISTRY_CAP_WEI", uint256(2 gwei));

        vm.startBroadcast(pk);

        DemoApp app = new DemoApp();
        QuotaPolicy policy = new QuotaPolicy(registry);
        policy.setRegistryMaxGasPrice(registryCap);
        policy.fundAndLock{value: fundAmount}();

        policy.setTargetAllowed(address(app), true);
        policy.setSelectorAllowed(address(app), DemoApp.accept.selector, true);
        policy.setSelectorAllowed(address(app), DemoApp.ping.selector, true);
        policy.setGasCap(1_000_000, 2 gwei);
        policy.setMaxValue(0);
        policy.setCooldown(0);
        policy.setQuota(roleA, quotaA);
        policy.setQuota(roleB, quotaB);
        policy.setVoucherConfig(voucherSigner, true);

        vm.stopBroadcast();

        emit Deployed(address(policy), address(app));
    }
}
