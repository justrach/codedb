#!/usr/bin/env python3
"""Generate a codedb release-signing Ed25519 seed. Never commit the seed."""
from __future__ import annotations

import argparse
import os
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parents[1]
sys.path.insert(0, str(ROOT / "scripts"))
from ed25519_pure import publickey  # noqa: E402


def main() -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument(
        "--out-dir",
        required=True,
        help="Directory to write new seed/public hex files",
    )
    args = parser.parse_args()
    seed = os.urandom(32)
    public = publickey(seed)
    out = Path(args.out_dir)
    out.mkdir(mode=0o700, parents=True, exist_ok=True)
    seed_path = out / "codedb-release-signing-seed.hex"
    pub_path = out / "codedb-release-signing-pub.hex"
    if pub_path.exists():
        parser.error(f"public key already exists at {pub_path}")
    fd = os.open(seed_path, os.O_WRONLY | os.O_CREAT | os.O_EXCL, 0o600)
    with os.fdopen(fd, "w") as seed_file:
        seed_file.write(seed.hex() + "\n")
    with pub_path.open("x") as pub_file:
        pub_file.write(public.hex() + "\n")
    sys.stdout.write(f"wrote {seed_path} (0600) and {pub_path}\n")
    return 0


if __name__ == "__main__":
    raise SystemExit(main())
