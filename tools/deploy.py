#!/usr/bin/env python3
"""deploy.py — deploy QuotaPolicy v3 on Pharos Atlantic (chain 688689).

v3 deploys + fully configures in ONE transaction (constructor allowlists
the demo target, sets caps/quotas/voucher signer, registers the 2 gwei
Sponsor Registry cap, and locks any value sent with the deployment).

Two funding modes:
  direct     Plain type-2 contract creation paid by the deployer;
             --lock-wei is sent as deployment value and locked in the
             Registry by the constructor.
  sponsored  Type-0x53 transaction to the canonical CREATE2 factory
             (0x4e59...4956C) with the permissionless FaucetSponsor as
             payer (daily 0.01 PROS allowance; deployment reserves
             gasLimit x 1 gwei against it). Deployment value is 0, so
             --lock-wei is locked afterwards via fundAndLock() paid
             from the deployer's liquid balance. Owner is set explicitly
             in the constructor, so the factory never owns the policy.

Safety: simulation only unless --broadcast is passed. Simulation runs
eth_estimateGas and, for sponsored mode, an eth_call of
FaucetSponsor.willPay(canonical ctx) from the deployer. Keys are read
from the roles file and never printed.

Usage:
    python3 tools/deploy.py --keys ~/.pharos-burner/roles.json \
        --mode sponsored --lock-wei 100000000000000 \
        --out deploy-v3.json [--broadcast]
"""

import argparse
import json
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import sponsored_tx as st

GWEI = 10 ** 9
REGISTRY = "0x6971878D08a820dCd2ac83a879752788aDE4F6C5"
FACTORY = "0x4e59b44847b379578588920cA78FbF26c0B4956C"
FAUCET_SPONSOR = "0x0873E89858D3B08da1B7Bd63a8846a12FfdB1356"
DEMO_APP = "0x5bd8b170eea3377a14e86f48e330383313ab426a"  # v2 rehearsal app, reused
SALT = st.keccak256(b"hawdiias-quotapolicy-v3")
REPO_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))


def enc_bytes4(b):
    return b + b"\x00" * 28


def build_initcode(deployer, role_a, role_b, quota_wei):
    with open(os.path.join(REPO_ROOT, "out", "QuotaPolicy.sol", "QuotaPolicy.json")) as f:
        creation = bytes.fromhex(json.load(f)["bytecode"]["object"][2:])
    args = b"".join([
        st.enc_addr(REGISTRY), st.enc_addr(deployer), st.enc_addr(DEMO_APP),
        enc_bytes4(st.selector("accept(uint256)")), enc_bytes4(st.selector("ping()")),
        st.enc_addr(role_a), st.enc_addr(role_b), st.enc_uint(quota_wei),
        st.enc_addr(deployer),  # voucher signer
    ])
    return creation + args


def predicted_address(initcode):
    digest = st.keccak256(b"\xff" + bytes.fromhex(FACTORY[2:]) + SALT + st.keccak256(initcode))
    return "0x" + digest[-20:].hex()


