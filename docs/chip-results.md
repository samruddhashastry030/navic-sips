# NavIC-SIPS chip results

Where the chip stands. The last review saw a trained model; this covers what
happened since — the model now runs inside a verified, signed-off SoC.

---

## 1. The headline

**The chip works in simulation and signs off physically.**

Driven only through its pins, with sustained S4 around 0.87 from prompt I/Q,
the chip boots, loads its weights from external flash over SPI, verifies
them, measures scintillation, runs the trained model, and publishes **SEVERE
with confidence 10** to the host — raising the interrupt line, which the host
clears with a register write. On request it runs its self-test and reports
pass, and it reports FAIL when the accelerator is deliberately damaged.
Both fail-safes force safe outputs.

The same design passes SKY130 signoff with timing closed at every corner,
and the laid-out netlist behaves exactly like the RTL: the same pin-level
test, run at gate level on the final layout (RUN_hier10), publishes the same
logits, class and confidence, and passes the self-test.

---

## 2. Verification

Every block is real RTL — no stubs anywhere. Firmware runs on the real
PicoRV32 from a boot ROM.

| Test | What it proves |
|---|---|
| Block testbenches | Each block against golden vectors from the Python model |
| `tb_soc_bus` | 65 checks on the system bus and all eight targets, including CPU sleep: the clock stops only after the CPU has seen its last ready, no request is served while it sleeps, and both wake-up sources work |
| System tests (6) | Firmware boots, loads weights, infers, publishes |
| `tb_top` | The whole chip through its pins only, as the receiver sees it, including the self-test (passes on a good chip, fails on a corrupted gate table) and the debug UART lines |
| `tb/top/check_inference.py` | The firmware's first inference, recorded at the CPU bus, recomputed independently: S4 history from the SICU reads, normalisation, order, and logits from the bit-exact Python model |
| `tb_top -DBAD_FLASH` | A corrupted flash image: fault pin after exactly three framed 0x03 reads, never ready, safe loop settings, "SIPS1 flash fault" on the UART |
| `tb_scrub` | A weight bit corrupted while running is detected and repaired |
| `tb/top/run_config.sh` | The firmware takes its margin, confidence scale and loop codes from the flash image; an image without the self-test reference fails the self-test |
| `python/ml/fixed_lstm.py` | Bit-exact Python model of the accelerator (64/64 golden vectors), used to compute the self-test reference |
| `tb/accel` | The accelerator's clock gate: golden results, clock stops when idle, no glitches |
| Gate-level, accelerator (`tb/gls/acc`) | The hardened accelerator netlist, clock tree and gate cell included |
| Gate-level, whole chip (`tb/gls/chip`) | `tb_top` on the final layout netlists (RUN_hier10): same logits, class, confidence and S4 as RTL, with the CPU sleeping between windows (ready pin on the same cycle as RTL); boot message, self-test and both fail-safes pass (41 min). The script first checks the layout's boot ROM holds today's firmware |

`tb/system`, an older suite of hand-assembled partial SoCs, was retired on
28 Nov 2026: it predated the real top level and had drifted from it. Its two
checks not covered elsewhere (an independent check of the inference, and a
corrupted flash image) now run against the real chip in `tb/top`.

**Every test was shown to fail when the design is broken**, not merely to
pass. Deliberate faults — a wrong weight bit, a swapped lookup table, a
missing strobe, a chip-select held low — were each injected and each caught.

Four bugs were found this way that no block-level test could have:

- the system bus accepting one CPU request twice, which corrupted every
  memory read
- the firmware feeding a saturated first window into its history, so every
  first prediction after power-up used one garbage sample
- a missing hardware strobe, which meant **the host would never have
  received a single result or interrupt** — the chip's entire purpose,
  silently absent, with all internal tests passing
- an unsynchronised reset that could leave flip-flops metastable at power-up

---

## 3. Physical signoff (SKY130, LibreLane)

Hierarchical build: CPU, LSTM accelerator and SICU hardened as macros,
placed with the two SRAMs on the chip top. Current run: RUN_hier10 (7 Dec
2026: CPU sleep; RUN_hier8 before it added the self-test and UART changes).
The worst setup path is the accelerator's start signal from the bus into the
accelerator's own clock-gate latch; its slack moves with placement (+2.89 ns
in RUN_hier8, +3.25 ns in RUN_hier9).

