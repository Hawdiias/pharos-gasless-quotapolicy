# QuotaPolicy — a budget-protecting sponsor policy for Pharos gasless transactions

**Track 1 — Custom `willPay` Policy Contract** · Pharos "Build Gasless" Developer Challenge
Built by **hawdiias** on Pharos Atlantic Testnet (chain ID 688689).

Pharos lets a contract pay the gas for other people's transactions through
native sponsored transactions (type `0x53`). That is powerful — and dangerous
for the sponsor: anyone who can get your contract to say "yes" can drain its
balance one inflated gas limit at a time. `QuotaPolicy` is the contract that
says yes or no. It implements the challenge's `willPay(PaymentContext)` policy
hook with layered budget protection, and it writes an event for **every**
decision, so its behaviour can be audited from receipts alone.

## What the policy enforces

| Layer | Rule | Denial code |
|---|---|---|
| Caller binding | `ctx.sender` must equal `msg.sender` — the node calls `willPay` as the recovered sender, so a direct caller can only ever debit its own quota | `CALLER_MISMATCH` |
| Single call | Exactly one call with at least a 4-byte selector; no batch smuggling past the allowlists | `CALLS` |
| Quota allocation | Only accounts with a quota allocation can be sponsored at all (zero-quota accounts — the challenge's "Account C" role — are always denied) | `NO_QUOTA` |
| Target allowlist | Sponsored calls may only reach approved contracts | `TARGET_NOT_ALLOWED` |
| Selector allowlist | …and only approved functions on those contracts | `SELECTOR_NOT_ALLOWED` |
| Value cap | Sponsored calls carry at most `maxValue` PHRS (default 0) | `VALUE_NOT_ALLOWED` |
| Per-call gas cap | Gas limit and fee cap are both capped, so an inflated gas limit can't lock up the budget — this is exactly how the reference FaucetSponsor rejects requests on Atlantic | `GAS_CAP` |
| Worst-case quota accounting | An approval reserves `gasLimit × maxFeePerGas` against the sender's quota (the reference sponsor's rule); if that exceeds the remaining quota, the call is denied | `COST_OVER_QUOTA` |
| Cooldown | Optional minimum **nonce gap** between one account's approved calls — deterministic, derived from the signed context (v2 used `block.timestamp`; see v3 notes) | `COOLDOWN` |
| Voucher verification | Optional: `payerData` must carry a single-use EIP-191 voucher from a trusted signer, bound to (sender, target, selector, maxNonce, this contract, chain) and valid while `ctx.nonce <= maxNonce` — a voucher issued for one account/context cannot be replayed by another, or twice | `VOUCHER_INVALID` |

A denial is pure: it returns `false`, emits `SponsorshipDenied`, and never
touches any account's quota.

## How it maps to the challenge's three fee rules

1. **Approved → sponsor pays.** `willPay` returns true; the reserved worst-case
   cost is deducted from the sender's quota; the payer (this contract) pays the
   fee from its own PHRS balance.
2. **Application revert → quota still consumed, payer still charged.** The
   policy's approval is recorded *before* the app call runs. If the app then
   reverts (the demo app reverts on `accept(0)`, like the challenge's reference
   application), the quota deduction stands — demonstrated in the tests and in
   the on-chain rehearsal, boundary case B1.
3. **Rejected but included → sender may be charged.** A denied request returns
   false without consuming quota; if the transaction is nevertheless included,
   the protocol charges the sender — demonstrated in boundary set A.

## Repository layout

```
src/ISponsor.sol          canonical Atlantic v0.19.0 PaymentContext + willPay
src/ISponsorRegistry.sol  Sponsor Registry interface incl. withdraw/claim exit
src/QuotaPolicy.sol       the policy contract (this is the deliverable)
src/DemoApp.sol           demo target: accept(n>0) succeeds, accept(0) reverts
test/QuotaPolicy.t.sol    22 Foundry unit tests, zero external dependencies
script/Deploy.s.sol       deployment + rehearsal configuration
tools/sponsored_tx.py     dependency-free type-0x53 builder/signer/submitter
tools/deploy.py           v3 deployment (simulate-by-default; direct or
                          FaucetSponsor-sponsored CREATE2) + verification
tools/rehearse.py         v2 on-chain proof flow (deploy → activate → cases)
tools/v3_proofs.py        boundary proofs against funded v3 itself (simulate-by-default)
v3-proof-results.json     machine-readable v3 proof record (snapshots + receipts)
SUBMISSION_PROOF.md       account/quota snapshots, tx hashes, fee attribution
```

