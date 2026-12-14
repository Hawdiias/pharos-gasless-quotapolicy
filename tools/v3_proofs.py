#!/usr/bin/env python3
"""v3_proofs.py — boundary proofs against the funded QuotaPolicy v3 itself.

QuotaPolicy v3 (0xb96b4bec94d26fc3361f0a2e2493d4f2fb92b31e) is the type-0x53
payer; rehearsal roles A/B hold 0.01 PROS quota each, C holds zero. Vouchers
are required (signer = deployer), single-use, maxNonce-bound.

Cases (each simulated via checkWillPay eth_call before any broadcast):
  1. control        B accept(7) sponsored   -> status 1, B pays 0, quota debited
  2. zero-quota     C accept(1) sponsored   -> declined NO_QUOTA, C pays own gas
  3. revert-burn    B accept(0) sponsored   -> status 0, quota still debited, B pays 0
  4. caller-binding C calls willPay naming B -> denied CALLER_MISMATCH (reason 9),
                    no quota touched (direct self-paid tx, event in receipt)
  Preflight-only evidence (eth_call, no broadcast):
  5. gas-cap        B ctx with gasLimit 1,500,000 -> checkWillPay (false, GAS_CAP=5)
  6. voucher-replay reuse of the consumed control voucher -> (false, VOUCHER_INVALID=8)

Safety: simulation only unless --broadcast. Testnet only. Keys are read from
the roles file and never printed. Spend is bounded: two approved reservations
of 300,000 gas x 1 gwei against quota; actual payer fees are gasUsed x 1 gwei
drawn from the Registry lock. The vault is never withdrawn/claimed and the
2 gwei registry cap is never changed.

Usage:
    python3 tools/v3_proofs.py --keys ~/.pharos-burner/roles.json \
        --out v3-proof-results.json [--broadcast]
"""

import argparse
import json
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import sponsored_tx as st

GWEI = 10 ** 9
POLICY = "0xb96b4bec94d26fc3361f0a2e2493d4f2fb92b31e"
REGISTRY = "0x6971878D08a820dCd2ac83a879752788aDE4F6C5"
APP = "0x5bd8b170eea3377a14e86f48e330383313ab426a"
GAS = 150_000
# willPay writes quota + lastNonce + voucherUsed, so an approved call needs
# more headroom than the 150k used vs ChallengeSponsor: the first control
# attempt at 150k ran out of gas in the app call (tx 0x4ff7e01d..., quota
# still debited). Approved cases therefore use 300k.
GAS_APPROVED = 300_000
CTX_SIG = "(uint256,address,uint64,uint64,uint256,uint256,(address,uint256,bytes)[],bytes)"


def pad32(b):
    return b + b"\x00" * ((-len(b)) % 32)


def canonical_ctx(sender, nonce, gas, to, calldata, payer_data=b"", max_fee=GWEI):
    """ABI-encode the Atlantic v0.19.0 8-field PaymentContext (single call)."""
    call_elem = st.enc_addr(to) + st.enc_uint(0) + st.enc_uint(96) \
        + st.enc_uint(len(calldata)) + pad32(calldata)
    calls = st.enc_uint(1) + st.enc_uint(32) + call_elem
    head = b"".join([
        st.enc_uint(st.CHAIN_ID), st.enc_addr(sender), st.enc_uint(nonce),
        st.enc_uint(gas), st.enc_uint(max_fee), st.enc_uint(0),
        st.enc_uint(256), st.enc_uint(256 + len(calls)),
    ])
    return head + calls + st.enc_uint(len(payer_data)) + pad32(payer_data)


def check_will_pay(from_addr, ctx):
    data = "0x" + (st.selector(f"checkWillPay({CTX_SIG})") + st.enc_uint(32) + ctx).hex()
    out = st.rpc("eth_call", [{"from": from_addr, "to": POLICY, "data": data}, "latest"])
    raw = bytes.fromhex(out[2:])
    return bool(int.from_bytes(raw[0:32], "big")), int.from_bytes(raw[32:64], "big")


def accept_calldata(n):
    return st.selector("accept(uint256)") + st.enc_uint(n)


