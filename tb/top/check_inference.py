"""
Independent check of the chip's first inference, from tb_top's bus trace.

tb_top records what the firmware did at the CPU bus (infer_trace.txt):
every S4 it read from the SICU, the 32 feature pairs it wrote to the
accelerator, and the logits the host result is based on. This script
recomputes both from first principles, without the firmware's C code:

  1. history: the firmware's rules on the S4 reads -- a saturated window
     with no history is dropped, otherwise it repeats the previous value;
     the first inference runs on the first 32 values, oldest first
  2. features: (s4 - mu) * 1/sd in Q8.8, mu and 1/sd from the image header
     (docs/firmware-arithmetic.md section 1), the same value on both inputs
  3. logits: python/ml/fixed_lstm.py, the bit-exact model of the accelerator

    python3 tb/top/check_inference.py infer_trace.txt rtl/weights
"""
import os
import sys

ROOT = os.path.abspath(os.path.join(os.path.dirname(__file__), "..", ".."))
sys.path.insert(0, os.path.join(ROOT, "python", "ml"))
import fixed_lstm  # noqa: E402

HIST_LEN = 32


def normalise(s4_q412, mu, invsd):
    s4_q88 = (s4_q412 + 8) >> 4
    out = ((s4_q88 - mu) * invsd + 128) >> 8
    return max(-32768, min(32767, out))


def main(trace, weights_dir):
    reads, feats, logits = [], [], None
    for line in open(trace):
        p = line.split()
        if not p:
            continue
        if p[0] == "R" and not feats:
            reads.append((int(p[1]), int(p[2])))
        elif p[0] == "F":
            feats.append((int(p[1]), int(p[2])))
        elif p[0] == "L":
            logits = [int(v) for v in p[1:4]]

    errors = 0

    def chk(what, ok, detail=""):
        nonlocal errors
        print(("pass  " if ok else "FAIL  ") + what + ("" if ok else "  " + detail))
        errors += 0 if ok else 1

    hist, last = [], 0
    for s4, sat in reads:
        if sat:
            if not hist:
                continue
            s4 = last
        last = s4
        hist.append(s4)
    print("       firmware read %d S4 windows, %d dropped as saturated, "
          "%d feature pairs written" % (len(reads), len(reads) - len(hist), len(feats)))
    chk("history: 32 values when the first inference started", len(hist) == HIST_LEN,
        "got %d" % len(hist))
    chk("accelerator fed exactly 32 timesteps", len(feats) == HIST_LEN, "got %d" % len(feats))
    if len(hist) < HIST_LEN or len(feats) < HIST_LEN or logits is None:
        print("FAIL: first inference, trace incomplete")
        return 1

    slots = fixed_lstm.read_slots(os.path.join(weights_dir, "weights.hex"))
    mu, invsd = fixed_lstm.s16(slots[0]), fixed_lstm.s16(slots[2])
    x = [normalise(h, mu, invsd) for h in hist[:HIST_LEN]]
    got = [fixed_lstm.s16(a) for a, _ in feats[:HIST_LEN]]
    bad = [t for t in range(HIST_LEN) if got[t] != x[t]]
    chk("features: normalised S4, oldest first", not bad,
        "first mismatch at timestep %d: fed %d, expected %d" % (bad[0], got[bad[0]], x[bad[0]])
        if bad else "")
    chk("features: same value on both inputs", all(a == b for a, b in feats[:HIST_LEN]))

    want = fixed_lstm.logits(slots, x, x, fixed_lstm.load_luts(weights_dir))
    print("       chip logits %s, Python model %s" % (logits, want))
    chk("logits bit-identical to the Python model", logits == want)

    print("PASS: first inference matches the independent model" if errors == 0
          else "FAIL: first inference, %d errors" % errors)
    return 1 if errors else 0


if __name__ == "__main__":
    sys.exit(main(sys.argv[1], sys.argv[2] if len(sys.argv) > 2 else os.path.join(ROOT, "rtl", "weights")))
