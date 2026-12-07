// =============================================================================
// imm_gen.v — Generador de inmediatos
// -----------------------------------------------------------------------------
// RISC-V reparte los bits del inmediato en posiciones distintas según el
// formato (I, S, B, U, J). Este módulo los "rearma" y extiende el signo.
// Detalle de diseño de RISC-V: el bit de signo SIEMPRE está en instr[31],
// así la extensión de signo puede empezar antes de saber el formato.
// =============================================================================
`include "rv32i_defs.vh"

module imm_gen (
    input  wire [31:0] instr,
    output reg  [31:0] imm
);
    wire s = instr[31];  // bit de signo

    always @(*) begin
        case (instr[6:0])
            // Formato I: loads, aritmética con inmediato, JALR
            `OP_IMM, `OP_LOAD, `OP_JALR:
                imm = {{20{s}}, instr[31:20]};
            // Formato S: stores (el inmediato está partido en dos)
            `OP_STORE:
                imm = {{20{s}}, instr[31:25], instr[11:7]};
            // Formato B: branches (múltiplo de 2, bit 0 implícito = 0)
            `OP_BRANCH:
                imm = {{19{s}}, s, instr[7], instr[30:25], instr[11:8], 1'b0};
            // Formato U: LUI y AUIPC (los 20 bits altos)
            `OP_LUI, `OP_AUIPC:
                imm = {instr[31:12], 12'b0};
            // Formato J: JAL (±1 MiB, bit 0 implícito = 0)
            `OP_JAL:
                imm = {{11{s}}, s, instr[19:12], instr[20], instr[30:21], 1'b0};
            default:
                imm = 32'b0;
        endcase
    end
endmodule
