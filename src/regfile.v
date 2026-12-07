// =============================================================================
// regfile.v — Banco de 32 registros de 32 bits (x0..x31)
// -----------------------------------------------------------------------------
// * Tres puertos de lectura combinacionales (rs1, rs2, rs3): el dato aparece
//   de inmediato, sin esperar al reloj. El tercero existe solo para la
//   instrucción mac, que necesita leer el acumulador (rd) además de rs1 y rs2.
// * Un puerto de escritura síncrono (rd): se escribe en el flanco de subida.
// * x0 está "cableado" a cero: leerlo siempre da 0 y escribirlo no hace nada.
// * NREGS = 32 para RV32I, 16 para RV32E (la mitad de flip-flops: clave en
//   chips pequeños como Tiny Tapeout). Con 16, el bit 4 del índice se ignora;
//   el núcleo es responsable de rechazar x16..x31 como instrucción ilegal.
// =============================================================================
module regfile #(
    parameter NREGS = 32
) (
    input  wire        clk,
    input  wire [4:0]  rs1,
    input  wire [4:0]  rs2,
    output wire [31:0] rd1,
    output wire [31:0] rd2,
    input  wire [4:0]  rs3,
    output wire [31:0] rd3,
    input  wire        we,
    input  wire [4:0]  rd,
    input  wire [31:0] wd
);
    localparam AW = (NREGS == 16) ? 4 : 5;     // bits de índice que se usan

    reg [31:0] regs [0:NREGS-1];

    wire [AW-1:0] a1 = rs1[AW-1:0];
    wire [AW-1:0] a2 = rs2[AW-1:0];
    wire [AW-1:0] a3 = rs3[AW-1:0];
    wire [AW-1:0] aw = rd[AW-1:0];

    assign rd1 = (a1 == 0) ? 32'b0 : regs[a1];
    assign rd2 = (a2 == 0) ? 32'b0 : regs[a2];
    assign rd3 = (a3 == 0) ? 32'b0 : regs[a3];

    always @(posedge clk) begin
        if (we && aw != 0)
            regs[aw] <= wd;
    end

    generate if (NREGS == 16) begin : g_unused_bit4
        // En RV32E el bit 4 de los índices no se usa (lo valida el núcleo)
        wire _unused = &{1'b0, rs1[4], rs2[4], rs3[4], rd[4]};
    end endgenerate

`ifdef FORMAL
    // =========================================================================
    // Verificación formal (SymbiYosys). El solver demuestra estas propiedades
    // para TODAS las secuencias posibles de entradas, no solo las que probamos.
    // =========================================================================

    // Propiedad 1: leer x0 siempre entrega cero.
    always @(*) begin
        if (rs1 == 5'd0) assert (rd1 == 32'b0);
        if (rs2 == 5'd0) assert (rd2 == 32'b0);
        if (rs3 == 5'd0) assert (rd3 == 32'b0);
    end

    // Propiedad 2: "lo que escribes es lo que lees".
    // f_addr es un registro elegido arbitrariamente por el solver (anyconst):
    // si la propiedad vale para un registro cualquiera, vale para todos.
    (* anyconst *) reg [4:0] f_addr;
    reg [31:0] f_data;
    reg        f_valid = 1'b0;

    always @(posedge clk) begin
        if (we && rd == f_addr && f_addr != 5'd0) begin
            f_data  <= wd;
            f_valid <= 1'b1;
        end
    end

    // x0 ya se cubrió en la Propiedad 1; aquí miramos x1..x31.
    // (Sin esta línea, la inducción encuentra un contraejemplo "imposible":
    //  un estado con f_valid=1 y f_addr=0. Buen ejemplo de cómo razona el solver.)
    always @(*) assume (f_addr != 5'd0);

    always @(*) begin
        // Invariante que hace la prueba inductiva: la memoria guarda el dato.
        if (f_valid) assert (regs[f_addr] == f_data);
        // Lo que queremos demostrar: los tres puertos lo leen correctamente.
        if (f_valid && rs1 == f_addr) assert (rd1 == f_data);
        if (f_valid && rs2 == f_addr) assert (rd2 == f_data);
        if (f_valid && rs3 == f_addr) assert (rd3 == f_data);
    end
`endif
endmodule
