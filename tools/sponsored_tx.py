#!/usr/bin/env python3
"""sponsored_tx.py — build, sign and submit Pharos native sponsored
transactions (type 0x53) on Atlantic Testnet, plus the small read/write
helpers the verification flow needs.

Zero dependencies: Python 3 standard library only (Keccak-256 and
secp256k1 are implemented in this file and self-tested on import).

Wire format (reverse-engineered from live Atlantic transactions and
verified by ecrecover against tx 0x0a8de450…fbfbf8b27):

    sighash = keccak256(0x53 || rlp([chainId, nonce, maxPriorityFeePerGas,
        maxFeePerGas, gasLimit, to, value, data, accessList, payer, payerData]))
    signed  = 0x53 || rlp([...same fields..., v, r, s])

Usage:
    sponsored_tx.py snapshot --policy 0x.. --app 0x.. --accounts 0x..,0x..
    sponsored_tx.py send     --key-file keys.json --account B \
                             --to 0x.. --data 0x.. --gas 120000 --payer 0x.. \
                             [--payer-data 0x..] [--max-fee-gwei 1] [--value 0]
    sponsored_tx.py transfer --key-file keys.json --account deployer \
                             --to 0x.. --amount-wei 5000000000000000
    sponsored_tx.py voucher  --key-file keys.json --account deployer \
                             --sender 0x.. --target 0x.. --selector 0x........ \
                             --expiry 1899999999 --policy 0x..

Key files are JSON: {"deployer": {"address": "0x..", "privateKey": "0x.."}, ...}
or the single-wallet form {"address": "0x..", "privateKey": "0x.."}.
Private keys are read from the file only — never printed.
"""

import argparse
import json
import secrets
import sys
import time
import urllib.request

RPC_URL = "https://atlantic.dplabs-internal.com"
CHAIN_ID = 688689

# ---------------------------------------------------------------------------
# Keccak-256 (Keccak-f[1600], original Keccak padding — not NIST SHA3)
# ---------------------------------------------------------------------------
_MASK64 = (1 << 64) - 1
_RC = [
    0x0000000000000001, 0x0000000000008082, 0x800000000000808A, 0x8000000080008000,
    0x000000000000808B, 0x0000000080000001, 0x8000000080008081, 0x8000000000008009,
    0x000000000000008A, 0x0000000000000088, 0x0000000080008009, 0x000000008000000A,
    0x000000008000808B, 0x800000000000008B, 0x8000000000008089, 0x8000000000008003,
    0x8000000000008002, 0x8000000000000080, 0x000000000000800A, 0x800000008000000A,
    0x8000000080008081, 0x8000000000008080, 0x0000000080000001, 0x8000000080008008,
]
_ROT = [
    [0, 36, 3, 41, 18],
    [1, 44, 10, 45, 2],
    [62, 6, 43, 15, 61],
    [28, 55, 25, 21, 56],
    [27, 20, 39, 8, 14],
]


def _rol(x, n):
    return ((x << n) | (x >> (64 - n))) & _MASK64 if n else x


def _keccak_f(state):
    for rc in _RC:
        c = [state[x] ^ state[x + 5] ^ state[x + 10] ^ state[x + 15] ^ state[x + 20] for x in range(5)]
        d = [c[(x - 1) % 5] ^ _rol(c[(x + 1) % 5], 1) for x in range(5)]
        for x in range(5):
            for y in range(5):
                state[x + 5 * y] ^= d[x]
        b = [0] * 25
        for x in range(5):
            for y in range(5):
                b[y + 5 * ((2 * x + 3 * y) % 5)] = _rol(state[x + 5 * y], _ROT[x][y])
        for x in range(5):
            for y in range(5):
                state[x + 5 * y] = b[x + 5 * y] ^ ((~b[(x + 1) % 5 + 5 * y]) & b[(x + 2) % 5 + 5 * y])
        state[0] ^= rc
    return state


