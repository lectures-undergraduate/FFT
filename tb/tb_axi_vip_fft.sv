`timescale 1ns / 1ps

import axi_vip_pkg::*;
import design_vip_sim_axi_vip_mst_0_pkg::*;
import design_vip_sim_axi_vip_ddr_0_pkg::*;

// Full Subsystem Behavioral Testbench using Xilinx AXI Master VIP + AXI Slave Memory VIP
// Exercises real axi_dma_0, axi_gpio_0, axi_gp_smc, axi_hp_smc, util_vector_logic, and axi_fft_0!
module tb_axi_vip_fft;

    bit aclk    = 1'b0;
    bit aresetn = 1'b0;

    always #5 aclk = ~aclk; // 100 MHz

    design_vip_sim_wrapper dut (
        .aclk   (aclk),
        .aresetn(aresetn)
    );

    // VIP Agents
    design_vip_sim_axi_vip_mst_0_mst_t     mst_agent;
    design_vip_sim_axi_vip_ddr_0_slv_mem_t ddr_agent;

    // Memory Map (identical to Zybo Z7-20 hardware)
    localparam bit [31:0] DMA_BASE   = 32'h4040_0000;
    localparam bit [31:0] GPIO_BASE  = 32'h4120_0000;
    localparam bit [31:0] TX_ADDR    = 32'h1010_0000;
    localparam bit [31:0] FLUSH_ADDR = 32'h1011_0000;
    localparam bit [31:0] RX_ADDR    = 32'h1020_0000;

    // AXI DMA Simple Register Offsets
    localparam bit [31:0] MM2S_DMACR  = 32'h00;
    localparam bit [31:0] MM2S_DMASR  = 32'h04;
    localparam bit [31:0] MM2S_SA     = 32'h18;
    localparam bit [31:0] MM2S_LENGTH = 32'h28;
    localparam bit [31:0] S2MM_DMACR  = 32'h30;
    localparam bit [31:0] S2MM_DMASR  = 32'h34;
    localparam bit [31:0] S2MM_DA     = 32'h48;
    localparam bit [31:0] S2MM_LENGTH = 32'h58;

    // AXI GPIO Offsets
    localparam bit [31:0] GPIO_CH1_DATA = 32'h00;
    localparam bit [31:0] GPIO_CH2_DATA = 32'h08;

    int pass_cnt = 0;
    int fail_cnt = 0;

    // AXI-Lite Register Write via Master VIP
    task automatic reg_write(input bit [31:0] addr, input bit [31:0] data);
        xil_axi_resp_t resp;
        mst_agent.AXI4LITE_WRITE_BURST(addr, 3'b000, data, resp);
        if (resp !== XIL_AXI_RESP_OKAY) begin
            $display("  [VIP_ERR] Write 0x%08h = 0x%08h got resp=%0d", addr, data, resp);
            fail_cnt++;
        end
    endtask

    // AXI-Lite Register Read via Master VIP
    task automatic reg_read(input bit [31:0] addr, output bit [31:0] data);
        xil_axi_resp_t resp;
        mst_agent.AXI4LITE_READ_BURST(addr, 3'b000, data, resp);
        if (resp !== XIL_AXI_RESP_OKAY) begin
            $display("  [VIP_ERR] Read 0x%08h got resp=%0d", addr, resp);
            fail_cnt++;
        end
    endtask

    // Soft-reset FFT via GPIO2[1], reset DMA, and send FFT config via GPIO1 + GPIO2[0]
    task automatic fft_reset_and_config(input bit [4:0] nfft_code, input bit [9:0] scale_sch, input bit fwd_inv);
        bit [31:0] cfg_word;
        bit [31:0] sr;
        int to;
        cfg_word = {16'd0, nfft_code, scale_sch, fwd_inv};

        // 1. Assert FFT soft reset (GPIO2[1] = 1 -> 0)
        reg_write(GPIO_BASE + GPIO_CH2_DATA, 32'h2);
        repeat (10) @(posedge aclk);
        reg_write(GPIO_BASE + GPIO_CH2_DATA, 32'h0);
        repeat (10) @(posedge aclk);

        // 2. Soft-reset AXI DMA (DMACR bit 2 = Reset)
        reg_write(DMA_BASE + MM2S_DMACR, 32'h4);
        to = 200;
        do begin
            reg_read(DMA_BASE + MM2S_DMACR, sr);
            to--;
        end while ((sr[2] == 1'b1) && (to > 0));

        // 3. Write FFT config and pulse s_axis_config_tvalid (GPIO2[0] = 1 -> 0)
        reg_write(GPIO_BASE + GPIO_CH1_DATA, cfg_word);
        reg_write(GPIO_BASE + GPIO_CH2_DATA, 32'h1);
        repeat (4) @(posedge aclk);
        reg_write(GPIO_BASE + GPIO_CH2_DATA, 32'h0);
        repeat (4) @(posedge aclk);
    endtask

    // Run 2-Frame DMA Transfer (Frame 1: Data, Frame 2: Flush) and verify against exact DFT/IDFT
    task automatic run_vip_fft_test(
        input string    test_name,
        input bit [4:0] nfft_code,
        input int       N,
        input bit       fwd_inv,
        input int       scenario
    );
        real pi = 3.14159265358979323846;
        bit signed [15:0] in_r[256];
        bit signed [15:0] in_i[256];
        bit signed [15:0] out_r[256];
        bit signed [15:0] out_i[256];
        bit [31:0] word32, sr;
        int bytes, to, k, n;
        real sum_sig, sum_err, mse_db, max_mag;
        int peak_bin;

        $display("\n-------------------------------------------------------------------------");
        $display("  [VIP TEST] %s (N=%0d, FWD_INV=%0d)", test_name, N, fwd_inv);
        $display("-------------------------------------------------------------------------");

        // 1. Prepare input vector & write to Slave VIP DDR3 memory via backdoor
        for (n = 0; n < N; n++) begin
            in_r[n] = 16'sd0;
            in_i[n] = 16'sd0;
            if (scenario == 0) begin
                // 4-Tone composite
                real v = 0.22 * $cos(2.0 * pi * 3.0  * n / N) +
                         0.22 * $cos(2.0 * pi * 7.0  * n / N) +
                         0.22 * $cos(2.0 * pi * 13.0 * n / N) +
                         0.22 * $cos(2.0 * pi * 21.0 * n / N);
                in_r[n] = $rtoi(v * 32767.0);
            end else if (scenario == 1) begin
                // Multi-tone + DC complex test for N=256
                real vr = 0.25 * $cos(2.0 * pi * 10.0 * n / N) + 0.20 * $cos(2.0 * pi * 45.0 * n / N);
                real vi = 0.25 * $sin(2.0 * pi * 10.0 * n / N) - 0.15 * $sin(2.0 * pi * 27.0 * n / N);
                in_r[n] = $rtoi(vr * 32767.0);
                in_i[n] = $rtoi(vi * 32767.0);
            end else begin
                // Dual-bin frequency spectrum for Inverse FFT
                if (n == 5)  begin in_r[n] = 16'sd16384; in_i[n] = 16'sd0;    end
                if (n == 19) begin in_r[n] = 16'sd0;     in_i[n] = 16'sd8192; end
            end

            word32 = {in_i[n], in_r[n]};
            ddr_agent.mem_model.backdoor_memory_write_4byte(TX_ADDR    + n*4, word32, 4'hF);
            ddr_agent.mem_model.backdoor_memory_write_4byte(FLUSH_ADDR + n*4, 32'd0,  4'hF);
            ddr_agent.mem_model.backdoor_memory_write_4byte(RX_ADDR    + n*4, 32'd0,  4'hF);
        end

        // 2. Configure FFT & DMA via Master VIP (exact Vitis driver sequence)
        fft_reset_and_config(nfft_code, 10'h3FF, fwd_inv);
        bytes = N * 4;

        // Enable MM2S and S2MM Run bits
        reg_write(DMA_BASE + S2MM_DMACR, 32'h0000_0001);
        reg_write(DMA_BASE + MM2S_DMACR, 32'h0000_0001);

        // Submit S2MM transfer first (receive 1 Natural-Order output frame)
        reg_write(DMA_BASE + S2MM_DA,     RX_ADDR);
        reg_write(DMA_BASE + S2MM_LENGTH, bytes);

        // Submit MM2S Frame 1 (data)
        reg_write(DMA_BASE + MM2S_SA,     TX_ADDR);
        reg_write(DMA_BASE + MM2S_LENGTH, bytes);
        to = 5000;
        do begin
            reg_read(DMA_BASE + MM2S_DMASR, sr);
            to--;
        end while ((sr[1] == 1'b0) && (to > 0));
        if (to == 0) begin
            $display("  [FAIL] MM2S Frame 1 timeout! DMASR=0x%08h", sr);
            fail_cnt++;
            return;
        end

        // Submit MM2S Frame 2 (flush frame to drain SDF + Ping-Pong buffer)
        reg_write(DMA_BASE + MM2S_SA,     FLUSH_ADDR);
        reg_write(DMA_BASE + MM2S_LENGTH, bytes);
        to = 5000;
        do begin
            reg_read(DMA_BASE + MM2S_DMASR, sr);
            to--;
        end while ((sr[1] == 1'b0) && (to > 0));
        if (to == 0) begin
            $display("  [FAIL] MM2S Frame 2 timeout! DMASR=0x%08h", sr);
            fail_cnt++;
            return;
        end

        // Wait for S2MM completion
        to = 5000;
        do begin
            reg_read(DMA_BASE + S2MM_DMASR, sr);
            to--;
        end while ((sr[1] == 1'b0) && (to > 0));
        if (to == 0) begin
            $display("  [FAIL] S2MM completion timeout! DMASR=0x%08h", sr);
            fail_cnt++;
            return;
        end

        // 3. Read output frame back from Slave VIP DDR3 memory and compute Normalized MSE
        sum_sig  = 0.0;
        sum_err  = 0.0;
        max_mag  = -1.0;
        peak_bin = 0;

        for (k = 0; k < N; k++) begin
            real ref_r, ref_i, ang, sign, er, ei, mag;
            word32   = ddr_agent.mem_model.backdoor_memory_read_4byte(RX_ADDR + k*4);
            out_r[k] = word32[15:0];
            out_i[k] = word32[31:16];

            ref_r = 0.0;
            ref_i = 0.0;
            sign  = fwd_inv ? -1.0 : 1.0;
            for (n = 0; n < N; n++) begin
                ang = sign * 2.0 * pi * real'(k) * real'(n) / real'(N);
                ref_r += real'(in_r[n]) * $cos(ang) - real'(in_i[n]) * $sin(ang);
                ref_i += real'(in_r[n]) * $sin(ang) + real'(in_i[n]) * $cos(ang);
            end
            ref_r /= real'(N);
            ref_i /= real'(N);

            er = real'(out_r[k]) - ref_r;
            ei = real'(out_i[k]) - ref_i;
            sum_err += er * er + ei * ei;
            sum_sig += ref_r * ref_r + ref_i * ref_i;

            mag = real'(out_r[k]) * real'(out_r[k]) + real'(out_i[k]) * real'(out_i[k]);
            if (mag > max_mag) begin
                max_mag  = mag;
                peak_bin = k;
            end
        end

        mse_db = (sum_sig > 1e-12 && sum_err > 1e-12) ? (10.0 * $log10(sum_err / sum_sig)) : -99.99;

        if (mse_db <= -40.0) begin
            $display("  [PASS] %s | Peak=%0d | Normalized MSE = %0.2f dB (Target <= -40 dB)",
                     test_name, peak_bin, mse_db);
            pass_cnt++;
        end else begin
            $display("  [FAIL] %s | Peak=%0d | Normalized MSE = %0.2f dB",
                     test_name, peak_bin, mse_db);
            fail_cnt++;
        end
    endtask

    initial begin
        $display("=========================================================================");
        $display("  Vivado AXI VIP Full-Subsystem Behavioral Simulation");
        $display("  AXI Master VIP -> axi_dma_0 / axi_gpio_0 -> axi_fft_0 -> AXI Slave DDR3 VIP");
        $display("=========================================================================");

        // Start VIP agents
        mst_agent = new("mst_agent", dut.design_vip_sim_i.axi_vip_mst.inst.IF);
        ddr_agent = new("ddr_agent", dut.design_vip_sim_i.axi_vip_ddr.inst.IF);

        // Enable realistic DDR3 random inter-beat latency (induces natural DMA backpressure!)
        ddr_agent.mem_model.set_inter_beat_gap_delay_policy(XIL_AXI_MEMORY_DELAY_RANDOM);
        ddr_agent.mem_model.set_inter_beat_gap_range(0, 2);

        mst_agent.start_master();
        ddr_agent.start_slave();

        // Release reset
        aresetn = 1'b0;
        repeat (20) @(posedge aclk);
        aresetn = 1'b1;
        repeat (20) @(posedge aclk);

        // Test 1: 4-Tone FFT (N=64)
        run_vip_fft_test("1. 4-Tone FFT (N=64, Random DDR Latency)", 5'd6, 64, 1'b1, 0);

        // Test 2: Dynamic Size Switch to N=256 via GPIO Soft-Reset + Config
        run_vip_fft_test("2. Complex Multi-Tone FFT (N=256)", 5'd8, 256, 1'b1, 1);

        // Test 3: Dynamic Size Switch back to N=64 + Inverse FFT (FWD_INV=0)
        run_vip_fft_test("3. Inverse FFT (N=64, FWD_INV=0)", 5'd6, 64, 1'b0, 2);

        $display("\n=========================================================================");
        $display("  AXI VIP SUBSYSTEM SUMMARY: PASS=%0d, FAIL=%0d", pass_cnt, fail_cnt);
        $display("=========================================================================\n");
        $finish;
    end

endmodule
