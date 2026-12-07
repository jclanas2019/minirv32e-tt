// =============================================================================
// alu.v — Unidad Aritmético-Lógica (100% combinacional)
// -----------------------------------------------------------------------------
// Recibe dos operandos de 32 bits y un código de operación; entrega el
// resultado en el mismo ciclo. No tiene reloj: es solo un circuito de
// compuertas que el sintetizador convierte en sumadores, desplazadores, etc.
// =============================================================================
`include "rv32i_defs.vh"

module alu #(
    // 1: multiplicador combinacional (rápido, grande). 0: la ALU no multiplica
    // y el núcleo lo hace en varios ciclos (lo usa la versión Tiny Tapeout).
    parameter COMB_MUL = 1
) (
    input  wire [31:0] a,
    input  wire [31:0] b,
    input  wire [3:0]  op,
    output reg  [31:0] y
);
    // Solo se usan los 5 bits bajos de b para desplazar (0..31), como dice la ISA.
    wire [4:0] shamt = b[4:0];

    always @(*) begin
        case (op)
            `ALU_ADD:  y = a + b;
            `ALU_SUB:  y = a - b;
            `ALU_SLL:  y = a << shamt;
            `ALU_SLT:  y = {31'b0, $signed(a) < $signed(b)};  // comparación con signo
            `ALU_SLTU: y = {31'b0, a < b};                    // comparación sin signo
            `ALU_XOR:  y = a ^ b;
            `ALU_SRL:  y = a >> shamt;                        // lógico: entran ceros
            `ALU_SRA:  y = $signed(a) >>> shamt;              // aritmético: copia el signo
            `ALU_OR:   y = a | b;
            `ALU_AND:  y = a & b;
`ifndef RV32I_BASE_ONLY
            `ALU_MUL:  y = (COMB_MUL != 0) ? a * b : 32'b0;  // 32 bits bajos del producto
`endif
            default:   y = 32'b0;
        endcase
    end
endmodule
