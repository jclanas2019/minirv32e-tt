// =============================================================================
// scratchpad.v — RAM interna de 1 ciclo ("TCM", tightly coupled memory)
// -----------------------------------------------------------------------------
// Memoria pequeña DENTRO del chip, mapeada en 0x2000_0000. Un acceso toma 1
// ciclo, en vez de ~60 por la memoria QSPI externa. Pensada para:
//   * la PILA (sp = 0x2000_0040): llamadas, variables locales, putdec...
//   * variables muy usadas
//   * rutinas cortas y críticas (también se puede EJECUTAR código desde aquí)
//
// Implementada con flip-flops: en Tiny Tapeout no hay macros de SRAM pequeñas,
// así que cada bit cuesta área. En SKY130 (medido con Yosys):
//    64 bytes (WORDS=16)  ~19.000 µm²   <- elegido: la pila del firmware de
//   128 bytes (WORDS=32)  ~39.800 µm²      sensores usa 48 bytes
// Las direcciones fuera del tamaño se "reflejan" (0x2000_0040 = 0x2000_0000):
// si la pila crece más de lo previsto, pisa sus propios datos, sin aviso.
// =============================================================================
module scratchpad #(
    parameter WORDS = 16               // 16 palabras = 64 bytes
) (
    input  wire        clk,
    input  wire        sel,            // acceso válido a esta memoria
    /* verilator lint_off UNUSEDSIGNAL */
    input  wire [31:0] addr,
    /* verilator lint_on UNUSEDSIGNAL */
    input  wire [3:0]  wstrb,
    input  wire [31:0] wdata,
    output wire [31:0] rdata
);
    localparam AW = $clog2(WORDS);

    reg [31:0] mem [0:WORDS-1];
    wire [AW-1:0] idx = addr[AW+1:2];

    assign rdata = mem[idx];

    always @(posedge clk) begin
        if (sel) begin
            if (wstrb[0]) mem[idx][7:0]   <= wdata[7:0];
            if (wstrb[1]) mem[idx][15:8]  <= wdata[15:8];
            if (wstrb[2]) mem[idx][23:16] <= wdata[23:16];
            if (wstrb[3]) mem[idx][31:24] <= wdata[31:24];
        end
    end
endmodule
