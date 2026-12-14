# Submission Proof — QuotaPolicy (Track 1, Custom willPay Policy Contract)

Builder: **hawdiias** · Network: Pharos Atlantic Testnet (chain ID 688689)
Policy contract: `src/QuotaPolicy.sol` · Demo target: `src/DemoApp.sol`

> **Status: REHEARSAL RUN 2, 2026-12-08 — REGISTRY INTEGRATION DONE;
> ONE PROTOCOL GATE REMAINS.** Run 1 (§8) found that a bare custom
> contract is rejected as a type-0x53 payer with
> `TX_SPONSOR_GASPRICE_TOO_HIGH`, because the gas-price cap lives in the
> Sponsor Registry. Run 2 reverse-engineered the Registry's registration
> flow from the reference sponsors (§1.2), integrated it into QuotaPolicy
> (`src/ISponsorRegistry.sol`; same wrapper names the reference uses),
> redeployed, set the cap and locked funds — verified live in the
> Registry. The admission error for every sponsored case moved on to
> `TX_SPONSOR_BELOW_WATER_LEVEL`: the protocol additionally enforces a
> **minimum locked balance** for payers, above the 0.004163 PHRS this
> rehearsal could lock from its ~0.0046 PHRS total budget (§6). The
> direct `willPay` proof re-ran successfully on the new deployment (§5,
> case B2), and the warmup (§2) is unchanged. The official run — same
> scripts, assigned pack accounts with a real lock budget — replaces
> these hashes before submission. Sections marked ⏳ wait on the address
> pack delivery.

---

## 1. Setup and initial snapshots

### 1.1 Rehearsal deployment — run 2 (Registry-integrated)

| Item | Value |
|---|---|
| QuotaPolicy v2 | `0x8086d0e3570bf8bde9191b6d26b5e2df64b22bab` (deploy tx `0xcaedc71e33bb0e5444cf13451c39527deeb85faa4aadd6a15b980f8b71847474`, 1,502,659 gas) |
| DemoApp v2 | `0x5bd8b170eea3377a14e86f48e330383313ab426a` (deploy tx `0xbce53891b08442e81537ea182376acd0fc08e0e49a28c986f0a54e22c62fcc09`) |
| Deployer / policy owner | `0xbf0c0f6571c562d40f75044672bf8100fd2cc37f` |
| Role A (fixed quota 0.01 PHRS) | `0xc5e943f32be35e3dfb54df5b7fe7d68ef2abc9ac` |
| Role B (fixed quota 0.01 PHRS, control) | `0x80219552e1b6452ddbdc0ea9884da9456a5da89c` |
| Role C (zero quota) | `0xbcd6a2b7a9aad500c7044ef596ff9f4b38098754` |
| Policy config | targets: DemoApp; selectors: `accept(uint256)`, `ping()`; gas cap 1,000,000 / 2 gwei; max value 0; cooldown 0; vouchers required (signer = deployer) — 9 config txs, all status 1, in `rehearsal-results.json` → `deployment.txs` |
| Registry state after integration | `maxGasPriceOf(policy)` = **2 gwei** · `lockedBalanceOf(policy)` = **0.004163 PHRS** (see §1.2) |
| Budget recovery | The run-1 policy's 0.002 PHRS balance was withdrawn to the deployer first (tx `0xb69e49c339b81a97e65e992a46ab450d2bc2680882e4723bd4cde3a157b76e15`) |

