// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {Fund} from "../src/Fund.sol";
import {FundToken} from "../src/FundToken.sol";
import {Base} from "./Base.sol";

contract FundTest is Base {
    // requests

    function test_subscription_at_the_price_set_after_the_request() public {
        _subscribe(alice, 10_500 * USD);
        uint256 id = _settle(105 * USD);
        assertEq(usdc.balanceOf(treasury), 10_010_500 * USD);
        fund.claim(id, alice); // anyone can deliver
        assertEq(token.balanceOf(alice), 100 * SHARE);
        vm.expectRevert(Fund.NothingToDo.selector);
        fund.claim(id, alice);
    }

    function test_redemption_is_paid_by_the_treasury() public {
        _holder(alice, 100_000 * USD);
        _redeem(alice, 1000 * SHARE);
        uint256 before = usdc.balanceOf(alice);
        uint256 id = _settle(110 * USD);
        fund.claim(id, alice);
        assertEq(usdc.balanceOf(alice) - before, 110_000 * USD);
        assertEq(token.totalSupply(), 0);
        assertEq(token.investorCount(), 0);
        assertEq(usdc.balanceOf(address(fund)), 0);
    }

    function test_new_money_pays_redemptions_first() public {
        _holder(alice, 100_000 * USD);
        _redeem(alice, 500 * SHARE);
        _subscribe(bob, 80_000 * USD);
        uint256 before = usdc.balanceOf(treasury);
        uint256 id = _settle(100 * USD);
        assertEq(usdc.balanceOf(treasury) - before, 30_000 * USD);
        fund.claim(id, alice);
        fund.claim(id, bob);
        assertEq(usdc.balanceOf(address(fund)), 0);
    }

    function test_settlement_is_all_or_nothing_when_the_treasury_is_short() public {
        _holder(alice, 100_000 * USD);
        _redeem(alice, 1000 * SHARE);
        vm.prank(treasury);
        usdc.approve(address(fund), 1);
        uint256 id = _close();
        vm.prank(valuer);
        fund.proposePrice(id, 100 * USD);
        vm.prank(operator);
        vm.expectRevert();
        fund.settle(id, 100 * USD);
        skip(WINDOW + 1);
        vm.prank(alice);
        fund.takeBack(id);
        assertEq(token.balanceOf(alice), 1000 * SHARE);
    }

    function test_request_rules() public {
        vm.expectRevert(Fund.BelowMinimum.selector);
        _subscribe(alice, 1000 * USD - 1);
        address stranger = makeAddr("stranger");
        vm.expectRevert(abi.encodeWithSelector(FundToken.NotEligible.selector, stranger));
        _subscribe(stranger, 1000 * USD);
        vm.expectRevert(Fund.NothingToDo.selector);
        _redeem(alice, 0);
        vm.expectRevert();
        _redeem(alice, 1);
        _holder(alice, 1000 * USD);
        _subscribe(alice, 1000 * USD);
        fund.claim(_settle(100 * USD), alice);
        vm.expectRevert(abi.encodeWithSelector(FundToken.LockedUntil.selector, block.timestamp + LOCKUP));
        _redeem(alice, 1);
    }

    function test_take_back_while_open_but_not_after_closing() public {
        _subscribe(alice, 1000 * USD);
        _subscribe(alice, 2000 * USD);
        vm.prank(alice);
        fund.takeBack(1);
        assertEq(usdc.balanceOf(alice), 1_000_000 * USD);
        assertEq(token.investorCount(), 0);
        _subscribe(alice, 1000 * USD);
        _close();
        vm.prank(alice);
        vm.expectRevert(Fund.PeriodNotOpen.selector);
        fund.takeBack(1);
    }

    function test_expired_period_returns_everything_even_during_a_pause() public {
        _holder(alice, 100_000 * USD);
        _redeem(alice, 10 * SHARE);
        _subscribe(alice, 5000 * USD);
        uint256 money = usdc.balanceOf(alice);
        uint256 id = _close();
        vm.prank(valuer);
        fund.proposePrice(id, 100 * USD);
        vm.prank(pauser);
        token.pause();
        skip(WINDOW + 1);
        vm.prank(alice);
        fund.takeBack(id);
        assertEq(usdc.balanceOf(alice) - money, 5000 * USD);
        assertEq(token.balanceOf(alice), 1000 * SHARE);
        vm.prank(admin);
        token.unpause();
        vm.prank(operator);
        vm.expectRevert(Fund.NotWaitingForPrice.selector);
        fund.settle(id, 100 * USD);
        _close(); // the next period is not blocked
    }

    function test_frozen_wallet_money_waits() public {
        _subscribe(alice, 1000 * USD);
        vm.prank(agent);
        token.setFrozen(alice, true, "sanctions");
        vm.prank(alice);
        vm.expectRevert(abi.encodeWithSelector(FundToken.WalletIsFrozen.selector, alice));
        fund.takeBack(1);
        uint256 id = _settle(100 * USD);
        vm.expectRevert(abi.encodeWithSelector(FundToken.WalletIsFrozen.selector, alice));
        fund.claim(id, alice);
        vm.prank(agent);
        token.setFrozen(alice, false, "cleared");
        fund.claim(id, alice);
        assertEq(token.balanceOf(alice), 10 * SHARE);
    }

    function test_redemption_money_waits_for_a_frozen_or_expired_investor() public {
        _holder(alice, 100_000 * USD);
        _redeem(alice, 1000 * SHARE);
        uint256 id = _settle(100 * USD);
        vm.prank(agent);
        token.setFrozen(alice, true, "sanctions");
        vm.expectRevert(abi.encodeWithSelector(FundToken.WalletIsFrozen.selector, alice));
        fund.claim(id, alice);
        vm.prank(agent);
        token.setFrozen(alice, false, "cleared");
        vm.prank(registrar);
        registry.setInvestor("alice", 826, uint64(block.timestamp));
        vm.expectRevert(abi.encodeWithSelector(FundToken.NotEligible.selector, alice));
        fund.claim(id, alice);
    }

    function test_a_redemption_taken_back_is_not_settled() public {
        _holder(alice, 100_000 * USD);
        _redeem(alice, 400 * SHARE);
        vm.prank(alice);
        fund.takeBack(2);
        uint256 before = usdc.balanceOf(treasury);
        _settle(100 * USD);
        assertEq(usdc.balanceOf(treasury), before);
        assertEq(token.totalSupply(), 1000 * SHARE);
        assertEq(token.balanceOf(alice), 1000 * SHARE);
    }

    function test_a_paid_subscription_keeps_its_place_under_the_cap() public {
        vm.prank(admin);
        token.setMaxInvestors(1);
        _subscribe(alice, 1000 * USD);
        vm.expectRevert(FundToken.TooManyInvestors.selector);
        _subscribe(bob, 1000 * USD);
        fund.claim(_settle(100 * USD), alice);
        assertEq(token.investorCount(), 1);
    }

    // pricing

    function test_price_needs_two_people() public {
        bytes32 role = fund.OPERATOR_ROLE();
        vm.prank(admin);
        fund.grantRole(role, valuer);
        uint256 id = _close();
        vm.startPrank(valuer);
        fund.proposePrice(id, 100 * USD);
        vm.expectRevert(Fund.SamePersonProposedAndSettled.selector);
        fund.settle(id, 100 * USD);
    }

    function test_price_change_before_settlement_is_noticed() public {
        uint256 id = _close();
        vm.startPrank(valuer);
        fund.proposePrice(id, 100 * USD);
        fund.proposePrice(id, 109 * USD);
        vm.stopPrank();
        vm.startPrank(operator);
        vm.expectRevert(Fund.PriceNotAsProposed.selector);
        fund.settle(id, 100 * USD);
        fund.settle(id, 109 * USD);
        assertEq(fund.lastPrice(), 109 * USD);
    }

    function test_price_move_is_capped_both_ways() public {
        uint256 id = _close();
        vm.startPrank(valuer);
        fund.proposePrice(id, 110 * USD);
        fund.proposePrice(id, 90 * USD);
        vm.expectRevert(Fund.PriceMoveTooLarge.selector);
        fund.proposePrice(id, 110 * USD + 1);
        vm.expectRevert(Fund.PriceMoveTooLarge.selector);
        fund.proposePrice(id, 90 * USD - 1);
        vm.expectRevert(Fund.PriceMoveTooLarge.selector);
        fund.proposePrice(id, 0);
    }

    function test_no_price_for_an_open_or_finished_period() public {
        vm.prank(valuer);
        vm.expectRevert(Fund.NotWaitingForPrice.selector);
        fund.proposePrice(1, 100 * USD);
        uint256 id = _close();
        vm.prank(operator);
        vm.expectRevert(Fund.PriceNotAsProposed.selector);
        fund.settle(id, 0);
        vm.prank(operator);
        vm.expectRevert(Fund.PreviousPeriodUnfinished.selector);
        fund.closePeriod();
        vm.prank(valuer);
        fund.proposePrice(id, 100 * USD);
        vm.prank(operator);
        fund.settle(id, 100 * USD);
        vm.prank(valuer);
        vm.expectRevert(Fund.NotWaitingForPrice.selector);
        fund.proposePrice(id, 101 * USD);
        vm.prank(operator);
        vm.expectRevert(Fund.NotWaitingForPrice.selector);
        fund.settle(id, 100 * USD);
    }

    function test_no_claim_before_settlement() public {
        _subscribe(alice, 1000 * USD);
        uint256 id = _close();
        vm.expectRevert(Fund.PeriodNotSettled.selector);
        fund.claim(id, alice);
    }

    // lost wallet, pause, access

    function test_requests_of_a_lost_wallet_can_move() public {
        _holder(alice, 100_000 * USD);
        usdc.mint(alice2, 1000 * USD);
        vm.prank(alice2);
        usdc.approve(address(fund), 1000 * USD);
        _subscribe(alice, 5000 * USD);
        _subscribe(alice2, 1000 * USD);
        _redeem(alice, 1000 * SHARE);
        vm.startPrank(agent);
        vm.expectRevert(Fund.DifferentInvestor.selector);
        fund.moveRequest(2, alice, bob);
        fund.moveRequest(2, alice, alice2);
        vm.stopPrank();
        fund.claim(_settle(100 * USD), alice2);
        assertEq(token.balanceOf(alice2), 60 * SHARE);
        assertEq(usdc.balanceOf(alice2), 100_000 * USD);
        assertEq(token.reservations("alice"), 0);
        assertEq(token.investorCount(), 1);
    }

    function test_pause_stops_the_fund() public {
        vm.prank(pauser);
        token.pause();
        vm.expectRevert(Fund.Paused.selector);
        _subscribe(alice, 1000 * USD);
        vm.expectRevert(Fund.Paused.selector);
        _redeem(alice, 1);
        vm.prank(operator);
        vm.expectRevert(Fund.Paused.selector);
        fund.closePeriod();
        vm.expectRevert(Fund.Paused.selector);
        fund.claim(1, alice);
    }

    function test_strangers_have_no_powers() public {
        vm.startPrank(alice);
        vm.expectRevert();
        fund.closePeriod();
        vm.expectRevert();
        fund.proposePrice(1, 1);
        vm.expectRevert();
        fund.settle(1, 1);
        vm.expectRevert();
        fund.moveRequest(1, alice, alice2);
        vm.expectRevert();
        fund.setTreasury(alice);
        vm.expectRevert();
        fund.setLimits(1, 1);
    }

    function test_bad_settings_are_refused() public {
        vm.startPrank(admin);
        vm.expectRevert(Fund.InvalidSetting.selector);
        fund.setTreasury(address(0));
        vm.expectRevert(Fund.InvalidSetting.selector);
        fund.setTreasury(address(fund));
        vm.expectRevert(Fund.InvalidSetting.selector);
        fund.setLimits(0, 1);
        vm.expectRevert(Fund.InvalidSetting.selector);
        fund.setLimits(1, 10_000);
        vm.expectRevert(Fund.InvalidSetting.selector);
        new Fund(token, treasury, 0, 1, 1, 1, admin, 0);
    }

    // rounding

    function testFuzz_rounding_never_favours_the_investor(uint256 a, uint256 b, uint256 price, uint256 back) public {
        a = bound(a, 1000 * USD, 1_000_000 * USD);
        b = bound(b, 1000 * USD, 1_000_000 * USD);
        price = bound(price, 90 * USD, 110 * USD);
        _subscribe(alice, a);
        _subscribe(bob, b);
        uint256 id = _settle(price);
        fund.claim(id, alice);
        fund.claim(id, bob);
        assertLe(token.totalSupply() * price / SHARE, a + b);
        assertApproxEqAbs(token.balanceOf(alice) * price / SHARE, a, 1);
        skip(LOCKUP);
        back = bound(back, 1, token.balanceOf(alice));
        _redeem(alice, back);
        _redeem(bob, token.balanceOf(bob));
        id = _settle(price);
        fund.claim(id, alice);
        fund.claim(id, bob);
        assertLe(usdc.balanceOf(address(fund)), 1);
        assertLe(usdc.balanceOf(alice), 1_000_000 * USD);
        assertLe(usdc.balanceOf(bob), 1_000_000 * USD);
    }

    function testFuzz_income_never_exceeds_what_was_paid_in(uint96 x, uint96 y, uint256 moved) public {
        uint256 first = bound(x, 1, 1_000_000 * USD);
        uint256 second = bound(y, 1, 1_000_000 * USD);
        _holder(alice, 333_333 * USD);
        _holder(bob, 77_777 * USD);
        vm.prank(treasury);
        token.distribute(first);
        moved = bound(moved, 0, token.balanceOf(alice));
        vm.prank(alice);
        token.transfer(bob, moved);
        vm.prank(treasury);
        token.distribute(second);
        uint256 sum = token.claimIncome(alice) + token.claimIncome(bob);
        assertLe(sum, first + second);
        assertApproxEqAbs(sum, first + second, 5);
    }
}
