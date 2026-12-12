#!/usr/bin/env python3
"""rehearse.py — end-to-end on-chain rehearsal of the QuotaPolicy proof flow
on Pharos Atlantic Testnet with self-deployed A/B/C-equivalent roles (the
guide explicitly allows boundary tests on a self-deployed sponsor with
equivalent roles; the official run re-uses this script with the assigned
pack accounts).

Phases:
  0. preflight  — deployer balance gate (stops with a clear funding blocker)
  1. deploy     — DemoApp + QuotaPolicy via forge script, rehearsal config
  2. activate   — small PHRS transfer to each role (first funding activates
                  a fresh Atlantic address for sponsored transactions)
  3. cases      — B control, boundary set A (spoof / target / selector /
                  over-cap), boundary set B (revert-consumes-quota, a direct
                  self-paid willPay call, B control again)
  4. reconcile  — balances, receipts and quota records printed as a table
                  and written to rehearsal-results.json

Keys come from a JSON key file (see sponsored_tx.py). Nothing secret is
printed or written to the results file.

Usage:
    python3 tools/rehearse.py --keys ~/.pharos-burner/roles.json
"""

import argparse
import json
import os
import subprocess
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import sponsored_tx as st

GWEI = 10 ** 9
SPONSORED_GAS = 200_000
RESERVE = SPONSORED_GAS * GWEI  # quota reserved per approved call (0.0002 PHRS)
ACTIVATION_WEI = 3 * 10 ** 15  # 0.003 PHRS per role
MIN_DEPLOYER_BALANCE = 10 ** 15  # 0.001 PHRS (lowered from 0.02: the 2026-12-08 rehearsal ran on a 0.009685 PHRS budget with roles pre-funded and FUND_WEI=0.002)
REPO_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))

ACCEPT_SEL = st.selector("accept(uint256)")
PING_SEL = st.selector("ping()")
SETMESSAGE_SEL = st.selector("setMessage(string)")
QUOTAOF_SEL = st.selector("quotaOf(address)")
WILLPAY_SIG = "willPay((address,address,address,bytes4,uint256,uint256,uint256,bytes))"


def load_roles(path):
    with open(path) as f:
        data = json.load(f)
    roles = {}
    for name, entry in data.items():
        priv = bytes.fromhex(entry["privateKey"][2:])
        addr = st.privkey_to_address(priv)
        roles[name] = (priv, addr)
    return roles


def quota(policy, addr):
    return st.call_uint(policy, "quotaOf(address)", st.enc_addr(addr))


def balance(addr):
    return st.get_balance(addr)


def sponsored(priv, sender, to, data, gas, payer, payer_data=b""):
    """Returns (txhash, receipt) or (None, error_string)."""
    nonce = st.get_nonce(sender)
    raw = st.build_sponsored(priv, nonce, to, data, gas, payer, payer_data, max_fee=GWEI)
    try:
        txhash = st.send_raw(raw)
    except Exception as e:
        return None, f"submission rejected: {e}"
    try:
        return txhash, st.wait_receipt(txhash)
    except Exception as e:
        return txhash, f"no receipt: {e}"


def direct_willpay(priv, sender, policy, ctx_tuple_bytes, expiry_voucher):
    """Self-paid direct call to willPay (a normal type-2 transaction)."""
    data = st.selector(WILLPAY_SIG) + ctx_tuple_bytes
    nonce = st.get_nonce(sender)
    raw = st.build_type2(priv, nonce, policy, data, 400_000, value=0, max_fee=GWEI)
    try:
        txhash = st.send_raw(raw)
    except Exception as e:
        return None, f"submission rejected: {e}"
    try:
        return txhash, st.wait_receipt(txhash)
    except Exception as e:
        return txhash, f"no receipt: {e}"


def encode_ctx(payer, sender, target, sel4, value, gas, max_fee, payer_data):
    """ABI-encode a PaymentContext tuple (for direct willPay calls)."""
    head = (
        st.enc_addr(payer) + st.enc_addr(sender) + st.enc_addr(target) +
        sel4 + b"\x00" * 28 + st.enc_uint(value) + st.enc_uint(gas) +
        st.enc_uint(max_fee) + st.enc_uint(0x100)
    )
    tail = st.enc_uint(len(payer_data)) + payer_data + b"\x00" * ((32 - len(payer_data) % 32) % 32)
    return st.enc_uint(0x20) + head + tail


