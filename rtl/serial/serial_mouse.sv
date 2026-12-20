// A Microsoft serial mouse on the UART's line (uart8250). The mouse runs on
// the power of DTR and RTS: when the driver raises both after dropping one
// (its reset), it answers 'M' (4Dh), as Microsoft's does. Its packets come
// from the host (pc-run --mouse serial, byte channel 1), already in the
// 3-byte format, and go out while it has power; without power they are
// taken and dropped, so the host's queue never stalls.
`default_nettype none

module serial_mouse #(
    parameter real CLK_HZ = 57272720.0
) (
    input  wire         clk,
    input  wire         rst,

    // Packets from the host
    input  wire         in_valid,
    input  wire   [7:0] in_data,
    output logic        in_ready,

    // The UART
    input  wire         dtr,
    input  wire         rts,
    output logic        rx_valid,
    output logic  [7:0] rx_data,
    input  wire         rx_ready
);
    // 'M' about 10 ms after power comes on (drivers wait for it up to a few
    // hundred)
    localparam int ID_CLKS = int'(CLK_HZ / 100.0);

    wire power = dtr && rts;
    logic power_d, id_pending;
    logic [$clog2(ID_CLKS + 1)-1:0] id_cnt;

    always_comb begin
        if (id_pending) begin
            rx_valid = id_cnt == 0;
            rx_data = 8'h4d;
            in_ready = !power;
        end else begin
            rx_valid = power && in_valid;
            rx_data = in_data;
            in_ready = !power || rx_ready;
        end
    end

    always_ff @(posedge clk) begin
        power_d <= power;
        if (power && !power_d) begin
            id_pending <= 1;
            id_cnt <= ($clog2(ID_CLKS + 1))'(ID_CLKS);
        end else if (!power) begin
            id_pending <= 0;
        end else if (id_pending) begin
            if (id_cnt != 0)
                id_cnt <= id_cnt - 1'b1;
            else if (rx_ready)
                id_pending <= 0;
        end
        if (rst) begin
            power_d <= 0;
            id_pending <= 0;
        end
    end
endmodule

`default_nettype wire
