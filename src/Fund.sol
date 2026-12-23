// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {
    AccessControlDefaultAdminRules
} from "@openzeppelin/contracts/access/extensions/AccessControlDefaultAdminRules.sol";
import {IERC20} from "@openzeppelin/contracts/token/ERC20/IERC20.sol";
import {SafeERC20} from "@openzeppelin/contracts/token/ERC20/utils/SafeERC20.sol";
import {ReentrancyGuard} from "@openzeppelin/contracts/utils/ReentrancyGuard.sol";
import {Math} from "@openzeppelin/contracts/utils/math/Math.sol";
import {FundToken} from "./FundToken.sol";

/// @title Subscriptions and redemptions at net asset value
/// @notice Investors send requests during an open period. After it closes, one person proposes the price and another
/// settles the period at that price. Nobody knows the price when they place a request (forward pricing).
///
///   open -> closed -> settled      investors claim shares or money
///                  -> expired      not settled in time: investors take their money and shares back
contract Fund is AccessControlDefaultAdminRules, ReentrancyGuard {
    using SafeERC20 for IERC20;

    /// @notice Proposes the net asset value per share, for example the fund administrator.
    bytes32 public constant VALUER_ROLE = keccak256("VALUER_ROLE");
    /// @notice Closes and settles periods. Must be a different account from the one that proposed the price.
    bytes32 public constant OPERATOR_ROLE = keccak256("OPERATOR_ROLE");
    /// @notice Moves requests of a lost wallet to another wallet of the same investor.
    bytes32 public constant TRANSFER_AGENT_ROLE = keccak256("TRANSFER_AGENT_ROLE");

    uint256 public constant SHARE = 1e18;
    uint256 public constant BPS = 10_000;

    struct Period {
        uint256 assetsIn; // money waiting to become shares
        uint256 sharesIn; // shares waiting to become money
        uint256 price; // currency units for one whole share
        address proposer;
        uint64 deadline; // zero while open
        uint64 settledAt; // zero until settled
    }

    FundToken public immutable token;
    IERC20 public immutable currency;
    /// @notice Time to settle a closed period. After that investors can take everything back.
    uint64 public immutable settlementWindow;

    /// @notice Receives subscriptions and pays redemptions. It must approve this contract for the currency.
    address public treasury;
    uint256 public minSubscription;
    /// @notice The largest price change between two periods, in basis points. Catches typing mistakes and theft.
    uint256 public maxMoveBps;
    uint256 public lastPrice;
    uint256 public current = 1;

    mapping(uint256 period => Period) public periods;
    mapping(uint256 period => mapping(address wallet => uint256)) public subscriptions;
    mapping(uint256 period => mapping(address wallet => uint256)) public redemptions;

    event TreasurySet(address indexed treasury);
    event LimitsSet(uint256 minSubscription, uint256 maxMoveBps);
    event SubscriptionRequested(uint256 indexed period, address indexed wallet, uint256 assets);
    event RedemptionRequested(uint256 indexed period, address indexed wallet, uint256 shares);
    event RequestReturned(uint256 indexed period, address indexed wallet, uint256 assets, uint256 shares);
    event RequestMoved(uint256 indexed period, address indexed oldWallet, address indexed newWallet);
    event PeriodClosed(uint256 indexed period, uint256 assetsIn, uint256 sharesIn, uint256 deadline);
    event PriceProposed(uint256 indexed period, uint256 price, address indexed proposer);
    event PeriodSettled(uint256 indexed period, uint256 price, uint256 paidIn, uint256 paidOut);
    event SharesClaimed(uint256 indexed period, address indexed wallet, uint256 shares);
    event MoneyClaimed(uint256 indexed period, address indexed wallet, uint256 assets);

    error InvalidSetting();
    error Paused();
    error BelowMinimum();
    error NothingToDo();
    error PeriodNotSettled();
    error PeriodNotOpen();
    error PreviousPeriodUnfinished();
    error NotWaitingForPrice();
    error PriceMoveTooLarge();
    error PriceNotAsProposed();
    error SamePersonProposedAndSettled();
    error DifferentInvestor();

    modifier whenNotPaused() {
        if (token.paused()) revert Paused();
        _;
    }

    constructor(
        FundToken token_,
        address treasury_,
        uint256 firstPrice,
        uint256 minSubscription_,
        uint256 maxMoveBps_,
        uint64 settlementWindow_,
        address admin,
        uint48 adminDelay
    ) AccessControlDefaultAdminRules(adminDelay, admin) {
        if (firstPrice == 0 || settlementWindow_ == 0) revert InvalidSetting();
        token = token_;
        currency = token_.currency();
        lastPrice = firstPrice;
        settlementWindow = settlementWindow_;
        _setTreasury(treasury_);
        _setLimits(minSubscription_, maxMoveBps_);
    }

    // ---------------------------------------------------------------------------------------------- administration

    function setTreasury(address treasury_) external onlyRole(DEFAULT_ADMIN_ROLE) {
        _setTreasury(treasury_);
    }

    function setLimits(uint256 minSubscription_, uint256 maxMoveBps_) external onlyRole(DEFAULT_ADMIN_ROLE) {
        _setLimits(minSubscription_, maxMoveBps_);
    }

    function _setTreasury(address treasury_) private {
        if (treasury_ == address(0) || treasury_ == address(this)) revert InvalidSetting();
        treasury = treasury_;
        emit TreasurySet(treasury_);
    }

    function _setLimits(uint256 minSubscription_, uint256 maxMoveBps_) private {
        if (minSubscription_ == 0 || maxMoveBps_ == 0 || maxMoveBps_ >= BPS) revert InvalidSetting();
        minSubscription = minSubscription_;
        maxMoveBps = maxMoveBps_;
        emit LimitsSet(minSubscription_, maxMoveBps_);
    }

    // --------------------------------------------------------------------------------------------------- investors

    /// @notice Ask to buy shares for `assets` at the price of the current period.
    function requestSubscription(uint256 assets) external nonReentrant whenNotPaused {
        if (assets < minSubscription) revert BelowMinimum();
        token.requireGoodStanding(msg.sender);
        uint256 id = current;
        bool first = subscriptions[id][msg.sender] == 0;
        subscriptions[id][msg.sender] += assets;
        periods[id].assetsIn += assets;
        emit SubscriptionRequested(id, msg.sender, assets);
        if (first) token.reserve(msg.sender);
        currency.safeTransferFrom(msg.sender, address(this), assets);
    }

    /// @notice Ask to sell shares at the price of the current period.
    function requestRedemption(uint256 shares) external nonReentrant whenNotPaused {
        if (shares == 0) revert NothingToDo();
        uint256 id = current;
        bool first = redemptions[id][msg.sender] == 0;
        redemptions[id][msg.sender] += shares;
        periods[id].sharesIn += shares;
        emit RedemptionRequested(id, msg.sender, shares);
        if (first) token.reserve(msg.sender);
        token.escrow(msg.sender, shares);
    }

    /// @notice Take back everything requested in a period that is still open, or that was not settled in time.
    /// Works during a pause, so a pause cannot trap money.
    function takeBack(uint256 id) external nonReentrant {
        Period storage p = periods[id];
        if (id != current && !_expired(p)) revert PeriodNotOpen();
        uint256 assets = subscriptions[id][msg.sender];
        uint256 shares = redemptions[id][msg.sender];
        if (assets == 0 && shares == 0) revert NothingToDo();
        if (assets != 0) {
            // A frozen wallet may be under sanctions: its money waits here.
            if (token.frozen(msg.sender)) revert FundToken.WalletIsFrozen(msg.sender);
            subscriptions[id][msg.sender] = 0;
            p.assetsIn -= assets;
        }
        if (shares != 0) {
            redemptions[id][msg.sender] = 0;
            p.sharesIn -= shares;
        }
        emit RequestReturned(id, msg.sender, assets, shares);
        if (shares != 0) {
            IERC20(address(token)).safeTransfer(msg.sender, shares);
            token.release(msg.sender);
        }
        if (assets != 0) {
            token.release(msg.sender);
            currency.safeTransfer(msg.sender, assets);
        }
    }

    /// @notice Deliver shares and money from a settled period. Anyone can call it, for example the operator for
    /// everyone. Both only ever go to the investor's own wallet.
    function claim(uint256 id, address wallet) external nonReentrant whenNotPaused {
        Period storage p = periods[id];
        if (p.settledAt == 0) revert PeriodNotSettled();
        uint256 assetsIn = subscriptions[id][wallet];
        uint256 sharesIn = redemptions[id][wallet];
        if (assetsIn == 0 && sharesIn == 0) revert NothingToDo();
        token.requireGoodStanding(wallet);
        subscriptions[id][wallet] = 0;
        redemptions[id][wallet] = 0;
        if (assetsIn != 0) {
            uint256 shares = Math.mulDiv(assetsIn, SHARE, p.price);
            emit SharesClaimed(id, wallet, shares);
            token.mint(wallet, shares, p.settledAt);
            token.release(wallet);
        }
        if (sharesIn != 0) {
            uint256 assets = Math.mulDiv(sharesIn, p.price, SHARE);
            emit MoneyClaimed(id, wallet, assets);
            token.release(wallet);
            currency.safeTransfer(wallet, assets);
        }
    }

    // -------------------------------------------------------------------------------------------------- operations

    /// @notice Stop taking requests for the current period and open the next one.
    function closePeriod() external onlyRole(OPERATOR_ROLE) whenNotPaused {
        uint256 id = current;
        if (id > 1) {
            Period storage before = periods[id - 1];
            if (before.settledAt == 0 && !_expired(before)) revert PreviousPeriodUnfinished();
        }
        Period storage p = periods[id];
        p.deadline = uint64(block.timestamp) + settlementWindow;
        current = id + 1;
        emit PeriodClosed(id, p.assetsIn, p.sharesIn, p.deadline);
    }

    /// @notice Propose the price per share for a closed period. Can be corrected until it is settled.
    function proposePrice(uint256 id, uint256 price) external onlyRole(VALUER_ROLE) {
        Period storage p = periods[id];
        if (p.deadline == 0 || p.settledAt != 0 || _expired(p)) revert NotWaitingForPrice();
        uint256 last = lastPrice;
        uint256 move = price > last ? price - last : last - price;
        if (price == 0 || move > Math.mulDiv(last, maxMoveBps, BPS)) revert PriceMoveTooLarge();
        p.price = price;
        p.proposer = msg.sender;
        emit PriceProposed(id, price, msg.sender);
    }

    /// @notice Settle a period in one step. `price` repeats the proposal, so a last-minute change cannot slip through.
    /// New money pays the redemptions first; the treasury receives the rest or covers the difference.
    function settle(uint256 id, uint256 price) external onlyRole(OPERATOR_ROLE) nonReentrant whenNotPaused {
        Period storage p = periods[id];
        if (p.deadline == 0 || p.settledAt != 0 || _expired(p)) revert NotWaitingForPrice();
        if (price == 0 || p.price != price) revert PriceNotAsProposed();
        if (p.proposer == msg.sender) revert SamePersonProposedAndSettled();
        p.settledAt = uint64(block.timestamp);
        lastPrice = price;
        uint256 paidIn = p.assetsIn;
        uint256 paidOut = Math.mulDiv(p.sharesIn, price, SHARE);
        emit PeriodSettled(id, price, paidIn, paidOut);
        if (p.sharesIn != 0) token.burn(p.sharesIn);
        if (paidIn > paidOut) currency.safeTransfer(treasury, paidIn - paidOut);
        // The treasury is set by the admin and approves this contract for exactly this purpose.
        // slither-disable-next-line arbitrary-send-erc20
        else if (paidOut > paidIn) currency.safeTransferFrom(treasury, address(this), paidOut - paidIn);
    }

    /// @notice Move the requests of a lost wallet to another wallet of the same investor.
    function moveRequest(uint256 id, address oldWallet, address newWallet) external onlyRole(TRANSFER_AGENT_ROLE) {
        bytes32 investor = token.registry().investorOf(oldWallet);
        if (investor == 0 || oldWallet == newWallet || investor != token.registry().investorOf(newWallet)) {
            revert DifferentInvestor();
        }
        emit RequestMoved(id, oldWallet, newWallet);
        _move(subscriptions[id], oldWallet, newWallet);
        _move(redemptions[id], oldWallet, newWallet);
    }

    function _move(mapping(address => uint256) storage requests, address oldWallet, address newWallet) private {
        uint256 amount = requests[oldWallet];
        if (amount == 0) return;
        bool merged = requests[newWallet] != 0;
        requests[oldWallet] = 0;
        requests[newWallet] += amount;
        if (merged) token.release(oldWallet); // two requests became one
    }

    function _expired(Period storage p) private view returns (bool) {
        return p.deadline != 0 && p.settledAt == 0 && block.timestamp > p.deadline;
    }
}
