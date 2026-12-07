// =============================================================================
// project.v — mini-rv32e v5 para Tiny Tapeout (IoT + I2C + RAM interna + TinyML)
// -----------------------------------------------------------------------------
// v5: SCK rápido (= clk), búfer de datos de 1 línea e instrucción dot4
//     (4 × int8 con signo, para redes neuronales cuantizadas: TinyML).
// v4: 64 bytes de RAM interna de 1 ciclo en 0x2000_0000 (pila, variables,
//     código crítico). v3: maestro I2C de hardware por transacciones (SCL uo_out[4], SDA: tirar
//     uo_out[5] -> MOSFET, leer ui_in[1]); mismo circuito que el I2C por
//     software de la v2. Novedades de la v2 respecto a la v1:
//   * QSPI (4 bits) + caché de instrucciones de 128 bytes
//   * Interrupciones (timer, UART RX, flanco en ui_in[0]) y WFI para dormir
//   * UART RX, PWM de 2 canales, contador de ciclos dormido
//
// IMPORTANTE: renombra el módulo a tt_um_<tu_usuario_github>_... antes de enviar.
//
// Pines
//   ui_in[0]     GPIO / fuente de interrupción (flanco de subida)
//   ui_in[1]     GPIO / lectura de SDA para el I2C
//   ui_in[6:2]   GPIO
//   ui_in[7]     UART RX (y GPIO)
//   uo_out[0]    UART TX
//   uo_out[1]    HALTED  (ECALL)
//   uo_out[2]    TRAP    (instrucción ilegal)
//   uo_out[3]    SLEEP   (núcleo dormido en WFI: mídelo con un osciloscopio)
//   uo_out[5:4]  GPIO_OUT[1:0]  o  I2C: [4] SCL, [5] tirar SDA (I2C_CFG bit31)
//   uo_out[6]    GPIO_OUT[2] o PWM canal 1
//   uo_out[7]    GPIO_OUT[3] o PWM canal 0
//   uio[0] CS0#  uio[1] SD0  uio[2] SD1  uio[3] SCK
//   uio[4] SD2   uio[5] SD3  uio[6] CS1# uio[7] CS2# (fijo en 1)
//   (mismo orden de pines que el QSPI Pmod de Tiny Tapeout)
// =============================================================================
`default_nettype none

module tt_um_jclanas2019_minirv32e_v5 (
    input  wire [7:0] ui_in,
    output wire [7:0] uo_out,
    input  wire [7:0] uio_in,
    output wire [7:0] uio_out,
    output wire [7:0] uio_oe,
    input  wire       ena,
    input  wire       clk,
    input  wire       rst_n
);
    reg rst;
    always @(posedge clk) rst <= ~rst_n;

    // ---------------------------------------------------------------- núcleo
    wire        mem_valid, mem_ready, mem_instr;
    wire [31:0] mem_addr, mem_wdata, mem_rdata;
    wire [3:0]  mem_wstrb;
    wire        irq_timer, irq_ext, fence_pulse;
    wire        halted, trap, sleeping;

    minirv5_core u_core (
        .clk(clk), .rst(rst),
        .mem_valid(mem_valid), .mem_addr(mem_addr), .mem_wdata(mem_wdata),
        .mem_wstrb(mem_wstrb), .mem_rdata(mem_rdata), .mem_ready(mem_ready),
        .mem_instr(mem_instr), .irq_timer(irq_timer), .irq_ext(irq_ext),
        .fence_pulse(fence_pulse), .halted(halted), .trap(trap), .sleeping(sleeping)
    );

    // ------------------------------------------------- decodificación del bus
    wire is_periph = (mem_addr[31:28] == 4'h1);
    wire is_spad   = (mem_addr[31:28] == 4'h2);      // RAM interna
    wire is_ext    = !is_periph && !is_spad;          // memoria QSPI externa
    wire cfg_quad, cfg_cache, cfg_fast, cfg_sbuf;
    wire [3:0] cfg_dummy;
    wire use_cache = mem_instr && cfg_cache && is_ext;

    // ---------------------------------------------------------------- caché
    wire        c_hit, c_refill, q_word_valid, q_ready;
    wire [31:0] c_rdata, q_rdata;
    wire [24:0] c_refill_addr;

    icache #(.LINES(8)) u_cache (
        .clk(clk), .rst(rst), .enable(cfg_cache), .flush(fence_pulse),
        .req(mem_valid && use_cache), .addr(mem_addr[24:0]),
        .hit(c_hit), .rdata(c_rdata),
        .refill_req(c_refill), .refill_addr(c_refill_addr),
        .word_valid(q_word_valid), .word(q_rdata), .refill_done(q_ready)
    );

    // ----------------------------------------------------------------- QSPI
    // ------------------------------------------- búfer de datos (v5)
    wire        use_sbuf = mem_valid && !mem_instr && is_ext && (mem_wstrb == 4'b0000) && cfg_sbuf;
    wire        s_hit, s_refill;
    wire [31:0] s_bdata;
    wire [24:0] s_refill_addr;

    sbuf u_sbuf (
        .clk(clk), .rst(rst), .enable(cfg_sbuf),
        .req(use_sbuf), .addr(mem_addr[24:0]), .hit(s_hit), .rdata(s_bdata),
        .wr(mem_valid && is_ext && (mem_wstrb != 4'b0000) && q_ready), .waddr(mem_addr[24:0]),
        .wstrb(mem_wstrb), .wdata(mem_wdata),
        .refill_req(s_refill), .refill_addr(s_refill_addr),
        .word_valid(q_word_valid), .word(q_rdata), .refill_done(q_ready)
    );

    wire        direct = mem_valid && is_ext && !use_cache && !use_sbuf;
    wire        refill = c_refill || s_refill;
    wire        cs0_n, cs1_n, sck;
    wire [3:0]  sd_out, sd_oe;
    wire [3:0]  sd_in = {uio_in[5], uio_in[4], uio_in[2], uio_in[1]};

    qspi_mem u_qspi (
        .clk(clk), .rst(rst), .quad(cfg_quad), .fast(cfg_fast), .dummy(cfg_dummy),
        .valid(refill || direct),
        .addr(c_refill ? c_refill_addr : s_refill ? s_refill_addr : mem_addr[24:0]),
        .wdata(mem_wdata),
        .wstrb(refill ? 4'b0000 : mem_wstrb),
        .burst(refill),
        .rdata(q_rdata), .word_valid(q_word_valid), .ready(q_ready),
        .cs0_n(cs0_n), .cs1_n(cs1_n), .sck(sck),
        .sd_out(sd_out), .sd_oe(sd_oe), .sd_in(sd_in)
    );

    // ------------------------------------------------------------ periféricos
    wire [31:0] p_rdata;
    wire        p_ready, uart_tx;
    wire [3:0]  gpio_pins;

    periph u_periph (
        .clk(clk), .rst(rst),
        .access(mem_valid && is_periph), .write(mem_wstrb != 4'b0000),
        .sel(mem_addr[6:2]), .wdata(mem_wdata), .rdata(p_rdata), .ready(p_ready),
        .ui_in(ui_in), .sleeping(sleeping),
        .uart_tx(uart_tx), .gpio_out_pins(gpio_pins),
        .irq_timer(irq_timer), .irq_ext(irq_ext),
        .cfg_quad(cfg_quad), .cfg_cache(cfg_cache), .cfg_fast(cfg_fast),
        .cfg_sbuf(cfg_sbuf), .cfg_dummy(cfg_dummy)
    );

    // ---------------------------------------------------- RAM interna (v4)
    wire [31:0] s_rdata;
    scratchpad #(.WORDS(16)) u_spad (
        .clk(clk), .sel(mem_valid && is_spad), .addr(mem_addr),
        .wstrb(mem_wstrb), .wdata(mem_wdata), .rdata(s_rdata)
    );

    assign mem_ready = is_spad   ? 1'b1    :                 // siempre en 1 ciclo
                       is_periph ? p_ready : use_cache ? c_hit   :
                       use_sbuf  ? s_hit   : (q_ready && !refill);
    assign mem_rdata = is_spad   ? s_rdata :
                       is_periph ? p_rdata : use_cache ? c_rdata :
                       use_sbuf  ? s_bdata : q_rdata;

    // ------------------------------------------------------------------ pines
    assign uo_out  = {gpio_pins, sleeping, trap, halted, uart_tx};
    assign uio_out = {1'b1, cs1_n, sd_out[3], sd_out[2], sck, sd_out[1], sd_out[0], cs0_n};
    assign uio_oe  = rst ? 8'h00 : {1'b1, 1'b1, sd_oe[3], sd_oe[2], 1'b1, sd_oe[1], sd_oe[0], 1'b1};

    wire _unused = &{1'b0, ena, uio_in[7:6], uio_in[3], uio_in[0], mem_addr[27:25]};
endmodule
