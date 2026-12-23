// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {Test} from "forge-std/Test.sol";
import {InvestorRegistry} from "../src/InvestorRegistry.sol";
import {FundToken} from "../src/FundToken.sol";
import {Fund} from "../src/Fund.sol";
import {Base, MockUSDC} from "./Base.sol";

/// Random investors, staff and time. Every action that must work is called without try/catch, so a revert is a bug.
contract Handler is Test {
    Fund internal fund;
    FundToken internal token;
    MockUSDC internal usdc;
    InvestorRegistry internal registry;
    address[5] public wallets;
    address internal agent;
    address internal valuer;
    address internal operator;
    address internal treasury;
    address internal pauser;
    address internal admin;
    uint256 public distributed;
    uint256 public incomeClaimed;
    uint256 public settled;

    constructor(Fund f, address[5] memory w, address[6] memory staff) {
        (fund, token, wallets) = (f, f.token(), w);
        (usdc, registry) = (MockUSDC(address(f.currency())), f.token().registry());
        (agent, valuer, operator, treasury, pauser, admin) =
        (staff[0], staff[1], staff[2], staff[3], staff[4], staff[5]);
    }

    function _wallet(uint256 seed) internal view returns (address) {
        return wallets[seed % 5];
    }

    function _good(address w) internal view returns (bool) {
        return !token.frozen(w) && !token.paused();
    }

    function _room(address w) internal view returns (bool) {
        bytes32 id = registry.investorOf(w);
        return token.sharesOf(id) + token.reservations(id) != 0 || token.investorCount() < token.maxInvestors();
    }

    function subscribe(uint256 seed, uint256 assets) external {
        address w = _wallet(seed);
        if (!_good(w) || !_room(w)) return;
        assets = bound(assets, 1000e6, 1_000_000e6);
        usdc.mint(w, assets);
        vm.startPrank(w);
        usdc.approve(address(fund), assets);
        fund.requestSubscription(assets);
        vm.stopPrank();
    }

    function redeem(uint256 seed, uint256 shares) external {
        address w = _wallet(seed);
        uint256 balance = token.balanceOf(w);
        if (balance == 0 || !_good(w) || token.lockedUntil(registry.investorOf(w)) > block.timestamp) return;
        vm.prank(w);
        fund.requestRedemption(bound(shares, 1, balance));
    }

    function transfer(uint256 a, uint256 b, uint256 shares) external {
        (address from, address to) = (_wallet(a), _wallet(b));
        if (!_good(from) || !_good(to) || !_room(to)) return;
        if (token.lockedUntil(registry.investorOf(from)) > block.timestamp) return;
        shares = bound(shares, 0, token.balanceOf(from));
        vm.prank(from);
        token.transfer(to, shares);
    }

    function takeBack(uint256 seed, uint256 period) external {
        address w = _wallet(seed);
        period = bound(period, 1, fund.current());
        (uint256 s, uint256 r) = (fund.subscriptions(period, w), fund.redemptions(period, w));
        if (s + r == 0 || (s != 0 && token.frozen(w))) return;
        (,,,, uint64 deadline, uint64 settledAt) = fund.periods(period);
        if (deadline != 0 && (settledAt != 0 || block.timestamp <= deadline)) return;
        vm.prank(w);
        fund.takeBack(period);
    }

    function claim(uint256 seed, uint256 period) external {
        address w = _wallet(seed);
        period = bound(period, 1, fund.current());
        (,,,,, uint64 settledAt) = fund.periods(period);
        if (settledAt == 0 || !_good(w)) return;
        if (fund.subscriptions(period, w) + fund.redemptions(period, w) == 0) return;
        fund.claim(period, w);
    }

    function closePeriod() external {
        uint256 id = fund.current();
        if (token.paused()) return;
        if (id > 1) {
            (,,,, uint64 deadline, uint64 settledAt) = fund.periods(id - 1);
            if (settledAt == 0 && block.timestamp <= deadline) return;
        }
        vm.prank(operator);
        fund.closePeriod();
    }

    function settle(uint256 move) external {
        uint256 id = fund.current() - 1;
        if (id == 0 || token.paused()) return;
        (,,,, uint64 deadline, uint64 settledAt) = fund.periods(id);
        if (settledAt != 0 || block.timestamp > deadline) return;
        uint256 last = fund.lastPrice();
        uint256 price = bound(move, last - last / 20, last + last / 20);
        vm.prank(valuer);
        fund.proposePrice(id, price);
        usdc.mint(treasury, 1e18);
        vm.prank(operator);
        fund.settle(id, price);
        settled++;
    }

    function distribute(uint256 amount) external {
        if (token.totalSupply() == token.balanceOf(address(fund))) return;
        amount = bound(amount, 1, 1_000_000e6);
        usdc.mint(treasury, amount);
        distributed += amount;
        vm.prank(treasury);
        token.distribute(amount);
    }

    function claimIncome(uint256 seed) external {
        address w = _wallet(seed);
        if (_good(w)) incomeClaimed += token.claimIncome(w);
    }

    function freeze(uint256 seed, bool on) external {
        vm.prank(agent);
        token.setFrozen(_wallet(seed), on, "");
    }

    function force(uint256 a, uint256 b, uint256 shares) external {
        (address from, address to) = (_wallet(a), _wallet(b));
        if (token.frozen(to) || !_room(to)) return;
        shares = bound(shares, 0, token.balanceOf(from));
        vm.prank(agent);
        token.forcedTransfer(from, to, shares, "");
    }

    function recover(bool back, uint256 period) external {
        // wallets 0 and 1 belong to one investor
        (address from, address to) = back ? (wallets[1], wallets[0]) : (wallets[0], wallets[1]);
        if (token.frozen(to)) return;
        vm.startPrank(agent);
        token.recoverWallet(from, to, "");
        fund.moveRequest(bound(period, 1, fund.current()), from, to);
        vm.stopPrank();
    }

    function pause(uint256 seed) external {
        if (token.paused()) {
            vm.prank(admin);
            token.unpause();
        } else if (seed % 5 == 0) {
            vm.prank(pauser);
            token.pause();
        }
    }

    function wait_(uint256 time) external {
        skip(bound(time, 1 hours, 20 days));
    }
}

