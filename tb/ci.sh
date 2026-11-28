#!/usr/bin/env bash
# Every test that runs without the PDK, as GitHub CI runs it.
#   bash tb/ci.sh            everything (~7 min)
#   bash tb/ci.sh quick      lint, model, firmware, block tests (~1 min)
#   bash tb/ci.sh chip       only the chip-level tests (~6 min)
# Needs iverilog, verilator, riscv64-unknown-elf-gcc, python3 with cocotb.
# Layout and gate-level runs need SKY130 and LibreLane and stay manual
# (flow/librelane/hier, tb/gls).
#
# The testbenches print "PASS: ..." / "FAIL ..." lines rather than set an
# exit code, so each log is checked here: no line may start with FAIL, and
# the expected number of PASS lines must be there.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"; cd "$ROOT"
LOG="$(mktemp -d)"; trap 'rm -rf "$LOG"' EXIT
R=rtl
MODE="${1:-all}"
step () { printf '\n### %s\n' "$1"; }
expect () {   # log file, number of PASS lines
  if grep -q '^FAIL' "$1"; then grep '^FAIL' "$1"; echo "CI: failure in $(basename "$1")"; exit 1; fi
  local n; n=$(grep -c '^PASS' "$1" || true)
  if [ "$n" -ne "$2" ]; then echo "CI: $(basename "$1"): expected $2 PASS lines, got $n"; exit 1; fi
}

if [ "$MODE" != chip ]; then
  step "lint: whole chip, verilator, warnings are errors"
  verilator --lint-only -Wno-TIMESCALEMOD --top-module navic_sips_top \
    $R/lint.vlt $R/*.sv $R/third_party/picorv32.v tb/top/sram_models.sv

  step "accelerator model: Python fixed-point vs the 64 golden vectors"
  python3 python/ml/fixed_lstm.py rtl/weights | tee "$LOG/model"
  expect "$LOG/model" 1

  step "firmware build"
  make -C fw

  step "block tests: cocotb (icarus)"
  ( cd tb/cocotb
    make -s -f Makefile      SIM=icarus SIM_BUILD=sim_build_uart
    make -s -f Makefile.sicu SIM=icarus SIM_BUILD=sim_build_sicu
    make -s -f Makefile.lstm SIM=icarus SIM_BUILD=sim_build_lstm ) 2>&1 | tee "$LOG/cocotb"
  # cocotb prints one summary per run: TESTS=n PASS=n FAIL=0 SKIP=0
  n=$(grep -cE 'TESTS=[0-9]+ +PASS=[0-9]+ +FAIL=0 ' "$LOG/cocotb" || true)
  [ "$n" -eq 3 ] || { echo "CI: a cocotb run failed or did not run ($n of 3 passed)"; exit 1; }

  step "block tests: plain Verilog"
  iverilog -g2012 -o "$LOG/regs.vvp" $R/navic_sips_regs.sv tb/tb_navic_sips_regs.sv
  vvp -n "$LOG/regs.vvp" | tee "$LOG/regs"; expect "$LOG/regs" 1
  iverilog -g2012 -o "$LOG/spi.vvp" $R/spi_master.sv tb/tb_spi_master.sv
  vvp -n "$LOG/spi.vvp" | tee "$LOG/spi";   expect "$LOG/spi" 1
  iverilog -g2012 -o "$LOG/bus.vvp" $R/soc_bus.sv tb/tb_soc_bus.sv 2>/dev/null
  ( cd fw && vvp -n "$LOG/bus.vvp" ) | tee "$LOG/bus"; expect "$LOG/bus" 1
  bash tb/accel/run.sh | tee "$LOG/gate"; expect "$LOG/gate" 1

  [ "$MODE" = quick ] && { echo; echo "CI: quick checks passed"; exit 0; }
fi

step "chip at its pins: tb_top, first inference, corrupted flash, weight scrub"
bash tb/top/run.sh | tee "$LOG/top"; expect "$LOG/top" 4

step "chip at its pins: tunables from the flash image"
bash tb/top/run_config.sh | tee "$LOG/cfg"; expect "$LOG/cfg" 2

echo; echo "CI: all checks passed"
