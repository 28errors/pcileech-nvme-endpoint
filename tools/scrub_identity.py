#!/usr/bin/env python3
"""Replace the reference device's personal identifiers in the Identify images.

The RTL reads 32-bit little-endian words from these .mem files. This script
loads the words as bytes, patches the fields that identify a specific physical
drive, and writes the words back in the same format.

Patched:
  id_ctrl.mem  SN (bytes 4:24), SUBNQN (bytes 768:1024)
  id_ns.mem    NSZE/NCAP/NUSE (0:24), NGUID (104:120), EUI64 (120:128)

The model and firmware strings are the reference device's public values; the
serial, NQN, EUI64 and NGUID are synthetic. Run from the repository root or
pass the rom directory as the first argument.
"""

from pathlib import Path
import sys

ROOT = Path(__file__).resolve().parent.parent
ROM = Path(sys.argv[1]) if len(sys.argv) > 1 else ROOT / "rtl" / "rom"


def load_mem(path: Path) -> bytearray:
    words = [int(line.strip(), 16) for line in path.read_text().splitlines() if line.strip()]
    return bytearray().join(w.to_bytes(4, "little") for w in words)


def save_mem(path: Path, data: bytearray) -> None:
    if len(data) % 4:
        raise ValueError(f"{path}: length is not a multiple of 4")
    with path.open("w", newline="\n") as f:
        for i in range(0, len(data), 4):
            f.write(f"{int.from_bytes(data[i:i + 4], 'little'):08x}\n")


def main() -> None:
    ctrl = ROM / "id_ctrl.mem"
    data = load_mem(ctrl)
    data[4:24] = b"PUBLIC0000000001" + b" " * 4
    nqn = b"nqn.2026-12.example:nvme:public-endpoint"
    data[768:1024] = nqn.ljust(256, b"\x00")
    save_mem(ctrl, data)

    ns = ROM / "id_ns.mem"
    data = load_mem(ns)
    for off in (0, 8, 16):
        data[off:off + 8] = (256).to_bytes(8, "little")
    data[104:120] = bytes.fromhex("00000000000000000200000000000001")
    data[120:128] = bytes.fromhex("0200000000000001")
    save_mem(ns, data)

    print("scrubbed", ctrl.name, "and", ns.name)


if __name__ == "__main__":
    main()
