// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {
    AccessControlDefaultAdminRules
} from "@openzeppelin/contracts/access/extensions/AccessControlDefaultAdminRules.sol";
import {ERC20} from "@openzeppelin/contracts/token/ERC20/ERC20.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {Pausable} from "@openzeppelin/contracts/utils/Pausable.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {InvestorRegistry} from "./InvestorRegistry.sol";

/// @title Permissioned share of a tokenised fund
/// @notice An ERC-20 that only eligible investors can hold. It enforces a lock-up and a cap on the number of
/// investors, lets the transfer agent freeze wallets and correct ownership, and pays income to holders.
contract FundToken is ERC20, Pausable, AccessControlDefaultAdminRules {
    using SafeERC20 for IERC20;

    /// @notice Freezes wallets, forces transfers and recovers lost wallets. Give it to a multisig.
    bytes32 public constant TRANSFER_AGENT_ROLE = keccak256("TRANSFER_AGENT_ROLE");
    /// @notice Can pause. Only the admin can unpause.
    bytes32 public constant PAUSER_ROLE = keccak256("PAUSER_ROLE");
    /// @notice Pays income to the holders.
    bytes32 public constant DISTRIBUTOR_ROLE = keccak256("DISTRIBUTOR_ROLE");

    uint256 private constant PRECISION = 2 ** 128;

    InvestorRegistry public immutable registry;
    /// @notice The currency of income payments, for example USDC.
    IERC20 public immutable currency;
    /// @notice Time after a subscription during which the investor cannot transfer or redeem.
    uint64 public immutable lockup;

    /// @notice The Fund contract: the only minter and burner.
    address public fund;
    uint256 public maxInvestors;
    uint256 public investorCount;

    mapping(address wallet => bool) public frozen;
    mapping(bytes32 investorId => uint256) public sharesOf;
    mapping(bytes32 investorId => uint256) public reservations;
    mapping(bytes32 investorId => uint256) public lockedUntil;

    uint256 public incomePerShare; // scaled by PRECISION
    mapping(address wallet => uint256) private _incomePaid;
    mapping(address wallet => uint256) private _incomeOwed;

    event FundSet(address indexed fund);
    event MaxInvestorsSet(uint256 maxInvestors);
    event WalletFrozen(address indexed wallet, bool frozen, bytes32 reason);
    event ForcedTransfer(address indexed from, address indexed to, uint256 shares, bytes32 reason);
    event WalletRecovered(address indexed oldWallet, address indexed newWallet, uint256 shares, bytes32 reason);
    event IncomeDistributed(uint256 amount, uint256 shares);
    event IncomePaid(address indexed wallet, uint256 amount);

    error OnlyFund();
    error FundAlreadySet();
    error NotEligible(address wallet);
    error WalletIsFrozen(address wallet);
    error LockedUntil(uint256 time);
    error TooManyInvestors();
    error UseTheFundContract();
    error DifferentInvestor();
    error NothingToDistribute();
    error InvalidAddress();

    modifier onlyFund() {
        if (msg.sender != fund) revert OnlyFund();
        _;
    }

    constructor(
        string memory name_,
        string memory symbol_,
        InvestorRegistry registry_,
        IERC20 currency_,
        uint64 lockup_,
        uint256 maxInvestors_,
        address admin,
        uint48 adminDelay
    ) ERC20(name_, symbol_) AccessControlDefaultAdminRules(adminDelay, admin) {
        if (address(registry_) == address(0) || address(currency_) == address(0)) {
            revert InvalidAddress();
        }
        registry = registry_;
        currency = currency_;
        lockup = lockup_;
        maxInvestors = maxInvestors_;
        emit MaxInvestorsSet(maxInvestors_);
    }

    // ---------------------------------------------------------------------------------------------- administration

    /// @notice Connect the Fund contract. Possible once.
    function setFund(address fund_) external onlyRole(DEFAULT_ADMIN_ROLE) {
        if (fund != address(0)) revert FundAlreadySet();
        if (fund_ == address(0)) revert InvalidAddress();
        fund = fund_;
        emit FundSet(fund_);
    }

    /// @notice A lower cap keeps existing investors and stops new ones.
    function setMaxInvestors(uint256 max) external onlyRole(DEFAULT_ADMIN_ROLE) {
        maxInvestors = max;
        emit MaxInvestorsSet(max);
    }

    function pause() external onlyRole(PAUSER_ROLE) {
        _pause();
    }

    function unpause() external onlyRole(DEFAULT_ADMIN_ROLE) {
        _unpause();
    }

    // ---------------------------------------------------------------------------------------------- transfer agent

    function setFrozen(address wallet, bool frozen_, bytes32 reason) external onlyRole(TRANSFER_AGENT_ROLE) {
        _setFrozen(wallet, frozen_, reason);
    }

    /// @notice Move shares without the holder's consent, for example after a court order. The receiver must be eligible.
    /// Works during a pause, on frozen wallets and inside the lock-up. Income earned so far stays with the old holder.
    function forcedTransfer(address from, address to, uint256 shares, bytes32 reason)
        external
        onlyRole(TRANSFER_AGENT_ROLE)
    {
        if (from == fund || from == address(0)) revert UseTheFundContract();
        _requireGoodStanding(to);
        _record(from, to, shares);
        emit ForcedTransfer(from, to, shares, reason);
    }

    /// @notice Move everything from a lost wallet to another wallet of the same investor and freeze the old one.
    function recoverWallet(address oldWallet, address newWallet, bytes32 reason)
        external
        onlyRole(TRANSFER_AGENT_ROLE)
    {
        bytes32 id = registry.investorOf(oldWallet);
        if (id == 0 || oldWallet == newWallet || id != registry.investorOf(newWallet)) revert DifferentInvestor();
        if (frozen[newWallet]) revert WalletIsFrozen(newWallet);
        uint256 shares = balanceOf(oldWallet);
        _record(oldWallet, newWallet, shares);
        _incomeOwed[newWallet] += _incomeOwed[oldWallet];
        _incomeOwed[oldWallet] = 0;
        _setFrozen(oldWallet, true, reason);
        emit WalletRecovered(oldWallet, newWallet, shares, reason);
    }

    function _setFrozen(address wallet, bool frozen_, bytes32 reason) private {
        frozen[wallet] = frozen_;
        emit WalletFrozen(wallet, frozen_, reason);
    }

    // ------------------------------------------------------------------------------------------------------ income

    /// @notice Pay income to everyone who holds shares now. Shares waiting for redemption in the Fund do not earn.
    function distribute(uint256 amount) external onlyRole(DISTRIBUTOR_ROLE) {
        uint256 shares = totalSupply() - balanceOf(fund);
        if (amount == 0 || shares == 0) revert NothingToDistribute();
        incomePerShare += Math.mulDiv(amount, PRECISION, shares);
        emit IncomeDistributed(amount, shares);
        currency.safeTransferFrom(msg.sender, address(this), amount);
    }

    function incomeOf(address wallet) public view returns (uint256) {
        if (wallet == fund) return 0;
        return _incomeOwed[wallet] + Math.mulDiv(balanceOf(wallet), incomePerShare - _incomePaid[wallet], PRECISION);
    }

    /// @notice Send a holder their income. Anyone can call it; the money only goes to the holder.
    function claimIncome(address wallet) external whenNotPaused returns (uint256 amount) {
        _requireGoodStanding(wallet);
        _settleIncome(wallet);
        amount = _incomeOwed[wallet];
        _incomeOwed[wallet] = 0;
        emit IncomePaid(wallet, amount);
        currency.safeTransfer(wallet, amount);
    }

    function _settleIncome(address wallet) private {
        _incomeOwed[wallet] = incomeOf(wallet);
        _incomePaid[wallet] = incomePerShare;
    }

    // ------------------------------------------------------------------------------------------- used by the Fund

    /// @notice Issue shares for a settled subscription. The lock-up counts from the settlement.
    function mint(address to, uint256 shares, uint256 settledAt) external onlyFund {
        bytes32 id = registry.investorOf(to);
        lockedUntil[id] = Math.max(lockedUntil[id], settledAt + lockup);
        _mint(to, shares);
    }

    /// @notice Burn redeemed shares that the Fund holds.
    function burn(uint256 shares) external onlyFund {
        _burn(fund, shares);
    }

    /// @notice Take shares from the holder who asked the Fund for a redemption.
    function escrow(address from, uint256 shares) external onlyFund {
        _transfer(from, fund, shares);
    }

    /// @notice Keep a place under the investor cap while a request is open, so that paid shares can always be issued.
    function reserve(address wallet) external onlyFund {
        bytes32 id = registry.investorOf(wallet);
        if (sharesOf[id] == 0 && reservations[id] == 0) _addInvestor();
        reservations[id] += 1;
    }

    function release(address wallet) external onlyFund {
        bytes32 id = registry.investorOf(wallet);
        reservations[id] -= 1;
        if (sharesOf[id] == 0 && reservations[id] == 0) investorCount -= 1;
    }

    // ------------------------------------------------------------------------------------------------------- rules

    /// @notice Revert unless the wallet is eligible and not frozen.
    function requireGoodStanding(address wallet) external view {
        _requireGoodStanding(wallet);
    }

    function _requireGoodStanding(address wallet) private view {
        if (frozen[wallet]) revert WalletIsFrozen(wallet);
        if (!registry.isEligible(wallet)) revert NotEligible(wallet);
    }

    function _update(address from, address to, uint256 shares) internal override {
        // The Fund can always burn what it holds and give escrowed shares back to their owner.
        if (from != fund || from == address(0)) {
            _requireNotPaused();
            if (from != address(0)) {
                _requireGoodStanding(from);
                uint256 until = lockedUntil[registry.investorOf(from)];
                if (block.timestamp < until) revert LockedUntil(until);
            }
            if (to != fund) _requireGoodStanding(to);
            else if (msg.sender != fund) revert UseTheFundContract(); // shares sent there directly would be lost
        }
        _record(from, to, shares);
    }

    /// @dev Moves shares and keeps income and the number of investors right. Contains no permission checks.
    function _record(address from, address to, uint256 shares) private {
        if (_isInvestor(from)) _settleIncome(from);
        if (_isInvestor(to)) _settleIncome(to);
        super._update(from, to, shares); // reverts if the balance is too low
        if (shares == 0) return;
        bytes32 fromId = _isInvestor(from) ? registry.investorOf(from) : bytes32(0);
        bytes32 toId = _isInvestor(to) ? registry.investorOf(to) : bytes32(0);
        if (fromId == toId) return;
        if (fromId != 0) {
            sharesOf[fromId] -= shares;
            if (sharesOf[fromId] == 0 && reservations[fromId] == 0) investorCount -= 1;
        }
        if (toId != 0) {
            if (sharesOf[toId] == 0 && reservations[toId] == 0) _addInvestor();
            sharesOf[toId] += shares;
        }
    }

    function _isInvestor(address account) private view returns (bool) {
        return account != address(0) && account != fund;
    }

    function _addInvestor() private {
        if (investorCount >= maxInvestors) revert TooManyInvestors();
        investorCount += 1;
    }
}
