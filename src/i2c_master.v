// =============================================================================
// i2c_master.v — Maestro I2C por TRANSACCIONES (v3)
// -----------------------------------------------------------------------------
// El procesador escribe UNA vez la orden y se va a dormir; el hardware hace
// toda la transacción y avisa con "done" (que puede despertar a WFI):
//
//   START  dir+W  buf[0] .. buf[wlen-1]  [START  dir+R  buf[0] .. buf[rlen-1]]  STOP
//
//   * wlen = 0           -> solo lectura:   START dir+R  ...  STOP
//   * rlen = 0           -> solo escritura: START dir+W  ...  STOP
//   * wlen > 0, rlen > 0 -> "leer registro": escribe el número de registro,
//                           START repetido y lee (típico del ADXL345)
//   * Al leer responde ACK a todos los bytes menos al último (NACK).
//   * Si el esclavo no responde (NACK) se aborta con STOP y se marca "nack".
//
// Cada bit se divide en 4 cuartos de "div" ciclos:  SCL = 0 1 1 0
//   - el dato se pone con SCL bajo (cuarto 0)
//   - se muestrea al final del 2º cuarto con SCL alto
//   f_SCL = clk / (4·div)   ->  div = 25 a 20 MHz = 200 kHz
//
// SCL es push-pull (los sensores usados no estiran el reloj). SDA se maneja
// como colector abierto: sda_pull = 1 significa "tirar la línea a 0".
// =============================================================================
module i2c_master (
    input  wire        clk,
    input  wire        rst,
    input  wire [15:0] div,          // ciclos por cuarto de bit (>= 4)

    input  wire        start,        // pulso: empezar transacción
    input  wire [6:0]  addr,
    input  wire [3:0]  wlen,         // 0..8
    input  wire [3:0]  rlen,         // 0..8

    // Búfer de 8 bytes (lo escribe/lee el procesador cuando no está ocupado)
    input  wire        buf_we0,      // escribir bytes 0..3
    input  wire        buf_we1,      // escribir bytes 4..7
    input  wire [31:0] buf_wdata,
    output wire [31:0] buf0,
    output wire [31:0] buf1,

    output wire        busy,
    output reg         nack,

    output reg         scl,
    output reg         sda_pull,
    input  wire        sda_in        // ya sincronizado
);
    localparam S_IDLE = 2'd0, S_START = 2'd1, S_BYTE = 2'd2, S_STOP = 2'd3;
    localparam G_ADDR = 1'b0, G_DATA = 1'b1;

    reg [1:0]  state;
    reg [1:0]  q;            // cuarto de bit
    reg [15:0] cnt;
    reg [3:0]  bitn;         // 0..7 datos, 8 = ACK
    reg [7:0]  sr;
    reg [3:0]  idx;
    reg        stage;        // dirección o datos
    reg        reading;      // fase de lectura
    reg        rw;           // bit R/W de la dirección en curso
    reg [6:0]  a_r;
    reg [3:0]  wl, rl;
    reg        ack_in;       // ACK recibido (0 = ACK)

    reg [7:0] b [0:7];
    assign buf0 = {b[3], b[2], b[1], b[0]};
    assign buf1 = {b[7], b[6], b[5], b[4]};
    assign busy = (state != S_IDLE);

    wire tick = (cnt >= div - 16'd1);
    wire send_ack = (idx + 4'd1 < rl);          // ACK salvo en el último byte leído

    integer k;
    always @(posedge clk) begin
        if (rst) begin
            state <= S_IDLE; q <= 2'd0; cnt <= 16'd0; bitn <= 4'd0; sr <= 8'd0;
            idx <= 4'd0; stage <= G_ADDR; reading <= 1'b0; rw <= 1'b0; a_r <= 7'd0;
            wl <= 4'd0; rl <= 4'd0; ack_in <= 1'b0; nack <= 1'b0;
            scl <= 1'b1; sda_pull <= 1'b0;
            for (k = 0; k < 8; k = k + 1) b[k] <= 8'd0;
        end else begin
            // ---- acceso del procesador al búfer (solo si está libre) ----
            if (!busy && buf_we0) {b[3], b[2], b[1], b[0]} <= buf_wdata;
            if (!busy && buf_we1) {b[7], b[6], b[5], b[4]} <= buf_wdata;

            if (state == S_IDLE) begin
                scl <= 1'b1;
                sda_pull <= 1'b0;
                cnt <= 16'd0;
                q   <= 2'd0;
                if (start) begin
                    a_r  <= addr;
                    wl   <= (wlen > 4'd8) ? 4'd8 : wlen;
                    rl   <= (rlen > 4'd8) ? 4'd8 : rlen;
                    rw   <= (wlen == 4'd0);
                    nack <= 1'b0;
                    state <= S_START;
                end
            end else if (!tick) begin
                cnt <= cnt + 16'd1;
            end else begin
                cnt <= 16'd0;
                q   <= q + 2'd1;
                case (state)
                    // ---------------- START (también START repetido) ------------
                    S_START: case (q)
                        2'd0: begin scl <= 1'b0; sda_pull <= 1'b0; end
                        2'd1: scl <= 1'b1;
                        2'd2: sda_pull <= 1'b1;           // SDA baja con SCL alto
                        default: begin
                            scl     <= 1'b0;
                            sr      <= {a_r, rw};
                            bitn    <= 4'd0;
                            stage   <= G_ADDR;
                            reading <= 1'b0;
                            state   <= S_BYTE;
                        end
                    endcase

                    // ---------------- un bit de un byte (o el ACK) --------------
                    S_BYTE: case (q)
                        2'd0: begin
                            scl <= 1'b0;
                            if (bitn < 4'd8) sda_pull <= reading ? 1'b0 : ~sr[7];
                            else             sda_pull <= reading ? send_ack : 1'b0;
                        end
                        2'd1: scl <= 1'b1;
                        2'd2: begin                                   // muestrear
                            if (bitn < 4'd8 && reading) sr <= {sr[6:0], sda_in};
                            if (bitn == 4'd8 && !reading) ack_in <= sda_in;
                        end
                        default: begin
                            scl <= 1'b0;
                            if (bitn < 4'd8) begin
                                if (!reading) sr <= {sr[6:0], 1'b0};
                                bitn <= bitn + 4'd1;
                            end else begin
                                bitn <= 4'd0;                         // terminó el byte
                                if (reading) begin
                                    b[idx[2:0]] <= sr;
                                    if (idx + 4'd1 < rl) idx <= idx + 4'd1;
                                    else state <= S_STOP;
                                end else if (ack_in) begin
                                    nack  <= 1'b1;                    // nadie respondió
                                    state <= S_STOP;
                                end else if (stage == G_ADDR && rw) begin
                                    if (rl == 4'd0) state <= S_STOP;
                                    else begin stage <= G_DATA; reading <= 1'b1; idx <= 4'd0; end
                                end else if (stage == G_ADDR) begin
                                    stage <= G_DATA; idx <= 4'd0; sr <= b[0];
                                end else if (idx + 4'd1 < wl) begin
                                    idx <= idx + 4'd1;
                                    sr  <= b[idx[2:0] + 3'd1];
                                end else if (rl != 4'd0) begin
                                    rw    <= 1'b1;                    // START repetido
                                    state <= S_START;
                                end else begin
                                    state <= S_STOP;
                                end
                            end
                        end
                    endcase

                    // ---------------- STOP ----------------------------------------
                    S_STOP: case (q)
                        2'd0: begin scl <= 1'b0; sda_pull <= 1'b1; end
                        2'd1: scl <= 1'b1;
                        2'd2: sda_pull <= 1'b0;           // SDA sube con SCL alto
                        default: state <= S_IDLE;
                    endcase

                    default: state <= S_IDLE;
                endcase
            end
        end
    end
endmodule
