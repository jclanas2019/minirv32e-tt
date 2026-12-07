// =============================================================================
// qspi_mem.v — Controlador de memoria SPI / QSPI (v2)
// -----------------------------------------------------------------------------
// Dos modos (bit "quad" de QSPI_CFG):
//
//   SPI  (1 bit) : leer 0x03, escribir 0x02. Dirección y datos por SD0/SD1.
//   QSPI (4 bits): leer 0xEB, escribir 0x38. El comando va de a 1 bit por SD0;
//                  dirección y datos van de a 4 bits por SD3..SD0.
//                  Las lecturas QSPI tienen "dummy" ciclos de espera (6 para
//                  la PSRAM APS6404). En los 2 primeros se manejan ceros (son
//                  los "mode bits" de una flash); en el resto el bus se suelta.
//
//   Lectura QSPI de 1 palabra : 8 + 6 + 6 +  8 = 28 ciclos de SCK
//   Lectura SPI  de 1 palabra : 8 + 24     + 32 = 64 ciclos de SCK   (v1)
//   Ráfaga QSPI de 4 palabras : 8 + 6 + 6 + 32 = 52 ciclos de SCK -> línea de caché
//
// Velocidad del reloj SCK (bit "fast" de QSPI_CFG, v5):
//   fast = 0: SCK = clk/2. Cada pulso dura 2 ciclos y el RP2 de la placa
//             alcanza a ver cada flanco: es el modo que se puede EMULAR.
//   fast = 1: SCK = clk. Un pulso por ciclo: SCK = ~clk mientras hay
//             transferencia (compuerta AND sin glitches, porque la habilitación
//             cambia en el flanco de subida, cuando ~clk = 0). Los datos salen
//             en el flanco de subida de clk y el esclavo los lee medio ciclo
//             después (subida de SCK); lo que entrega el esclavo se captura
//             en el flanco de BAJADA de clk (= subida de SCK, modo 0).
//             El doble de rápido: un relleno de línea de caché pasa de
//             ~110 a ~55 ciclos. Requiere memoria real (no emulable ciclo a ciclo).
// Modo 0. Bytes little-endian; dentro de cada byte se envía primero el bit
// (o nibble) más significativo.
// addr[24] elige el chip: 0 -> CS0 (uio[0]), 1 -> CS1 (uio[6]).
// =============================================================================
module qspi_mem (
    input  wire        clk,
    input  wire        rst,
    input  wire        quad,         // configuración: 1 = QSPI, 0 = SPI
    input  wire        fast,         // configuración: 1 = SCK a la frecuencia de clk
    input  wire [3:0]  dummy,        // ciclos de espera en lectura QSPI

    input  wire        valid,
    /* verilator lint_off UNUSEDSIGNAL */   // addr[1:0]: el byte lo dice wstrb
    input  wire [24:0] addr,
    /* verilator lint_on UNUSEDSIGNAL */
    input  wire [31:0] wdata,
    input  wire [3:0]  wstrb,        // 0 = lectura
    input  wire        burst,        // lectura de 4 palabras seguidas
    output reg  [31:0] rdata,
    output reg         word_valid,   // pulso por cada palabra leída
    output reg         ready,        // pulso: terminó la transacción

    output reg         cs0_n,
    output reg         cs1_n,
    output wire        sck,
    output reg  [3:0]  sd_out,       // SD3..SD0
    output reg  [3:0]  sd_oe,
    input  wire [3:0]  sd_in
);
    localparam IDLE = 3'd0, CMD = 3'd1, ADDR = 3'd2, DUMMY = 3'd3,
               DATA = 3'd4, DONE = 3'd5;

    reg [2:0]  state;
    reg [7:0]  sr_cmd;
    reg [23:0] sr_addr;
    reg [31:0] sr_w;        // datos a escribir (primer byte en [31:24])
    /* verilator lint_off UNUSEDSIGNAL */
    reg [31:0] rx;          // rx[31] se descarta al desplazar
    /* verilator lint_on UNUSEDSIGNAL */
    reg [7:0]  cnt;         // ciclos de SCK que faltan en la fase actual
    reg [5:0]  wcnt;        // ciclos de SCK que faltan para completar la palabra
    reg [7:0]  data_cnt;    // largo de la fase de datos
    reg        q;           // modo latcheado al inicio de la transacción
    reg [3:0]  dmy;
    reg        is_wr;
    reg        f;           // modo rápido latcheado al inicio de la transacción
    reg        sck_r;       // SCK en modo lento

    // ---- Modo rápido: captura en el flanco de bajada de clk ----
    reg [3:0] sd_cap;
    always @(negedge clk) sd_cap <= sd_in;
    wire [3:0] sd_i = f ? sd_cap : sd_in;

    wire xfer = (state == CMD) || (state == ADDR) || (state == DUMMY) || (state == DATA);
    assign sck = f ? (xfer & ~clk) : sck_r;

    // ---- Escrituras de 1, 2 o 4 bytes: primer byte y cantidad ----
    reg [1:0] first;
    reg [2:0] nbytes;
    always @(*) begin
        case (wstrb)
            4'b0011: begin first = 2'd0; nbytes = 3'd2; end
            4'b1100: begin first = 2'd2; nbytes = 3'd2; end
            4'b0001: begin first = 2'd0; nbytes = 3'd1; end
            4'b0010: begin first = 2'd1; nbytes = 3'd1; end
            4'b0100: begin first = 2'd2; nbytes = 3'd1; end
            4'b1000: begin first = 2'd3; nbytes = 3'd1; end
            default: begin first = 2'd0; nbytes = 3'd4; end
        endcase
    end
    wire [31:0] wshift = wdata >> {first, 3'b000};
    wire [31:0] wbytes = {wshift[7:0], wshift[15:8], wshift[23:16], wshift[31:24]};
    wire        wr     = (wstrb != 4'b0000);

    wire [31:0] rx_next = q ? {rx[27:0], sd_i} : {rx[30:0], sd_i[1]};
    wire [5:0]  word_sck = q ? 6'd8 : 6'd32;

    // ---- Qué se maneja en cada línea SD según la fase ----
    //  Fuera de las fases de 4 bits: SD0 = dato serial, SD1 = entrada,
    //  SD2/SD3 = 1 (WP#/HOLD# de la flash, para que no se bloquee).
    always @(*) begin
        sd_out = 4'b1100;
        sd_oe  = 4'b1101;
        case (state)
            CMD:  sd_out = {3'b110, sr_cmd[7]};
            ADDR: if (q) begin sd_out = sr_addr[23:20]; sd_oe = 4'b1111; end
                  else       sd_out = {3'b110, sr_addr[23]};
            DUMMY: begin
                if (cnt + 8'd2 > {4'b0, dmy}) begin sd_out = 4'b0000; sd_oe = 4'b1111; end
                else                                sd_oe  = 4'b0000;
            end
            DATA: begin
                if (is_wr) begin
                    if (q) begin sd_out = sr_w[31:28]; sd_oe = 4'b1111; end
                    else         sd_out = {3'b110, sr_w[31]};
                end else if (q) begin
                    sd_oe = 4'b0000;                 // la memoria maneja SD3..SD0
                end
            end
            default: ;
        endcase
    end

    always @(posedge clk) begin
        if (rst) begin
            state <= IDLE; cs0_n <= 1'b1; cs1_n <= 1'b1; sck_r <= 1'b0; f <= 1'b0;
            ready <= 1'b0; word_valid <= 1'b0; rdata <= 32'b0; rx <= 32'b0;
            sr_cmd <= 8'b0; sr_addr <= 24'b0; sr_w <= 32'b0;
            cnt <= 8'd0; wcnt <= 6'd0; data_cnt <= 8'd0;
            q <= 1'b0; dmy <= 4'd0; is_wr <= 1'b0;
        end else begin
            ready      <= 1'b0;
            word_valid <= 1'b0;
            case (state)
                IDLE: begin
                    if (valid && !ready) begin
                        q     <= quad;
                        f     <= fast;
                        dmy   <= dummy;
                        is_wr <= wr;
                        sr_cmd  <= wr ? (quad ? 8'h38 : 8'h02) : (quad ? 8'hEB : 8'h03);
                        sr_addr <= {addr[23:2], wr ? first : 2'b00};
                        sr_w    <= wbytes;
                        if (wr) data_cnt <= quad ? {4'b0, nbytes, 1'b0} : {2'b0, nbytes, 3'b000};
                        else    data_cnt <= (quad ? 8'd8 : 8'd32) << (burst ? 2 : 0);
                        cs0_n <= addr[24];
                        cs1_n <= ~addr[24];
                        sck_r <= 1'b0;
                        cnt   <= 8'd8;
                        state <= CMD;
                    end
                end

                CMD, ADDR, DUMMY, DATA: begin
                    if (!f && !sck_r) begin
                        sck_r <= 1'b1;                        // modo lento: subida
                    end else begin
                        sck_r <= 1'b0;                        // fin del pulso de SCK
                        case (state)
                            CMD:  sr_cmd  <= {sr_cmd[6:0], 1'b0};
                            ADDR: sr_addr <= q ? {sr_addr[19:0], 4'b0} : {sr_addr[22:0], 1'b0};
                            DATA: begin
                                if (is_wr) begin
                                    sr_w <= q ? {sr_w[27:0], 4'b0} : {sr_w[30:0], 1'b0};
                                end else begin
                                    rx <= rx_next;
                                    if (wcnt == 6'd1) begin
                                        rdata <= {rx_next[7:0], rx_next[15:8],
                                                  rx_next[23:16], rx_next[31:24]};
                                        word_valid <= 1'b1;
                                        wcnt <= word_sck;
                                    end else begin
                                        wcnt <= wcnt - 6'd1;
                                    end
                                end
                            end
                            default: ;
                        endcase

                        if (cnt == 8'd1) begin                // fin de la fase
                            case (state)
                                CMD: begin
                                    state <= ADDR;
                                    cnt   <= q ? 8'd6 : 8'd24;
                                end
                                ADDR: begin
                                    wcnt <= word_sck;
                                    if (!is_wr && q && dmy != 4'd0) begin
                                        state <= DUMMY;
                                        cnt   <= {4'b0, dmy};
                                    end else begin
                                        state <= DATA;
                                        cnt   <= data_cnt;
                                    end
                                end
                                DUMMY: begin
                                    state <= DATA;
                                    cnt   <= data_cnt;
                                end
                                default: begin                // DATA
                                    cs0_n <= 1'b1;
                                    cs1_n <= 1'b1;
                                    state <= DONE;
                                end
                            endcase
                        end else begin
                            cnt <= cnt - 8'd1;
                        end
                    end
                end

                DONE: begin
                    ready <= 1'b1;
                    state <= IDLE;
                end

                default: state <= IDLE;
            endcase
        end
    end
endmodule