def snapshot(addrs):
    return {
        "block": int(st.rpc("eth_blockNumber", []), 16),
        "lockedWei": st.call_uint(REGISTRY, "lockedBalanceOf(address)", st.enc_addr(POLICY)),
        "registryCapWei": st.call_uint(REGISTRY, "maxGasPriceOf(address)", st.enc_addr(POLICY)),
        "accounts": {
            name: {
                "address": addr,
                "balanceWei": st.get_balance(addr),
                "nonce": st.get_nonce(addr),
                "quotaWei": st.call_uint(POLICY, "quotaOf(address)", st.enc_addr(addr)),
            } for name, addr in addrs.items()
        },
    }


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--keys", required=True)
    ap.add_argument("--out", required=True)
    ap.add_argument("--broadcast", action="store_true",
                    help="actually send transactions (default: simulate only)")
    args = ap.parse_args()

    with open(args.keys) as f:
        keys = json.load(f)
    roles = {}
    for name, entry in keys.items():
        priv = bytes.fromhex(entry["privateKey"][2:])
        roles[name] = (priv, st.privkey_to_address(priv))
    dep_priv, dep = roles["deployer"]
    addrs = {n: roles[n][1] for n in ("deployer", "A", "B", "C")}

    record = {"policy": POLICY, "registry": REGISTRY, "app": APP,
              "gasLimit": GAS, "maxFeeWei": GWEI, "cases": [], "preflights": []}

    def save():
        with open(args.out, "w") as f:
            json.dump(record, f, indent=2)

    record["initial"] = snapshot(addrs)
    print(f"[init] locked {record['initial']['lockedWei']} cap "
          f"{record['initial']['registryCapWei']} block {record['initial']['block']}")
    for n, a in record["initial"]["accounts"].items():
        print(f"[init] {n} {a['address']} bal {a['balanceWei']} nonce {a['nonce']} quota {a['quotaWei']}")
    assert record["initial"]["registryCapWei"] == 2 * GWEI
    assert record["initial"]["lockedWei"] >= 45 * 10 ** 18

    def sponsored_case(name, role, n, expect_ok, expect_reason, use_voucher, gas=GAS):
        priv, sender = roles[role]
        nonce = st.get_nonce(sender)
        calldata = accept_calldata(n)
        payer_data = b""
        if use_voucher:
            payer_data = st.make_voucher(dep_priv, sender, APP,
                                         st.selector("accept(uint256)"), nonce, POLICY)
        ctx = canonical_ctx(sender, nonce, gas, APP, calldata, payer_data)
        ok, reason = check_will_pay(sender, ctx)
        print(f"[sim:{name}] checkWillPay -> ok={ok} reason={reason} (nonce {nonce})")
        assert (ok, reason) == (expect_ok, expect_reason), \
            f"{name}: simulation {(ok, reason)} != expected {(expect_ok, expect_reason)}"
        case = {"name": name, "sender": sender, "role": role, "nonce": nonce,
                "call": f"accept({n})", "gasLimit": gas, "simOk": ok, "simReason": reason,
                "before": snapshot(addrs)}
        if args.broadcast:
            raw = st.build_sponsored(priv, nonce, APP, calldata, gas, POLICY,
                                     payer_data=payer_data, max_fee=GWEI)
            txh = st.send_raw(raw)
            rc = st.wait_receipt(txh)
            case.update({
                "tx": txh, "status": int(rc["status"], 16),
                "gasUsed": int(rc["gasUsed"], 16),
                "block": int(rc["blockNumber"], 16),
                "receiptType": rc.get("type"), "payer": rc.get("payer"),
                "logs": [{"address": l["address"], "topics": l["topics"],
                          "data": l["data"]} for l in rc.get("logs", [])],
            })
            print(f"[{name}] tx {txh} status {case['status']} gas {case['gasUsed']}")
        case["after"] = snapshot(addrs)
        record["cases"].append(case)
        save()
        return payer_data, nonce

    # 1. B clean control — sponsored, B pays 0, quota debited reservation.
    control_voucher, control_nonce = sponsored_case(
        "control-B-accept7", "B", 7, True, 0, use_voucher=True, gas=GAS_APPROVED)
    # 2. C zero-quota decline — NO_QUOTA fires before the voucher check.
    sponsored_case("zero-quota-C-accept1", "C", 1, False, 1, use_voucher=False)
    # 3. B revert-burn — accept(0) reverts at the app; quota still consumed.
    sponsored_case("revert-burn-B-accept0", "B", 0, True, 0, use_voucher=True, gas=GAS_APPROVED)

    # 4. Caller binding on-chain: C calls willPay directly naming B as
    #    ctx.sender. Must deny CALLER_MISMATCH (9) and touch no quota.
    c_priv, c_addr = roles["C"]
    b_addr = roles["B"][1]
    ctx = canonical_ctx(b_addr, st.get_nonce(b_addr), GAS, APP, accept_calldata(7))
    ok, reason = check_will_pay(c_addr, ctx)
    print(f"[sim:caller-binding] checkWillPay from C naming B -> ok={ok} reason={reason}")
    assert (ok, reason) == (False, 9)
    willpay_data = bytes.fromhex("1e0cf379") + st.enc_uint(32) + ctx
    est = int(st.rpc("eth_estimateGas", [{
        "from": c_addr, "to": POLICY, "data": "0x" + willpay_data.hex()}]), 16)
    print(f"[sim:caller-binding] eth_estimateGas = {est}; C balance {st.get_balance(c_addr)}")
    case = {"name": "caller-binding-C-names-B", "sender": c_addr, "role": "C",
            "call": "willPay(ctx.sender=B) direct", "simOk": ok, "simReason": reason,
            "estimateGas": est, "before": snapshot(addrs)}
    if args.broadcast:
        gas = min(90_000, est + 20_000)
        assert gas * GWEI <= st.get_balance(c_addr), "C cannot cover caller-binding tx"
        raw = st.build_type2(c_priv, st.get_nonce(c_addr), POLICY, willpay_data,
                             gas, max_fee=GWEI)
        txh = st.send_raw(raw)
        rc = st.wait_receipt(txh)
        case.update({
            "tx": txh, "status": int(rc["status"], 16),
            "gasUsed": int(rc["gasUsed"], 16),
            "block": int(rc["blockNumber"], 16),
            "logs": [{"address": l["address"], "topics": l["topics"],
                      "data": l["data"]} for l in rc.get("logs", [])],
        })
        print(f"[caller-binding] tx {txh} status {case['status']} gas {case['gasUsed']}")
    case["after"] = snapshot(addrs)
    record["cases"].append(case)
    save()

    # 5. Preflight: gas cap — B ctx over the 1,000,000 per-call cap.
    ctx = canonical_ctx(b_addr, st.get_nonce(b_addr), 1_500_000, APP, accept_calldata(7))
    ok, reason = check_will_pay(b_addr, ctx)
    print(f"[preflight:gas-cap] checkWillPay -> ok={ok} reason={reason}")
    assert (ok, reason) == (False, 5)
    record["preflights"].append(
        {"name": "gas-cap-B-1500000", "ok": ok, "reason": reason,
         "note": "checkWillPay eth_call from B; per-call cap is 1,000,000 gas / 2 gwei"})

    # 6. Preflight: voucher replay — the control voucher is single-use.
    if args.broadcast:
        ctx = canonical_ctx(b_addr, control_nonce, GAS_APPROVED, APP, accept_calldata(7),
                            control_voucher)
        ok, reason = check_will_pay(b_addr, ctx)
        print(f"[preflight:voucher-replay] checkWillPay -> ok={ok} reason={reason}")
        assert (ok, reason) == (False, 8)
        record["preflights"].append(
            {"name": "voucher-replay-control", "ok": ok, "reason": reason,
             "note": "consumed control voucher presented again; single-use enforced"})

    record["final"] = snapshot(addrs)
    save()
    print(f"[final] locked {record['final']['lockedWei']} block {record['final']['block']}")
    print("[done] " + ("broadcast complete" if args.broadcast else "simulation only"))


if __name__ == "__main__":
    main()
