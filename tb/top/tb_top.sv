// tb_top.sv -- the chip, tested only through its pins.
//
// Everything is driven and observed at navic_sips_top's ports, the way the
// receiver baseband would see it: the host bus, the interrupt line, ready and
// fault pins, the SPI pins to a flash chip, and the prompt I/Q pins. The
// testbench looks inside the chip only to COMPUTE what the host should see
// (the accelerator's logits, the SICU's last S4), never to observe results.
//
// This is the test that would have caught the missing pred_valid strobe:
// without it, the host reads class 0 and never sees an interrupt.
//
// RTL runs also record the firmware's first inference at the CPU bus
// (infer_trace.txt): every S4 it reads from the SICU, the 32 features it
// writes to the accelerator, and the logits. tb/top/check_inference.py
// rebuilds the features from those reads with the firmware's rules and
// recomputes the logits with the bit-exact Python model.
//
// -DBAD_FLASH corrupts one byte of the flash image: the chip must raise the
// fault pin after exactly three separately framed reads, never become ready,
// keep safe loop settings, and say so on the UART.
`timescale 1ns/1ps
`default_nettype none
// Firmware tunables the flash image's config block sets (python/ml/
// config_block.py); defaults are the shipping values. tb/top/run_config.sh
// overrides them to prove the firmware reads the block.
`ifndef CFG_MARGIN
 `define CFG_MARGIN 64
`endif
`ifndef CFG_SHIFT
 `define CFG_SHIFT 6
`endif
`ifndef CFG_LOOP0
 `define CFG_LOOP0 32'h020
`endif
`ifndef CFG_LOOP1
 `define CFG_LOOP1 32'h021
`endif
`ifndef CFG_LOOP2
 `define CFG_LOOP2 32'h01B
`endif
// Gate-level runs (tb/gls/chip/run.sh): GLS instantiates the layout netlist,
// which has no parameters, and replaces the three looks inside the chip with
// the values an RTL run recorded (GLS_L0/L1/L2 logits, GLS_S4 report);
// HALF_NS sets the clock (16.5 = the chip's 33 ns).
`ifndef HALF_NS
 `define HALF_NS 5
`endif
module tb_top;
  localparam GAP = 8;                           // cycles between I/Q samples
  // navic_sips_regs register map
  localparam [4:0] A_ID = 5'h00, A_CTRL = 5'h04, A_STATUS = 5'h08,
                   A_INDEX = 5'h0C, A_LOOPCFG = 5'h10, A_IRQST = 5'h14,
                   A_IRQEN = 5'h18;

  reg clk = 0, rst_n = 0;
  always #(`HALF_NS) clk = ~clk;

  // ---- pins -----------------------------------------------------------------
  reg         bus_sel = 0, bus_we = 0;
  reg  [ 4:0] bus_addr = 0;
  reg  [31:0] bus_wdata = 0;
  wire [31:0] bus_rdata;
  wire        bus_ack;
  reg         iq_valid = 0;
  reg  [15:0] iq_i = 0, iq_q = 0;
  wire        spi_cs_n, spi_sclk, spi_mosi, spi_miso;
  reg         bypass_pin = 0;
  wire        irq, ready_pin, fault_pin, uart_tx;

