// =============================================================================
// uart_rx.v — Receptor UART 8N1
// -----------------------------------------------------------------------------
// Espera el bit de inicio (0), confirma a la mitad del bit, y luego muestrea
// cada bit de datos en su centro. "rx" debe venir ya sincronizado al reloj.
// =============================================================================
module uart_rx (
    input  wire        clk,
    input  wire        rst,
    input  wire [15:0] div,       // ciclos por bit (mismo valor que el TX)
    input  wire        rx,
    output reg  [7:0]  data,
    output reg         done       // pulso: llegó un byte
);
    localparam IDLE = 2'd0, START = 2'd1, BITS = 2'd2, STOP = 2'd3;
    reg [1:0]  state;
    reg [15:0] cnt;
    reg [2:0]  bit_i;
    reg [7:0]  shift;

    always @(posedge clk) begin
        done <= 1'b0;
        if (rst) begin
            state <= IDLE; cnt <= 16'd0; bit_i <= 3'd0; shift <= 8'd0; data <= 8'd0;
        end else begin
            case (state)
                IDLE: if (!rx) begin
                    cnt   <= (div >> 1);           // ir al centro del bit de inicio
                    state <= START;
                end
                START: begin
                    if (cnt > 16'd1) cnt <= cnt - 16'd1;
                    else if (!rx) begin cnt <= div; bit_i <= 3'd0; state <= BITS; end
                    else state <= IDLE;            // era ruido
                end
                BITS: begin
                    if (cnt > 16'd1) cnt <= cnt - 16'd1;
                    else begin
                        shift <= {rx, shift[7:1]}; // LSB primero
                        cnt   <= div;
                        if (bit_i == 3'd7) state <= STOP;
                        bit_i <= bit_i + 3'd1;
                    end
                end
                STOP: begin
                    if (cnt > 16'd1) cnt <= cnt - 16'd1;
                    else begin
                        data  <= shift;
                        done  <= rx;               // solo si el bit de parada es 1
                        state <= IDLE;
                    end
                end
                default: state <= IDLE;
            endcase
        end
    end
endmodule
