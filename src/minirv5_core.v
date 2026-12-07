// =============================================================================
// minirv5_core.v — Núcleo RV32E multiciclo v5: interrupciones, bajo consumo y
//                  la instrucción dot4 para TinyML
// -----------------------------------------------------------------------------
// v5: dot4 rd, rs1, rs2   (custom-0, funct3 = 001, funct7 = 0000000)
//       rd = rd + Σ_{i=0..3} int8(rs1.byte[i]) × int8(rs2.byte[i])
//     Es la operación central de una capa densa o convolucional cuantizada a
//     int8 (TensorFlow Lite Micro, CMSIS-NN): 4 MACs por instrucción.
//     Se hace con UN multiplicador de 8×8 con signo, un byte por ciclo (4
//     ciclos): 4 multiplicadores en paralelo costaban ~12.000 µm² más y la
//     inferencia apenas ganaba, porque está limitada por la memoria.
// -----------------------------------------------------------------------------
// Sobre el núcleo v1 (tt/src/minirv_mc_core.v) agrega lo mínimo del modo
// máquina de RISC-V para un microcontrolador IoT:
//
//   CSRs        mstatus (MIE, MPIE), mie (MTIE, MEIE), mtvec, mepc, mcause, mip
//   Instrucc.   csrrw/csrrs/csrrc (+ variantes con inmediato), mret, wfi
//   Interrupc.  timer (mcause = 0x80000007) y externa (0x8000000B):
//               UART RX o flanco en ui_in[0]
//   WFI         el núcleo DUERME: no pide memoria, el bus SPI queda quieto
//               (SCK detenido = casi sin consumo dinámico) hasta que llega
//               una interrupción habilitada. Base del "duty cycling" en IoT.
//   FENCE       vacía la caché de instrucciones
//
// Simplificaciones (documentadas): solo modo máquina, mtvec en modo directo,
// ECALL/EBREAK siguen deteniendo el núcleo (lo usan las pruebas) y las
// instrucciones ilegales detienen el núcleo en vez de saltar a mtvec.
// =============================================================================
`include "rv32i_defs.vh"

module minirv5_core #(
    parameter [31:0] RESET_PC = 32'h0000_0000
) (
    input  wire        clk,
    input  wire        rst,

    output reg         mem_valid,
    output reg  [31:0] mem_addr,
    output wire [31:0] mem_wdata,
    output reg  [3:0]  mem_wstrb,
    input  wire [31:0] mem_rdata,
    input  wire        mem_ready,
    output wire        mem_instr,     // 1 = el acceso es una instrucción

    input  wire        irq_timer,
    input  wire        irq_ext,
    output reg         fence_pulse,   // vaciar la caché

    output wire        halted,
    output wire        trap,
    output wire        sleeping       // dentro de WFI
);
    localparam S_FETCH = 3'd0, S_EXEC = 3'd1, S_MEM = 3'd2, S_MUL = 3'd3,
               S_HALT  = 3'd4, S_TRAP = 3'd5, S_WFI = 3'd6, S_DOT = 3'd7;

    reg [2:0]  state;
    reg [31:0] pc;
    reg [31:0] instr;

    // ------------------------------------------------------------------------
    // Decodificación (módulos compartidos con la v1)
    // ------------------------------------------------------------------------
    wire [6:0]  opcode = instr[6:0];
    wire [4:0]  rs1    = instr[19:15];
    wire [4:0]  rs2    = instr[24:20];
    wire [4:0]  rd     = instr[11:7];
    wire [2:0]  funct3 = instr[14:12];
    wire [11:0] csr_a  = instr[31:20];

    wire       reg_write, src_b_imm, mem_write;
    wire       is_branch, is_jal, is_jalr, halt_dec, illegal_dec;
    wire [1:0] src_a_sel, wb_sel;
    wire [3:0] alu_op;

    decoder u_decoder (
        .instr(instr), .reg_write(reg_write), .src_a_sel(src_a_sel),
        .src_b_imm(src_b_imm), .alu_op(alu_op), .mem_write(mem_write),
        .wb_sel(wb_sel), .is_branch(is_branch), .is_jal(is_jal),
        .is_jalr(is_jalr), .halt(halt_dec), .illegal(illegal_dec)
    );

    wire [31:0] imm;
    imm_gen u_imm_gen (.instr(instr), .imm(imm));

    // ---- Instrucciones de sistema (decodificadas aquí, no en decoder.v) ----
    wire is_system = (opcode == `OP_SYSTEM);
    wire is_csr    = is_system && (funct3 != 3'b000) && (funct3 != 3'b100);
    wire is_mret   = (instr == 32'h3020_0073);
    wire is_wfi    = (instr == 32'h1050_0073);
    wire is_ecall  = is_system && (funct3 == 3'b000) && (rs1 == 5'd0) && (rd == 5'd0)
                     && (csr_a == 12'h000 || csr_a == 12'h001);       // ECALL / EBREAK
    wire sys_bad   = is_system && !(is_csr || is_mret || is_wfi || is_ecall);
    wire is_fence  = (opcode == `OP_FENCE);
    wire is_dot4   = (opcode == `OP_CUSTOM0) && (funct3 == 3'b001) && (instr[31:25] == 7'b0);

    // ---- RV32E: qué campos de registro usa cada instrucción ----
    wire uses_rs1 = is_system ? (is_csr && !funct3[2])
                              : !(opcode == `OP_LUI || opcode == `OP_AUIPC || opcode == `OP_JAL);
    wire uses_rs2 = (opcode == `OP_REG || opcode == `OP_STORE ||
                     opcode == `OP_BRANCH || opcode == `OP_CUSTOM0);
    wire uses_rd  = (reg_write && !is_system) || is_csr || is_dot4;
    wire bad_reg  = (uses_rs1 && rs1[4]) || (uses_rs2 && rs2[4]) || (uses_rd && rd[4]);
    wire illegal  = (illegal_dec && !is_system && !is_dot4) || bad_reg || sys_bad;

    wire is_load  = (opcode == `OP_LOAD);
    wire is_mul   = reg_write && (alu_op == `ALU_MUL);
    wire is_mac   = (wb_sel == `WB_MAC);

    // ------------------------------------------------------------------------
    // CSRs
    // ------------------------------------------------------------------------
    reg        st_mie, st_mpie;          // mstatus.MIE (bit 3), mstatus.MPIE (bit 7)
    reg        ie_mtie, ie_meie;         // mie.MTIE (bit 7), mie.MEIE (bit 11)
    reg [29:0] mtvec;                    // [31:2]
    reg [29:0] mepc;                     // [31:2]
    reg        mcause_int;
    reg [3:0]  mcause_code;

    wire pend_t   = irq_timer && ie_mtie;
    wire pend_e   = irq_ext   && ie_meie;
    wire pending  = pend_t || pend_e;
    wire take_irq = st_mie && pending;

    reg [31:0] csr_rdata;
    always @(*) begin
        case (csr_a)
            12'h300: csr_rdata = {24'b0, st_mpie, 3'b0, st_mie, 3'b0};
            12'h304: csr_rdata = {20'b0, ie_meie, 3'b0, ie_mtie, 7'b0};
            12'h305: csr_rdata = {mtvec, 2'b00};
            12'h341: csr_rdata = {mepc, 2'b00};
            12'h342: csr_rdata = {mcause_int, 27'b0, mcause_code};
            12'h344: csr_rdata = {20'b0, irq_ext, 3'b0, irq_timer, 7'b0};
            default: csr_rdata = 32'b0;
        endcase
    end

    // ------------------------------------------------------------------------
    // Registros, ALU, saltos, LSU (igual que la v1)
    // ------------------------------------------------------------------------
    wire [31:0] rs1_val, rs2_val, rs3_val;
    reg         rf_we;
    reg  [31:0] rf_wd;

    regfile #(.NREGS(16)) u_regfile (
        .clk(clk), .rs1(rs1), .rs2(rs2), .rd1(rs1_val), .rd2(rs2_val),
        .rs3(rd), .rd3(rs3_val), .we(rf_we), .rd(rd), .wd(rf_wd)
    );

    wire [31:0] csr_src  = funct3[2] ? {27'b0, rs1} : rs1_val;    // zimm o registro
    reg  [31:0] csr_wval;
    always @(*) begin
        case (funct3[1:0])
            2'b01:   csr_wval = csr_src;                 // csrrw
            2'b10:   csr_wval = csr_rdata | csr_src;     // csrrs
            default: csr_wval = csr_rdata & ~csr_src;    // csrrc
        endcase
    end
    // csrrs/csrrc con x0 o inmediato 0 solo leen (no escriben)
    wire csr_write = (funct3[1:0] == 2'b01) || (rs1 != 5'd0);

    reg  [31:0] alu_a;
    wire [31:0] alu_b = src_b_imm ? imm : rs2_val;
    wire [31:0] alu_y;
    always @(*) begin
        case (src_a_sel)
            `SRC_A_PC:   alu_a = pc;
            `SRC_A_ZERO: alu_a = 32'b0;
            default:     alu_a = rs1_val;
        endcase
    end
    alu #(.COMB_MUL(0)) u_alu (.a(alu_a), .b(alu_b), .op(alu_op), .y(alu_y));

    wire branch_taken;
    branch_unit u_branch (.a(rs1_val), .b(rs2_val), .funct3(funct3), .taken(branch_taken));

    wire [31:0] load_data;
    wire [3:0]  lsu_wstrb;
    lsu u_lsu (
        .addr(alu_y), .funct3(funct3), .mem_write(mem_write), .store_data(rs2_val),
        .dmem_wdata(mem_wdata), .dmem_wstrb(lsu_wstrb), .dmem_rdata(mem_rdata),
        .load_data(load_data)
    );

    wire [31:0] pc_plus4    = pc + 32'd4;
    wire [31:0] pc_plus_imm = pc + imm;
    reg  [31:0] next_pc;
    always @(*) begin
        if (is_jal)                         next_pc = pc_plus_imm;
        else if (is_jalr)                   next_pc = {alu_y[31:1], 1'b0};
        else if (is_branch && branch_taken) next_pc = pc_plus_imm;
        else                                next_pc = pc_plus4;
    end

    reg [31:0] mul_a, mul_b, mul_acc;

    // ---- dot4: un producto int8 × int8 con signo por ciclo (reusa mul_a/b/acc) ----
    reg  [1:0]         dcnt;
    wire signed [15:0] dprod = $signed(mul_a[7:0]) * $signed(mul_b[7:0]);
    wire [31:0]        dacc  = mul_acc + {{16{dprod[15]}}, dprod};

    // ------------------------------------------------------------------------
    // Escritura de registros
    // ------------------------------------------------------------------------
    wire exec_ok = (state == S_EXEC) && !take_irq && !illegal;

    always @(*) begin
        rf_we = 1'b0;
        rf_wd = alu_y;
        case (state)
            S_EXEC: begin
                if (exec_ok && is_csr) begin
                    rf_we = 1'b1;
                    rf_wd = csr_rdata;
                end else if (exec_ok && !is_system && !is_load && !mem_write && !is_mul && reg_write) begin
                    rf_we = 1'b1;
                    rf_wd = (wb_sel == `WB_PC4) ? pc_plus4 : alu_y;
                end
            end
            S_MEM: if (mem_ready && is_load) begin rf_we = 1'b1; rf_wd = load_data; end
            S_MUL: if (mul_b == 32'b0)        begin rf_we = 1'b1; rf_wd = mul_acc;   end
            S_DOT: if (dcnt == 2'd3)          begin rf_we = 1'b1; rf_wd = dacc;      end
            default: ;
        endcase
    end

    // ------------------------------------------------------------------------
    // Máquina de estados
    // ------------------------------------------------------------------------
    task automatic goto_fetch(input [31:0] a);
        begin
            pc        <= a;
            mem_valid <= 1'b1;
            mem_addr  <= a;
            mem_wstrb <= 4'b0000;
            state     <= S_FETCH;
        end
    endtask

    always @(posedge clk) begin
        fence_pulse <= 1'b0;
        if (rst) begin
            state <= S_FETCH; pc <= RESET_PC; instr <= 32'h0000_0013;
            mem_valid <= 1'b1; mem_addr <= RESET_PC; mem_wstrb <= 4'b0000;
            mul_a <= 32'b0; mul_b <= 32'b0; mul_acc <= 32'b0; dcnt <= 2'd0;
            st_mie <= 1'b0; st_mpie <= 1'b0; ie_mtie <= 1'b0; ie_meie <= 1'b0;
            mtvec <= 30'b0; mepc <= 30'b0; mcause_int <= 1'b0; mcause_code <= 4'd0;
        end else begin
            case (state)
                S_FETCH: begin
                    if (mem_ready) begin
                        instr     <= mem_rdata;
                        mem_valid <= 1'b0;
                        state     <= S_EXEC;
                    end
                end

                S_EXEC: begin
                    if (take_irq) begin
                        // Entrada a la interrupción: la instrucción actual NO se
                        // ejecuta; mret volverá a ella.
                        mepc        <= pc[31:2];
                        mcause_int  <= 1'b1;
                        mcause_code <= pend_e ? 4'd11 : 4'd7;   // externa tiene prioridad
                        st_mpie     <= st_mie;
                        st_mie      <= 1'b0;
                        goto_fetch({mtvec, 2'b00});
                    end else if (illegal) begin
                        state <= S_TRAP;
                    end else if (is_ecall) begin
                        state <= S_HALT;
                    end else if (is_load || mem_write) begin
                        mem_valid <= 1'b1;
                        mem_addr  <= alu_y;
                        mem_wstrb <= lsu_wstrb;
                        state     <= S_MEM;
                    end else if (is_mul) begin
                        mul_a   <= rs1_val;
                        mul_b   <= rs2_val;
                        mul_acc <= is_mac ? rs3_val : 32'b0;
                        state   <= S_MUL;
                    end else if (is_dot4) begin
                        mul_a   <= rs1_val;
                        mul_b   <= rs2_val;
                        mul_acc <= rs3_val;          // acumulador = rd
                        dcnt    <= 2'd0;
                        state   <= S_DOT;
                    end else if (is_wfi) begin
                        state <= S_WFI;                       // a dormir
                    end else if (is_mret) begin
                        st_mie  <= st_mpie;
                        st_mpie <= 1'b1;
                        goto_fetch({mepc, 2'b00});
                    end else begin
                        if (is_csr && csr_write) begin
                            case (csr_a)
                                12'h300: begin st_mie <= csr_wval[3]; st_mpie <= csr_wval[7]; end
                                12'h304: begin ie_mtie <= csr_wval[7]; ie_meie <= csr_wval[11]; end
                                12'h305: mtvec <= csr_wval[31:2];
                                12'h341: mepc  <= csr_wval[31:2];
                                12'h342: begin mcause_int <= csr_wval[31]; mcause_code <= csr_wval[3:0]; end
                                default: ;                    // mip y otros: solo lectura
                            endcase
                        end
                        if (is_fence) fence_pulse <= 1'b1;
                        goto_fetch(next_pc);
                    end
                end

                S_MEM: begin
                    if (mem_ready) begin
                        pc        <= pc_plus4;
                        mem_addr  <= pc_plus4;
                        mem_wstrb <= 4'b0000;
                        state     <= S_FETCH;
                    end
                end

                S_MUL: begin
                    if (mul_b == 32'b0) begin
                        goto_fetch(pc_plus4);
                    end else begin
                        if (mul_b[0]) mul_acc <= mul_acc + mul_a;
                        mul_a <= mul_a << 1;
                        mul_b <= mul_b >> 1;
                    end
                end

                S_DOT: begin                      // un byte por ciclo
                    if (dcnt == 2'd3) begin
                        goto_fetch(pc_plus4);
                    end else begin
                        mul_acc <= dacc;
                        mul_a   <= mul_a >> 8;
                        mul_b   <= mul_b >> 8;
                        dcnt    <= dcnt + 2'd1;
                    end
                end

                S_WFI: begin
                    // Despierta con cualquier interrupción HABILITADA en mie,
                    // aunque mstatus.MIE esté apagado (así lo pide la ISA).
                    if (pending) goto_fetch(pc_plus4);
                end

                default: ;   // S_HALT / S_TRAP
            endcase
        end
    end

    assign mem_instr = (state == S_FETCH);
    assign halted    = (state == S_HALT);
    assign trap      = (state == S_TRAP);
    assign sleeping  = (state == S_WFI);

    wire _unused = &{1'b0, halt_dec};
endmodule
