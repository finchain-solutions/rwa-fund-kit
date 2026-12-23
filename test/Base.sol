// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {Test} from "forge-std/Test.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {InvestorRegistry} from "../src/InvestorRegistry.sol";
import {FundToken} from "../src/FundToken.sol";
import {Fund} from "../src/Fund.sol";

contract MockUSDC is ERC20("USD Coin", "USDC") {
    function decimals() public pure override returns (uint8) {
        return 6;
    }

    function mint(address to, uint256 amount) external {
        _mint(to, amount);
    }
}

abstract contract Base is Test {
    uint256 internal constant USD = 1e6;
    uint256 internal constant SHARE = 1e18;
    uint64 internal constant LOCKUP = 30 days;
    uint64 internal constant WINDOW = 5 days;

    address internal admin = makeAddr("admin");
    address internal registrar = makeAddr("registrar");
    address internal agent = makeAddr("agent");
    address internal valuer = makeAddr("valuer");
    address internal operator = makeAddr("operator");
    address internal pauser = makeAddr("pauser");
    address internal treasury = makeAddr("treasury");
    address internal alice = makeAddr("alice");
    address internal alice2 = makeAddr("alice2");
    address internal bob = makeAddr("bob");
    address internal carol = makeAddr("carol");

    MockUSDC internal usdc;
    InvestorRegistry internal registry;
    FundToken internal token;
    Fund internal fund;

    function setUp() public virtual {
        vm.warp(1_800_000_000);
        usdc = new MockUSDC();
        registry = new InvestorRegistry(admin, 1 days);
        token = new FundToken("Example Fund", "EXF", registry, usdc, LOCKUP, 3, admin, 1 days);
        fund = new Fund(token, treasury, 100 * USD, 1000 * USD, 1000, WINDOW, admin, 1 days);

        vm.startPrank(admin);
        token.setFund(address(fund));
        registry.grantRole(registry.REGISTRAR_ROLE(), registrar);
        token.grantRole(token.TRANSFER_AGENT_ROLE(), agent);
        token.grantRole(token.PAUSER_ROLE(), pauser);
        token.grantRole(token.DISTRIBUTOR_ROLE(), treasury);
        fund.grantRole(fund.TRANSFER_AGENT_ROLE(), agent);
        fund.grantRole(fund.VALUER_ROLE(), valuer);
        fund.grantRole(fund.OPERATOR_ROLE(), operator);
        vm.stopPrank();

        _register(alice, "alice");
        _link(alice2, "alice");
        _register(bob, "bob");
        _register(carol, "carol");
        usdc.mint(treasury, 10_000_000 * USD);
        vm.startPrank(treasury);
        usdc.approve(address(fund), type(uint256).max);
        usdc.approve(address(token), type(uint256).max);
        vm.stopPrank();
    }

    function _register(address wallet, bytes32 id) internal {
        vm.prank(registrar);
        registry.setInvestor(id, 826, uint64(block.timestamp + 3650 days));
        _link(wallet, id);
        _fundWallet(wallet);
    }

    function _link(address wallet, bytes32 id) internal {
        vm.prank(registrar);
        registry.linkWallet(wallet, id);
    }

    function _fundWallet(address wallet) internal {
        usdc.mint(wallet, 1_000_000 * USD);
        vm.prank(wallet);
        usdc.approve(address(fund), type(uint256).max);
    }

    function _subscribe(address wallet, uint256 assets) internal {
        vm.prank(wallet);
        fund.requestSubscription(assets);
    }

    function _redeem(address wallet, uint256 shares) internal {
        vm.prank(wallet);
        fund.requestRedemption(shares);
    }

    function _close() internal returns (uint256 id) {
        id = fund.current();
        vm.prank(operator);
        fund.closePeriod();
    }

    function _settle(uint256 price) internal returns (uint256 id) {
        id = _close();
        vm.prank(valuer);
        fund.proposePrice(id, price);
        vm.prank(operator);
        fund.settle(id, price);
    }

    /// Give a wallet shares that are past the lock-up.
    function _holder(address wallet, uint256 assets) internal {
        _subscribe(wallet, assets);
        fund.claim(_settle(fund.lastPrice()), wallet);
        skip(LOCKUP);
    }
}
