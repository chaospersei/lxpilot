"""Verify the two private helpers against an authorized router without changing networking.
Token on stdin only. A 0700 directory contains its temporary 0600 configuration.
"""
import json
import os
from pathlib import Path
import re
import subprocess
import sys
import tempfile
import time


def main():
    if len(sys.argv) != 5 or sys.stdin.isatty():
        sys.exit("Expected helper directory, gateway, HTTPS port, certificate pin and token on stdin")
    _, binaries, gateway, port, pin = sys.argv
    pin = pin.replace(":", "").lower()
    token = sys.stdin.readline().rstrip("\r\n")
    if not re.fullmatch("[a-f0-9]{64}", token):
        sys.exit("Invalid token format")
    os.umask(0o077)
    with tempfile.TemporaryDirectory(prefix="lxpilot-auto-") as name:
        folder = Path(name)
        config, policy = folder / "home.json", folder / "policy.json"
        policy.write_bytes((Path.home() / "Library/Application Support/LxPilot/vpn-only.json").read_bytes())
        config.write_text(json.dumps(dict(gateway=gateway, port=port, fingerprint=pin, token=token)))
        previous = None
        for _ in range(4):
            proof = subprocess.run([Path(binaries) / "LxGuardHome", folder], timeout=10, capture_output=True)
            revision = proof.stdout.strip()
            if proof.returncode or not re.fullmatch(rb"[0-9a-f]{16}", revision):
                print("Home check status", proof.returncode)
                previous = None
            elif previous == revision:
                for kind in ("A", "AAAA"):
                    cmd = [Path(binaries) / "LxGuardDNS", "--verify-home", config, policy, revision, kind]
                    result = subprocess.run(cmd, capture_output=True, timeout=5)
                    if result.returncode:
                        sys.exit("DNS verification failed for " + kind + ", status " + str(result.returncode))
                print("PASS: verified two observations, DNS permission, HTTPS A and AAAA in LxWrt pools")
                return
            else:
                previous = revision
            time.sleep(1)
        sys.exit("No two consecutive authenticated observations")


if __name__ == "__main__":
    main()