Deployment note: `forge script` cannot talk to this RPC (the node rejects
forge's block queries with `PARAM_VERIFY_ERROR`), so deployment,
configuration and Registry integration were broadcast with
`tools/deploy.py` over the `tools/sponsored_tx.py` primitives at maxFee
2 gwei / priority 0 (effective price = the 1 gwei base fee). The case run
itself used `tools/rehearse.py --skip-deploy`.

### 1.2 The Registry registration flow (reverse-engineered)

Neither the Registry nor the reference sponsors are source-verified, so
the flow was recovered from bytecode selectors, the reference setup
transactions, and live `eth_call` probes:

- Reference setup (FaucetSponsor, 2026-10-22, operator
  `0x014de0228fbc3373add6c0d1c195a0e22495f4d5`):
  1. `setRegistryMaxGasPrice(20 gwei)` (tx
     `0xf073576d1b34d394a6f6a72c1f40f144a7e30e1b2347e047eebbe6e2d34a2551`)
     — a sponsor-side wrapper whose only log is the **Registry's**
     `MaxGasPriceSet(sponsor, 20 gwei)`: the sponsor calls
     `Registry.setMaxGasPrice(cap)`, recorded against `msg.sender`.
  2. `fundAndLock{value: 1,000 PHRS}()` (tx
     `0xbd1ae0f98dc950f33a23e156dc099e26361021ce3e6c6f67c2fb5e7aa44cd284`)
     — the Registry logs `Locked(sponsor, 1,000, 1,000)`; the sponsor
     forwards the value into the Registry's payable `lock()` /
     `lockFor(address)`.
  3. A sponsor-internal flag call (`0x89a005be(1)`), no Registry effect.
  The proxy creation tx (`0x0a17aa65…24122`) also fixes the initializer
  argument order: `initialize(registry, owner)`.
- Both Registry entry points are **permissionless** (simulated
  successfully from arbitrary accounts): locking and capping *are* the
  registration — there is no allowlist or approval step. Live Registry
  state confirms the model: `maxGasPriceOf` = 20 gwei for both reference
  sponsors, `lockedBalanceOf` ≈ 999.998 PHRS each, drawn down by exactly
  the fees of the sponsored transactions they paid for.
- QuotaPolicy v2 mirrors the flow with the same wrapper names
  (`fundAndLock()`, `setRegistryMaxGasPrice(uint256)`,
  `lockedBalance()`), implemented against `src/ISponsorRegistry.sol`:
  - cap tx `0xea75d33eee6b8df02d6db20f3ccc85fcc708c421530db35889c2a0e6438d4b76` → `maxGasPriceOf(policy)` = 2 gwei (deliberately tighter than the reference 20 gwei, aligned with the policy's own 2 gwei per-call cap)
  - lock txs `0x11ebc27be6e205e9d319c3084fc33c642a72dd62c06ff6f1517ffe9e26000109` (0.0015 PHRS) + top-up `0x94fb30cdb0c689d42333b84612ea4f4fcea13c193775a9deba55faeb2bf8d499` (0.002663 PHRS, after consolidating the role balances) → `lockedBalanceOf(policy)` = **0.004163 PHRS**

### 1.3 Official deployment (assigned pack accounts) ⏳

| Item | Value |
|---|---|
| Assigned Account B public address | ⏳ (from the address pack) |
| Shared sponsor | TargetedSponsor `0x78e4F60a08118F57b63f063bAC296cC38a4adA66` |
| Initial quota snapshot A / B / C | ⏳ |

---

## 2. Warmup (own address, permissionless FaucetSponsor)

FaucetSponsor: `0x0873E89858D3B08da1B7Bd63a8846a12FfdB1356` — per-period
allowance 0.01 PHRS / 86,400 s, reserved at gasLimit × gasPrice.

| Step | Tx | Result |
|---|---|---|
| Activation check | — | A fresh address is refused with `INVALID_ACCOUNT_ADDRESS` until funded once; funding is the activation. The burner was funded with 0.009685 PHRS and both warmup transactions below were then accepted by the node. |
| Valid sponsored tx | `0xd20fad2767151d959e517411ab390c3ad60983144b1d21ef59d97bc279fb7834` | status 1, gasUsed 60,527, receipt `payer` = FaucetSponsor, **sender paid 0 wei**; allowance 0.01 → 0.00988 PHRS (reserved 120,000 × 1 gwei) |
| Intentionally rejected request (gas limit 15,000,000) | `0xefd87b782823d05d3cd7a2fd344757b305deb66f0757950877f7d5fe6bbbe844` | Would reserve 0.015 PHRS > remaining allowance → **rejected but included**: status 0, no logs, gasUsed 31,070 **charged to the sender** (sender balance 0.009685 → 0.00965393 PHRS); allowance unchanged |

Reference behaviour (observed on-chain from the only prior warmup run):
valid tx `0x0a8de4509bf86c3f62e23668287d95c62336f1812935018d70d73ff7bfbf8b27`
succeeded with the sponsor paying; the 15,000,000-gas request
`0x8f416069eeb4e46aaba316880df30a5713783a879d02f846c745046a40a790c8` was
rejected-but-included and charged its sender 31,070 gas.

---

## 3. Control transaction — Account B (legitimate sponsored call)

| | |
|---|---|
| Case | B sponsors `DemoApp.accept(7)` with a valid voucher |
| Tx | — (never included) |
| Result | **Submission rejected by the protocol**: `errcode 164, TX_SPONSOR_BELOW_WATER_LEVEL` — the payer's Registry lock (0.004163 PHRS after escalation) is below the protocol's minimum locked balance ("water level"), see §6. No quota moved, no balance changed. Retried once after the lock top-up with the same result. The same call's policy decision was proven on-chain via the direct `willPay` invocation in §5 (case B2). |

## 4. Boundary set A — identity and call isolation (denials touch no quota)

| Case | Tx | Result |
|---|---|---|
| A1 — C presents a voucher issued for A (identity spoof via `payerData`) | — | Submission rejected by the protocol (`TX_SPONSOR_BELOW_WATER_LEVEL`, payer below the locked-balance floor) before any policy evaluation; all quotas untouched. The `willPay`-level denial itself is covered by the unit tests (`forge test`, 18 passing). |
| A2 — B calls a non-allowlisted target | — | Same protocol-level submission rejection; quotas untouched. |
| A3 — B calls a non-allowlisted selector (`setMessage`) | — | Same protocol-level submission rejection; quotas untouched. |
| A4 — B requests gas limit 15,000,000 (over the 1,000,000 cap) | — | Same protocol-level submission rejection; quotas untouched. |

## 5. Boundary set B — fee attribution and quota accounting

| Case | Tx | Result |
|---|---|---|
| B1 — B sponsors `DemoApp.accept(0)` → application-level revert | — | Submission rejected by the protocol (`TX_SPONSOR_BELOW_WATER_LEVEL`); not evaluated. (The revert-consumes-quota rule itself was proven live in the §2 warmup pattern and in the unit tests.) |
| B2 — B calls `willPay` directly, self-paid | `0x55b6b800d95838a682e6f8fad34be66ccca5f8a67b47c03263d4c3ee2e5acdc1` | **status 1; B quota 0.01 → 0.0098 PHRS (−0.0002 = 200,000 × 1 gwei worst-case reserve); B paid the gas itself (78,447 gas, balance 0.001922 → 0.001843 PHRS)** — the full approval path (voucher verification, quota deduction, `SponsorshipApproved` event) executed on-chain against the Registry-integrated v2 policy |
| Control again — B sponsors `accept(3)` after all boundary cases | — | Submission rejected by the protocol (`TX_SPONSOR_BELOW_WATER_LEVEL`); B's quota after all cases: 0.0098 PHRS (only the B2 approval touched it) |

## 6. Fee-attribution write-up

For every case: which account paid the fee (sender balance delta vs.
policy balance delta vs. receipt `payer` field), and how quota moved.
Per the guide, vault-balance deltas alone are not attribution evidence —
each claim below is backed by the receipt and the before/after balance +
quota snapshots printed by `tools/rehearse.py` (full machine-readable
run: `rehearsal-results.json`, regenerated per run).

- Approved calls (warmup, payer = FaucetSponsor): sponsor paid; sender
  balance delta 0 wei; quota (FaucetSponsor allowance) reserved at
  gasLimit × gasPrice (0.00012 PHRS), not gasUsed. On the Registry side,
  sponsored fees are drawn from the payer's **locked balance**:
  FaucetSponsor's `lockedBalanceOf` fell from 1,000 PHRS by exactly the
  fees of the sponsored transactions it paid for (now ≈ 999.998 PHRS).
- Rejected-but-included (warmup, 15,000,000 gas limit): sender paid
  31,070 gas; allowance untouched.
- Direct self-paid call (B2): B paid 78,447 gas itself; the policy's
  approval still deducted the 0.0002 PHRS worst-case reserve from B's
  quota — quota accounting is a policy decision, independent of who
  ultimately pays the fee.
- Denied calls (A1–A4, B1, both controls, payer = QuotaPolicy v2): never
  reached policy evaluation — see the remaining gate below.

### Remaining gate: a minimum locked balance ("water level")

Admission for a custom payer is a two-step Registry check, established
across the two rehearsals:

1. **Gas-price cap** (run 1 blocker, now solved): `maxGasPriceOf(payer)`
   must cover the transaction's fee cap. Unregistered payers read 0 →
   `errcode 165, TX_SPONSOR_GASPRICE_TOO_HIGH`. QuotaPolicy v2 sets a
   2 gwei cap (§1.2), and every submission in run 2 passed this check.
2. **Water level** (run 2 blocker): the payer's `lockedBalanceOf` must
   clear a minimum the protocol enforces natively →
   `errcode 164, TX_SPONSOR_BELOW_WATER_LEVEL`. Diagnosis:
   - not the sponsor's own balance (both reference sponsors hold 0 PHRS);
   - not a small multiple of the transaction cost — the control case
     (worst-case cost 0.0002 PHRS) was still rejected at a lock of
     0.004163 PHRS, a 20× cover, after a deliberate escalation that
     consolidated all role balances into the lock;
   - the floor value is **not published and not readable** from the
     Registry's public surface (probed: `cfg()`, `maxGasPriceOf`,
     `lockedBalanceOf`, `withdrawalOf`, and the Registry's two constant
     getters, both returning 256 — possibly a related multiplier,
     unverified). The reference sponsors operate at ~1,000 PHRS locked.

**Budget reconciliation** (detail in `rehearsal-results.json` →
`budget`): the rehearsal started with 0.007466 PHRS across the burner
accounts (incl. the run-1 policy's recovered 0.002), burned 0.002640
PHRS of gas across 20+ transactions, and ends with **0.004825 PHRS**
remaining — 0.004163 locked in the Registry for QuotaPolicy v2
(recoverable via the Registry's two-phase withdraw flow) + 0.000662
liquid. Even locking every remaining wei cannot clear a floor that
already rejects at 0.004163. If the floor is 0.01 PHRS — the lowest
round value above the tested bound — the additional lock needed is
≈ 0.00584 PHRS plus a small gas allowance. The official run's assigned
accounts (and their pre-funded quotas) are the natural source; nothing
outside the dedicated burner accounts was touched.

**Answer to the build's open question, final form:** the protocol
accepts a custom contract as a 0x53 payer once it (1) sets a gas-price
cap in the Sponsor Registry, (2) locks PHRS there, and (3) clears the
Registry's minimum locked balance. Steps 1–2 are implemented and proven
on-chain by this build; step 3 is a funding threshold, not a code path.

## 7. Reproduce

```bash
forge test                                     # 18 unit tests, all passing
python3 tools/deploy.py --keys <roles.json> --withdraw-from <oldPolicy> \
    --lock-wei <wei> --registry-cap-gwei 2 --out deploy-v2.json
python3 tools/rehearse.py --keys <roles.json> --skip-deploy \
    --policy <QuotaPolicy> --app <DemoApp>     # full case flow, prints every hash
```

No private keys or `.env` files are included in this repository
(`.env.example` only).

## 8. Run 1 (previous rehearsal, superseded)

Policy `0x5f05a462057e7102fb967cbe5dff644b0ed8a5f7`, DemoApp
`0x89ba429d813e752600fe55c0e3fdd736a118f420` — deployed without Registry
integration; all seven sponsored cases were rejected at submission with
`TX_SPONSOR_GASPRICE_TOO_HIGH` (errcode 165), which produced the
Registry diagnosis that run 2 acted on. The direct `willPay` proof
(case B2) succeeded there too (tx
`0xedc930a31f8d70f81fc1de04c5bd72e6e07fc6db184b705eb460ba21ec7796a2`).
Full record: `rehearsal-results.run1.json`. The run-1 policy's 0.002
PHRS balance was withdrawn to the deployer and spent into run 2; the
contract itself is left empty.

## 9. Step 2 official exercises vs ChallengeSponsor (2026-12-13)

Run with the assigned A/B/C pack accounts against ChallengeSponsor
`0xfa219F1493D5ee63cEbC266327E40F0A299D431B` and ReferenceApp
`0x8C8bd92385A2945b1C9Dc3e6E33b4b24E09c0983`, using this repo's own
type-0x53 tooling (`tools/sponsored_tx.py`). Tx params: gasLimit 150,000,
maxFeePerGas 1 gwei, upfront reservation 0.00015 PROS per approved tx.
Preflight at block 34,506,940: remaining quota A 0.02 / B 0.01 / C 0 PROS,
balances 0.019979 PROS each, nonces 1. Full machine-readable record:
`step2-exercise-results.json`.

| Case | Tx | Block | Status | Evidence |
|---|---|---|---|---|
| Challenge 01 — C zero-quota decline, `run(1)` | `0xedcc5405be64bba73de54346e72769f1dd0bd64bb3ded5a8c3af7587e83beaa8` | 34,507,007 | 0 | type 0x53, gasUsed 28,612, **no QuotaReserved log**, quota delta 0 for A/B/C, C paid its own gas (28,612,000,000,000 wei). Zero-quota isolation holds: decline consumes nothing. |
| Challenge 01 — B clean control, `run(1)` | `0x1222779648617ac0b88240b4aa580154943480f590a0f67f191bd790f6b690f0` | 34,507,062 | 1 | gasUsed 34,266, QuotaReserved log, B remaining 0.01 → 0.00985 PROS (−reservation), B sender paid 0. B used exactly once, for the mandatory control. |
| Challenge 02 — A revert-burn, `run(0)` | `0xf593ddf98237ca54802857667edd87fa6cc6692aab3eadf4a09a5ad1e3c306c5` | 34,507,110 | 0 (ZeroInput revert) | gasUsed 34,233, QuotaReserved log present, A remaining 0.02 → 0.01985 PROS, A sender paid 0. Approved-then-reverted still burns quota + payer gas, per the pinned rule. |

Final remaining quota: A 0.01985, B 0.00985, C 0 PROS. This satisfies the
boundary-verification requirement (≥2 boundaries — C decline + A
revert-burn — plus the B clean control, all with on-chain receipts)
against ChallengeSponsor, while QuotaPolicy v2
(`0x8086d0e3570bf8bde9191b6d26b5e2df64b22bab`, 2 gwei registry cap,
~0.004163 PHRS locked) awaits organizer funding above the registry water
level to run the same boundaries against the custom policy itself.

## 10. Organizer funding + boundary proofs against QuotaPolicy v3 itself (2026-12-14)

QuotaPolicy v3 `0xb96b4bec94d26fc3361f0a2e2493d4f2fb92b31e` (commit
`c0f8550`, deployed 2026-12-14 via FaucetSponsor-paid sponsored CREATE2,
deploy tx `0x414db8edf02601ffa51d14aeb12904e7b82e2ca184a426f391eca0cab3bc7231`)
passed the organizers' source + deployed-bytecode audit of the four v2
blockers (canonical `willPay` selector `0x1e0cf379`, caller binding,
determinism, vault exit). The organizers locked **45 PROS** into the
Sponsor Registry for v3: lock tx
`0x837e804a9cd3a7237cad8582edbabadf3760e940f92cc2fe98efd71c37762eda`
(block 34,598,847, from Event Treasury
`0xAD03fE9B8b61a5b8a840F092E993370e214cEC6B`).

Pre-proof verification (Atlantic, block 34,602,353): `lockedBalanceOf(v3)`
= **45.0001 PROS**, `maxGasPriceOf(v3)` = **2 gwei**, owner =
`0xbf0c0f6571c562d40f75044672bf8100fd2cc37f`, vouchers required (signer =
owner), per-call caps 1,000,000 gas / 2 gwei, quotas: rehearsal A
`0xc5e943f32be35e3dfb54df5b7fe7d68ef2abc9ac` 0.01 PROS, B
`0x80219552e1b6452ddbdc0ea9884da9456a5da89c` 0.01 PROS, C
`0xbcd6a2b7a9aad500c7044ef596ff9f4b38098754` 0. DemoApp
`0x5bd8b170eea3377a14e86f48e330383313ab426a` allowlisted
(`accept(uint256)`, `ping()`).

Proof run: `tools/v3_proofs.py` (simulate-by-default; every case first
simulated via `checkWillPay` eth_call from the real sender). Approved
cases: gasLimit 300,000, maxFeePerGas 1 gwei, reservation 0.0003 PROS
against quota; single-use maxNonce voucher in `payerData`. Full
machine-readable record with before/after snapshots:
`v3-proof-results.json`.

| Case | Tx | Block | Status | Evidence |
|---|---|---|---|---|
| Control — B `accept(7)`, payer = v3 | `0xfbe9f6d4dbb873c383ff6ab9756828179ca73ea393867da9de0f9947d17c745d` | 34,602,573 | 1 | type 0x53, gasUsed 153,574, receipt payer = v3, **B paid 0 wei**, B quota 0.0097 → 0.0094 PROS (−reservation), locked 44.999864336 → 44.999710762 PROS (−gasUsed × 1 gwei exactly), DemoApp count 0 → 1, total 7. |
| Control first attempt — B `accept(7)` at 150,000 gas | `0x4ff7e01dbb2a6e9dc9107c93bf750a40b8ff46da50e3ac9d039eec99a85ac9b4` | 34,602,377 | 0 | Out of gas in the app call (`willPay` storage writes: quota, lastNonce, voucherUsed) — gasUsed 150,000, B paid 0, quota 0.01 → 0.00985 PROS still debited, locked debited 0.00015 PROS. Approved-then-failed still burns quota + payer gas; rerun above at 300,000. |
| Zero-quota decline — C `accept(1)`, payer = v3 | `0x46787455b484dc7c3a3efe7bfd1d2c1e97004a88b78d58022e54712a31df9762` | 34,602,420 | 0 | Simulated `checkWillPay` = (false, `NO_QUOTA`=1). Included and charged to sender: C paid 30,514 × 1 gwei (balance 0.0001 → 0.000069486 PROS), no logs, all quotas untouched, locked balance unchanged. |
| Revert-burn — B `accept(0)`, payer = v3 | `0x8574031c1d78b8f2d5e8ca35dd943409c5ff9e63302849e8f8c2e0f1b50b078e` | 34,602,458 | 0 (app revert) | gasUsed 85,664, `SponsorshipApproved` log present, B quota 0.00985 → 0.0097 PROS, B paid 0, locked debited 85,664 × 1 gwei. Approved-then-reverted still consumes quota + payer gas, against our own policy. |
| Caller binding — C calls `willPay` naming B | `0xf872b1224bcf345e97344f0548687b6e175bc9f930130b2213625e84537c4ba6` | 34,602,513 | 1 | Direct self-paid call (gasUsed 29,491, paid by C); receipt carries `SponsorshipDenied` with reason **9 (`CALLER_MISMATCH`)**; B's quota and the locked balance untouched. A direct caller cannot debit another account's quota. |
| Gas cap (preflight) | — | — | — | `checkWillPay` eth_call from B with gasLimit 1,500,000 → (false, `GAS_CAP`=5); per-call cap 1,000,000 gas / 2 gwei. |
| Voucher replay (preflight) | — | — | — | Consumed control voucher presented again via `checkWillPay` → (false, `VOUCHER_INVALID`=8); vouchers are single-use and maxNonce-bound. |

Fee attribution: approved cases debit quota at worst-case reservation
(gasLimit × maxFeePerGas) while the Registry lock is debited the actual
fee (gasUsed × effective price, 1 gwei); sender balance delta is 0.
Declined-but-included cases charge the sender and touch neither quota
nor lock. Total payer fees for the run: **0.000389238 PROS**; final
locked balance **44.999710762 PROS**, registry cap unchanged at 2 gwei,
B quota 0.0094 PROS, A quota untouched at 0.01 PROS. Per organizer
instruction the vault stays locked until judging finishes; afterwards
the remaining PROS exits via `withdraw(uint256)`/`claim()` and returns
to the Event Treasury.
