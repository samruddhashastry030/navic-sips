"""
Is the firmware in a layout's boot ROM the firmware we are testing against?

The boot ROM is synthesized into gates from the firmware image named in the
run's SYNTH_PARAMETERS (FW_HEX). make_configs.py rebuilds the firmware and
points FW_HEX at a copy named by its hash (navic_sips_top/rom/), so each
run records exactly which image it was built with. The gate-level test
compares against an RTL run of today's fw/firmware.hex, so a stale ROM
would show up as a puzzling design difference; this check says so plainly.

    python3 check_rom.py <run>/resolved.json fw/firmware.hex
exit 0: match, or cannot tell (older run); exit 1: mismatch
"""
import json
import os
import re
import sys


def main(cfg, fw):
    try:
        params = json.load(open(cfg)).get("SYNTH_PARAMETERS") or []
    except OSError:
        print("note: %s not found; cannot check which firmware is in the ROM" % cfg)
        return 0
    rom = next((re.sub(r'^FW_HEX="?|"$', "", p) for p in params if p.startswith("FW_HEX")), None)
    if not rom or "/rom/firmware-" not in rom:
        print("note: this run predates ROM tracking; cannot check which firmware is in its ROM")
        return 0
    if not os.path.exists(rom):
        print("note: %s is gone; cannot check which firmware is in the ROM" % rom)
        return 0
    if open(rom, "rb").read() != open(fw, "rb").read():
        print("FAIL: this layout's boot ROM was built from %s, not today's fw/firmware.hex.\n"
              "      Re-run the layout (make_configs.py, then librelane), or test with the\n"
              "      firmware it was built from." % os.path.basename(rom))
        return 1
    print("boot ROM matches today's firmware (%s)" % os.path.basename(rom))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1], sys.argv[2]))
