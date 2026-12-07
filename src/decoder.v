// =============================================================================
// decoder.v — Unidad de control
// -----------------------------------------------------------------------------
// Mira el opcode (y funct3/funct7) y decide cómo configurar el datapath:
// qué entra a la ALU, si se escribe un registro, si se accede a memoria, etc.
// Es combinacional: un "traductor" de instrucción a señales de control.
// =============================================================================
`include "rv32i_defs.vh"

module decoder (
    /* verilator lint_off UNUSEDSIGNAL */  // solo miramos algunos campos
    input  wire [31:0] instr,
    /* verilator lint_on UNUSEDSIGNAL */
    output reg         reg_write,   // escribir en rd
    output reg  [1:0]  src_a_sel,   // operando A de la ALU (ver SRC_A_*)
    output reg         src_b_imm,   // 1: operando B = inmediato, 0: = rs2
    output reg  [3:0]  alu_op,
    output reg         mem_write,   // instrucción store
    output reg  [1:0]  wb_sel,      // qué se escribe en rd (ver WB_*)
    output reg         is_branch,
    output reg         is_jal,
    output reg         is_jalr,
    output reg         halt,        // ECALL / EBREAK: detener la simulación
    output reg         illegal      // opcode desconocido
);
    wire [6:0] opcode = instr[6:0];
    wire [2:0] funct3 = instr[14:12];
    wire       f7b5   = instr[30];   // distingue ADD/SUB y SRL/SRA
`ifndef RV32I_BASE_ONLY
    wire [6:0] funct7 = instr[31:25];  // solo lo usan mul y mac
`endif

    always @(*) begin
        // Valores por defecto: "no hacer nada". Evita latches y olvidos.
        reg_write = 1'b0;
        src_a_sel = `SRC_A_RS1;
        src_b_imm = 1'b0;
        alu_op    = `ALU_ADD;
        mem_write = 1'b0;
        wb_sel    = `WB_ALU;
        is_branch = 1'b0;
        is_jal    = 1'b0;
        is_jalr   = 1'b0;
        halt      = 1'b0;
        illegal   = 1'b0;

        case (opcode)
            `OP_REG: begin                       // add, sub, and, sll, ...
                reg_write = 1'b1;
                alu_op    = {f7b5, funct3};
`ifndef RV32I_BASE_ONLY
                // Extensión M (solo MUL): funct7 = 0000001, funct3 = 000
                if (funct7 == 7'b0000001) begin
                    if (funct3 == 3'b000) begin
                        alu_op = `ALU_MUL;
                    end else begin
                        reg_write = 1'b0;        // MULH/DIV/REM no implementadas
                        illegal   = 1'b1;
                    end
                end
`endif
            end
            `OP_IMM: begin                       // addi, andi, slli, srai, ...
                reg_write = 1'b1;
                src_b_imm = 1'b1;
                // Solo los shifts a la derecha usan f7b5 (SRLI vs SRAI).
                // En ADDI ese bit es parte del inmediato: ¡no hay SUBI!
                alu_op    = (funct3 == 3'b101) ? {f7b5, funct3} : {1'b0, funct3};
            end
            `OP_LOAD: begin                      // dirección = rs1 + imm
                reg_write = 1'b1;
                src_b_imm = 1'b1;
                wb_sel    = `WB_MEM;
            end
            `OP_STORE: begin                     // dirección = rs1 + imm
                src_b_imm = 1'b1;
                mem_write = 1'b1;
            end
            `OP_BRANCH: begin                    // la comparación la hace branch_unit
                is_branch = 1'b1;
            end
            `OP_JAL: begin                       // rd = PC+4; PC = PC + imm
                reg_write = 1'b1;
                is_jal    = 1'b1;
                wb_sel    = `WB_PC4;
            end
            `OP_JALR: begin                      // rd = PC+4; PC = (rs1 + imm) & ~1
                reg_write = 1'b1;
                is_jalr   = 1'b1;
                src_b_imm = 1'b1;
                wb_sel    = `WB_PC4;
            end
            `OP_LUI: begin                       // rd = 0 + imm
                reg_write = 1'b1;
                src_a_sel = `SRC_A_ZERO;
                src_b_imm = 1'b1;
            end
            `OP_AUIPC: begin                     // rd = PC + imm
                reg_write = 1'b1;
                src_a_sel = `SRC_A_PC;
                src_b_imm = 1'b1;
            end
            `OP_FENCE: begin
                // Con un solo núcleo y memoria simple, FENCE no necesita hacer nada.
            end
            `OP_SYSTEM: begin
                halt = 1'b1;                     // ECALL/EBREAK detienen el núcleo
            end
`ifndef RV32I_BASE_ONLY
            `OP_CUSTOM0: begin
                // mac rd, rs1, rs2   ->   rd = rd + rs1 * rs2
                // Formato R con funct3 = 000 y funct7 = 0000000. El resto del
                // espacio custom-0 queda libre para futuras instrucciones.
                if (funct3 == 3'b000 && funct7 == 7'b0000000) begin
                    reg_write = 1'b1;
                    alu_op    = `ALU_MUL;        // la ALU calcula rs1 * rs2 ...
                    wb_sel    = `WB_MAC;         // ... y el write-back le suma rd
                end else begin
                    illegal = 1'b1;
                end
            end
`endif
            default: begin
                illegal = 1'b1;
            end
        endcase
    end
endmodule
