// =============================================================================
// lsu.v — Load/Store Unit
// -----------------------------------------------------------------------------
// La memoria trabaja con palabras de 32 bits, pero RISC-V permite leer y
// escribir bytes (8) y medias palabras (16). Este módulo:
//  * STORE: replica el dato y genera "wstrb" (qué bytes de la palabra escribir)
//  * LOAD:  extrae el byte/half correcto y extiende signo o ceros
// Simplificación educativa: no detecta accesos desalineados.
// =============================================================================
module lsu (
    /* verilator lint_off UNUSEDSIGNAL */  // solo importan los 2 bits bajos
    input  wire [31:0] addr,        // dirección calculada por la ALU
    /* verilator lint_on UNUSEDSIGNAL */
    input  wire [2:0]  funct3,      // tamaño y signo del acceso
    input  wire        mem_write,
    input  wire [31:0] store_data,  // valor de rs2
    output reg  [31:0] dmem_wdata,
    output reg  [3:0]  dmem_wstrb,
    input  wire [31:0] dmem_rdata,
    output reg  [31:0] load_data
);
    wire [1:0]  off     = addr[1:0];
    // Desplaza la palabra leída para dejar el byte/half pedido en los bits bajos
    /* verilator lint_off UNUSEDSIGNAL */
    wire [31:0] shifted = dmem_rdata >> {off, 3'b000};
    /* verilator lint_on UNUSEDSIGNAL */

    // ---- STORE ----
    always @(*) begin
        case (funct3[1:0])
            2'b00: begin  // SB
                dmem_wdata = {4{store_data[7:0]}};
                dmem_wstrb = 4'b0001 << off;
            end
            2'b01: begin  // SH
                dmem_wdata = {2{store_data[15:0]}};
                dmem_wstrb = 4'b0011 << {off[1], 1'b0};
            end
            default: begin  // SW
                dmem_wdata = store_data;
                dmem_wstrb = 4'b1111;
            end
        endcase
        if (!mem_write) dmem_wstrb = 4'b0000;
    end

    // ---- LOAD ----
    always @(*) begin
        case (funct3)
            3'b000:  load_data = {{24{shifted[7]}},  shifted[7:0]};   // LB
            3'b001:  load_data = {{16{shifted[15]}}, shifted[15:0]};  // LH
            3'b100:  load_data = {24'b0, shifted[7:0]};               // LBU
            3'b101:  load_data = {16'b0, shifted[15:0]};              // LHU
            default: load_data = dmem_rdata;                          // LW
        endcase
    end
endmodule
