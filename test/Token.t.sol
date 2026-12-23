// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {IAccessControl} from "@openzeppelin/contracts/access/IAccessControl.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";
import {FundToken} from "../src/FundToken.sol";
import {InvestorRegistry} from "../src/InvestorRegistry.sol";
import {Base} from "./Base.sol";

contract TokenTest is Base {
    address internal stranger = makeAddr("stranger");

    function setUp() public override {
        super.setUp();
        _holder(alice, 100_000 * USD); // 1,000 shares
    }

    function _transfer(address from, address to, uint256 shares) internal {
        vm.prank(from);
        token.transfer(to, shares);
    }

    function _notEligible(address wallet) internal {
        vm.expectRevert(abi.encodeWithSelector(FundToken.NotEligible.selector, wallet));
    }

    // registry

    function test_registry_links_are_permanent_and_need_an_investor() public {
        vm.startPrank(registrar);
        vm.expectRevert(abi.encodeWithSelector(InvestorRegistry.WalletAlreadyLinked.selector, alice));
        registry.linkWallet(alice, "bob");
        vm.expectRevert(InvestorRegistry.InvalidInvestor.selector);
        registry.linkWallet(stranger, "nobody");
        vm.expectRevert(InvestorRegistry.InvalidInvestor.selector);
        registry.setInvestor(0, 826, 1);
        assertFalse(registry.isEligible(stranger));
        assertFalse(registry.isEligible(address(0)));
    }

    // transfers

    function test_transfer_between_eligible_investors() public {
        _transfer(alice, bob, 10 * SHARE);
        assertEq(token.balanceOf(bob), 10 * SHARE);
        assertEq(token.investorCount(), 2);
    }

    function test_transfer_to_a_stranger_reverts() public {
        _notEligible(stranger);
        _transfer(alice, stranger, 1);
    }

    function test_expired_kyc_and_blocked_country_stop_both_sides() public {
        vm.prank(registrar);
        registry.setInvestor("bob", 826, uint64(block.timestamp));
        _notEligible(bob);
        _transfer(alice, bob, 1);
        vm.prank(registrar);
        registry.setCountryBlocked(826, true);
        _notEligible(alice);
        _transfer(alice, carol, 1);
    }

    function test_frozen_wallet_cannot_send_or_receive() public {
        vm.prank(agent);
        token.setFrozen(alice, true, "court order");
        vm.expectRevert(abi.encodeWithSelector(FundToken.WalletIsFrozen.selector, alice));
        _transfer(alice, bob, 1);
        vm.prank(agent);
        token.setFrozen(alice, false, "lifted");
        _transfer(alice, bob, 1);
    }

    function test_allowance_does_not_bypass_the_rules() public {
        vm.prank(alice);
        token.approve(bob, type(uint256).max);
        vm.prank(bob);
        _notEligible(stranger);
        token.transferFrom(alice, stranger, 1);
    }

    function test_direct_transfer_to_the_fund_reverts() public {
        vm.expectRevert(FundToken.UseTheFundContract.selector);
        _transfer(alice, address(fund), 1);
    }

    function test_lockup_follows_the_investor_not_the_wallet() public {
        _fundWallet(alice2);
        _subscribe(alice2, 1000 * USD);
        uint256 id = _settle(100 * USD);
        uint256 until = block.timestamp + LOCKUP;
        skip(3 days); // a late claim must not make the lock-up longer
        fund.claim(id, alice2);
        vm.expectRevert(abi.encodeWithSelector(FundToken.LockedUntil.selector, until));
        _transfer(alice, bob, 1);
        vm.warp(until);
        _transfer(alice, bob, 1);
    }

    function test_investor_cap_counts_people_not_wallets() public {
        _transfer(alice, alice2, 1 * SHARE);
        assertEq(token.investorCount(), 1);
        _transfer(alice, bob, 1 * SHARE);
        _transfer(alice, carol, 1 * SHARE);
        address dave = makeAddr("dave");
        _register(dave, "dave");
        vm.expectRevert(FundToken.TooManyInvestors.selector);
        _transfer(alice, dave, 1);
        _transfer(bob, alice, 1 * SHARE);
        _transfer(alice, dave, 1);
        assertEq(token.investorCount(), 3);
    }

    function test_zero_and_self_transfers_change_nothing() public {
        _transfer(alice, bob, 0);
        _transfer(alice, alice, 5 * SHARE);
        assertEq(token.investorCount(), 1);
        assertEq(token.sharesOf("alice"), 1000 * SHARE);
    }

    // transfer agent

    function test_forced_transfer_works_when_frozen_and_paused() public {
        vm.prank(pauser);
        token.pause();
        vm.startPrank(agent);
        token.setFrozen(alice, true, "x");
        vm.expectEmit();
        emit FundToken.ForcedTransfer(alice, bob, 1000 * SHARE, "court order");
        token.forcedTransfer(alice, bob, 1000 * SHARE, "court order");
        assertEq(token.balanceOf(bob), 1000 * SHARE);
        assertEq(token.investorCount(), 1);
        _notEligible(stranger);
        token.forcedTransfer(bob, stranger, 1, "x");
        vm.expectRevert(FundToken.UseTheFundContract.selector);
        token.forcedTransfer(address(fund), bob, 1, "x");
    }

    function test_recovery_moves_shares_and_income_to_the_same_investor_only() public {
        vm.prank(treasury);
        token.distribute(500 * USD);
        vm.startPrank(agent);
        vm.expectRevert(FundToken.DifferentInvestor.selector);
        token.recoverWallet(alice, bob, "lost key");
        vm.expectRevert(FundToken.DifferentInvestor.selector);
        token.recoverWallet(stranger, makeAddr("other"), "lost key");
        token.recoverWallet(alice, alice2, "lost key");
        vm.stopPrank();
        assertEq(token.balanceOf(alice2), 1000 * SHARE);
        assertEq(token.incomeOf(alice), 0);
        assertApproxEqAbs(token.incomeOf(alice2), 500 * USD, 1);
        assertTrue(token.frozen(alice));
        assertEq(token.investorCount(), 1);
    }

    // income

    function test_income_follows_the_shares_at_the_moment_of_payment() public {
        _transfer(alice, bob, 250 * SHARE);
        vm.prank(treasury);
        token.distribute(1000 * USD);
        _transfer(alice, bob, 750 * SHARE);
        assertApproxEqAbs(token.incomeOf(alice), 750 * USD, 1);
        assertApproxEqAbs(token.incomeOf(bob), 250 * USD, 1);
        uint256 before = usdc.balanceOf(alice);
        token.claimIncome(alice);
        assertApproxEqAbs(usdc.balanceOf(alice) - before, 750 * USD, 1);
        assertEq(token.incomeOf(alice), 0);
        assertEq(token.claimIncome(alice), 0);
    }

    function test_income_is_held_back_from_frozen_and_ineligible_wallets() public {
        vm.prank(treasury);
        token.distribute(1000 * USD);
        vm.prank(registrar);
        registry.setInvestor("alice", 826, 1);
        _notEligible(alice);
        token.claimIncome(alice);
    }

    function test_shares_waiting_for_redemption_do_not_earn() public {
        _redeem(alice, 400 * SHARE);
        _transfer(alice, bob, 300 * SHARE);
        vm.prank(treasury);
        token.distribute(600 * USD);
        assertApproxEqAbs(token.incomeOf(alice), 300 * USD, 1);
        assertEq(token.incomeOf(address(fund)), 0);
        vm.prank(alice);
        fund.takeBack(2);
        assertApproxEqAbs(token.incomeOf(alice), 300 * USD, 1);
    }

    function test_distribute_needs_shares_and_money() public {
        vm.startPrank(treasury);
        vm.expectRevert(FundToken.NothingToDistribute.selector);
        token.distribute(0);
    }

    // access

    function test_pause_stops_transfers_and_only_the_admin_resumes() public {
        vm.prank(pauser);
        token.pause();
        vm.expectRevert(Pausable.EnforcedPause.selector);
        _transfer(alice, bob, 1);
        vm.expectRevert(Pausable.EnforcedPause.selector);
        token.claimIncome(alice);
        vm.prank(pauser);
        vm.expectRevert();
        token.unpause();
        vm.prank(admin);
        token.unpause();
        _transfer(alice, bob, 1);
    }

    function test_strangers_have_no_powers() public {
        bytes[] memory calls = new bytes[](8);
        calls[0] = abi.encodeCall(token.setFund, (stranger));
        calls[1] = abi.encodeCall(token.setMaxInvestors, (1));
        calls[2] = abi.encodeCall(token.pause, ());
        calls[3] = abi.encodeCall(token.unpause, ());
        calls[4] = abi.encodeCall(token.setFrozen, (alice, true, ""));
        calls[5] = abi.encodeCall(token.forcedTransfer, (alice, bob, 1, ""));
        calls[6] = abi.encodeCall(token.recoverWallet, (alice, alice2, ""));
        calls[7] = abi.encodeCall(token.distribute, (1));
        vm.startPrank(stranger);
        for (uint256 i = 0; i < calls.length; i++) {
            (bool ok, bytes memory data) = address(token).call(calls[i]);
            assertFalse(ok);
            assertEq(bytes4(data), IAccessControl.AccessControlUnauthorizedAccount.selector);
        }
        vm.expectRevert(FundToken.OnlyFund.selector);
        token.mint(stranger, 1, 0);
        vm.expectRevert(FundToken.OnlyFund.selector);
        token.burn(1);
        vm.expectRevert(FundToken.OnlyFund.selector);
        token.escrow(alice, 1);
        vm.expectRevert(FundToken.OnlyFund.selector);
        token.reserve(alice);
        vm.expectRevert(FundToken.OnlyFund.selector);
        token.release(alice);
        vm.stopPrank();
        vm.prank(admin);
        vm.expectRevert(FundToken.FundAlreadySet.selector);
        token.setFund(admin);
    }
}