def canonical_ctx(sender, nonce, gas, to, calldata):
    """ABI-encode the Atlantic v0.19.0 8-field PaymentContext (single call)."""
    def pad32(b):
        return b + b"\x00" * ((-len(b)) % 32)
    call_elem = st.enc_addr(to) + st.enc_uint(0) + st.enc_uint(96) \
        + st.enc_uint(len(calldata)) + pad32(calldata)
    calls = st.enc_uint(1) + st.enc_uint(32) + call_elem
    head = b"".join([
        st.enc_uint(st.CHAIN_ID), st.enc_addr(sender), st.enc_uint(nonce),
        st.enc_uint(gas), st.enc_uint(GWEI), st.enc_uint(0),
        st.enc_uint(256), st.enc_uint(256 + len(calls)),
    ])
    return head + calls + st.enc_uint(0)  # empty payerData


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--keys", required=True)
    ap.add_argument("--mode", choices=["direct", "sponsored"], default="sponsored")
    ap.add_argument("--lock-wei", type=int, default=100_000_000_000_000)
    ap.add_argument("--quota-wei", type=int, default=10 ** 16)
    ap.add_argument("--gas", type=int, default=2_900_000)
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
    initcode = build_initcode(dep, roles["A"][1], roles["B"][1], args.quota_wei)
    factory_calldata = SALT + initcode
    policy = predicted_address(initcode)
    record = {"mode": args.mode, "deployer": dep, "predictedPolicy": policy,
              "demoApp": DEMO_APP, "lockWei": args.lock_wei, "txs": []}

    def save():
        with open(args.out, "w") as f:
            json.dump(record, f, indent=2)

    print(f"[start] deployer {dep} balance {st.get_balance(dep)} wei nonce {st.get_nonce(dep)}")
    print(f"[start] predicted policy {policy} initcode {len(initcode)} bytes mode {args.mode}")

    # ---- simulation (always) -------------------------------------------
    est = int(st.rpc("eth_estimateGas", [{
        "from": dep, "to": FACTORY, "data": "0x" + factory_calldata.hex()}]), 16)
    record["estimateGas"] = est
    print(f"[sim] eth_estimateGas(factory deploy) = {est}")
    if est > args.gas:
        raise RuntimeError(f"estimate {est} exceeds --gas {args.gas}")
    if args.mode == "sponsored":
        ctx = canonical_ctx(dep, st.get_nonce(dep), args.gas, FACTORY, factory_calldata)
        data = "0x1e0cf379" + st.enc_uint(32).hex() + ctx.hex()
        out = st.rpc("eth_call", [{"from": dep, "to": FAUCET_SPONSOR,
                                   "data": data, "gas": hex(args.gas)}, "latest"])
        record["faucetWillPaySim"] = out
        print(f"[sim] FaucetSponsor.willPay(ctx) eth_call -> {out}")
        if int(out, 16) != 1:
            raise RuntimeError("FaucetSponsor simulation declined; not broadcasting")
    else:
        need = args.gas * GWEI + args.lock_wei
        bal = st.get_balance(dep)
        print(f"[sim] direct mode needs ~{need} wei, deployer has {bal}")
        if bal < need:
            raise RuntimeError("deployer balance too low for direct deployment + lock")
    save()
    if not args.broadcast:
        print("[sim] simulation only; pass --broadcast to deploy")
        return

    # ---- broadcast -------------------------------------------------------
    def send(raw, kind):
        txh = st.send_raw(raw)
        rc = st.wait_receipt(txh)
        entry = {"kind": kind, "tx": txh, "status": int(rc["status"], 16),
                 "gasUsed": int(rc["gasUsed"], 16)}
        if rc.get("contractAddress"):
            entry["contract"] = rc["contractAddress"]
        record["txs"].append(entry)
        save()
        print(f"[{kind}] tx {txh} status {entry['status']} gas {entry['gasUsed']}")
        if entry["status"] != 1:
            raise RuntimeError(f"tx {txh} ({kind}) reverted")
        return entry

    if args.mode == "sponsored":
        raw = st.build_sponsored(dep_priv, st.get_nonce(dep), FACTORY,
                                 factory_calldata, args.gas, FAUCET_SPONSOR)
        send(raw, "deploy:sponsored-create2")
    else:
        nonce = st.get_nonce(dep)
        fields = [st.CHAIN_ID, nonce, 0, GWEI, args.gas, b"", args.lock_wei, initcode, []]
        sighash = st.keccak256(b"\x02" + st.rlp(fields))
        v, r, s = st.sign(dep_priv, sighash)
        entry = send(b"\x02" + st.rlp(fields + [v, r, s]), "deploy:direct-create")
        policy = entry["contract"]
        record["policy"] = policy

    if args.mode == "sponsored" and args.lock_wei > 0:
        raw = st.build_type2(dep_priv, st.get_nonce(dep), policy,
                             st.selector("fundAndLock()"), 150_000,
                             value=args.lock_wei, max_fee=GWEI)
        send(raw, "registry:fundAndLock")
    record["policy"] = policy

    # ---- verify on-chain -------------------------------------------------
    code = st.rpc("eth_getCode", [policy, "latest"])
    code_bytes = bytes.fromhex(code[2:])
    checks = {
        "codeBytes": len(code_bytes),
        "willPaySelectorPresent": bytes.fromhex("1e0cf379") in code_bytes,
        "withdrawSelectorPresent": st.selector("withdraw(uint256)") in code_bytes,
        "claimSelectorPresent": st.selector("claim()") in code_bytes,
        "owner": "0x" + st.eth_call(policy, "0x" + st.selector("owner()").hex())[-40:],
        "registryCapWei": st.call_uint(REGISTRY, "maxGasPriceOf(address)", st.enc_addr(policy)),
        "lockedWei": st.call_uint(REGISTRY, "lockedBalanceOf(address)", st.enc_addr(policy)),
        "quotaA": st.call_uint(policy, "quotaOf(address)", st.enc_addr(roles["A"][1])),
        "quotaB": st.call_uint(policy, "quotaOf(address)", st.enc_addr(roles["B"][1])),
        "targetAllowed": st.call_uint(policy, "targetAllowed(address)", st.enc_addr(DEMO_APP)),
    }
    record["verify"] = checks
    save()
    print(f"[verify] {json.dumps(checks)}")
    assert checks["codeBytes"] > 0 and checks["willPaySelectorPresent"]
    assert checks["withdrawSelectorPresent"] and checks["claimSelectorPresent"]
    assert checks["owner"].lower() == dep.lower(), "owner mismatch"
    assert checks["registryCapWei"] == 2 * GWEI, "registry cap mismatch"
    assert checks["lockedWei"] == args.lock_wei, "locked balance mismatch"
    print(f"[done] QuotaPolicy v3 at {policy}; record in {args.out}")


if __name__ == "__main__":
    main()