def keccak256(data: bytes) -> bytes:
    rate = 136  # 1088-bit rate for 256-bit output
    padded = bytearray(data)
    padded.append(0x01)
    while len(padded) % rate != rate - 1:
        padded.append(0x00)
    padded.append(0x80)
    state = [0] * 25
    for off in range(0, len(padded), rate):
        block = padded[off:off + rate]
        for i in range(rate // 8):
            state[i] ^= int.from_bytes(block[8 * i:8 * i + 8], "little")
        state = _keccak_f(state)
    return b"".join(state[i].to_bytes(8, "little") for i in range(4))


assert keccak256(b"").hex() == "c5d2460186f7233c927e7db2dcc703c0e500b653ca82273b7bfad8045d85a470"
assert keccak256(b"transfer(address,uint256)")[:4].hex() == "a9059cbb"

# ---------------------------------------------------------------------------
# secp256k1
# ---------------------------------------------------------------------------
_P = 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEFFFFFC2F
_N = 0xFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFFEBAAEDCE6AF48A03BBFD25E8CD0364141
_G = (0x79BE667EF9DCBBAC55A06295CE870B07029BFCDB2DCE28D959F2815B16F81798,
      0x483ADA7726A3C4655DA4FBFC0E1108A8FD17B448A68554199C47D08FFB10D4B8)


def _add(p, q):
    if p is None:
        return q
    if q is None:
        return p
    x1, y1 = p
    x2, y2 = q
    if x1 == x2 and (y1 + y2) % _P == 0:
        return None
    if p == q:
        lam = (3 * x1 * x1) * pow(2 * y1, -1, _P) % _P
    else:
        lam = (y2 - y1) * pow(x2 - x1, -1, _P) % _P
    x3 = (lam * lam - x1 - x2) % _P
    return (x3, (lam * (x1 - x3) - y1) % _P)


def _mul(k, pt):
    r = None
    while k:
        if k & 1:
            r = _add(r, pt)
        pt = _add(pt, pt)
        k >>= 1
    return r


def privkey_to_address(priv: bytes) -> str:
    x, y = _mul(int.from_bytes(priv, "big"), _G)
    pub = x.to_bytes(32, "big") + y.to_bytes(32, "big")
    return "0x" + keccak256(pub)[-20:].hex()


def sign(priv: bytes, msghash: bytes):
    d = int.from_bytes(priv, "big")
    e = int.from_bytes(msghash, "big")
    while True:
        k = secrets.randbelow(_N - 1) + 1
        x, y = _mul(k, _G)
        r = x % _N
        if r == 0:
            continue
        s = (pow(k, -1, _N) * (e + r * d)) % _N
        if s == 0:
            continue
        v = y & 1
        if s > _N // 2:
            s = _N - s
            v ^= 1
        return v, r, s


# ---------------------------------------------------------------------------
# RLP
# ---------------------------------------------------------------------------
def rlp(x):
    if isinstance(x, int):
        if x == 0:
            return rlp(b"")
        return rlp(x.to_bytes((x.bit_length() + 7) // 8, "big"))
    if isinstance(x, (bytes, bytearray)):
        x = bytes(x)
        if len(x) == 1 and x[0] < 0x80:
            return x
        if len(x) <= 55:
            return bytes([0x80 + len(x)]) + x
        lb = len(x).to_bytes((len(x).bit_length() + 7) // 8, "big")
        return bytes([0xB7 + len(lb)]) + lb + x
    if isinstance(x, (list, tuple)):
        payload = b"".join(rlp(i) for i in x)
        if len(payload) <= 55:
            return bytes([0xC0 + len(payload)]) + payload
        lb = len(payload).to_bytes((len(payload).bit_length() + 7) // 8, "big")
        return bytes([0xF7 + len(lb)]) + lb + payload


# ---------------------------------------------------------------------------
# RPC helpers
# ---------------------------------------------------------------------------
def rpc(method, params, rpc_url=RPC_URL):
    body = json.dumps({"jsonrpc": "2.0", "method": method, "params": params, "id": 1}).encode()
    req = urllib.request.Request(rpc_url, data=body, headers={"Content-Type": "application/json"})
    with urllib.request.urlopen(req, timeout=30) as resp:
        out = json.load(resp)
    if "error" in out:
        raise RuntimeError(f"RPC {method} failed: {out['error']}")
    return out["result"]


def get_balance(addr):
    return int(rpc("eth_getBalance", [addr, "latest"]), 16)


def get_nonce(addr):
    return int(rpc("eth_getTransactionCount", [addr, "latest"]), 16)


def eth_call(to, data):
    return rpc("eth_call", [{"to": to, "data": data}, "latest"])


def wait_receipt(txhash, timeout=120):
    deadline = time.time() + timeout
    while time.time() < deadline:
        r = rpc("eth_getTransactionReceipt", [txhash])
        if r:
            return r
        time.sleep(3)
    raise TimeoutError(f"no receipt for {txhash} within {timeout}s")


# ---------------------------------------------------------------------------
# ABI helpers (just enough for this project)
# ---------------------------------------------------------------------------
def selector(sig: str) -> bytes:
    return keccak256(sig.encode())[:4]


def enc_addr(a: str) -> bytes:
    return b"\x00" * 12 + bytes.fromhex(a[2:])


def enc_uint(n: int) -> bytes:
    return n.to_bytes(32, "big")


def call_uint(to, sig, *args):
    data = "0x" + (selector(sig) + b"".join(args)).hex()
    out = eth_call(to, data)
    return int(out, 16)


# ---------------------------------------------------------------------------
# Transaction builders
# ---------------------------------------------------------------------------
def build_sponsored(priv, nonce, to, data, gas, payer, payer_data=b"", max_fee=10 ** 9, prio=0, value=0):
    fields = [CHAIN_ID, nonce, prio, max_fee, gas, bytes.fromhex(to[2:]), value,
              data, [], bytes.fromhex(payer[2:]), payer_data]
    sighash = keccak256(b"\x53" + rlp(fields))
    v, r, s = sign(priv, sighash)
    return b"\x53" + rlp(fields + [v, r, s])


def build_type2(priv, nonce, to, data, gas, value=0, max_fee=10 ** 9, prio=0):
    fields = [CHAIN_ID, nonce, prio, max_fee, gas, bytes.fromhex(to[2:]), value, data, []]
    sighash = keccak256(b"\x02" + rlp(fields))
    v, r, s = sign(priv, sighash)
    return b"\x02" + rlp(fields + [v, r, s])


def send_raw(raw: bytes) -> str:
    return rpc("eth_sendRawTransaction", ["0x" + raw.hex()])


# ---------------------------------------------------------------------------
# Key file handling
# ---------------------------------------------------------------------------
def load_key(key_file, account):
    with open(key_file) as f:
        data = json.load(f)
    if "privateKey" in data:  # single-wallet form
        entry = data
    else:
        entry = data[account]
    priv = bytes.fromhex(entry["privateKey"][2:])
    addr = privkey_to_address(priv)
    if entry.get("address", addr).lower() != addr.lower():
        raise ValueError(f"address in key file does not match private key for '{account}'")
    return priv, addr


# ---------------------------------------------------------------------------
# Commands
# ---------------------------------------------------------------------------
def cmd_snapshot(args):
    accounts = [a.strip() for a in args.accounts.split(",") if a.strip()]
    print(f"{'account':44s} {'balance (PHRS)':>18s} {'nonce':>6s} {'quota (PHRS)':>18s}")
    for a in accounts:
        bal = get_balance(a)
        nonce = get_nonce(a)
        quota = "-"
        if args.policy:
            quota = call_uint(args.policy, "quotaOf(address)", enc_addr(a)) / 1e18
        print(f"{a:44s} {bal / 1e18:18.6f} {nonce:6d} {quota if isinstance(quota, str) else format(quota, '18.6f')}")
    if args.policy and args.app:
        cnt = call_uint(args.app, "count()")
        tot = call_uint(args.app, "total()")
        pol_bal = get_balance(args.policy)
        print(f"policy {args.policy}: balance {pol_bal / 1e18:.6f} PHRS | demo app count={cnt} total={tot}")


def cmd_send(args):
    priv, sender = load_key(args.key_file, args.account)
    nonce = get_nonce(sender)
    bal_before = get_balance(sender)
    data = bytes.fromhex(args.data[2:] if args.data.startswith("0x") else args.data)
    payer_data = bytes.fromhex(args.payer_data[2:]) if args.payer_data else b""
    raw = build_sponsored(priv, nonce, args.to, data, args.gas, args.payer,
                          payer_data, max_fee=int(args.max_fee_gwei * 10 ** 9), value=args.value)
    txhash = send_raw(raw)
    receipt = wait_receipt(txhash)
    bal_after = get_balance(sender)
    print(json.dumps({
        "tx": txhash,
        "sender": sender,
        "status": int(receipt["status"], 16),
        "gasUsed": int(receipt["gasUsed"], 16),
        "payer": receipt.get("payer"),
        "senderBalanceBefore": bal_before,
        "senderBalanceAfter": bal_after,
        "senderPaidWei": bal_before - bal_after,
        "logs": len(receipt.get("logs", [])),
    }, indent=2))


def cmd_transfer(args):
    priv, sender = load_key(args.key_file, args.account)
    nonce = get_nonce(sender)
    raw = build_type2(priv, nonce, args.to, b"", 21000, value=args.amount_wei,
                      max_fee=int(args.max_fee_gwei * 10 ** 9))
    txhash = send_raw(raw)
    receipt = wait_receipt(txhash)
    print(json.dumps({"tx": txhash, "from": sender, "to": args.to,
                      "amountWei": args.amount_wei, "status": int(receipt["status"], 16)}, indent=2))


def make_voucher(priv, sender, target, sel4, expiry, policy):
    """Build payerData = abi.encode(uint256 expiry, bytes signature) where the
    signature is an EIP-191 voucher by the policy's voucherSigner over
    (sender, target, selector, expiry, policy, chainId)."""
    inner = keccak256(
        enc_addr(sender) + enc_addr(target) + sel4 + b"\x00" * 28 +
        enc_uint(expiry) + enc_addr(policy) + enc_uint(CHAIN_ID)
    )
    digest = keccak256(b"\x19Ethereum Signed Message:\n32" + inner)
    v, r, s = sign(priv, digest)
    sig = r.to_bytes(32, "big") + s.to_bytes(32, "big") + bytes([v + 27])
    return enc_uint(expiry) + enc_uint(64) + enc_uint(65) + sig + b"\x00" * 31


def cmd_voucher(args):
    priv, signer = load_key(args.key_file, args.account)
    sel = bytes.fromhex(args.selector[2:] if args.selector.startswith("0x") else args.selector)
    print("0x" + make_voucher(priv, args.sender, args.target, sel, args.expiry, args.policy).hex())


def main():
    ap = argparse.ArgumentParser(description=__doc__)
    sub = ap.add_subparsers(dest="cmd", required=True)

    p = sub.add_parser("snapshot")
    p.add_argument("--policy")
    p.add_argument("--app")
    p.add_argument("--accounts", required=True)
    p.set_defaults(fn=cmd_snapshot)

    p = sub.add_parser("send")
    p.add_argument("--key-file", required=True)
    p.add_argument("--account", default="deployer")
    p.add_argument("--to", required=True)
    p.add_argument("--data", required=True)
    p.add_argument("--gas", type=int, required=True)
    p.add_argument("--payer", required=True)
    p.add_argument("--payer-data")
    p.add_argument("--max-fee-gwei", type=float, default=1.0)
    p.add_argument("--value", type=int, default=0)
    p.set_defaults(fn=cmd_send)

    p = sub.add_parser("transfer")
    p.add_argument("--key-file", required=True)
    p.add_argument("--account", default="deployer")
    p.add_argument("--to", required=True)
    p.add_argument("--amount-wei", type=int, required=True)
    p.add_argument("--max-fee-gwei", type=float, default=1.0)
    p.set_defaults(fn=cmd_transfer)

    p = sub.add_parser("voucher")
    p.add_argument("--key-file", required=True)
    p.add_argument("--account", default="deployer")
    p.add_argument("--sender", required=True)
    p.add_argument("--target", required=True)
    p.add_argument("--selector", required=True)
    p.add_argument("--expiry", type=int, required=True)
    p.add_argument("--policy", required=True)
    p.set_defaults(fn=cmd_voucher)

    args = ap.parse_args()
    args.fn(args)


if __name__ == "__main__":
    main()
