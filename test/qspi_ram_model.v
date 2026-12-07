// =============================================================================
// qspi_ram_model.v — Modelo de memoria SPI/QSPI para simulación rápida
// -----------------------------------------------------------------------------
// Entiende los mismos comandos que micropython/minirv_emu.py:
//   0x03 leer SPI   0x02 escribir SPI   0xEB leer QSPI (DUMMY ciclos)   0x38 escribir QSPI
// Maneja sus salidas solo en la fase de datos de una lectura (sd_oe).
// =============================================================================
`timescale 1ns/1ps

module qspi_ram_model #(
    parameter SIZE  = 16384,
    parameter DUMMY = 6
) (
    input  wire       cs_n,
    input  wire       sck,
    input  wire [3:0] sd,          // valor resuelto del bus
    output reg  [3:0] sd_out,
    output reg  [3:0] sd_oe
);
    reg [7:0]  mem [0:SIZE-1];
    reg [7:0]  cmd, shift;
    reg [23:0] addr;
    integer    nrise, reads, writes, qreads, qwrites, k, dstart;
    reg        quad;

    initial begin
        sd_out = 0; sd_oe = 0; nrise = 0; reads = 0; writes = 0; qreads = 0; qwrites = 0;
    end

    always @(posedge cs_n) begin nrise = 0; sd_oe <= 4'b0000; end

    always @(posedge sck) if (!cs_n) begin
        nrise = nrise + 1;
        if (nrise <= 8) begin
            cmd = {cmd[6:0], sd[0]};
            if (nrise == 8) begin
                quad = (cmd == 8'hEB || cmd == 8'h38);
                case (cmd)
                    8'h03: reads   = reads + 1;
                    8'h02: writes  = writes + 1;
                    8'hEB: qreads  = qreads + 1;
                    8'h38: qwrites = qwrites + 1;
                    default: $display("[ram] ERROR: comando desconocido %02x", cmd);
                endcase
            end
        end else if (!quad && nrise <= 32) begin
            addr = {addr[22:0], sd[0]};
        end else if (quad && nrise <= 14) begin
            addr = {addr[19:0], sd};
        end else if (cmd == 8'h02) begin                      // escritura SPI
            shift = {shift[6:0], sd[0]};
            if (((nrise - 32) % 8) == 0) mem[(addr + (nrise - 33) / 8) % SIZE] = shift;
        end else if (cmd == 8'h38) begin                      // escritura QSPI
            shift = {shift[3:0], sd};
            if (((nrise - 14) % 2) == 0) mem[(addr + (nrise - 15) / 2) % SIZE] = shift;
        end
    end

    // Los datos de lectura cambian con el flanco de bajada
    always @(negedge sck) if (!cs_n) begin
        if (cmd == 8'h03 && nrise >= 32) begin
            k = nrise - 32;
            sd_out <= {2'b00, mem[(addr + k / 8) % SIZE][7 - (k % 8)], 1'b0};
            sd_oe  <= 4'b0010;                                // solo SD1
        end else if (cmd == 8'hEB && nrise >= 14 + DUMMY) begin
            k = nrise - 14 - DUMMY;                           // nibble k
            sd_out <= (k % 2 == 0) ? mem[(addr + k / 2) % SIZE][7:4]
                                   : mem[(addr + k / 2) % SIZE][3:0];
            sd_oe  <= 4'b1111;
        end else begin
            sd_oe  <= 4'b0000;
        end
    end
endmodule
