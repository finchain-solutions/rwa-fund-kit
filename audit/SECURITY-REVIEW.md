# Internal security review

**This is a review by the authors, not an independent audit.** Scope: `src/InvestorRegistry.sol`,
`src/FundToken.sol`, `src/Fund.sol`. Solidity 0.8.39, OpenZeppelin Contracts 5.6.1.

## Method

- Manual review of every external function: who can call it, in which state, and what it leaves behind.
- 44 tests: unit, two fuzz tests (1,000 runs each) and four invariants (256 runs of 100 random calls each) in which
  an unexpected revert counts as a failure.
- Slither 0.11.6: no open findings with the settings in `slither.config.json`, which skip the `timestamp` and
  `reentrancy-benign` detectors.
- Mutation checks: 20 bugs put into the contracts by hand, one at a time. The tests first caught 18. The other two
  showed gaps in the tests, which were closed; now all 20 are caught.

## Found and fixed during development

| Finding | Fix |
|---|---|
| Slither: requests called the token before all state was written | All state is written first. The functions also have a reentrancy guard |
| The tests did not notice if a redemption taken back stayed in the period's total | New test; invariant runs now start with holders past their lock-up |
| The tests did not notice if redemption money was paid to a frozen wallet | New test |

## Accepted risks

| Risk | Why, and what to do |
|---|---|
| **The price comes from people.** A valuer and an operator who work together can set a wrong price within the limit, every period | Use separate companies for the two roles and publish the valuation |
| **The admin has full power over roles, treasury and limits** | Use a multisig with a timelock. Handover of the admin role has a delay |
| **The transfer agent can move anyone's shares** | Usual for regulated securities. Use a multisig; every action has a public event |
| Income paid between settlement and claim does not reach shares that are not claimed yet | The operator should claim for everyone right after settlement, before paying income |
| A new subscription locks all shares of that investor again | Chosen for simplicity. Separate lots would need more code |
| An investor who loses eligibility after settlement waits for shares or money until it is restored | Intended: sanctions and expired KYC must stop payments |
| A frozen wallet cannot take back a subscription | Intended, for the same reason. The transfer agent can move requests to another wallet of the investor |
| A pause longer than the settlement window makes the closed period expire | Investors take everything back and nothing is lost |
| Rounding leaves tiny amounts in the contracts | Less than one unit of the currency per claim, always in favour of the fund |
| Wallet links are permanent | Counting per investor depends on it. Freeze a wallet that is no longer used |

## Not covered

Formal verification, economic modelling, the legal structure, key management, the KYC provider and the custodian.