| | |
|---|---|
| Die | 2000 x 1200 um (2.4 mm2) |
| Macros | cpu_core 640x560, acc_core 520x420, sicu 460x400 um; SRAMs 2 KB weights, 1 KB data |
| Clock | 33 ns (~30 MHz) |
| Setup, worst corner | **+1.79 ns** |
| Hold, worst corner | **+0.096 ns** |
| Power | **~36 mW** (tt; 29-42 mW across the nine corners; default activity, see note) |
| KLayout DRC / LVS / antenna | **0 / 0 / 0** |
| Max-slew / max-cap warnings | 67 / 11 (not signoff errors; RUN_hier4 had 98 / 21) |

**Accelerator power, measured.** From switching activity recorded in a
gate-level simulation of the hardened accelerator (tb/gls/acc, OpenSTA,
tt): **3.28 mW while computing, 66 uW idle** with its clock gated. A
forecast takes 3.3 ms, about **11 uJ**. Of the idle 66 uW, nearly all is
eight clock buffers ahead of the gate cell (~7 uW each).

**CPU power, measured.** Same method on the CPU macro inside the
whole-chip gate-level run (`tb/gls/chip/run.sh power`, cycles
400,000-420,000, firmware in its main loop, tt): **7.07 mW** -- flip-flops
3.46 mW, clock tree 2.89 mW, logic 0.72 mW, leakage 0.2 uW. About 90% is
the clock itself, so it is nearly the same whether the code computes or
polls. That measurement is from before CPU sleep (next paragraph), with
the clock's activity taken from its SDC definition; taking it from the
recording instead, as the script now does so that a stopped clock shows,
gives 5.95 mW for the same running CPU. Compare windows within one
method.

