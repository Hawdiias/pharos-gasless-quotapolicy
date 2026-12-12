#!/usr/bin/env python3
"""deploy.py — deploy + configure + Registry-integrate QuotaPolicy v2 on
Pharos Atlantic using the sponsored_tx.py primitives (forge script cannot
talk to this RPC: it rejects forge's block queries with PARAM_VERIFY_ERROR).

Steps (all transactions are plain type-2 at maxFee 1 gwei / priority 0,
i.e. an effective price of the 1 gwei base fee):
  0. (optional) withdraw the previous policy's balance back to the deployer
  1. create DemoApp
  2. create QuotaPolicy(registry)
  3. rehearsal configuration (allowlists, gas cap, quotas, vouchers)
  4. Sponsor Registry integration, mirroring the reference sponsors:
     setRegistryMaxGasPrice(cap) then fundAndLock{value: lock}()
  5. verify the Registry state (maxGasPriceOf / lockedBalanceOf)

Every transaction hash + gasUsed is recorded to the --out JSON file
incrementally, so a mid-run failure still leaves a full record.

Usage:
    python3 tools/deploy.py --keys ~/.pharos-burner/roles.json \
        --withdraw-from 0x<oldPolicy> --lock-wei 1500000000000000 \
        --registry-cap-gwei 2 --out deploy-v2.json
"""

import argparse
import json
import os
import sys

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import sponsored_tx as st

GWEI = 10 ** 9
REGISTRY = "0x6971878D08a820dCd2ac83a879752788aDE4F6C5"
REPO_ROOT = os.path.dirname(os.path.dirname(os.path.abspath(__file__)))
RESERVE_WEI = 4 * 10 ** 14  # deployer keeps at least this much after the lock


