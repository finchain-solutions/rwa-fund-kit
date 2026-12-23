// SPDX-License-Identifier: MIT
pragma solidity 0.8.39;

import {
    AccessControlDefaultAdminRules
} from "@openzeppelin/contracts/access/extensions/AccessControlDefaultAdminRules.sol";

/// @title Who may hold the fund's shares
/// @notice Stores the result of KYC checks, never personal data: an opaque investor id, a country and an expiry date.
/// One investor can have several wallets. Limits are counted per investor, not per wallet.
contract InvestorRegistry is AccessControlDefaultAdminRules {
    /// @notice Runs KYC and records the result.
    bytes32 public constant REGISTRAR_ROLE = keccak256("REGISTRAR_ROLE");

    struct Investor {
        uint16 country; // ISO 3166-1 numeric
        uint64 validUntil; // the KYC check must be renewed by then
    }

    mapping(bytes32 investorId => Investor) public investors;
    mapping(address wallet => bytes32 investorId) public investorOf;
    mapping(uint16 country => bool) public countryBlocked;

    event InvestorSet(bytes32 indexed investorId, uint16 country, uint64 validUntil);
    event WalletLinked(address indexed wallet, bytes32 indexed investorId);
    event CountryBlocked(uint16 indexed country, bool blocked);

    error InvalidInvestor();
    error WalletAlreadyLinked(address wallet);

    constructor(address admin, uint48 adminDelay) AccessControlDefaultAdminRules(adminDelay, admin) {}

    /// @notice Record or renew a KYC result. Set validUntil to the past to revoke.
    function setInvestor(bytes32 investorId, uint16 country, uint64 validUntil) external onlyRole(REGISTRAR_ROLE) {
        if (investorId == 0 || country == 0) revert InvalidInvestor();
        investors[investorId] = Investor(country, validUntil);
        emit InvestorSet(investorId, country, validUntil);
    }

    /// @notice A link is permanent, because share counts per investor depend on it. Freeze a lost wallet in the token.
    function linkWallet(address wallet, bytes32 investorId) external onlyRole(REGISTRAR_ROLE) {
        if (wallet == address(0) || investors[investorId].country == 0) revert InvalidInvestor();
        if (investorOf[wallet] != 0) revert WalletAlreadyLinked(wallet);
        investorOf[wallet] = investorId;
        emit WalletLinked(wallet, investorId);
    }

    function setCountryBlocked(uint16 country, bool blocked) external onlyRole(REGISTRAR_ROLE) {
        countryBlocked[country] = blocked;
        emit CountryBlocked(country, blocked);
    }

    /// @notice True if the wallet belongs to an investor with a valid KYC check in a permitted country.
    function isEligible(address wallet) external view returns (bool) {
        Investor memory i = investors[investorOf[wallet]];
        return i.validUntil > block.timestamp && !countryBlocked[i.country];
    }
}