`ifdef GLS
  navic_sips_top dut (
`else
  navic_sips_top #(.FW_HEX("firmware.hex"), .LUT_SIG("lut_sigmoid.hex"),
                   .LUT_TANH("lut_tanh.hex")) dut (
`endif
    .clk_i(clk), .rst_ni(rst_n),
    .bus_sel_i(bus_sel), .bus_we_i(bus_we), .bus_addr_i(bus_addr),
    .bus_wdata_i(bus_wdata), .bus_rdata_o(bus_rdata), .bus_ack_o(bus_ack),
    .iq_valid_i(iq_valid), .iq_i_i(iq_i), .iq_q_i(iq_q),
    .spi_cs_no(spi_cs_n), .spi_sclk_o(spi_sclk), .spi_mosi_o(spi_mosi),
    .spi_miso_i(spi_miso),
    .bypass_pin_i(bypass_pin), .irq_o(irq), .ready_pin_o(ready_pin),
    .fault_pin_o(fault_pin), .uart_tx_o(uart_tx));

  // ---- SPI flash chip on the SPI pins (mode 0, 0x03 READ) --------------------
  reg [7:0]  flash [0:4095];
  reg [7:0]  f_shift_in, f_shift_out;
  reg [2:0]  f_bitcnt;  reg [23:0] f_addr;  reg [2:0] f_state;  reg f_miso;
  integer    k;
  assign spi_miso = spi_cs_n ? 1'bz : f_miso;
  initial begin
    for (k = 0; k < 4096; k = k + 1) flash[k] = 8'hFF;
    $readmemh("flash.hex", flash);
`ifdef BAD_FLASH
    flash[1000] = flash[1000] ^ 8'h01;          // one bit, inside the weights
`endif
  end
  // What the flash chip saw: chip-select falls and each command byte.
  integer    f_cs_falls = 0, f_bad_cmds = 0;
  always @(negedge spi_cs_n) if (rst_n === 1'b1) f_cs_falls = f_cs_falls + 1;
  always @(posedge spi_sclk)
    if (!spi_cs_n && f_state == 3'd0 && f_bitcnt == 3'd7
        && {f_shift_in[6:0], spi_mosi} != 8'h03) f_bad_cmds = f_bad_cmds + 1;
  always @(negedge spi_cs_n) begin f_bitcnt <= 0; f_state <= 0; f_miso <= 0; end
  always @(posedge spi_sclk) if (!spi_cs_n) begin
    f_shift_in <= {f_shift_in[6:0], spi_mosi};
    if (f_bitcnt == 3'd7) begin
      case (f_state)
        3'd0: f_state <= 1;
        3'd1: begin f_addr[23:16] <= {f_shift_in[6:0], spi_mosi}; f_state <= 2; end
        3'd2: begin f_addr[15:8]  <= {f_shift_in[6:0], spi_mosi}; f_state <= 3; end
        3'd3: begin f_addr[7:0]   <= {f_shift_in[6:0], spi_mosi}; f_state <= 4; end
        default: f_addr <= f_addr + 1;
      endcase
      f_bitcnt <= 0;
    end else f_bitcnt <= f_bitcnt + 1;
  end
  always @(negedge spi_sclk) if (!spi_cs_n) begin
    if (f_state == 4) begin
      if (f_bitcnt == 0) begin
        f_shift_out <= flash[f_addr[11:0]]; f_miso <= flash[f_addr[11:0]][7];
      end else f_miso <= f_shift_out[6-(f_bitcnt-1)];
    end else f_miso <= 1'b0;
  end

  // ---- prompt I/Q on the I/Q pins: one-cycle strobe per sample ---------------
  // Rotating carrier, amplitude scintillation whose depth ramps steeply so
  // S4 climbs well past the SEVERE threshold of 0.5.
  reg  [31:0] lfsr = 32'hACE1_2468;
  integer     gap = 0, n_samp = 0, n_win = 0;
  real        amp, phase = 0.0, depth, r;
  always @(posedge clk) begin
    iq_valid <= 1'b0;
    if (rst_n) begin
      gap = gap + 1;
      if (gap >= GAP) begin
        gap   = 0;
        lfsr  = {lfsr[30:0], lfsr[31] ^ lfsr[21] ^ lfsr[1] ^ lfsr[0]};
        r     = ($itor(lfsr[15:0]) / 32768.0) - 1.0;
        depth = 0.03 + 0.022 * n_win;
        if (depth > 0.95) depth = 0.95;
        amp   = 1200.0 * (1.0 + depth * r);
        phase = phase + 0.013;
        iq_i  <= $rtoi(amp * $cos(phase));
        iq_q  <= $rtoi(amp * $sin(phase));
        iq_valid <= 1'b1;
        n_samp = n_samp + 1;
        if (n_samp == 500) begin n_samp = 0; n_win = n_win + 1; end
      end
    end
  end

  // ---- host bus master -------------------------------------------------------
  task automatic host_xfer(input we, input [4:0] a, input [31:0] wd,
                           output [31:0] rd);
    begin
      @(negedge clk); bus_sel = 1; bus_we = we; bus_addr = a; bus_wdata = wd;
      @(negedge clk); bus_sel = 0; bus_we = 0;
      while (!bus_ack) @(negedge clk);
      rd = bus_rdata;
    end
  endtask
  reg [31:0] hd;
  task automatic hrd(input [4:0] a, output [31:0] v); host_xfer(0, a, 0, v); endtask
  task automatic hwr(input [4:0] a, input [31:0] v); host_xfer(1, a, v, hd); endtask

  // ---- checks ----------------------------------------------------------------
  integer errors = 0, cyc = 0, cyc_ready = 0;

  // ---- debug UART receiver on uart_tx_o: 8N1, divisor 263 clocks per bit
  // (CLK_FREQ_HZ 30,303,030 / 115,200). Prints each line the firmware sends.
  localparam integer UART_DIV = 263;
  reg [8*40-1:0] u_line = 0;
  reg [7:0]      u_byte;
  integer        u_i, u_lines = 0;
  reg            u_up = 0, u_bist_pass = 0, u_bist_fail = 0, u_reloaded = 0;
  reg            u_fault = 0;
  always begin
    @(negedge uart_tx);
    if (rst_n === 1'b1) begin
      repeat (UART_DIV / 2) @(posedge clk);            // middle of the start bit
      for (u_i = 0; u_i < 8; u_i = u_i + 1) begin
        repeat (UART_DIV) @(posedge clk); u_byte[u_i] = uart_tx;
      end
      repeat (UART_DIV) @(posedge clk);                // stop bit
      if (u_byte == 8'h0A) begin
        $display("       UART: \"%0s\" (cycle %0d)", u_line, cyc);
        if (u_line == "SIPS1 up")       u_up = 1;
        if (u_line == "BIST pass")      u_bist_pass = 1;
        if (u_line == "BIST FAIL")      u_bist_fail = 1;
        if (u_line == "SIPS1 reloaded") u_reloaded = 1;
        if (u_line == "SIPS1 flash fault") u_fault = 1;
        u_line = 0; u_lines = u_lines + 1;
      end else u_line = {u_line[8*39-1:0], u_byte};
    end
  end
  always @(posedge clk) cyc = cyc + 1;
  task automatic chk(input [511:0] what, input [31:0] got, input [31:0] exp);
    if (got !== exp) begin
      $display("FAIL  %0s: got %h expected %h", what, got, exp); errors = errors + 1;
    end else $display("pass  %0s", what);
  endtask

`ifndef GLS
`ifndef BAD_FLASH
 `define TRACE
`endif
`endif
`ifdef TRACE
  // ---- the firmware's first inference, recorded at the CPU bus -----------
  // R <s4> <saturated>: an S4 read from the SICU, with the saturation flag
  //                     of the status read just before it
  // F <feat0> <feat1>:  a feature pair written to the accelerator
  // L <l0> <l1> <l2>:   the logits the host result is based on
  integer    tr_fd;
  reg [31:0] tr_st = 0;
  reg        tr_done = 0;
  initial tr_fd = $fopen("infer_trace.txt", "w");
  always @(posedge clk)
    if (!tr_done && dut.mem_valid && dut.mem_ready) begin
      if (dut.mem_wstrb == 4'b0000) begin
        if (dut.mem_addr == 32'h6000_0004) tr_st = dut.mem_rdata;
        if (dut.mem_addr == 32'h6000_0008)
          $fdisplay(tr_fd, "R %0d %0d", dut.mem_rdata[15:0], tr_st[1]);
      end else if (dut.mem_addr == 32'h7000_0008)
        $fdisplay(tr_fd, "F %0d %0d", $signed(dut.mem_wdata[15:0]),
                  $signed(dut.mem_wdata[31:16]));
    end
`endif

`ifndef GLS
  // ---- CPU sleep: how much of the time its clock is stopped ---------------
  integer cpu_sleep_cyc = 0, cpu_sleeps = 0, cpu_awake_cyc = 0;
  reg     cpu_en_d = 1'b1;
  always @(posedge clk) if (rst_n) begin
    if (!dut.cpu_clk_en) cpu_sleep_cyc = cpu_sleep_cyc + 1;
    else                 cpu_awake_cyc = cpu_awake_cyc + 1;
    if (cpu_en_d && !dut.cpu_clk_en) cpu_sleeps = cpu_sleeps + 1;
    cpu_en_d <= dut.cpu_clk_en;
  end
  // Awake time per window: from the CPU waking to its next sleep.
  // Measurable only in the cold start: in this time-compressed test a
  // forecast (~0.1 M cycles) outlasts ~25 windows, so after it the next
  // window is always waiting and the CPU does not sleep. On silicon a window
  // is 10 s (~330 M cycles) and a forecast 3.3 ms.
  integer w_rd = -1, w_n = 0, w_sum = 0, w_max = 0;
  always @(posedge clk) if (rst_n) begin
    if (!cpu_en_d && dut.cpu_clk_en) w_rd = cyc;   // woke
    if (cpu_en_d && !dut.cpu_clk_en && w_rd >= 0) begin
      w_n = w_n + 1; w_sum = w_sum + (cyc - w_rd);
      if (cyc - w_rd > w_max) w_max = cyc - w_rd;
      w_rd = -1;
    end
  end
`endif

  // What the firmware's margin rule should publish, from the real logits.
  integer e_cls, e_conf;
  task automatic expected_result;
    integer l0, l1, l2, ru, m;
    begin
`ifdef GLS
      l0 = `GLS_L0; l1 = `GLS_L1; l2 = `GLS_L2;      // recorded by the RTL run
`else
      l0 = $signed(dut.accel_logit0); l1 = $signed(dut.accel_logit1);
      l2 = $signed(dut.accel_logit2);
      $display("       REF logits %0d %0d %0d s4 %0d", l0, l1, l2, dut.s4_report);
`ifdef TRACE
      if (!tr_done) begin
        $fdisplay(tr_fd, "L %0d %0d %0d", l0, l1, l2);
        $fclose(tr_fd); tr_done = 1;
      end
`endif
`endif
      ru = (l0 > l1) ? l0 : l1;
      if (l2 - ru >= `CFG_MARGIN) begin e_cls = 2; m = l2 - ru; end
      else if (l1 > l0) begin e_cls = 1; m = l1 - ((l0 > l2) ? l0 : l2); end
      else begin e_cls = 0; m = l0 - ((l1 > l2) ? l1 : l2); end
      e_conf = m >>> `CFG_SHIFT; if (e_conf > 15) e_conf = 15; if (e_conf < 0) e_conf = 0;
      $display("       accelerator logits %0d %0d %0d -> class %0d, conf %0d",
               l0, l1, l2, e_cls, e_conf);
    end
  endtask

  // loop settings per class, packed [2:0] pll [3] fll [6:4] tcoh [8:7] band
  function automatic [31:0] loop_for(input integer c);
    case (c)
      0: loop_for = `CFG_LOOP0;      // default LOOP(0,0,2,0)
      1: loop_for = `CFG_LOOP1;      // default LOOP(1,0,2,0)
      default: loop_for = `CFG_LOOP2;   // default LOOP(3,1,1,0)
    endcase
  endfunction
  localparam [31:0] LOOP_SAFE = 32'h033;   // PLL 3, FLL 0, T_coh 3, band 0

  reg [31:0] v, st;

  // Wait for a self-test result: BIST_DONE is cleared by the request and set
  // by the firmware's result pulse.
  task automatic bist_wait(output [31:0] s);
    integer t0;
    begin
      t0 = cyc;
      s = 0;
      while (!s[10] && cyc < t0 + 2_000_000) hrd(A_STATUS, s);
      $display("       self-test result after %0d cycles: STATUS = %h", cyc - t0, s);
    end
  endtask
  initial begin
    repeat (5) @(posedge clk); rst_n = 1;
    repeat (5) @(posedge clk);

    $display("=== reset, as the host sees it ===");
    hrd(A_ID, v);       chk("device ID 0x51950001", v, 32'h5195_0001);
    chk("ready pin low while booting", ready_pin, 0);
    chk("fault pin low", fault_pin, 0);
    hrd(A_LOOPCFG, v);  chk("loop settings safe while booting", v, LOOP_SAFE);
    hwr(A_IRQEN, 32'h1);                        // enable the SEVERE interrupt
    hrd(A_IRQEN, v);    chk("SEVERE interrupt enabled", v, 1);

`ifdef BAD_FLASH
    $display("\n=== corrupted flash image ===");
    wait (fault_pin === 1'b1 || ready_pin === 1'b1 || cyc > 4_000_000);
    $display("       fault pin rose at cycle %0d; the flash saw %0d chip-select falls",
             cyc, f_cs_falls);
    chk("fault pin raised", fault_pin, 1);
    chk("three separately framed reads (chip select rises between)", f_cs_falls, 3);
    chk("every command was a 0x03 READ", f_bad_cmds, 0);
    chk("chip select released after giving up", spi_cs_n, 1);
    hrd(A_STATUS, v);
    chk("STATUS: fault flagged", v[9], 1);
    chk("STATUS: weights not ready", v[8], 0);
    chk("STATUS: no prediction", v[2], 0);
    hrd(A_IRQST, v);    chk("IRQST: fault latched", v[1], 1);
    hrd(A_LOOPCFG, v);  chk("loop settings safe", v, LOOP_SAFE);
    wait (u_fault === 1'b1 || cyc > 4_500_000);
    chk("UART: \"SIPS1 flash fault\"", u_fault, 1);
    repeat (100_000) @(posedge clk);            // ~25 more I/Q windows
    chk("ready pin never rises", ready_pin, 0);
    hrd(A_INDEX, v);    chk("no S4 published: the chip never starts measuring", v[15:0], 0);
    chk("no further flash reads", f_cs_falls, 3);
    $display("");
    if (errors == 0) $display("PASS: corrupted flash image, tested at the pins");
    else             $display("FAIL: corrupted flash image, %0d errors", errors);
    $finish;
`endif

    $display("\n=== boot, weight load, 330 s cold start ===");
    wait (ready_pin === 1'b1 || fault_pin === 1'b1);
    cyc_ready = cyc;
    chk("fault pin still low", fault_pin, 0);
    $display("       ready pin rose at cycle %0d (%0d I/Q windows sent since reset)", cyc, n_win);
    repeat (4) @(posedge clk);

    $display("\n=== first result, read over the host bus ===");
    expected_result;
    hrd(A_STATUS, st);
    $display("       STATUS = %h", st);
    chk("STATUS: prediction valid", st[2], 1);
    chk("STATUS: weights ready", st[8], 1);
    chk("STATUS: not bypassed", st[7], 0);
    chk("STATUS: class from the margin rule", st[1:0], e_cls);
    chk("STATUS: confidence", st[6:3], e_conf);
    hrd(A_INDEX, v);
    $display("       INDEX S4 = %0.4f  (SICU's last S4 %0.4f)",
`ifdef GLS
             v[15:0] / 4096.0, 0.0);
    chk("INDEX: host S4 = the RTL run's", v[15:0], `GLS_S4);
`else
             v[15:0] / 4096.0, dut.sicu_s4 / 4096.0);
    chk("INDEX: host S4 = what the firmware reported", v[15:0], dut.s4_report);
`endif
    chk("INDEX: host S4 is non-zero", v[15:0] != 0, 1);
    hrd(A_LOOPCFG, v);  chk("LOOPCFG: settings for that class", v, loop_for(e_cls));
    hrd(A_IRQST, v);
    if (e_cls == 2) begin
      chk("IRQST: SEVERE latched", v[0], 1);
      chk("irq pin asserted on SEVERE", irq, 1);
      hwr(A_IRQST, 32'h1);                      // RW1C
      hrd(A_IRQST, v);  chk("IRQST cleared by write-1", v[0], 0);
      chk("irq pin released", irq, 0);
    end else begin
      chk("no SEVERE interrupt for class < 2", v[0], 0);
      chk("irq pin quiet", irq, 0);
    end

    chk("UART: boot message \"SIPS1 up\"", u_up, 1);

    $display("\n=== self-test (CTRL.BIST) ===");
    hwr(A_IRQEN, 32'h4);                        // only the BIST-done interrupt
    hwr(A_IRQST, 32'h7);
    hwr(A_CTRL, 32'h4);                         // BIST: write-1 pulse
    bist_wait(st);
    chk("BIST: done", st[10], 1);
`ifdef NO_KAT
    // An image without the self-test reference (an older export): the
    // accelerator cannot be checked, so the self-test must report FAIL.
    chk("BIST without a reference in the image: FAIL", st[11], 0);
`else
    chk("BIST: pass", st[11], 1);
`endif
    hrd(A_IRQST, v);  chk("IRQST: BIST done latched", v[2], 1);
    chk("irq pin asserted on BIST done", irq, 1);
    hwr(A_IRQST, 32'h4);
    hrd(A_IRQST, v);  chk("IRQST: BIST done cleared by write-1", v[2], 0);
    chk("irq pin released", irq, 0);
`ifdef NO_KAT
    wait (u_bist_fail === 1'b1 || cyc > cyc_ready + 3_000_000);
    chk("UART: \"BIST FAIL\"", u_bist_fail, 1);
`else
    wait (u_bist_pass === 1'b1 || cyc > cyc_ready + 3_000_000);
    chk("UART: \"BIST pass\"", u_bist_pass, 1);
`endif
`ifndef GLS
`ifndef NO_KAT
    // The self-test must FAIL on a broken chip -- and on the kind of fault it
    // exists for: one the SRAM scrub cannot see. Corrupt the middle of the
    // accelerator's sigmoid table (inputs near 0), request a self-test, then
    // repair the table and check it passes again.
    for (u_i = 100; u_i < 156; u_i = u_i + 1)
      dut.u_acc.u_lstm.lut_sigmoid[u_i] = dut.u_acc.u_lstm.lut_sigmoid[u_i] + 16'sd8;
    hwr(A_CTRL, 32'h4);
    bist_wait(st);
    chk("BIST on a corrupted gate table: done", st[10], 1);
    chk("BIST on a corrupted gate table: FAIL", st[11], 0);
    wait (u_bist_fail === 1'b1 || cyc > cyc_ready + 4_000_000);
    chk("UART: \"BIST FAIL\"", u_bist_fail, 1);
    for (u_i = 100; u_i < 156; u_i = u_i + 1)
      dut.u_acc.u_lstm.lut_sigmoid[u_i] = dut.u_acc.u_lstm.lut_sigmoid[u_i] - 16'sd8;
    hwr(A_CTRL, 32'h4);
    bist_wait(st);
    chk("BIST after the repair: pass", st[11], 1);
`endif
`endif
    hwr(A_IRQST, 32'h7);
    hwr(A_IRQEN, 32'h1);

    $display("\n=== host fail-safe: software bypass ===");
    hwr(A_CTRL, 32'h2);                         // BYPASS
    repeat (2) @(posedge clk);
    hrd(A_STATUS, v);
    chk("bypass: class forced to NOMINAL", v[1:0], 0);
    chk("bypass: prediction not valid", v[2], 0);
    chk("bypass: flagged", v[7], 1);
    hrd(A_LOOPCFG, v);  chk("bypass: loop settings safe", v, LOOP_SAFE);
    hrd(A_INDEX, v);    chk("bypass: S4 hidden", v[15:0], 0);
    chk("bypass: ready pin low", ready_pin, 0);
    hwr(A_CTRL, 32'h0);
    repeat (2) @(posedge clk);
    chk("bypass released: ready pin back", ready_pin, 1);

    $display("\n=== host fail-safe: hardware bypass pin ===");
    bypass_pin = 1;
    repeat (4) @(posedge clk);                  // two-flop synchroniser
    hrd(A_LOOPCFG, v);  chk("pin bypass: loop settings safe", v, LOOP_SAFE);
    chk("pin bypass: ready pin low", ready_pin, 0);
    bypass_pin = 0;
    repeat (4) @(posedge clk);
    chk("pin released: ready pin back", ready_pin, 1);

`ifndef GLS
    $display("\n=== CPU sleep ===");
    $display("       CPU clock stopped %0d of %0d cycles (%0d%%), %0d sleeps",
             cpu_sleep_cyc, cpu_sleep_cyc + cpu_awake_cyc,
             100 * cpu_sleep_cyc / (cpu_sleep_cyc + cpu_awake_cyc), cpu_sleeps);
    if (w_n > 0)
      $display("       CPU awake per window without a forecast: avg %0d, max %0d cycles over %0d windows (max %0.2f ms at 33 ns)",
               w_sum / w_n, w_max, w_n, w_max * 33.0e-6);
    chk("CPU sleeps while it waits", cpu_sleeps > 0, 1);
`endif
    $display("");
    if (errors == 0) $display("PASS: chip top level, tested at its pins");
    else             $display("FAIL: chip top level, %0d errors", errors);
    $finish;
  end

  initial begin wait (cyc == 6_000_000); $display("FAIL: timeout, %0d windows", n_win); $finish; end

`ifdef VCD_CPU
  // Switching activity of the CPU over a window of the run, for
  // tb/gls/chip/run.sh power: the CPU's power from recorded activity.
  initial begin
    wait (cyc == `VCD_FROM);
    $dumpfile("cpu.vcd"); $dumpvars(0, dut.u_cpu);
    wait (cyc == `VCD_TO);
    $dumpflush;
    $display("       recorded CPU activity, cycles %0d-%0d (%0d windows sent so far)",
             `VCD_FROM, `VCD_TO, n_win);
    $finish;
  end
`endif
endmodule
`default_nettype wire