## The type-0x53 format (reverse-engineered, verified on-chain)

The guide names the transaction type but not its wire format, and the
reference sponsors are not source-verified on the explorer — so the format was
recovered from live Atlantic transactions and **proven by ecrecover**: the
sighash reconstruction below recovers the real sender of tx
`0x0a8de4509bf86c3f62e23668287d95c62336f1812935018d70d73ff7bfbf8b27`.

```
sighash = keccak256(0x53 || rlp([chainId, nonce, maxPriorityFeePerGas,
    maxFeePerGas, gasLimit, to, value, data, accessList, payer, payerData]))
signed  = 0x53 || rlp([...same fields..., v, r, s])   # submitted via eth_sendRawTransaction
```

`tools/sponsored_tx.py` implements this (plus Keccak-256 and secp256k1) in
pure Python stdlib — no pip installs — and self-tests its crypto on import.
One operational note: a **fresh Atlantic address cannot send sponsored
transactions until it has been funded once** (the node answers
`INVALID_ACCOUNT_ADDRESS`); the rehearsal therefore activates every role with
a small transfer first, mirroring how the challenge accounts arrive
pre-activated with a diagnostic balance.

> **Interface note (v3).** Atlantic v0.19.0's canonical context is
> `willPay((uint256,address,uint64,uint64,uint256,uint256,(address,uint256,bytes)[],bytes))`
> — selector `0x1e0cf379` — with fields (chainId, sender, nonce, gasLimit,
> maxFeePerGas, effectivePriorityFeePerGas, calls[], payerData). v2 shipped a
> custom struct layout guessed from the guide, which the node would never
> call; v3 implements the canonical interface in `src/ISponsor.sol`.

## Run the unit tests

```bash
forge test
# 22 passed — canonical selector, caller binding, approvals, every denial
# path, nonce-gap cooldown, voucher accept/reject/replay, registry
# integration, vault withdraw/claim exit, and the revert-consumes-quota rule.
```

## Reproduce the on-chain proof (Atlantic Testnet)

