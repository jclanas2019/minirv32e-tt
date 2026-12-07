// =============================================================================
// branch_unit.v — Decide si un branch se toma
// -----------------------------------------------------------------------------
// Compara rs1 y rs2 según funct3. Es un comparador separado de la ALU:
// así la comparación y el cálculo del destino (PC+imm, en core.v) ocurren
// en paralelo, sin compartir hardware.
// =============================================================================
module branch_unit (
    input  wire [31:0] a,       // rs1
    input  wire [31:0] b,       // rs2
    input  wire [2:0]  funct3,
    output reg         taken
);
    always @(*) begin
        case (funct3)
            3'b000:  taken = (a == b);                    // BEQ
            3'b001:  taken = (a != b);                    // BNE
            3'b100:  taken = ($signed(a) <  $signed(b));  // BLT
            3'b101:  taken = ($signed(a) >= $signed(b));  // BGE
            3'b110:  taken = (a <  b);                    // BLTU
            3'b111:  taken = (a >= b);                    // BGEU
            default: taken = 1'b0;                        // 010/011 no existen
        endcase
    end
endmodule
