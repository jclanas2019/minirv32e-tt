// =============================================================================
// tb_fast.v — Simulación rápida de mini-rv32e v2
// -----------------------------------------------------------------------------
//   vvp sim.vvp +hex=../sw/test_v2.hex [+rx_at=N] [+rx_byte=N] [+edge_at=N] [+ui=N] [+vcd]
// * Memoria QSPI (modelo Verilog) en CS0 y RAM A en CS1.
// * Detector de CONTENCIÓN: avisa si el chip y la memoria manejan la misma
//   línea SD a la vez (en silicio eso puede dañar los pines).
// * Envía 'K' por UART RX en el ciclo rx_at y sube ui_in[0] en edge_at.
// * Al terminar, mide el ciclo de trabajo del PWM en uo_out[7] y uo_out[6].
// =============================================================================
`timescale 1ns/1ps
`default_nettype none

module tb_fast;
    reg clk = 0, rst_n = 0;
    always #10 clk = ~clk;

    reg  [7:0] ui_in = 8'h80;          // ui_in[7] = UART RX en reposo (1)
    wire [7:0] uo_out, uio_out, uio_oe;

    // ---- Bus QSPI resuelto: chip, memoria o pull-up ----
    wire [3:0] chip_sd    = {uio_out[5], uio_out[4], uio_out[2], uio_out[1]};
    wire [3:0] chip_sd_oe = {uio_oe[5],  uio_oe[4],  uio_oe[2],  uio_oe[1]};
    wire [3:0] m0_out, m0_oe, m1_out, m1_oe;
    wire [3:0] mem_out = m0_oe ? m0_out : m1_out;
    wire [3:0] mem_oe  = m0_oe | m1_oe;
    wire [3:0] bus;
    genvar g;
    generate for (g = 0; g < 4; g = g + 1) begin : g_bus
        assign bus[g] = chip_sd_oe[g] ? chip_sd[g] : (mem_oe[g] ? mem_out[g] : 1'b1);
    end endgenerate
    wire [7:0] uio_in = {2'b00, bus[3], bus[2], 1'b0, bus[1], bus[0], 1'b0};

    tt_um_jclanas2019_minirv32e_v5 dut (
        .ui_in(ui_in), .uo_out(uo_out), .uio_in(uio_in), .uio_out(uio_out),
        .uio_oe(uio_oe), .ena(1'b1), .clk(clk), .rst_n(rst_n)
    );

    qspi_ram_model #(.SIZE(16384)) ram0 (.cs_n(uio_out[0]), .sck(uio_out[3]), .sd(bus),
                                         .sd_out(m0_out), .sd_oe(m0_oe));
    qspi_ram_model #(.SIZE(4096))  ram1 (.cs_n(uio_out[6]), .sck(uio_out[3]), .sd(bus),
                                         .sd_out(m1_out), .sd_oe(m1_oe));

    integer contention = 0;
    always @(posedge clk) if (rst_n && |(chip_sd_oe & mem_oe)) begin
        if (contention < 5) $display("[tb] ERROR: contención en SD (chip_oe=%b mem_oe=%b)",
                                     chip_sd_oe, mem_oe);
        contention = contention + 1;
    end

    // ---- Receptor UART (uo_out[0]), div = 4 ----
    localparam DIV = 4;
    integer k;
    reg [7:0] ch;
    initial forever begin
        @(negedge uo_out[0]);
        repeat (DIV + DIV/2) @(posedge clk);
        for (k = 0; k < 8; k = k + 1) begin ch[k] = uo_out[0]; repeat (DIV) @(posedge clk); end
        $write("%c", ch); $fflush();
    end

    // ---- Estímulos: byte por UART RX y flanco en ui_in[0] ----
    integer cycles = 0, rx_at = 20000, edge_at = 30000, b, rx_byte = 8'h4B, ui = 0;
    task send_byte(input [7:0] v);
        begin
            ui_in[7] = 1'b0; repeat (DIV) @(posedge clk);
            for (b = 0; b < 8; b = b + 1) begin ui_in[7] = v[b]; repeat (DIV) @(posedge clk); end
            ui_in[7] = 1'b1; repeat (DIV) @(posedge clk);
        end
    endtask
    always @(posedge clk) if (rst_n) cycles <= cycles + 1;
    initial begin
        void'($value$plusargs("rx_at=%d", rx_at));
        void'($value$plusargs("edge_at=%d", edge_at));
        void'($value$plusargs("rx_byte=%d", rx_byte));
        if ($value$plusargs("ui=%d", ui)) ui_in[6:0] = ui[6:0];
        wait (cycles == rx_at);   send_byte(rx_byte[7:0]);   // 'K' por defecto
        wait (cycles >= edge_at); ui_in[0] = 1'b1;
    end

    reg [1023:0] hexfile;
    reg [31:0]   words [0:4095];
    integer      i, hi0, hi1, sleep_pin;

    initial begin
        if (!$value$plusargs("hex=%s", hexfile)) hexfile = "../sw/test_v2.hex";
        for (i = 0; i < 4096; i = i + 1) words[i] = 32'h0;
        $readmemh(hexfile, words);
        for (i = 0; i < 4096; i = i + 1) begin
            ram0.mem[4*i]   = words[i][7:0];   ram0.mem[4*i+1] = words[i][15:8];
            ram0.mem[4*i+2] = words[i][23:16]; ram0.mem[4*i+3] = words[i][31:24];
        end
        if ($test$plusargs("vcd")) begin $dumpfile("tb_fast.vcd"); $dumpvars(0, tb_fast); end
        $display("[tb] programa: %0s", hexfile);
        $display("[tb] ---------------- UART ----------------");

        repeat (5) @(posedge clk);
        if (uio_oe !== 8'h00) $display("[tb] ERROR: uio_oe debe ser 0 durante el reset");
        rst_n = 1;

        sleep_pin = 0;
        while (!uo_out[1] && !uo_out[2] && cycles < 5_000_000) begin
            @(posedge clk);
            if (uo_out[3]) sleep_pin = sleep_pin + 1;
        end
        repeat (300) @(posedge clk);

        hi0 = 0; hi1 = 0;                                     // mide el PWM
        for (i = 0; i < 1000; i = i + 1) begin
            @(posedge clk);
            if (uo_out[7]) hi0 = hi0 + 1;
            if (uo_out[6]) hi1 = hi1 + 1;
        end

        $display("[tb] --------------------------------------");
        $display("[tb] ciclos=%0d  dormido=%0d (%0d%%)  SPI: lect=%0d escr=%0d  QSPI: lect=%0d escr=%0d",
                 cycles, sleep_pin, (sleep_pin * 100) / (cycles > 0 ? cycles : 1),
                 ram0.reads, ram0.writes, ram0.qreads, ram0.qwrites);
        $display("[tb] PWM canal0=%0d%%  canal1=%0d%%   contención=%0d", hi0 / 10, hi1 / 10, contention);
        if (uo_out[2])
            $display("[tb] *** FAIL *** trap en pc=%08x", dut.u_core.pc);
        else if (!uo_out[1])
            $display("[tb] *** FAIL *** timeout (pc=%08x)", dut.u_core.pc);
        else if (dut.u_core.u_regfile.regs[10] != 0)
            $display("[tb] *** FAIL *** a0 = %0d", dut.u_core.u_regfile.regs[10]);
        else if (contention != 0)
            $display("[tb] *** FAIL *** hubo contención en el bus");
        else
            $display("[tb] *** PASS ***");
        $finish;
    end
endmodule
