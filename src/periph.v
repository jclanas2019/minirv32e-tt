// =============================================================================
// periph.v — Periféricos de mini-rv32e v5 (en 0x1000_0000)
// -----------------------------------------------------------------------------
//  off  nombre        acceso  descripción
//  0x00 UART_DATA     W / R   escribir = enviar (espera si está ocupada);
//                             leer = último byte recibido (limpia rx_valid)
//  0x04 UART_STATUS   R / W   bit0 tx_busy, bit1 rx_valid, bit2 rx_overrun
//                             (escribir bit2 = 1 limpia overrun)
//  0x08 UART_DIV      RW      ciclos por bit, TX y RX (4 tras el reset)
//  0x0C GPIO_OUT      RW      4 bits -> uo_out[7:4]
//  0x10 GPIO_IN       R       ui_in (ui_in[7] es además UART RX)
//  0x14 CYCLES        R       ciclos desde el reset
//  0x18 SLEEP_CYCLES  R       ciclos dormido en WFI  (activo = CYCLES - SLEEP)
//  0x1C IRQ_EN        RW      bit0 = UART RX, bit1 = flanco de subida en ui_in[0]
//  0x20 IRQ_PENDING   R / W   bit0 = rx_valid, bit1 = flanco ui_in[0]
//                             (escribir bit1 = 1 lo limpia)
//  0x24 MTIME         RW      +1 por ciclo
//  0x28 MTIMECMP      RW      interrupción de timer cuando (MTIME - MTIMECMP) >= 0
//                             (con signo: funciona bien aunque MTIME dé la vuelta)
//  0x2C PWM_CTRL      RW      bit0 canal 0 (uo_out[7]), bit1 canal 1 (uo_out[6])
//  0x30 PWM_PERIOD    RW      ciclos por período (16 bits)
//  0x34 PWM_DUTY0     RW      ciclos en alto del canal 0
//  0x38 PWM_DUTY1     RW      ciclos en alto del canal 1
//  0x3C QSPI_CFG      RW      bit0 QSPI (1) / SPI (0), bit1 caché ON,
//                             bit2 SCK rápido = clk (v5; 0 tras el reset),
//                             bit3 búfer de datos ON (v5; 1 tras el reset),
//                             bits 7:4 ciclos dummy de lectura QSPI (6)
//  ---- v3: maestro I2C por transacciones (ver i2c_master.v) ----
//  0x40 I2C_CMD       W       escribir = empezar: [6:0] dirección,
//                             [11:8] bytes a escribir, [15:12] bytes a leer
//  0x44 I2C_STATUS    R / W   bit0 ocupado, bit1 terminó (done), bit2 NACK
//                             (escribir bit1 = 1 limpia "done")
//  0x48 I2C_CFG       RW      [15:0] ciclos por cuarto de bit (25 = 200 kHz
//                             a 20 MHz), bit31 = I2C habilitado: toma
//                             uo_out[4] (SCL) y uo_out[5] (tirar SDA)
//  0x4C I2C_BUF0      RW      bytes 0..3 del búfer (byte 0 en bits 7:0)
//  0x50 I2C_BUF1      RW      bytes 4..7
//  IRQ_EN / IRQ_PENDING bit2 = transacción I2C terminada
//  SDA se lee en ui_in[1].
// =============================================================================
module periph (
    input  wire        clk,
    input  wire        rst,

    input  wire        access,       // acceso del núcleo a 0x1000_00xx
    input  wire        write,
    input  wire [4:0]  sel,          // addr[6:2]
    input  wire [31:0] wdata,
    output reg  [31:0] rdata,
    output wire        ready,

    input  wire [7:0]  ui_in,
    input  wire        sleeping,

    output wire        uart_tx,
    output wire [3:0]  gpio_out_pins,   // uo_out[7:4] (con PWM e I2C superpuestos)
    output wire        irq_timer,
    output wire        irq_ext,

    output reg         cfg_quad,
    output reg         cfg_cache,
    output reg         cfg_fast,
    output reg         cfg_sbuf,
    output reg  [3:0]  cfg_dummy
);
    // ---- Entradas sincronizadas ----
    reg [7:0] in_s1, in_s2;
    reg       in0_prev;
    always @(posedge clk) begin
        in_s1    <= ui_in;
        in_s2    <= in_s1;
        in0_prev <= in_s2[0];
    end

    // ---- Registros ----
    reg [15:0] uart_div;
    reg [3:0]  gpio_out;
    reg [31:0] cycles, sleep_cycles, mtime, mtimecmp;
    reg [2:0]  irq_en;
    reg        gpio_edge;
    reg [1:0]  pwm_en;
    reg [15:0] pwm_period, pwm_duty0, pwm_duty1, pwm_cnt;
    reg [7:0]  rx_byte;
    reg        rx_valid, rx_overrun;

    wire wr      = access && write;
    wire rd      = access && !write;
    wire uart_wr = wr && (sel == 5'd0);
    wire uart_busy;
    wire [7:0] rx_data;
    wire       rx_done;

    assign ready = access && !(uart_wr && uart_busy);

    uart_tx u_tx (
        .clk(clk), .rst(rst), .div(uart_div), .start(uart_wr && !uart_busy),
        .data(wdata[7:0]), .busy(uart_busy), .tx(uart_tx)
    );
    uart_rx u_rx (
        .clk(clk), .rst(rst), .div(uart_div), .rx(in_s2[7]),
        .data(rx_data), .done(rx_done)
    );

    // ---- I2C (v3) ----
    reg  [15:0] i2c_div;
    reg         i2c_en, i2c_done;
    reg  [15:0] i2c_cmd;
    wire        i2c_busy, i2c_nack, i2c_scl, i2c_sda_pull;
    wire [31:0] i2c_buf0, i2c_buf1;
    wire        i2c_go = wr && (sel == 5'd16) && !i2c_busy;
    reg         i2c_busy_d;

    i2c_master u_i2c (
        .clk(clk), .rst(rst), .div(i2c_div),
        .start(i2c_go), .addr(wdata[6:0]), .wlen(wdata[11:8]), .rlen(wdata[15:12]),
        .buf_we0(wr && sel == 5'd19), .buf_we1(wr && sel == 5'd20), .buf_wdata(wdata),
        .buf0(i2c_buf0), .buf1(i2c_buf1),
        .busy(i2c_busy), .nack(i2c_nack),
        .scl(i2c_scl), .sda_pull(i2c_sda_pull), .sda_in(in_s2[1])
    );

    always @(posedge clk) begin
        if (rst) begin
            i2c_div <= 16'd25; i2c_en <= 1'b0; i2c_done <= 1'b0;
            i2c_cmd <= 16'd0; i2c_busy_d <= 1'b0;
        end else begin
            i2c_busy_d <= i2c_busy;
            // Todos los registros del I2C se escriben SOLO en este bloque
            // (antes I2C_CFG y el borrado de "done" estaban en el bloque de
            // abajo: dos bloques manejando el mismo flip-flop).
            if (wr && sel == 5'd18) begin
                i2c_div <= wdata[15:0];
                i2c_en  <= wdata[31];
            end
            if (i2c_go) begin
                i2c_cmd  <= wdata[15:0];
                i2c_done <= 1'b0;
            end else if (i2c_busy_d && !i2c_busy) begin
                i2c_done <= 1'b1;                      // terminó (gana sobre el borrado)
            end else if (wr && sel == 5'd17 && wdata[1]) begin
                i2c_done <= 1'b0;                      // borrar el aviso
            end
        end
    end

    always @(posedge clk) begin
        if (rst) begin
            uart_div <= 16'd4; gpio_out <= 4'b0;
            cycles <= 32'b0; sleep_cycles <= 32'b0;
            mtime <= 32'b0; mtimecmp <= 32'h7FFF_FFFF;
            irq_en <= 3'b0; gpio_edge <= 1'b0;
            pwm_en <= 2'b0; pwm_period <= 16'd256; pwm_duty0 <= 16'd0;
            pwm_duty1 <= 16'd0; pwm_cnt <= 16'd0;
            rx_byte <= 8'd0; rx_valid <= 1'b0; rx_overrun <= 1'b0;
            cfg_quad <= 1'b1; cfg_cache <= 1'b1; cfg_dummy <= 4'd6;
            cfg_fast <= 1'b0; cfg_sbuf <= 1'b1;
        end else begin
            cycles <= cycles + 32'd1;
            mtime  <= mtime + 32'd1;
            if (sleeping) sleep_cycles <= sleep_cycles + 32'd1;

            // PWM: contador libre 0 .. período-1
            pwm_cnt <= (pwm_cnt + 16'd1 >= pwm_period) ? 16'd0 : pwm_cnt + 16'd1;

            // Flanco de subida en ui_in[0]
            if (in_s2[0] && !in0_prev) gpio_edge <= 1'b1;

            // UART RX
            if (rx_done) begin
                if (rx_valid) rx_overrun <= 1'b1;
                rx_byte  <= rx_data;
                rx_valid <= 1'b1;
            end
            if (rd && sel == 5'd0) rx_valid <= 1'b0;      // leer limpia

            if (wr) begin
                case (sel)
                    5'd1:  if (wdata[2]) rx_overrun <= 1'b0;
                    5'd2:  uart_div   <= wdata[15:0];
                    5'd3:  gpio_out   <= wdata[3:0];
                    5'd7:  irq_en     <= wdata[2:0];
                    5'd8:  if (wdata[1]) gpio_edge <= 1'b0;
                    5'd9:  mtime      <= wdata;
                    5'd10: mtimecmp   <= wdata;
                    5'd11: pwm_en     <= wdata[1:0];
                    5'd12: pwm_period <= wdata[15:0];
                    5'd13: pwm_duty0  <= wdata[15:0];
                    5'd14: pwm_duty1  <= wdata[15:0];
                    5'd15: begin
                        cfg_quad  <= wdata[0];
                        cfg_cache <= wdata[1];
                        cfg_fast  <= wdata[2];
                        cfg_sbuf  <= wdata[3];
                        cfg_dummy <= wdata[7:4];
                    end
                    default: ;
                endcase
            end
        end
    end

    always @(*) begin
        case (sel)
            5'd0:  rdata = {24'b0, rx_byte};
            5'd1:  rdata = {29'b0, rx_overrun, rx_valid, uart_busy};
            5'd2:  rdata = {16'b0, uart_div};
            5'd3:  rdata = {28'b0, gpio_out};
            5'd4:  rdata = {24'b0, in_s2};
            5'd5:  rdata = cycles;
            5'd6:  rdata = sleep_cycles;
            5'd7:  rdata = {29'b0, irq_en};
            5'd8:  rdata = {29'b0, i2c_done, gpio_edge, rx_valid};
            5'd9:  rdata = mtime;
            5'd10: rdata = mtimecmp;
            5'd11: rdata = {30'b0, pwm_en};
            5'd12: rdata = {16'b0, pwm_period};
            5'd13: rdata = {16'b0, pwm_duty0};
            5'd14: rdata = {16'b0, pwm_duty1};
            5'd15: rdata = {24'b0, cfg_dummy, cfg_sbuf, cfg_fast, cfg_cache, cfg_quad};
            5'd16: rdata = {16'b0, i2c_cmd};
            5'd17: rdata = {29'b0, i2c_nack, i2c_done, i2c_busy};
            5'd18: rdata = {i2c_en, 15'b0, i2c_div};
            5'd19: rdata = i2c_buf0;
            5'd20: rdata = i2c_buf1;
            default: rdata = 32'b0;
        endcase
    end

    /* verilator lint_off UNUSEDSIGNAL */
    wire [31:0] tdiff = mtime - mtimecmp;   // solo importa el signo
    /* verilator lint_on UNUSEDSIGNAL */
    assign irq_timer = !tdiff[31];
    assign irq_ext   = (irq_en[0] && rx_valid) || (irq_en[1] && gpio_edge) ||
                       (irq_en[2] && i2c_done);

    wire pwm0 = pwm_en[0] && (pwm_cnt < pwm_duty0);
    wire pwm1 = pwm_en[1] && (pwm_cnt < pwm_duty1);
    assign gpio_out_pins = {pwm_en[0] ? pwm0 : gpio_out[3],
                            pwm_en[1] ? pwm1 : gpio_out[2],
                            i2c_en ? i2c_sda_pull : gpio_out[1],     // uo_out[5]
                            i2c_en ? i2c_scl      : gpio_out[0]};    // uo_out[4]
endmodule