**CPU sleep.** The firmware now stops the CPU's clock while it waits
(SYS+0x14; a SKY130 clock-gate cell in the chip top, `rtl/soc_bus.sv`).
A new S4 window or a host self-test request restarts it; both are the
latched flags the firmware already used, so none is missed. Per 10 s window
the CPU is awake about 24,400 cycles for bookkeeping (mostly the weight
scrub, measured in `tb_top`) plus ~101,000 for the forecast: about 4 ms,
so it sleeps ~99.96% of the time. Measured on RUN_hier10 from gate-level
activity (`tb/gls/chip/run.sh power`, the clock's activity from the
recording, tt): **5.95 mW awake, 0.18 uW asleep** (leakage only; every
internal and switching term zero), so **~2.6 uW on average**, from ~6-7 mW
before. Not included: the clock gate cell and the few top-level clock
buffers ahead of it, which keep toggling (a few tens of uW, by the
accelerator's ~7 uW per buffer), and the bus and ROM activity that polling
used to cause, which sleep also removes. The bus tests check the two rules
that keep the CPU from losing a bus handshake while its clock is stopped
(each shown to fail when removed: without them one UART byte was sent 11
times).

Power note: the 39.5 uW previously listed here was wrong. The post-route
report of the earlier hierarchical run (RUN_hier2, 57-openroad-stapostpnr,
nom_tt_025C_1v80) gives 36.5 mW total: clock tree 4.4 mW, flip-flops 5.0 mW,
combinational 24.2 mW, macros 2.9 mW, leakage 28 uW. Activity is the tool's
default, not a real workload; a VCD-driven report will refine it.
RUN_hier8 gave 36.56 mW at nom_tt_025C_1v80 and 29.3-42.1 mW across the
nine corners (lowest at ss/100 C/1.60 V, highest at ff/-40 C/1.95 V). The
single `power__total` in LibreLane's metrics.json, 42.09 mW, is that
highest corner.

Magic DRC reports ~8.4 million violations, all inside the vendor SRAM
macros: it does not apply the foundry's bitcell rule exemptions. The count
is the same with stub logic as with the full chip, KLayout reports zero on
the same layout, and LVS is clean. **If the shuttle's precheck requires
Magic DRC, this needs a waiver** — worth asking about early.

Remaining: 67 max-slew and 11 max-cap warnings on the chip top (RUN_hier4
had 98 and 21, the flat build 1,128 and 149). Not signoff errors, but they
mean the timing numbers carry more uncertainty than the slack figures
suggest. The worst is -0.32 ns of slew slack on one net inside the
accelerator macro (unchanged since RUN_hier4).

**SRAM address pins.** The SRAM timing models limit the address and
write-mask pins to a 0.04 ns input transition, below what any SKY130 buffer
reaches through a routed wire (best ~0.043 ns). These pins account for 34
of the slew warnings and cannot be fixed by the flow. They also made
OpenROAD's post-routing repair stop (RSZ-0090) once the self-test change
moved the glue logic, because the pins shared nets with the CPU address
bus. In the layout build each of the 34 pins now has its own buffer and a
short net (`sram_pin_*` in `rtl/navic_sips_top.sv`) that the resizer leaves
alone, so the bus behind them is repaired normally. Turning post-routing
repair off instead (RUN_hier5b) also signed off, but tripled the glue-logic
slew warnings.

**Transition headroom.** As with the clock (layout at 27 ns, signoff at
33 ns), the chip top is laid out to a 1.0 ns transition target and signed
off against the cells' 1.5 ns limit (`pnr.sdc` vs `base.sdc`). Without it
(RUN_hier7), antenna diodes and wire added after the last repair pushed one
glue net to ~2.0 ns at the slow corner.

---

## 4. Decisions taken, with the numbers behind them

**One frequency band, not two.** The L2 band is worth 0.021 F1. Dropping it
saves ~178,000 um2 and removes the requirement that the receiver expose both
bands. The shipping model uses S4 on L1 only.

**No CORDIC.** It existed for a square root the SICU now does internally,
and for a phase arctangent serving sigma-phi — a feature we cannot validate
and do not use. Both dropped.

**Keep the accelerator, clock-gated.** Software on the CPU computes the same
logits bit for bit in 3.3 million cycles (109 ms of each 10 s), so the
accelerator is not needed for speed. It is kept for energy: 101,100 cycles
per forecast, and with a clock gate (one sky130_fd_sc_hd__dlclkp_2) it
idles at 66 uW instead of an estimated ~2.5 mW. See experiments/README.md.

**Chip clock 33 ns (~30 MHz).** Nothing is throughput-bound: the SICU
produces one result per 10 s, inference takes 3 ms. Every block closes at
this clock at every corner.

**Firmware in ROM.** 1,120 bytes in a 2 KB ROM, synthesised into silicon.
It cannot be changed after tape-out. What a retrained model or the receiver
interface may need to change -- the SEVERE decision margin, the confidence
scale and the loop-setting codes -- comes from a config block in the flash
image (rtl/weights/WEIGHT_FORMAT.md, python/ml/config_block.py), with the
shipping values as built-in fallbacks. The weights and that block are
updatable in flash; the code that loads them is not.

---

## 5. What is left

**Shuttle integration.** Pads or the shuttle's wrapper, its pin positions,
power entry and precheck rules (including the Magic DRC waiver for the
SRAMs). This is the main physical task left, and it depends on which
shuttle the chip goes on.

**Interface specifications not yet agreed with the receiver side:**

- the **host bus timing** — how long the host holds data after the clock
  edge. The current constraint is a placeholder, and it determined a real
  hold-timing fix.
- the **loop-setting codes** — the firmware writes a 3-bit PLL bandwidth
  code, but nothing defines what each code means in hertz. The KPI
  experiment gives the values we want (5 / 15 / 50 Hz); the mapping to codes
  is an interface decision. The codes now live in the flash image, so this
  can be settled after tape-out.

**Operating point.** Recall is a dial. The model currently catches 60% of
severe events at 58% precision; tuned for recall it catches **72% at 44%**.
For a receiver a false alarm costs a briefly noisier tracking loop while a
miss can cost lock — so the higher-recall point is arguably right, but that
is a systems judgement rather than a machine-learning one.

**Ground-station data.** Everything rests on COSMIC-2 satellite-to-satellite
measurements. The model transfers well across season, year and region, but
the observing geometry differs from a receiver on the ground looking up.
That is the one limitation we cannot test our way around.