contract InvariantsTest is Base {
    Handler internal handler;
    address[5] internal wallets;
    bytes32[4] internal ids = [bytes32("alice"), "bob", "carol", "dave"];

    function setUp() public override {
        super.setUp();
        address dave = makeAddr("dave");
        _register(dave, "dave"); // four investors for three places
        wallets = [alice, alice2, bob, carol, dave];
        // Start with holders past their lock-up, so that random runs reach redemptions.
        _holder(alice, 300_000 * USD);
        _holder(bob, 200_000 * USD);
        handler = new Handler(fund, wallets, [agent, valuer, operator, treasury, pauser, admin]);
        targetContract(address(handler));
    }

    /// The Fund always holds enough for every open request and every unclaimed redemption.
    function invariant_fund_is_solvent() public view {
        uint256 money;
        uint256 shares;
        for (uint256 id = 1; id <= fund.current(); id++) {
            (uint256 assetsIn, uint256 sharesIn, uint256 price,,, uint64 settledAt) = fund.periods(id);
            uint256 subs;
            uint256 reds;
            for (uint256 i = 0; i < 5; i++) {
                uint256 r = fund.redemptions(id, wallets[i]);
                reds += r;
                subs += fund.subscriptions(id, wallets[i]);
                if (settledAt != 0) money += r * price / 1e18;
            }
            if (settledAt == 0) {
                assertEq(subs, assetsIn);
                assertEq(reds, sharesIn);
                money += subs;
                shares += reds;
            }
        }
        assertGe(usdc.balanceOf(address(fund)), money);
        assertEq(token.balanceOf(address(fund)), shares);
    }

    /// The token always holds enough to pay all income, and never owes more than was paid in.
    function invariant_income_is_covered() public view {
        uint256 owed;
        for (uint256 i = 0; i < 5; i++) {
            owed += token.incomeOf(wallets[i]);
        }
        assertGe(usdc.balanceOf(address(token)), owed);
        assertLe(owed + handler.incomeClaimed(), handler.distributed());
    }

    /// Counting per investor matches the balances, and the cap holds.
    function invariant_investor_accounting() public view {
        uint256 count;
        uint256 total;
        for (uint256 i = 0; i < 4; i++) {
            uint256 shares = token.sharesOf(ids[i]);
            total += shares;
            if (shares + token.reservations(ids[i]) != 0) count++;
        }
        assertEq(token.sharesOf("alice"), token.balanceOf(alice) + token.balanceOf(alice2));
        assertEq(total + token.balanceOf(address(fund)), token.totalSupply());
        assertEq(count, token.investorCount());
        assertLe(count, token.maxInvestors());
    }

    /// Each reservation belongs to exactly one open or unclaimed request.
    function invariant_reservations_match_requests() public view {
        uint256 open;
        uint256 reserved;
        for (uint256 id = 1; id <= fund.current(); id++) {
            for (uint256 i = 0; i < 5; i++) {
                if (fund.subscriptions(id, wallets[i]) != 0) open++;
                if (fund.redemptions(id, wallets[i]) != 0) open++;
            }
        }
        for (uint256 i = 0; i < 4; i++) {
            reserved += token.reservations(ids[i]);
        }
        assertEq(open, reserved);
    }
}
