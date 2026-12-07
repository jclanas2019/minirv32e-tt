// =============================================================================
// icache.v — Caché de instrucciones de mapeo directo
// -----------------------------------------------------------------------------
// LINES líneas de 16 bytes (4 instrucciones). Con 8 líneas = 128 bytes: cabe
// completo un lazo típico (un PID, el bucle principal de un sensor IoT).
//
//   addr[3:2]          -> palabra dentro de la línea
//   addr[3+IW:4]       -> índice de línea
//   addr[24:4+IW]      -> tag (qué bloque de memoria está guardado)
//
// Acierto (hit): la instrucción sale en el MISMO ciclo (sin tocar la memoria).
// Fallo (miss): se pide una ráfaga de 4 palabras al controlador QSPI, se llena
// la línea y en el ciclo siguiente ya es un acierto.
//
// Solo instrucciones: los loads/stores van directo a memoria. Si un programa
// escribe código en memoria, debe ejecutar FENCE (vacía la caché), igual que
// en un RISC-V real.
// =============================================================================
module icache #(
    parameter LINES = 8          // potencia de 2
) (
    input  wire        clk,
    input  wire        rst,
    input  wire        enable,
    input  wire        flush,

    input  wire        req,          // el núcleo pide una instrucción
    /* verilator lint_off UNUSEDSIGNAL */
    input  wire [24:0] addr,
    /* verilator lint_on UNUSEDSIGNAL */
    output wire        hit,
    output reg  [31:0] rdata,

    output reg         refill_req,   // pedir ráfaga al controlador QSPI
    output wire [24:0] refill_addr,
    input  wire        word_valid,
    input  wire [31:0] word,
    input  wire        refill_done
);
    localparam IW = $clog2(LINES);
    localparam TW = 25 - 4 - IW;

    reg [31:0]   w0 [0:LINES-1];
    reg [31:0]   w1 [0:LINES-1];
    reg [31:0]   w2 [0:LINES-1];
    reg [31:0]   w3 [0:LINES-1];
    reg [TW-1:0] tags [0:LINES-1];
    reg [LINES-1:0] valid;

    wire [IW-1:0] idx = addr[4+IW-1:4];
    wire [TW-1:0] tag = addr[24:4+IW];

    assign hit = enable && valid[idx] && (tags[idx] == tag);

    always @(*) begin
        case (addr[3:2])
            2'd0:    rdata = w0[idx];
            2'd1:    rdata = w1[idx];
            2'd2:    rdata = w2[idx];
            default: rdata = w3[idx];
        endcase
    end

    reg [IW-1:0] r_idx;
    reg [TW-1:0] r_tag;
    reg [1:0]    r_word;
    reg [20:0]   r_base;      // addr[24:4] de la línea que se está llenando
    assign refill_addr = {r_base, 4'b0000};

    always @(posedge clk) begin
        if (rst || flush || !enable) begin
            valid      <= {LINES{1'b0}};
            refill_req <= 1'b0;
            r_word     <= 2'd0;
            r_idx      <= {IW{1'b0}};
            r_tag      <= {TW{1'b0}};
            r_base     <= 21'b0;
        end else if (!refill_req) begin
            if (req && !hit) begin                      // fallo: llenar la línea
                refill_req <= 1'b1;
                r_idx      <= idx;
                r_tag      <= tag;
                r_base     <= addr[24:4];
                r_word     <= 2'd0;
                valid[idx] <= 1'b0;
            end
        end else begin
            if (word_valid) begin
                case (r_word)
                    2'd0:    w0[r_idx] <= word;
                    2'd1:    w1[r_idx] <= word;
                    2'd2:    w2[r_idx] <= word;
                    default: w3[r_idx] <= word;
                endcase
                r_word <= r_word + 2'd1;
            end
            if (refill_done) begin
                tags[r_idx]  <= r_tag;
                valid[r_idx] <= 1'b1;
                refill_req   <= 1'b0;
            end
        end
    end
endmodule
