`timescale 1ns / 1ps

// Radix-2^2 SDF Stage Pair
// Combines BF2I, BF2II, and Twiddle Factor Multiplier
module r22sdf_pair #(
    parameter D1 = 512,
    parameter D2 = 256,
    parameter HAS_ROT = 1,
    parameter TOTAL_N = 1024
)(
    input  wire                  clk,
    input  wire                  rst_n,
    input  wire                  sync_flush,
    input  wire                  clk_en,
    input  wire                  fwd_inv,
    input  wire                  scale1,
    input  wire                  scale2,
    input  wire                  din_valid,
    input  wire signed [15:0]    din_real,
    input  wire signed [15:0]    din_imag,
    input  wire                  din_ovf,
    output wire                  dout_valid,
    output wire signed [15:0]    dout_real,
    output wire signed [15:0]    dout_imag,
    output wire                  dout_ovf
);

    // BF2I
    wire                  bf1_valid;
    wire signed [15:0]    bf1_real;
    wire signed [15:0]    bf1_imag;
    wire                  bf1_ovf;

    r22sdf_bf2i #(
        .DELAY(D1)
    ) u_bf2i (
        .clk       (clk),
        .rst_n     (rst_n),
        .sync_flush(sync_flush),
        .clk_en    (clk_en),
        .scale     (scale1),
        .din_valid (din_valid),
        .din_real  (din_real),
        .din_imag  (din_imag),
        .din_ovf   (din_ovf),
        .dout_valid(bf1_valid),
        .dout_real (bf1_real),
        .dout_imag (bf1_imag),
        .dout_ovf  (bf1_ovf)
    );

    // BF2II
    wire                  bf2_valid;
    wire signed [15:0]    bf2_real;
    wire signed [15:0]    bf2_imag;
    wire [9:0]            tw_addr;
    wire                  tw_en;
    wire                  bf2_ovf;

    r22sdf_bf2ii #(
        .DELAY  (D2),
        .TOTAL_N(TOTAL_N)
    ) u_bf2ii (
        .clk         (clk),
        .rst_n       (rst_n),
        .sync_flush  (sync_flush),
        .clk_en      (clk_en),
        .fwd_inv     (fwd_inv),
        .scale       (scale2),
        .din_valid   (bf1_valid),
        .din_real    (bf1_real),
        .din_imag    (bf1_imag),
        .din_ovf     (bf1_ovf),
        .dout_valid  (bf2_valid),
        .dout_real   (bf2_real),
        .dout_imag   (bf2_imag),
        .twiddle_addr(tw_addr),
        .twiddle_en  (tw_en),
        .dout_ovf    (bf2_ovf)
    );

    generate
        if (HAS_ROT) begin : gen_mult
            // Twiddle ROM (1 clock synchronous read latency)
            wire [31:0] tw_data;
            twiddle_rom u_twiddle_rom (
                .clk    (clk),
                .clk_en (clk_en),
                .fwd_inv(fwd_inv),
                .addr   (tw_addr),
                .dout   (tw_data)
            );

            // Align data and overflow sideband with ROM read latency (1 cycle)
            reg                  bf2_valid_d1;
            reg signed [15:0]    bf2_real_d1;
            reg signed [15:0]    bf2_imag_d1;
            reg                  bf2_ovf_d1;

            always @(posedge clk or negedge rst_n) begin
                if (!rst_n) begin
                    bf2_valid_d1 <= 1'b0;
                    bf2_real_d1  <= 16'd0;
                    bf2_imag_d1  <= 16'd0;
                    bf2_ovf_d1   <= 1'b0;
                end else if (sync_flush) begin
                    bf2_valid_d1 <= 1'b0;
                    bf2_ovf_d1   <= 1'b0;
                end else if (clk_en) begin
                    bf2_valid_d1 <= bf2_valid;
                    bf2_real_d1  <= bf2_real;
                    bf2_imag_d1  <= bf2_imag;
                    bf2_ovf_d1   <= bf2_ovf;
                end
            end

            // Complex Multiplier (3 clock latency)
            wire signed [15:0] mult_real;
            wire signed [15:0] mult_imag;
            wire               mult_ovf;

            complex_mult u_cmult (
                .clk   (clk),
                .rst_n (rst_n),
                .clk_en(clk_en),
                .ar    (bf2_real_d1),
                .ai    (bf2_imag_d1),
                .wr    (tw_data[15:0]),
                .wi    (tw_data[31:16]),
                .pr    (mult_real),
                .pi    (mult_imag),
                .ovf   (mult_ovf)
            );

            // Valid & overflow pipeline alignment (mult latency = 3 cycles)
            reg [2:0] val_pipe;
            reg [2:0] ovf_pipe;
            always @(posedge clk or negedge rst_n) begin
                if (!rst_n) begin
                    val_pipe <= 3'b0;
                    ovf_pipe <= 3'b0;
                end else if (sync_flush) begin
                    val_pipe <= 3'b0;
                    ovf_pipe <= 3'b0;
                end else if (clk_en) begin
                    val_pipe <= {val_pipe[1:0], bf2_valid_d1};
                    ovf_pipe <= {ovf_pipe[1:0], bf2_ovf_d1};
                end
            end

            assign dout_valid = val_pipe[2];
            assign dout_real  = mult_real;
            assign dout_imag  = mult_imag;
            assign dout_ovf   = val_pipe[2] & (ovf_pipe[2] | mult_ovf);

        end else begin : gen_no_mult
            assign dout_valid = bf2_valid;
            assign dout_real  = bf2_real;
            assign dout_imag  = bf2_imag;
            assign dout_ovf   = bf2_valid & bf2_ovf;
        end
    endgenerate

endmodule
