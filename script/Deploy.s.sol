// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {Script} from "forge-std/Script.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {Fund} from "../src/Fund.sol";
import {FundToken} from "../src/FundToken.sol";
import {InvestorRegistry} from "../src/InvestorRegistry.sol";

/// Deploys the three contracts. ADMIN (use a multisig) then calls token.setFund and grants the roles.
contract Deploy is Script {
    function run() external returns (InvestorRegistry registry, FundToken token, Fund fund) {
        address admin = vm.envAddress("ADMIN");
        IERC20 currency = IERC20(vm.envAddress("CURRENCY"));
        address treasury = vm.envAddress("TREASURY");
        vm.startBroadcast();
        registry = new InvestorRegistry(admin, 2 days);
        token = new FundToken("Example Fund", "EXF", registry, currency, 90 days, 99, admin, 2 days);
        // First price 100.00, minimum subscription 1,000.00, price move up to 5 %, five days to settle.
        fund = new Fund(token, treasury, 100e6, 1000e6, 500, 5 days, admin, 2 days);
        vm.stopBroadcast();
    }
}