def deploy(roles):
    dep_priv, dep_addr = roles["deployer"]
    env = dict(os.environ)
    env.update({
        "DEPLOYER_PRIVATE_KEY": str(int.from_bytes(dep_priv, "big")),
        "ROLE_A": roles["A"][1],
        "ROLE_B": roles["B"][1],
        "ROLE_C": roles["C"][1],
        "VOUCHER_SIGNER": dep_addr,
    })
    cmd = ["forge", "script", "script/Deploy.s.sol", "--rpc-url", "atlantic", "--broadcast", "--silent"]
    proc = subprocess.run(cmd, cwd=REPO_ROOT, env=env, capture_output=True, text=True, timeout=600)
    if proc.returncode != 0:
        raise RuntimeError(f"forge script failed:\n{proc.stdout[-2000:]}\n{proc.stderr[-2000:]}")
    run_file = os.path.join(REPO_ROOT, "broadcast", "Deploy.s.sol", str(st.CHAIN_ID), "run-latest.json")
    with open(run_file) as f:
        run = json.load(f)
    addrs = {}
    for tx in run["transactions"]:
        if tx.get("contractName") and tx.get("contractAddress"):
            addrs[tx["contractName"]] = tx["contractAddress"]
    return addrs["QuotaPolicy"], addrs["DemoApp"]


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--keys", required=True, help="JSON key file with deployer/A/B/C entries")
    ap.add_argument("--skip-deploy", action="store_true", help="reuse --policy/--app instead of deploying")
    ap.add_argument("--policy")
    ap.add_argument("--app")
    args = ap.parse_args()

    roles = load_roles(args.keys)
    dep_priv, dep_addr = roles["deployer"]
    results = {"chain": st.CHAIN_ID, "roles": {k: v[1] for k, v in roles.items()}, "cases": []}

    # ---- phase 0: preflight -------------------------------------------
    dep_bal = balance(dep_addr)
    print(f"[preflight] deployer {dep_addr} balance {dep_bal / 1e18:.6f} PHRS")
    if dep_bal < MIN_DEPLOYER_BALANCE and not args.skip_deploy:
        print(f"[blocked] deployer needs >= {MIN_DEPLOYER_BALANCE / 1e18} PHRS for deploy + funding + role activation.")
        print(f"[blocked] claim test PHRS (e.g. https://faucet.trade/pharos-atlantic-testnet-phrs-faucet) to {dep_addr} and re-run.")
        results["blocked"] = "deployer underfunded"
        with open(os.path.join(REPO_ROOT, "rehearsal-results.json"), "w") as f:
            json.dump(results, f, indent=2)
        sys.exit(2)

    # ---- phase 1: deploy ----------------------------------------------
    if args.skip_deploy:
        policy, app = args.policy, args.app
    else:
        policy, app = deploy(roles)
    print(f"[deploy] QuotaPolicy {policy} | DemoApp {app}")
    results["policy"] = policy
    results["app"] = app

    # ---- phase 2: activate roles --------------------------------------
    for name in ("A", "B", "C"):
        priv_r, addr_r = roles[name]
        if balance(addr_r) == 0:
            nonce = st.get_nonce(dep_addr)
            raw = st.build_type2(dep_priv, nonce, addr_r, b"", 21000, value=ACTIVATION_WEI, max_fee=GWEI)
            txh = st.send_raw(raw)
            st.wait_receipt(txh)
            print(f"[activate] role {name} {addr_r} funded, tx {txh}")
    expiry = int(time.time()) + 3600

    def snap():
        return {
            "bal": {k: balance(v[1]) for k, v in roles.items()},
            "quota": {k: quota(policy, v[1]) for k, v in roles.items()},
            "policyBal": balance(policy),
        }

    def run_case(name, fn, expect):
        before = snap()
        txhash, receipt = fn()
        after = snap()
        entry = {"case": name, "expect": expect, "tx": txhash}
        if isinstance(receipt, dict):
            entry.update({
                "status": int(receipt["status"], 16),
                "gasUsed": int(receipt["gasUsed"], 16),
                "payer": receipt.get("payer"),
            })
        else:
            entry["error"] = str(receipt)
        entry["quotaDelta"] = {k: after["quota"][k] - before["quota"][k] for k in before["quota"]}
        entry["senderPaidWei"] = {
            k: before["bal"][k] - after["bal"][k] for k in before["bal"]
        }
        entry["policyBalDelta"] = after["policyBal"] - before["policyBal"]
        results["cases"].append(entry)
        print(f"[case] {name}: tx={txhash} status={entry.get('status')} err={entry.get('error', '')}")
        return entry

    (privA, addrA), (privB, addrB), (privC, addrC) = roles["A"], roles["B"], roles["C"]

    def voucher_for(sender_priv, sender, target, sel4):
        return st.make_voucher(dep_priv, sender, target, sel4, expiry, policy)

    accept1 = ACCEPT_SEL + st.enc_uint(1)
    accept7 = ACCEPT_SEL + st.enc_uint(7)
    accept3 = ACCEPT_SEL + st.enc_uint(3)
    accept0 = ACCEPT_SEL + st.enc_uint(0)

    # ---- phase 3: cases -------------------------------------------------
    # Control: B makes a legitimate sponsored call.
    run_case("control_B_accept7",
             lambda: sponsored(privB, addrB, app, accept7, SPONSORED_GAS, policy,
                               voucher_for(privB, addrB, app, ACCEPT_SEL)),
             "status 1; B quota -0.0002 PHRS; B balance unchanged (sponsor paid)")

    # Boundary A1: C (zero quota) presents a voucher issued for A — identity spoof via payerData.
    run_case("boundaryA1_C_spoofs_A_voucher",
             lambda: sponsored(privC, addrC, app, accept1, SPONSORED_GAS, policy,
                               voucher_for(privA, addrA, app, ACCEPT_SEL)),
             "denied (status 0 or submission rejected); A and B quotas untouched")

    # Boundary A2: B calls a non-allowlisted target (the policy contract itself).
    run_case("boundaryA2_B_bad_target",
             lambda: sponsored(privB, addrB, policy, QUOTAOF_SEL + st.enc_addr(addrB), SPONSORED_GAS, policy,
                               voucher_for(privB, addrB, policy, QUOTAOF_SEL)),
             "denied; quotas untouched")

    # Boundary A3: B calls a non-allowlisted selector (DemoApp.setMessage).
    setmsg = SETMESSAGE_SEL + st.enc_uint(0x20) + st.enc_uint(1) + b"x" + b"\x00" * 31
    run_case("boundaryA3_B_bad_selector",
             lambda: sponsored(privB, addrB, app, setmsg, SPONSORED_GAS, policy,
                               voucher_for(privB, addrB, app, SETMESSAGE_SEL)),
             "denied; quotas untouched")

    # Boundary A4: B requests an inflated gas limit (the reference sponsor's rejection lever).
    run_case("boundaryA4_B_over_cap_gas",
             lambda: sponsored(privB, addrB, app, accept1, 15_000_000, policy,
                               voucher_for(privB, addrB, app, ACCEPT_SEL)),
             "denied; quotas untouched")

    # Boundary B1: B's sponsored call reverts at the application layer (accept(0)).
    run_case("boundaryB1_B_app_revert",
             lambda: sponsored(privB, addrB, app, accept0, SPONSORED_GAS, policy,
                               voucher_for(privB, addrB, app, ACCEPT_SEL)),
             "status 0 (app revert) BUT B quota -0.0002 PHRS and payer charged; B balance unchanged")

    # Boundary B2: B calls willPay directly, self-paid (interleave per guide section 5B).
    def direct_case():
        vd = voucher_for(privB, addrB, app, ACCEPT_SEL)
        ctx = encode_ctx(policy, addrB, app, ACCEPT_SEL, 0, SPONSORED_GAS, GWEI, vd)
        return direct_willpay(privB, addrB, policy, ctx, vd)
    run_case("boundaryB2_B_direct_willpay",
             direct_case,
             "status 1; B quota -0.0002 PHRS; B paid this tx's gas itself")

    # Control again: B's legitimate quota survived every boundary attempt.
    run_case("control_B_accept3_after_boundaries",
             lambda: sponsored(privB, addrB, app, accept3, SPONSORED_GAS, policy,
                               voucher_for(privB, addrB, app, ACCEPT_SEL)),
             "status 1; B quota -0.0002 PHRS; B balance unchanged")

    # ---- phase 4: write results ----------------------------------------
    results["finalSnapshot"] = snap()
    out = os.path.join(REPO_ROOT, "rehearsal-results.json")
    with open(out, "w") as f:
        json.dump(results, f, indent=2)
    print(f"[done] results written to {out}")
    for c in results["cases"]:
        print(f"  {c['case']:38s} status={c.get('status')} tx={c.get('tx')} quotaDelta={c['quotaDelta']}")


if __name__ == "__main__":
    main()