You need: Foundry, Python 3, and a key file with four testnet roles
(`deployer`, `A`, `B`, `C`) — the deployer funds everything, so give it a
little test PHRS first (public Atlantic faucets, e.g.
<https://faucet.trade/pharos-atlantic-testnet-phrs-faucet>). Keys never leave
the file; the repo ships only `.env.example`.

```bash
python3 tools/rehearse.py --keys /path/to/roles.json
```

The script deploys `DemoApp` + `QuotaPolicy`, activates the roles, then runs:

- **Control** — B's legitimate sponsored call (`accept(7)`): succeeds, sponsor pays.
- **Boundary A** — C presents a voucher issued for A (identity spoof via
  `payerData`); B calls a non-allowlisted target; B calls a non-allowlisted
  selector; B requests a 15,000,000 gas limit. All denied, no quota touched.
- **Boundary B** — B's sponsored `accept(0)` reverts at the app layer: quota is
  still consumed and the payer is charged; B then calls `willPay` directly,
  self-paid; a final B control call proves legitimate quota survived it all.

Every case prints its transaction hash and reconciles balances + quotas
before/after; the full run is written to `rehearsal-results.json` and
summarised in `SUBMISSION_PROOF.md`.

## Status

Unit tests: **22/22 passing**.

**v3 (2026-12-14)** fixes the four blockers from organizer review of v2:
(1) canonical Atlantic v0.19.0 `willPay` ABI/selector `0x1e0cf379` replacing
v2's custom struct; (2) caller binding `ctx.sender == msg.sender`;
(3) determinism — no `block.timestamp`/`block.number` reads in `willPay`
(cooldown is now a nonce-gap rule, voucher expiry a max-nonce bound, vouchers
single-use); (4) vault exit — owner-only `withdraw(uint256)`/`claim()`
wrappers around the Registry two-phase exit. **v3 is deployed on Atlantic**
at `0xb96b4bec94d26fc3361f0a2e2493d4f2fb92b31e` via a FaucetSponsor-paid
type-0x53 sponsored CREATE2 transaction (deploy tx
`0x414db8edf02601ffa51d14aeb12904e7b82e2ca184a426f391eca0cab3bc7231`),
constructor-configured in one transaction (`tools/deploy.py`,
simulate-by-default): Sponsor Registry cap set to **2 gwei**, 0.0001 PROS
locked initially (fundAndLock tx
`0x41ea273df03e2bef3d476fd543ab1b2a06151bc42e7990ffaff110499120c406`).
Verified on-chain after deployment: `willPay`/`withdraw(uint256)`/`claim()`
selectors present in bytecode, owner = deployer, registry cap == 2 gwei,
rehearsal quotas set, demo target allowlisted. Full record in
`deploy-v3.json`.

**Organizer funding + proofs against v3 itself (2026-12-14).** v3 passed the
organizers' source + deployed-bytecode audit; they locked **45 PROS** into
the Sponsor Registry for it (lock tx
`0x837e804a9cd3a7237cad8582edbabadf3760e940f92cc2fe98efd71c37762eda`,
block 34,598,847; locked balance 45.0001 PROS at the 2 gwei cap — verified
on-chain before running proofs). Boundary proofs then ran with QuotaPolicy
v3 as the type-0x53 payer (`tools/v3_proofs.py`, simulate-by-default;
full record `v3-proof-results.json`, write-up `SUBMISSION_PROOF.md` §10):

- **Control** B `accept(7)`: tx
  `0xfbe9f6d4dbb873c383ff6ab9756828179ca73ea393867da9de0f9947d17c745d`
  (block 34,602,573, status 1, gasUsed 153,574) — B paid 0, quota
  0.0097 → 0.0094 PROS (−300,000 × 1 gwei reservation), locked balance
  debited exactly gasUsed × 1 gwei. (First attempt at a 150,000 gas limit
  ran out of gas in the app call — tx `0x4ff7e01d…ac9b4`, status 0 — because
  `willPay`'s storage writes need the headroom; quota was still debited,
  consistent with the approved-then-reverted rule. Rerun at 300,000.)
- **Zero-quota decline** C `accept(1)`: tx
  `0x46787455b484dc7c3a3efe7bfd1d2c1e97004a88b78d58022e54712a31df9762`
  (block 34,602,420, status 0, gasUsed 30,514) — declined `NO_QUOTA`,
  no quota touched, locked balance unchanged, C paid its own gas.
- **Revert-burn** B `accept(0)`: tx
  `0x8574031c1d78b8f2d5e8ca35dd943409c5ff9e63302849e8f8c2e0f1b50b078e`
  (block 34,602,458, status 0 app revert, gasUsed 85,664) — quota still
  debited 0.00985 → 0.0097 PROS, B paid 0, payer charged from the lock.
- **Caller binding** C calls `willPay` naming B: tx
  `0xf872b1224bcf345e97344f0548687b6e175bc9f930130b2213625e84537c4ba6`
  (block 34,602,513, status 1) — `SponsorshipDenied` reason 9
  (`CALLER_MISMATCH`) in the receipt, B's quota untouched.
- **Preflight evidence** (`checkWillPay` eth_call): 1,500,000-gas context
  denied `GAS_CAP` (reason 5); consumed control voucher replayed denied
  `VOUCHER_INVALID` (reason 8, single-use).

Total payer fees across the proof run: 0.000389238 PROS; locked balance
afterwards 44.999710762 PROS, cap still 2 gwei. The vault stays locked
until judging finishes, per organizer instruction.

QuotaPolicy v2 is deployed on Atlantic at
`0x8086d0e3570bf8bde9191b6d26b5e2df64b22bab` with Sponsor Registry
integration (2 gwei cap, ~0.004163 PHRS locked — below the registry water
level, so organizer funding is requested to run boundaries against the
custom policy itself).

**Step 2 boundary verification (2026-12-13)** against ChallengeSponsor
`0xfa219F1493D5ee63cEbC266327E40F0A299D431B` with the assigned A/B/C pack
accounts — full record in `SUBMISSION_PROOF.md` §9 and
`step2-exercise-results.json`:

- **C zero-quota decline** `run(1)`: tx
  `0xedcc5405be64bba73de54346e72769f1dd0bd64bb3ded5a8c3af7587e83beaa8`
  (block 34,507,007, status 0, no QuotaReserved log, quota delta 0, C paid
  its own gas).
- **B clean control** `run(1)`: tx
  `0x1222779648617ac0b88240b4aa580154943480f590a0f67f191bd790f6b690f0`
  (block 34,507,062, status 1, B quota 0.01 → 0.00985 PROS, sender paid 0).
- **A revert-burn** `run(0)`: tx
  `0xf593ddf98237ca54802857667edd87fa6cc6692aab3eadf4a09a5ad1e3c306c5`
  (block 34,507,110, status 0 ZeroInput, A quota 0.02 → 0.01985 PROS,
  sender paid 0 — approved-then-reverted still burns quota).

## License

MIT
