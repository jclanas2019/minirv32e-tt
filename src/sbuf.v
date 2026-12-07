// =============================================================================
// sbuf.v — Búfer de lectura de datos ("stream buffer") de 1 línea (v5)
// -----------------------------------------------------------------------------
// Los loads a memoria externa ya no leen una palabra suelta (~30-60 ciclos):
// traen la línea completa de 16 bytes en ráfaga y la guardan aquí. Los
// siguientes loads a la misma línea salen en 1 ciclo.
//
// Pensado para TinyML: los pesos de una red neuronal se leen en orden, uno
// tras otro. Con una sola línea se aprovecha la ráfaga QSPI sin "ensuciar" la
// caché de instrucciones (que quedaría llena de pesos y sin código).
//
// Coherencia: las escrituras van siempre a la memoria externa ("write-through")
// y, si caen en la línea guardada, también la ACTUALIZAN aquí: nunca se lee
// un dato viejo y un lazo "leer-modificar-escribir" sigue acertando.
// =============================================================================
module sbuf (
    input  wire        clk,
    input  wire        rst,
    input  wire        enable,

    input  wire        req,          // load a memoria externa
    /* verilator lint_off UNUSEDSIGNAL */
    input  wire [24:0] addr,
    /* verilator lint_on UNUSEDSIGNAL */
    output wire        hit,
    output reg  [31:0] rdata,

    input  wire        wr,           // store a memoria externa
    /* verilator lint_off UNUSEDSIGNAL */
    input  wire [24:0] waddr,
    /* verilator lint_on UNUSEDSIGNAL */
    input  wire [3:0]  wstrb,
    input  wire [31:0] wdata,

    output reg         refill_req,
    output wire [24:0] refill_addr,
    input  wire        word_valid,
    input  wire [31:0] word,
    input  wire        refill_done
);
    reg [31:0] w0, w1, w2, w3;
    reg [20:0] tag;                  // addr[24:4] de la línea guardada
    reg        valid;
    reg [1:0]  r_word;
    reg [20:0] r_tag;

    assign hit = enable && valid && (tag == addr[24:4]);
    assign refill_addr = {r_tag, 4'b0000};

    always @(*) begin
        case (addr[3:2])
            2'd0:    rdata = w0;
            2'd1:    rdata = w1;
            2'd2:    rdata = w2;
            default: rdata = w3;
        endcase
    end

    function [31:0] merge(input [31:0] old);
        begin
            merge = {wstrb[3] ? wdata[31:24] : old[31:24],
                     wstrb[2] ? wdata[23:16] : old[23:16],
                     wstrb[1] ? wdata[15:8]  : old[15:8],
                     wstrb[0] ? wdata[7:0]   : old[7:0]};
        end
    endfunction

    always @(posedge clk) begin
        if (rst || !enable) begin
            valid <= 1'b0; refill_req <= 1'b0; r_word <= 2'd0; r_tag <= 21'b0;
            tag <= 21'b0; w0 <= 32'b0; w1 <= 32'b0; w2 <= 32'b0; w3 <= 32'b0;
        end else begin
            if (wr && valid && tag == waddr[24:4]) begin  // escritura: actualizar
                case (waddr[3:2])
                    2'd0:    w0 <= merge(w0);
                    2'd1:    w1 <= merge(w1);
                    2'd2:    w2 <= merge(w2);
                    default: w3 <= merge(w3);
                endcase
            end
            if (!refill_req) begin
                if (req && !hit && !wr) begin
                    refill_req <= 1'b1;
                    r_tag      <= addr[24:4];
                    r_word     <= 2'd0;
                    valid      <= 1'b0;
                end
            end else begin
                if (word_valid) begin
                    case (r_word)
                        2'd0:    w0 <= word;
                        2'd1:    w1 <= word;
                        2'd2:    w2 <= word;
                        default: w3 <= word;
                    endcase
                    r_word <= r_word + 2'd1;
                end
                if (refill_done) begin
                    tag        <= r_tag;
                    valid      <= 1'b1;
                    refill_req <= 1'b0;
                end
            end
        end
    end
endmodule
