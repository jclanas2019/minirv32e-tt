// =============================================================================
// rv32i_defs.vh — Constantes compartidas del procesador mini-rv32i
// =============================================================================
`ifndef RV32I_DEFS_VH
`define RV32I_DEFS_VH

// ---- Opcodes RV32I (bits [6:0] de la instrucción) ---------------------------
`define OP_LUI      7'b0110111
`define OP_AUIPC    7'b0010111
`define OP_JAL      7'b1101111
`define OP_JALR     7'b1100111
`define OP_BRANCH   7'b1100011
`define OP_LOAD     7'b0000011
`define OP_STORE    7'b0100011
`define OP_IMM      7'b0010011
`define OP_REG      7'b0110011
`define OP_FENCE    7'b0001111
`define OP_SYSTEM   7'b1110011
`define OP_CUSTOM0  7'b0001011   // espacio reservado por RISC-V para extensiones propias

// ---- Operaciones de la ALU --------------------------------------------------
// Truco de diseño: el código es {funct7[5], funct3}. Así el decodificador
// casi no tiene que "traducir": copia bits de la instrucción directamente.
`define ALU_ADD     4'b0_000
`define ALU_SUB     4'b1_000
`define ALU_SLL     4'b0_001
`define ALU_SLT     4'b0_010
`define ALU_SLTU    4'b0_011
`define ALU_XOR     4'b0_100
`define ALU_SRL     4'b0_101
`define ALU_SRA     4'b1_101
`define ALU_OR      4'b0_110
`define ALU_AND     4'b0_111
`define ALU_MUL     4'b1_111   // código libre (no existe {1,111} en RV32I): multiplicación

// ---- Selector del operando A de la ALU --------------------------------------
`define SRC_A_RS1   2'd0   // registro rs1 (caso normal)
`define SRC_A_PC    2'd1   // PC          (AUIPC)
`define SRC_A_ZERO  2'd2   // cero        (LUI)

// ---- Selector de lo que se escribe en el registro destino (write-back) ------
`define WB_ALU      2'd0   // resultado de la ALU
`define WB_MEM      2'd1   // dato leído de memoria (loads)
`define WB_PC4      2'd2   // PC + 4 (dirección de retorno en JAL/JALR)
`define WB_MAC      2'd3   // rd + resultado de la ALU (instrucción mac)

`endif
