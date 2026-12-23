# rwa-fund-kit

Smart contracts for a tokenised fund: a permissioned share token, subscriptions and redemptions in USDC at net asset
value, and income payments to holders.

For asset managers, tokenisation platforms and fintech companies that put funds, credit or real estate on chain.

[![tests](https://github.com/finchain-solutions/rwa-fund-kit/actions/workflows/tests.yml/badge.svg)](https://github.com/finchain-solutions/rwa-fund-kit/actions/workflows/tests.yml)

```
 investor ── USDC ──► Fund ──► treasury / custodian          InvestorRegistry
    ▲                  │  period closes, price is set,              │ who is eligible
    │                  ▼  a second person settles                   ▼
    └── shares ◄── FundToken ◄── checks every transfer ─────────────┘
           └── income in USDC
```

| Contract | Job |
|---|---|
| [`InvestorRegistry`](src/InvestorRegistry.sol) | Results of KYC checks: an opaque investor id, country, expiry date. No personal data |
| [`FundToken`](src/FundToken.sol) | ERC-20 share that only eligible investors can hold. Lock-up, investor cap, freeze, forced transfer, wallet recovery, income |
| [`Fund`](src/Fund.sol) | Collects requests per period and settles them at one price |

## How a period works

1. **Open.** Investors request subscriptions (USDC) and redemptions (shares). They can take a request back.
2. **Closed.** No more requests. The next period opens at once.
3. **Price.** The valuer proposes the net asset value per share. A large jump from the last price is refused.
4. **Settled.** A different person settles by repeating the same price. New money pays redemptions first; the treasury
   receives the rest or covers the difference. It happens completely or not at all.
5. **Claimed.** Shares and money are delivered. Anyone can trigger it, so the operator can do it for everybody.

If a closed period is not settled in time, investors take their money and shares back. A pause does not block that.

## What it enforces

| Rule | How it works |
|---|---|
| Eligibility | Sender and receiver need a valid KYC result in a permitted country |
| Forward pricing | Requests are placed before the price is known, so nobody can trade on an old price |
| Two people for a price | The proposer cannot settle, even with both roles |
| Investor cap | Counts investors, not wallets. A paid subscription keeps its place |
| Lock-up | Counts per investor, so a second wallet does not avoid it |
| Income | Split by shares held at the moment of payment. Shares waiting for redemption do not earn |
| Lost wallet | The transfer agent moves shares, income and open requests to another wallet of the same investor |
| Court order | Freeze and forced transfer, each with a public event and a reason code |
| Rounding | Always in favour of the fund, never of the investor |

## Quick start

You need [Foundry](https://getfoundry.sh) and Node.js.

```bash
git clone https://github.com/finchain-solutions/rwa-fund-kit && cd rwa-fund-kit
npm ci
git clone --depth 1 --branch v1.9.7 https://github.com/foundry-rs/forge-std lib/forge-std
forge test
```

Deploy to a testnet with [`script/Deploy.s.sol`](script/Deploy.s.sol):

```bash
ADMIN=0x... CURRENCY=0x... TREASURY=0x... forge script script/Deploy.s.sol --rpc-url $RPC_URL --broadcast --account deployer
```

Then the admin calls `token.setFund(fund)` and grants the roles, and the treasury approves the Fund for the currency.

## Roles

| Role | Can do | Give it to |
|---|---|---|
| Default admin | Grant roles, set the treasury and limits, unpause. Handover has a delay | Multisig with a timelock |
| Registrar | Record KYC results, block countries | KYC service |
| Transfer agent | Freeze, force transfers, recover wallets | Multisig |
| Valuer | Propose a price | Fund administrator |
| Operator | Close and settle periods | Operations team, not the valuer |
| Distributor | Pay income | Treasury |
| Pauser | Pause | On-call engineer or monitoring bot |

## Security

44 tests: unit tests for every rule, two fuzz tests, and four invariants over random sequences of all actions
(256 runs of 100 calls each):

- the Fund always holds enough for every open request and unclaimed redemption;
- the token always holds enough for all income, and never owes more than was paid in;
- shares and investors are counted correctly and the cap holds;
- every reserved place belongs to exactly one request.

CI also runs [Slither](https://github.com/crytic/slither). Our own review, accepted risks and mutation checks are in
[audit/SECURITY-REVIEW.md](audit/SECURITY-REVIEW.md).

**There has been no independent audit and the contracts are not deployed anywhere.** Get an audit before real money
goes in.

## Before production

- **Legal structure first.** Fund shares are securities in most countries. The offering, licences and investor rules
  need a lawyer. Nothing here is legal advice.
- The price comes from people. The contracts limit mistakes, but cannot know what the assets are worth.
- Not ERC-3643 compatible: it has the same kind of controls with a smaller interface. If a platform or custodian
  requires that standard, use an implementation such as [T-REX](https://github.com/TokenySolutions/T-REX).
- Fees, redemption gates, several share classes and several currencies are not included.
- The contracts cannot be upgraded. A new version means a new token and a migration.
- Use a plain ERC-20 such as USDC. Tokens that charge a fee on transfer or change balances are not supported.

## Related

- [stablecoin-escrow](https://github.com/finchain-solutions/stablecoin-escrow) · USDC/USDT escrow with arbitration
- [withdrawal-guard](https://github.com/finchain-solutions/withdrawal-guard) · policy engine in front of a transaction signer
- [payout-ledger](https://github.com/finchain-solutions/payout-ledger) · double-entry ledger and payouts

## Built by FinChain Solutions

Payments, fintech, blockchain and tokenisation engineering: [finchain-solutions.com](https://finchain-solutions.com)

MIT licensed.
