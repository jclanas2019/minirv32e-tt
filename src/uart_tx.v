// =============================================================================
// uart_tx.v — Transmisor UART 8N1
// -----------------------------------------------------------------------------
// Envía: 1 bit de inicio (0), 8 bits de datos (LSB primero), 1 bit de parada (1).
// Cada bit dura "div" ciclos de reloj. Ejemplo: reloj de 10 MHz y 115200 baud
// -> div = 10_000_000 / 115_200 ≈ 87.
// =============================================================================
module uart_tx (
    input  wire        clk,
    input  wire        rst,
    input  wire [15:0] div,       // ciclos de reloj por bit (>= 1)
    input  wire        start,     // pulso: enviar "data"
    input  wire [7:0]  data,
    output wire        busy,
    output wire        tx
);
    reg [9:0]  shifter;           // {parada, datos[7:0], inicio}
    reg [3:0]  bits_left;
    reg [15:0] count;

    assign busy = (bits_left != 4'd0);
    assign tx   = busy ? shifter[0] : 1'b1;   // en reposo la línea está en 1

    always @(posedge clk) begin
        if (rst) begin
            shifter   <= 10'h3FF;
            bits_left <= 4'd0;
            count     <= 16'd0;
        end else if (!busy) begin
            if (start) begin
                shifter   <= {1'b1, data, 1'b0};
                bits_left <= 4'd10;
                count     <= 16'd1;
            end
        end else if (count >= div) begin
            shifter   <= {1'b1, shifter[9:1]};
            bits_left <= bits_left - 4'd1;
            count     <= 16'd1;
        end else begin
            count <= count + 16'd1;
        end
    end
endmodule
