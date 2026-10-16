"""
Bit-exact integer model of rtl/lstm_accel.sv (and fw/lstm_sw.c), in plain
Python, for computing expected accelerator outputs from a weight image
without torch.

Same arithmetic as the RTL: Q8.8, products summed at full width, one
round-half-up-then-saturate per sum, gates i f g o, 256-entry LUTs over
[-8, +8]. Checked against all 64 golden vectors:
    python3 python/ml/fixed_lstm.py rtl/weights/
"""
import os
import sys

N_FEAT, HIDDEN, SEQ_LEN, N_CLASS = 2, 8, 32, 3
G = 4 * HIDDEN
WIH0 = 5
WHH0 = WIH0 + G * N_FEAT
BIH0 = WHH0 + G * HIDDEN
BHH0 = BIH0 + G
WIH1 = BHH0 + G
WHH1 = WIH1 + G * HIDDEN
BIH1 = WHH1 + G * HIDDEN
BHH1 = BIH1 + G
HEDW = BHH1 + G
HEDB = HEDW + N_CLASS * HIDDEN


def s16(v):
    v &= 0xFFFF
    return v - 0x10000 if v & 0x8000 else v


def sat_round(a):
    r = (a + 128) >> 8          # Python >> floors, as Verilog >>> on signed
    return max(-32768, min(32767, r))


def lut_index(x):
    xc = max(-2048, min(2048, x))
    n = (((xc + 2048) << 8) - (xc + 2048) + 2048) >> 12
    return max(0, min(255, n))


def load_luts(weights_dir):
    def rd(name):
        return [s16(int(l, 16)) for l in open(os.path.join(weights_dir, name))
                if l.strip()]
    return rd("lut_sigmoid.hex"), rd("lut_tanh.hex")


def logits(slots, x0, x1, luts):
    """slots: 1024 slot values (any sign convention); x0, x1: 32 inputs each."""
    w = [s16(v) for v in slots]
    sig, tanh = luts
    h = [[0] * HIDDEN for _ in range(2)]
    c = [[0] * HIDDEN for _ in range(2)]
    for t in range(SEQ_LEN):
        hp = [row[:] for row in h]
        for l in range(2):
            in_w = HIDDEN if l else N_FEAT
            wih, whh = (WIH1, WHH1) if l else (WIH0, WHH0)
            bih, bhh = (BIH1, BHH1) if l else (BIH0, BHH0)
            for u in range(HIDDEN):
                gate = [0] * 4
                for gs in range(4):
                    row = gs * HIDDEN + u
                    acc = (w[bih + row] << 8) + (w[bhh + row] << 8)
                    for k in range(in_w):
                        op = h[0][k] if l else (x1[t] if k else x0[t])
                        acc += w[wih + row * in_w + k] * op
                    for k in range(HIDDEN):
                        acc += w[whh + row * HIDDEN + k] * hp[l][k]
                    ix = lut_index(sat_round(acc))
                    gate[gs] = tanh[ix] if gs == 2 else sig[ix]
                cn = sat_round(gate[1] * c[l][u] + gate[0] * gate[2])
                c[l][u] = cn
                h[l][u] = sat_round(gate[3] * tanh[lut_index(cn)])
    out = []
    for k in range(N_CLASS):
        acc = w[HEDB + k] << 8
        for j in range(HIDDEN):
            acc += w[HEDW + k * HIDDEN + j] * h[1][j]
        out.append(sat_round(acc))
    return out


def read_slots(weights_hex):
    slots = []
    for word in open(weights_hex).read().split():
        v = int(word, 16)
        slots += [v & 0xFFFF, v >> 16]
    return slots


def check_golden(weights_dir):
    slots = read_slots(os.path.join(weights_dir, "weights.hex"))
    luts = load_luts(weights_dir)
    n = bad = 0
    seq = []
    for line in open(os.path.join(weights_dir, "golden_vectors.hex")):
        l = line.strip()
        if not l or l.startswith("//"):
            continue
        if l.startswith("EXP"):
            exp = [s16(int(v, 16)) for v in l.split()[1:4]]
            got = logits(slots, [a for a, _ in seq], [b for _, b in seq], luts)
            if got != exp:
                bad += 1
                print("vector %d: got %s expected %s" % (n, got, exp))
            n += 1
            seq = []
            continue
        a, b = l.split()
        seq.append((s16(int(a, 16)), s16(int(b, 16))))
    print("%s: %d of %d golden vectors bit-exact" % ("FAIL" if bad else "PASS", n - bad, n))
    return bad == 0


if __name__ == "__main__":
    sys.exit(0 if check_golden(sys.argv[1] if len(sys.argv) > 1 else "rtl/weights") else 1)
