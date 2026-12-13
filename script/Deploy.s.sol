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

/// @notice Deploys QuotaPolicy v3 to Pharos Atlantic in ONE transaction:
///         the constructor allowlists the demo target (accept + ping;
///         setMessage stays off), sets caps (1,000,000 gas / 2 gwei,
///         value 0), grants quotas to ROLE_A/ROLE_B (ROLE_C gets none),
///         requires vouchers from VOUCHER_SIGNER (default: deployer),
///         registers the 2 gwei cap in the Sponsor Registry, and locks
///         FUND_WEI there. Set TARGET_APP to reuse an existing DemoApp
///         instead of deploying a fresh one.
///         Note: forge script cannot talk to the Atlantic RPC (it rejects
///         forge's block queries); the actual deployment used
///         tools/deploy.py, which mirrors this script exactly.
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
        uint256 quota = vm.envOr("QUOTA_WEI", uint256(0.01 ether));
        uint256 fundAmount = vm.envOr("FUND_WEI", uint256(0));
        address voucherSigner = vm.envOr("VOUCHER_SIGNER", deployer);
        address registry = vm.envOr("REGISTRY", address(0x6971878D08a820dCd2ac83a879752788aDE4F6C5));
        address targetApp = vm.envOr("TARGET_APP", address(0));

        vm.startBroadcast(pk);

        DemoApp app = targetApp == address(0) ? new DemoApp() : DemoApp(targetApp);
        QuotaPolicy policy = new QuotaPolicy{value: fundAmount}(
            registry,
            deployer,
            address(app),
            DemoApp.accept.selector,
            DemoApp.ping.selector,
            roleA,
            roleB,
            quota,
            voucherSigner
        );

        vm.stopBroadcast();

        emit Deployed(address(policy), address(app));
    }
}
