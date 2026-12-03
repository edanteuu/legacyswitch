#!/usr/bin/env python3
"""LegacySwitch loop-proof table generator.

Turns origin / reactive / callback transaction hashes into a markdown
table with explorer links, ready to paste into the README proof section
and the DoraHacks submission.

Explorers:
  origin + callback  -> Base Sepolia  https://sepolia.basescan.org
  reactive           -> Lasna         https://lasna.reactscan.net

Usage examples:
  # One loop:
  python3 proof_table.py \
    --loop "Heartbeat reset" \
    --origin 0x<heartbeat tx on Base Sepolia> \
    --reactive 0x<reactive tx on Lasna> \
    --callback 0x<callback tx on Base Sepolia>

  # Several loops (repeat --loop/--origin/--reactive/--callback in order),
  # callback may be "-" for loops that correctly produce no callback
  # (e.g. heartbeat reset, pause edge case):
  python3 proof_table.py \
    --loop "Heartbeat resets countdown" --origin 0xaaa... --reactive 0xbbb... --callback - \
    --loop "Silence past window releases" --origin 0xccc... --reactive 0xddd... --callback 0xeee...

  # Also write the table to a file:
  python3 proof_table.py ... --out proof.md
"""

import argparse
import re
import sys

BASE_EXPLORER = "https://sepolia.basescan.org"
LASNA_EXPLORER = "https://lasna.reactscan.net"
HASH_RE = re.compile(r"^0x[0-9a-fA-F]{64}$")


def short(h: str) -> str:
    return h[:10] + "…" + h[-6:]


def link(h: str, explorer: str) -> str:
    if h == "-":
        return "— (none, by design)"
    return f"[{short(h)}]({explorer}/tx/{h})"


def validate(name: str, h: str) -> None:
    if h != "-" and not HASH_RE.match(h):
        sys.exit(f"error: {name} is not a 0x-prefixed 32-byte tx hash: {h!r}")


def main() -> None:
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    p.add_argument("--loop", action="append", required=True, help="loop label (repeat per loop)")
    p.add_argument("--origin", action="append", required=True, help="origin tx hash on Base Sepolia")
    p.add_argument("--reactive", action="append", required=True, help="reactive tx hash on Lasna")
    p.add_argument("--callback", action="append", required=True, help="callback tx hash on Base Sepolia, or - if none")
    p.add_argument("--out", help="also write the table to this file")
    args = p.parse_args()

    n = len(args.loop)
    if not (len(args.origin) == len(args.reactive) == len(args.callback) == n):
        sys.exit("error: --loop/--origin/--reactive/--callback must be repeated the same number of times")

    rows = []
    for i in range(n):
        validate(f"loop {i+1} origin", args.origin[i])
        validate(f"loop {i+1} reactive", args.reactive[i])
        validate(f"loop {i+1} callback", args.callback[i])
        rows.append(
            f"| {i+1} | {args.loop[i]} | {link(args.origin[i], BASE_EXPLORER)} "
            f"| {link(args.reactive[i], LASNA_EXPLORER)} | {link(args.callback[i], BASE_EXPLORER)} |"
        )

    table = "\n".join([
        "| # | Loop | Origin event (Base Sepolia) | Reactive tx (Lasna) | Callback (Base Sepolia) |",
        "|---|------|------------------------------|---------------------|--------------------------|",
        *rows,
    ])
    print(table)
    if args.out:
        with open(args.out, "w") as f:
            f.write(table + "\n")
        print(f"\nwrote {args.out}", file=sys.stderr)


if __name__ == "__main__":
    main()