def load_artifact(name):
    # out/<Contract>.sol/<Contract>.json
    path = os.path.join(REPO_ROOT, "out", name, name.split(".")[0] + ".json")
    with open(path) as f:
        art = json.load(f)
    return bytes.fromhex(art["bytecode"]["object"][2:])


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--keys", required=True)
    ap.add_argument("--withdraw-from", help="previous policy address to drain back to the deployer first")
    ap.add_argument("--lock-wei", type=int, default=1500000000000000)
    ap.add_argument("--registry-cap-gwei", type=float, default=2.0)
    ap.add_argument("--quota-a-wei", type=int, default=10 ** 16)
    ap.add_argument("--quota-b-wei", type=int, default=10 ** 16)
    ap.add_argument("--out", required=True)
    args = ap.parse_args()

    with open(args.keys) as f:
        keys = json.load(f)
    roles = {}
    for name, entry in keys.items():
        priv = bytes.fromhex(entry["privateKey"][2:])
        roles[name] = (priv, st.privkey_to_address(priv))
    dep_priv, dep_addr = roles["deployer"]
    record = {"deployer": dep_addr, "txs": []}

    def save():
        with open(args.out, "w") as f:
            json.dump(record, f, indent=2)

    def send(to, data, gas, value=0, kind="call"):
        nonce = st.get_nonce(dep_addr)
        if to is None:  # contract creation: empty `to` field
            fields = [st.CHAIN_ID, nonce, 0, GWEI, gas, b"", value, data, []]
            sighash = st.keccak256(b"\x02" + st.rlp(fields))
            v, r, s = st.sign(dep_priv, sighash)
            raw = b"\x02" + st.rlp(fields + [v, r, s])
        else:
            raw = st.build_type2(dep_priv, nonce, to, data, gas, value=value, max_fee=GWEI)
        txh = st.send_raw(raw)
        rc = st.wait_receipt(txh)
        entry = {"kind": kind, "tx": txh, "status": int(rc["status"], 16),
                 "gasUsed": int(rc["gasUsed"], 16)}
        if rc.get("contractAddress"):
            entry["contract"] = rc["contractAddress"]
        if to:
            entry["to"] = to
        record["txs"].append(entry)
        save()
        print(f"[{kind}] tx {txh} status {entry['status']} gas {entry['gasUsed']}")
        if entry["status"] != 1:
            raise RuntimeError(f"tx {txh} ({kind}) reverted")
        return entry

    def call_data(sig, *abi_args):
        return st.selector(sig) + b"".join(abi_args)

    print(f"[start] deployer {dep_addr} balance {st.get_balance(dep_addr) / 1e18:.6f} PHRS")

    # ---- step 0: recover the previous policy's balance -------------------
    if args.withdraw_from:
        old = args.withdraw_from
        old_bal = st.get_balance(old)
        owner = "0x" + st.eth_call(old, "0x" + st.selector("owner()").hex())[-40:]
        print(f"[withdraw] old policy {old} balance {old_bal / 1e18:.6f} PHRS owner {owner}")
        if old_bal > 0:
            if owner.lower() != dep_addr.lower():
                raise RuntimeError("deployer is not the old policy's owner; cannot withdraw")
            send(old, call_data("withdraw(address,uint256)", st.enc_addr(dep_addr), st.enc_uint(old_bal)),
                 100_000, kind="withdraw-old-policy")
        print(f"[withdraw] deployer balance now {st.get_balance(dep_addr) / 1e18:.6f} PHRS")

    # ---- steps 1-2: deploy ------------------------------------------------
    app_code = load_artifact("DemoApp.sol")
    app = send(None, app_code, 600_000, kind="create")["contract"]
    record["app"] = app
    print(f"[deploy] DemoApp {app}")

    policy_code = load_artifact("QuotaPolicy.sol") + st.enc_addr(REGISTRY)
    pol_entry = send(None, policy_code, 2_400_000, kind="create")
    policy = pol_entry["contract"]
    record["policy"] = policy
    save()
    print(f"[deploy] QuotaPolicy {policy}")

    # ---- step 3: configuration --------------------------------------------
    accept_sel = st.selector("accept(uint256)")
    ping_sel = st.selector("ping()")
    addrA, addrB = roles["A"][1], roles["B"][1]
    config = [
        ("setTargetAllowed(address,bool)", (st.enc_addr(app), st.enc_uint(1))),
        ("setSelectorAllowed(address,bytes4,bool)", (st.enc_addr(app), accept_sel + b"\x00" * 28, st.enc_uint(1))),
        ("setSelectorAllowed(address,bytes4,bool)", (st.enc_addr(app), ping_sel + b"\x00" * 28, st.enc_uint(1))),
        ("setGasCap(uint256,uint256)", (st.enc_uint(1_000_000), st.enc_uint(2 * GWEI))),
        ("setMaxValue(uint256)", (st.enc_uint(0),)),
        ("setCooldown(uint256)", (st.enc_uint(0),)),
        ("setQuota(address,uint256)", (st.enc_addr(addrA), st.enc_uint(args.quota_a_wei))),
        ("setQuota(address,uint256)", (st.enc_addr(addrB), st.enc_uint(args.quota_b_wei))),
        ("setVoucherConfig(address,bool)", (st.enc_addr(dep_addr), st.enc_uint(1))),
    ]
    for sig, abi_args in config:
        send(policy, call_data(sig, *abi_args), 100_000, kind=f"config:{sig.split('(')[0]}")

    # ---- step 4: Registry integration --------------------------------------
    cap_wei = int(args.registry_cap_gwei * GWEI)
    send(policy, call_data("setRegistryMaxGasPrice(uint256)", st.enc_uint(cap_wei)),
         150_000, kind="registry:setMaxGasPrice")

    dep_bal = st.get_balance(dep_addr)
    max_lock = dep_bal - RESERVE_WEI - 200_000 * GWEI  # keep reserve + fundAndLock gas
    lock = min(args.lock_wei, max_lock)
    if lock < 8 * 10 ** 14:
        raise RuntimeError(f"deployer balance {dep_bal} too low to lock >= 0.0008 PHRS after reserve")
    if lock != args.lock_wei:
        print(f"[registry] lock clamped to {lock} wei by deployer balance")
    send(policy, call_data("fundAndLock()"), 250_000, value=lock, kind="registry:fundAndLock")
    record["lockWei"] = lock
    record["registryCapWei"] = cap_wei

    # ---- step 5: verify -----------------------------------------------------
    reg_cap = st.call_uint(REGISTRY, "maxGasPriceOf(address)", st.enc_addr(policy))
    reg_lock = st.call_uint(REGISTRY, "lockedBalanceOf(address)", st.enc_addr(policy))
    pol_lock = st.call_uint(policy, "lockedBalance()")
    record["registryState"] = {"maxGasPriceOf": reg_cap, "lockedBalanceOf": reg_lock,
                               "policyLockedBalance": pol_lock}
    record["deployerBalanceAfter"] = st.get_balance(dep_addr)
    save()
    print(f"[verify] REG.maxGasPriceOf(policy) = {reg_cap} | REG.lockedBalanceOf(policy) = {reg_lock} "
          f"| policy.lockedBalance() = {pol_lock}")
    assert reg_cap == cap_wei, "registry cap mismatch"
    assert reg_lock == lock and pol_lock == lock, "registry lock mismatch"
    print(f"[done] deployer balance after: {record['deployerBalanceAfter'] / 1e18:.6f} PHRS")
    print(f"[done] record written to {args.out}")


if __name__ == "__main__":
    main()
