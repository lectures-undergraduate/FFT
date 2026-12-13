`timescale 1ns / 1ps

// Ping-Pong Bit-Reversal Buffer for Continuous 100% Throughput
// Reorders Bit-reversed output from R2^2SDF Core into Natural Order (k = 0..N-1)
// Implemented with Ping-Pong Distributed RAM (LUTRAM) banks (0 BRAM)
// Generates xk_index (tuser) and frame boundary (tlast) for AXI DMA S2MM.
module bit_reverse_buffer #(
    parameter DATA_WIDTH = 32, // 16-bit Imag + 16-bit Real
    parameter N          = 1024,
    parameter LOG2_N     = 10
)(
    input  wire                  clk,
    input  wire                  rst_n,
    input  wire                  sync_flush,
    input  wire                  clk_en,
    input  wire [3:0]            cfg_nfft,  // 6: 64, 8: 256, 10: 1024
    
    // Core input (Bit-reversed stream with cycle-aligned overflow sideband)
    input  wire                  core_valid,
    input  wire [DATA_WIDTH-1:0] core_data,
    input  wire                  core_ovf,
    
    // Natural Order Stream Output (AXI Compatible, with per-frame overflow flag)
    output reg                   out_valid,
    output reg  [DATA_WIDTH-1:0] out_data,
    output reg  [LOG2_N-1:0]     out_user,  // xk_index (0..N-1)
    output reg                   out_last,  // tlast on index N-1
    output reg                   out_ovf    // per-frame overflow flag valid on out_last
);

    // Active length based on cfg_nfft (default 1024 if cfg_nfft not in {6,8})
    wire [3:0] eff_nfft = (cfg_nfft == 4'd6 || cfg_nfft == 4'd8) ? cfg_nfft : 4'd10;
    wire [LOG2_N-1:0] cur_limit = (1 << eff_nfft) - 1;

    // Bit reversal function parameterized by nfft
    function [LOG2_N-1:0] bit_rev(input [LOG2_N-1:0] in, input [3:0] nfft);
        integer j;
        begin
            bit_rev = {LOG2_N{1'b0}};
            for (j = 0; j < LOG2_N; j = j + 1) begin
                if (j < nfft)
                    bit_rev[nfft - 1 - j] = in[j];
            end
        end
    endfunction

    // Two memory banks (Ping-Pong LUTRAM)
    reg [DATA_WIDTH-1:0] ram_bank0 [0:N-1];
    reg [DATA_WIDTH-1:0] ram_bank1 [0:N-1];

    integer mem_init_i;
    initial begin
        for (mem_init_i = 0; mem_init_i < N; mem_init_i = mem_init_i + 1) begin
            ram_bank0[mem_init_i] = {DATA_WIDTH{1'b0}};
            ram_bank1[mem_init_i] = {DATA_WIDTH{1'b0}};
        end
    end

    // Bank toggle, write counter, and per-bank frame overflow latches
    reg [LOG2_N-1:0] wr_cnt;
    reg              active_wr_bank;
    reg [1:0]        bank_ovf;

    // Read counter
    reg [LOG2_N-1:0] rd_cnt;
    reg              active_rd_bank;
    reg              rd_en;

    // Write address
    wire [LOG2_N-1:0] wr_addr = bit_rev(wr_cnt, eff_nfft);

    // Synchronous memory write (no async reset on RAM arrays)
    always @(posedge clk) begin
        if (clk_en && core_valid) begin
            if (active_wr_bank == 1'b0)
                ram_bank0[wr_addr] <= core_data;
            else
                ram_bank1[wr_addr] <= core_data;
        end
    end

    // Write control logic & per-bank overflow accumulation (no cross-frame leakage)
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            wr_cnt         <= {LOG2_N{1'b0}};
            active_wr_bank <= 1'b0;
            bank_ovf       <= 2'b00;
        end else if (sync_flush) begin
            wr_cnt         <= {LOG2_N{1'b0}};
            active_wr_bank <= 1'b0;
            bank_ovf       <= 2'b00;
        end else if (clk_en) begin
            if (core_valid) begin
                if (wr_cnt == {LOG2_N{1'b0}})
                    bank_ovf[active_wr_bank] <= core_ovf;
                else
                    bank_ovf[active_wr_bank] <= bank_ovf[active_wr_bank] | core_ovf;

                if (wr_cnt == cur_limit) begin
                    wr_cnt         <= {LOG2_N{1'b0}};
                    active_wr_bank <= ~active_wr_bank;
                end else begin
                    wr_cnt <= wr_cnt + 1'b1;
                end
            end
        end
    end

    // Read logic
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            rd_cnt         <= {LOG2_N{1'b0}};
            active_rd_bank <= 1'b0;
            rd_en          <= 1'b0;
        end else if (sync_flush) begin
            rd_cnt         <= {LOG2_N{1'b0}};
            active_rd_bank <= 1'b0;
            rd_en          <= 1'b0;
        end else if (clk_en) begin
            if (core_valid && (wr_cnt == cur_limit)) begin
                rd_en          <= 1'b1;
                rd_cnt         <= {LOG2_N{1'b0}};
                active_rd_bank <= active_wr_bank; // Read the bank that just completed writing
            end else if (rd_en) begin
                if (rd_cnt == cur_limit) begin
                    rd_cnt <= {LOG2_N{1'b0}};
                    // If no new frame arrived, hold off reading
                    if (!(core_valid && (wr_cnt == cur_limit)))
                        rd_en <= 1'b0;
                    else
                        active_rd_bank <= active_wr_bank;
                end else begin
                    rd_cnt <= rd_cnt + 1'b1;
                end
            end
        end
    end

    // Synchronous Read output register
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            out_valid <= 1'b0;
            out_data  <= {DATA_WIDTH{1'b0}};
            out_user  <= {LOG2_N{1'b0}};
            out_last  <= 1'b0;
            out_ovf   <= 1'b0;
        end else if (sync_flush) begin
            out_valid <= 1'b0;
            out_last  <= 1'b0;
            out_ovf   <= 1'b0;
        end else if (clk_en) begin
            out_valid <= rd_en;
            if (rd_en) begin
                out_data <= (active_rd_bank == 1'b0) ? ram_bank0[rd_cnt] : ram_bank1[rd_cnt];
                out_user <= rd_cnt;
                out_last <= (rd_cnt == cur_limit);
                out_ovf  <= (rd_cnt == cur_limit) ? bank_ovf[active_rd_bank] : 1'b0;
            end else begin
                out_last <= 1'b0;
                out_ovf  <= 1'b0;
            end
        end
    end

endmodule
