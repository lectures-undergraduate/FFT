`timescale 1ns / 1ps

import axi_vip_pkg::*;
import design_vip_sg_axi_vip_mst_0_pkg::*;
import design_vip_sg_axi_vip_ddr_0_pkg::*;

// Full Subsystem Scatter-Gather DMA Behavioral Testbench (Vivado 2025.2)
// AXI Master VIP (PS GP0) -> axi_dma_0 (SG Mode, 64-bit HP0, 64-beat burst)
//                         -> axi_fft_0 (Radix-2^2 SDF) -> AXI Slave DDR3 VIP
module tb_axi_vip_fft_sg;

    bit aclk    = 1'b0;
    bit aresetn = 1'b0;

    always #5 aclk = ~aclk; // 100 MHz (10 ns period)

    design_vip_sg_wrapper dut (
        .aclk   (aclk),
        .aresetn(aresetn)
    );

    design_vip_sg_axi_vip_mst_0_mst_t     mst_agent;
    design_vip_sg_axi_vip_ddr_0_slv_mem_t ddr_agent;

    // Memory Map (identical to Zybo Z7-20 hardware)
    localparam bit [31:0] DMA_BASE     = 32'h4040_0000;
    localparam bit [31:0] GPIO_BASE    = 32'h4120_0000;
    localparam bit [31:0] MM2S_BD_BASE = 32'h1000_0000; // 64B-aligned MM2S BD ring
    localparam bit [31:0] S2MM_BD_BASE = 32'h1001_0000; // 64B-aligned S2MM BD ring
    localparam bit [31:0] TX_BUF_BASE  = 32'h1010_0000; // Contiguous TX frames + flush
    localparam bit [31:0] RX_BUF_BASE  = 32'h1020_0000; // Contiguous RX output frames

    // AXI DMA Scatter-Gather Register Offsets (PG021)
    localparam bit [31:0] MM2S_DMACR    = 32'h00;
    localparam bit [31:0] MM2S_DMASR    = 32'h04;
    localparam bit [31:0] MM2S_CURDESC  = 32'h08;
    localparam bit [31:0] MM2S_TAILDESC = 32'h10;
    localparam bit [31:0] S2MM_DMACR    = 32'h30;
    localparam bit [31:0] S2MM_DMASR    = 32'h34;
    localparam bit [31:0] S2MM_CURDESC  = 32'h38;
    localparam bit [31:0] S2MM_TAILDESC = 32'h40;

    // AXI GPIO Offsets
    localparam bit [31:0] GPIO_CH1_DATA = 32'h00;
    localparam bit [31:0] GPIO_CH2_DATA = 32'h08;

    // Cycle counter & live AXIS bus performance monitors
    longint unsigned cyc = 0;
    always @(posedge aclk) begin
        if (!aresetn) cyc <= 0;
        else          cyc <= cyc + 1;
    end

    bit mon_en  = 1'b0;
    bit mon_clr = 1'b0;
    longint unsigned s0_first_cyc, s0_last_cyc, s0_beats, s0_stall_cyc, s0_idle_cyc;
    longint unsigned s1_first_cyc, s1_last_cyc, s1_beats, s1_stall_cyc, s1_idle_cyc;
    bit s0_started, s1_started;

    wire s0_v = dut.design_vip_sg_i.axi_fft_0.s_axis_data_tvalid;
    wire s0_r = dut.design_vip_sg_i.axi_fft_0.s_axis_data_tready;
    wire s1_v = dut.design_vip_sg_i.axi_fft_0.m_axis_data_tvalid;
    wire s1_r = dut.design_vip_sg_i.axi_fft_0.m_axis_data_tready;
    wire ev_unexp = dut.design_vip_sg_i.axi_fft_0.event_tlast_unexpected;
    wire ev_miss  = dut.design_vip_sg_i.axi_fft_0.event_tlast_missing;
    int  ev_err_cnt;

    always @(posedge aclk) begin
        if (!aresetn || mon_clr) begin
            s0_started   <= 1'b0; s0_first_cyc <= 0; s0_last_cyc <= 0;
            s0_beats     <= 0;    s0_stall_cyc <= 0; s0_idle_cyc <= 0;
            s1_started   <= 1'b0; s1_first_cyc <= 0; s1_last_cyc <= 0;
            s1_beats     <= 0;    s1_stall_cyc <= 0; s1_idle_cyc <= 0;
            ev_err_cnt   <= 0;
        end else if (mon_en) begin
            if (ev_unexp || ev_miss) ev_err_cnt <= ev_err_cnt + 1;
            if (s0_v && s0_r) begin
                if (!s0_started) begin s0_started <= 1'b1; s0_first_cyc <= cyc; end
                s0_last_cyc <= cyc;
                s0_beats    <= s0_beats + 1;
            end else if (s0_started) begin
                if (s0_v && !s0_r) s0_stall_cyc <= s0_stall_cyc + 1;
                else if (!s0_v)    s0_idle_cyc  <= s0_idle_cyc + 1;
            end

            if (s1_v && s1_r) begin
                if (!s1_started) begin s1_started <= 1'b1; s1_first_cyc <= cyc; end
                s1_last_cyc <= cyc;
                s1_beats    <= s1_beats + 1;
            end else if (s1_started) begin
                if (s1_v && !s1_r) s1_stall_cyc <= s1_stall_cyc + 1;
                else if (!s1_v)    s1_idle_cyc  <= s1_idle_cyc + 1;
            end
        end
    end

    // Debug monitor for S2MM stall intervals in Test 2 (first 12 stalls)
    bit s1_in_stall = 1'b0;
    longint unsigned s1_stall_start = 0;
    int s1_stall_prints = 0;
    always @(posedge aclk) begin
        if (!aresetn || mon_clr) begin
            s1_in_stall <= 1'b0;
            s1_stall_prints <= 0;
        end else if (mon_en && s1_started) begin
            if (s1_v && !s1_r) begin
                if (!s1_in_stall) begin
                    s1_in_stall <= 1'b1;
                    s1_stall_start <= cyc;
                end
            end else if (s1_in_stall) begin
                s1_in_stall <= 1'b0;
                if (s1_stall_prints < 15) begin
                    $display("    [S2MM_STALL #%0d] at beat=%0d, start_cyc=%0d, dur=%0d cyc",
                             s1_stall_prints, s1_beats, s1_stall_start, cyc - s1_stall_start);
                    s1_stall_prints <= s1_stall_prints + 1;
                end
            end
        end
    end

    // Trace M_AXI_SG & M_AXI_S2MM around the big stall (cyc 8765..10070)
    int tr_cnt = 0;
    always @(posedge aclk) begin
        if (aresetn && mon_en && s1_beats >= 3070 && s1_beats <= 3080 && tr_cnt < 40) begin
            if (dut.design_vip_sg_i.axi_dma_0.m_axi_sg_arvalid && dut.design_vip_sg_i.axi_dma_0.m_axi_sg_arready) begin
                $display("      [TRACE @%0d] SG_AR addr=0x%08h len=%0d", cyc, dut.design_vip_sg_i.axi_dma_0.m_axi_sg_araddr, dut.design_vip_sg_i.axi_dma_0.m_axi_sg_arlen);
                tr_cnt <= tr_cnt + 1;
            end
            if (dut.design_vip_sg_i.axi_dma_0.m_axi_sg_awvalid && dut.design_vip_sg_i.axi_dma_0.m_axi_sg_awready) begin
                $display("      [TRACE @%0d] SG_AW addr=0x%08h", cyc, dut.design_vip_sg_i.axi_dma_0.m_axi_sg_awaddr);
                tr_cnt <= tr_cnt + 1;
            end
            if (dut.design_vip_sg_i.axi_dma_0.m_axi_sg_bvalid && dut.design_vip_sg_i.axi_dma_0.m_axi_sg_bready) begin
                $display("      [TRACE @%0d] SG_B resp=%0d", cyc, dut.design_vip_sg_i.axi_dma_0.m_axi_sg_bresp);
                tr_cnt <= tr_cnt + 1;
            end
            if (dut.design_vip_sg_i.axi_dma_0.m_axi_s2mm_awvalid && dut.design_vip_sg_i.axi_dma_0.m_axi_s2mm_awready) begin
                $display("      [TRACE @%0d] S2MM_AW addr=0x%08h len=%0d", cyc, dut.design_vip_sg_i.axi_dma_0.m_axi_s2mm_awaddr, dut.design_vip_sg_i.axi_dma_0.m_axi_s2mm_awlen);
                tr_cnt <= tr_cnt + 1;
            end
            if (dut.design_vip_sg_i.axi_dma_0.m_axi_s2mm_bvalid && dut.design_vip_sg_i.axi_dma_0.m_axi_s2mm_bready) begin
                $display("      [TRACE @%0d] S2MM_B resp=%0d", cyc, dut.design_vip_sg_i.axi_dma_0.m_axi_s2mm_bresp);
                tr_cnt <= tr_cnt + 1;
            end
            if (dut.design_vip_sg_i.axi_dma_0.m_axi_mm2s_arvalid && dut.design_vip_sg_i.axi_dma_0.m_axi_mm2s_arready) begin
                $display("      [TRACE @%0d] MM2S_AR addr=0x%08h len=%0d", cyc, dut.design_vip_sg_i.axi_dma_0.m_axi_mm2s_araddr, dut.design_vip_sg_i.axi_dma_0.m_axi_mm2s_arlen);
                tr_cnt <= tr_cnt + 1;
            end
        end
    end

    int pass_cnt = 0;
    int fail_cnt = 0;

    task automatic reg_write(input bit [31:0] addr, input bit [31:0] data);
        xil_axi_resp_t resp;
        mst_agent.AXI4LITE_WRITE_BURST(addr, 3'b000, data, resp);
        if (resp !== XIL_AXI_RESP_OKAY) begin
            $display("  [VIP_ERR] Write 0x%08h = 0x%08h resp=%0d", addr, data, resp);
            fail_cnt++;
        end
    endtask

    task automatic reg_read(input bit [31:0] addr, output bit [31:0] data);
        xil_axi_resp_t resp;
        mst_agent.AXI4LITE_READ_BURST(addr, 3'b000, data, resp);
        if (resp !== XIL_AXI_RESP_OKAY) begin
            $display("  [VIP_ERR] Read 0x%08h resp=%0d", addr, resp);
            fail_cnt++;
        end
    endtask

    // Write a 64-byte PG021 Scatter-Gather Buffer Descriptor into Slave DDR VIP
    task automatic write_bd(
        input bit [31:0] bd_addr,
        input bit [31:0] nxt_addr,
        input bit [31:0] buf_addr,
        input int        buf_len,
        input bit        tx_sof,
        input bit        tx_eof
    );
        bit [31:0] ctrl;
        int w;
        ctrl = {4'd0, tx_sof, tx_eof, 3'd0, buf_len[22:0]};
        for (w = 0; w < 16; w++)
            ddr_agent.mem_model.backdoor_memory_write_4byte(bd_addr + w*4, 32'd0, 4'hF);
        ddr_agent.mem_model.backdoor_memory_write_4byte(bd_addr + 32'h00, nxt_addr, 4'hF);
        ddr_agent.mem_model.backdoor_memory_write_4byte(bd_addr + 32'h08, buf_addr, 4'hF);
        ddr_agent.mem_model.backdoor_memory_write_4byte(bd_addr + 32'h18, ctrl,     4'hF);
        ddr_agent.mem_model.backdoor_memory_write_4byte(bd_addr + 32'h1C, 32'd0,    4'hF); // STATUS = 0
    endtask

    task automatic fft_and_dma_reset_config(
        input bit [4:0] nfft_code,
        input bit [9:0] scale_sch,
        input bit       fwd_inv
    );
        bit [31:0] cfg_word, sr;
        int to;
        cfg_word = {16'd0, nfft_code, scale_sch, fwd_inv};

        // 1. Soft-reset FFT via GPIO2[1]
        reg_write(GPIO_BASE + GPIO_CH2_DATA, 32'h2);
        repeat (10) @(posedge aclk);
        reg_write(GPIO_BASE + GPIO_CH2_DATA, 32'h0);
        repeat (10) @(posedge aclk);

        // 2. Soft-reset AXI DMA (resets both MM2S and S2MM)
        reg_write(DMA_BASE + MM2S_DMACR, 32'h4);
        to = 200;
        do begin
            reg_read(DMA_BASE + MM2S_DMACR, sr);
            to--;
        end while ((sr[2] == 1'b1) && (to > 0));

        // 3. Configure FFT via GPIO1 + GPIO2[0] pulse
        reg_write(GPIO_BASE + GPIO_CH1_DATA, cfg_word);
        reg_write(GPIO_BASE + GPIO_CH2_DATA, 32'h1);
        repeat (4) @(posedge aclk);
        reg_write(GPIO_BASE + GPIO_CH2_DATA, 32'h0);
        repeat (4) @(posedge aclk);
    endtask

    task automatic run_sg_multi_frame_test(
        input string    test_name,
        input bit [4:0] nfft_code,
        input int       N,
        input int       num_frames,
        input bit       fwd_inv,
        input bit [9:0] scale_sch,
        input int       scenario,
        input bit       fast_check_first_last
    );
        real pi = 3.14159265358979323846;
        bit signed [15:0] in_r[1024];
        bit signed [15:0] in_i[1024];
        bit [31:0] word32, bd_stat, sr_m, sr_s;
        int f, n, k, frame_bytes, to;
        longint unsigned t_launch, t_done, wall_cyc;
        longint unsigned s0_span, s1_span;
        real wall_us, wall_msps, s0_msps, s1_msps, worst_mse;
        int pass_frames;

        frame_bytes = N * 4;
        $display("\n=========================================================================");
        $display("  [SG VIP TEST] %s (N=%0d, Frames=%0d, FWD_INV=%0d, scale=0x%03h)",
                 test_name, N, num_frames, fwd_inv, scale_sch);
        $display("=========================================================================");

        // 1. Prepare single reference pattern & replicate across all TX frames (+ 1 zero flush frame)
        for (n = 0; n < N; n++) begin
            in_r[n] = 16'sd0;
            in_i[n] = 16'sd0;
            if (scenario == 0) begin
                // 4-Tone composite (exact hardware 4-Tone)
                int k1, k2, k3, k4;
                real v;
                k1 = (12 * N / 1024); if (k1 < 1) k1 = 1;
                k2 = (35 * N / 1024); if (k2 <= k1) k2 = k1 + 2;
                k3 = (88 * N / 1024); if (k3 <= k2) k3 = k2 + 4;
                k4 = (150 * N / 1024); if (k4 <= k3) k4 = k3 + 6;
                v = 0.22 * $cos(2.0 * pi * k1 * n / N) +
                    0.22 * $cos(2.0 * pi * k2 * n / N) +
                    0.22 * $cos(2.0 * pi * k3 * n / N) +
                    0.22 * $cos(2.0 * pi * k4 * n / N);
                in_r[n] = $rtoi(v * 32767.0);
            end else begin
                // Dual-bin IFFT spectrum
                if (n == 5)  begin in_r[n] = 16'sd16384; in_i[n] = 16'sd0;    end
                if (n == 19) begin in_r[n] = 16'sd0;     in_i[n] = 16'sd8192; end
            end
        end

        for (f = 0; f < num_frames; f++) begin
            for (n = 0; n < N; n++) begin
                word32 = {in_i[n], in_r[n]};
                ddr_agent.mem_model.backdoor_memory_write_4byte(TX_BUF_BASE + f*frame_bytes + n*4, word32, 4'hF);
                ddr_agent.mem_model.backdoor_memory_write_4byte(RX_BUF_BASE + f*frame_bytes + n*4, 32'd0,  4'hF);
            end
        end
        // Flush frame (frame index = num_frames)
        for (n = 0; n < N; n++)
            ddr_agent.mem_model.backdoor_memory_write_4byte(TX_BUF_BASE + num_frames*frame_bytes + n*4, 32'd0, 4'hF);

        // 2. Build Scatter-Gather BD Rings in DDR (MM2S: num_frames+1 BDs, S2MM: num_frames BDs)
        for (f = 0; f <= num_frames; f++) begin
            bit [31:0] cur_bd = MM2S_BD_BASE + f * 64;
            bit [31:0] nxt_bd = (f == num_frames) ? MM2S_BD_BASE : (MM2S_BD_BASE + (f + 1) * 64);
            write_bd(cur_bd, nxt_bd, TX_BUF_BASE + f * frame_bytes, frame_bytes, 1'b1, 1'b1);
        end
        for (f = 0; f < num_frames; f++) begin
            bit [31:0] cur_bd = S2MM_BD_BASE + f * 64;
            bit [31:0] nxt_bd = (f == num_frames - 1) ? S2MM_BD_BASE : (S2MM_BD_BASE + (f + 1) * 64);
            write_bd(cur_bd, nxt_bd, RX_BUF_BASE + f * frame_bytes, frame_bytes, 1'b0, 1'b0);
        end

        // 3. Reset & Configure FFT + DMA
        fft_and_dma_reset_config(nfft_code, scale_sch, fwd_inv);

        // Start live AXIS monitors cleanly
        mon_en  = 1'b0;
        mon_clr = 1'b1;
        @(posedge aclk);
        mon_clr = 1'b0;
        mon_en  = 1'b1;

        // 4. Arm S2MM SG Ring FIRST (ALL num_frames pre-queued -> ZERO CPU intervention!)
        reg_write(DMA_BASE + S2MM_CURDESC,  S2MM_BD_BASE);
        reg_write(DMA_BASE + S2MM_DMACR,    32'h0000_0001); // RS = 1
        reg_write(DMA_BASE + S2MM_TAILDESC, S2MM_BD_BASE + (num_frames - 1) * 64);

        // 5. Launch MM2S SG Ring (ALL num_frames + 1 flush frames in ONE autonomous SG chain!)
        reg_write(DMA_BASE + MM2S_CURDESC,  MM2S_BD_BASE);
        reg_write(DMA_BASE + MM2S_DMACR,    32'h0000_0001); // RS = 1
        t_launch = cyc;
        reg_write(DMA_BASE + MM2S_TAILDESC, MM2S_BD_BASE + num_frames * 64);

        // 6. Wait for last S2MM BD Cmplt bit (Bit 31) via DDR backdoor (fast timeout = 25000 cycles)
        to = 25000;
        do begin
            @(posedge aclk);
            bd_stat = ddr_agent.mem_model.backdoor_memory_read_4byte(
                S2MM_BD_BASE + (num_frames - 1) * 64 + 32'h1C);
            if ((to % 500) == 0) begin
                reg_read(DMA_BASE + S2MM_DMASR, sr_s);
                if (sr_s[14]) break; // Err_Irq -> abort immediately!
            end
            to--;
        end while ((bd_stat[31] == 1'b0) && (to > 0));
        t_done = cyc;

        // Also wait briefly for MM2S flush BD completion
        repeat (50) @(posedge aclk);
        mon_en = 1'b0;
        reg_read(DMA_BASE + MM2S_DMASR, sr_m);
        reg_read(DMA_BASE + S2MM_DMASR, sr_s);

        if (to == 0 || sr_s[14] || sr_m[14]) begin
            $display("  [FAIL] SG DMA err/timeout! MM2S_DMASR=0x%08h S2MM_DMASR=0x%08h last_BD_stat=0x%08h",
                     sr_m, sr_s, bd_stat);
            fail_cnt++;
            return;
        end

        // 7. Compute Exact Cycle-Accurate Theoretical Throughput Metrics
        wall_cyc  = t_done - t_launch;
        wall_us   = real'(wall_cyc) * 0.01; // 100 MHz -> 0.01 us/cycle
        wall_msps = real'(N * num_frames) / wall_us;
        s0_span   = (s0_last_cyc >= s0_first_cyc) ? (s0_last_cyc - s0_first_cyc + 1) : 1;
        s1_span   = (s1_last_cyc >= s1_first_cyc) ? (s1_last_cyc - s1_first_cyc + 1) : 1;
        s0_msps   = real'(s0_beats) * 100.0 / real'(s0_span);
        s1_msps   = real'(s1_beats) * 100.0 / real'(s1_span);

        $display("  [SG TIMING @ 100 MHz]");
        $display("    Wall-Clock (TailDesc -> Last S2MM BD Cmplt) : %0d cycles (%.2f us)", wall_cyc, wall_us);
        $display("    Effective Multi-Frame System Throughput     : %.2f MS/s (incl. pipeline+flush)", wall_msps);
        $display("    MM2S AXIS Input  (slot_0): beats=%0d, span=%0d cyc -> %.2f MS/s (stall=%0d, idle_gap=%0d)",
                 s0_beats, s0_span, s0_msps, s0_stall_cyc, s0_idle_cyc);
        $display("    S2MM AXIS Output (slot_1): beats=%0d, span=%0d cyc -> %.2f MS/s (S2MM_backpressure=%0d, idle=%0d)",
                 s1_beats, s1_span, s1_msps, s1_stall_cyc, s1_idle_cyc);
        $display("    DMA Status: MM2S_DMASR=0x%08h, S2MM_DMASR=0x%08h, FFT_Event_Errs=%0d",
                 sr_m, sr_s, ev_err_cnt);

        // 8. Verify every frame's output (for N=1024 10 frames, check frame 0 & last frame vs DFT + bitwise identity across all 10!)
        pass_frames = 0;
        worst_mse   = -999.0;
        for (f = 0; f < num_frames; f++) begin
            bit [31:0] f_stat = ddr_agent.mem_model.backdoor_memory_read_4byte(S2MM_BD_BASE + f * 64 + 32'h1C);
            if (!f_stat[31] || (f_stat[22:0] != frame_bytes[22:0])) begin
                $display("  [FAIL] Frame %0d BD status bad: 0x%08h", f, f_stat);
                fail_cnt++;
                continue;
            end
            if (fast_check_first_last && f > 0 && f < num_frames - 1) begin
                // Verify exact bitwise equality to Frame 0 (identical input -> identical output!)
                int diff_cnt = 0;
                for (k = 0; k < N; k++) begin
                    bit [31:0] w0 = ddr_agent.mem_model.backdoor_memory_read_4byte(RX_BUF_BASE + k*4);
                    bit [31:0] wf = ddr_agent.mem_model.backdoor_memory_read_4byte(RX_BUF_BASE + f*frame_bytes + k*4);
                    if (w0 !== wf) diff_cnt++;
                end
                if (diff_cnt == 0) pass_frames++;
                else begin
                    $display("  [FAIL] Frame %0d differs from Frame 0 at %0d samples!", f, diff_cnt);
                    fail_cnt++;
                end
            end else begin
                real sum_sig = 0.0, sum_err = 0.0, mse_db;
                for (k = 0; k < N; k++) begin
                    bit signed [15:0] or_k, oi_k;
                    real ref_r = 0.0, ref_i = 0.0, ang, sign, er, ei;
                    word32 = ddr_agent.mem_model.backdoor_memory_read_4byte(RX_BUF_BASE + f*frame_bytes + k*4);
                    or_k   = word32[15:0];
                    oi_k   = word32[31:16];
                    sign   = fwd_inv ? -1.0 : 1.0;
                    for (n = 0; n < N; n++) begin
                        ang    = sign * 2.0 * pi * real'(k) * real'(n) / real'(N);
                        ref_r += real'(in_r[n]) * $cos(ang) - real'(in_i[n]) * $sin(ang);
                        ref_i += real'(in_r[n]) * $sin(ang) + real'(in_i[n]) * $cos(ang);
                    end
                    ref_r /= real'(N);
                    ref_i /= real'(N);
                    er = real'(or_k) - ref_r;
                    ei = real'(oi_k) - ref_i;
                    sum_err += er * er + ei * ei;
                    sum_sig += ref_r * ref_r + ref_i * ref_i;
                end
                mse_db = (sum_sig > 1e-12 && sum_err > 1e-12) ? (10.0 * $log10(sum_err / sum_sig)) : -99.99;
                if (mse_db > worst_mse) worst_mse = mse_db;
                if (mse_db <= -40.0) pass_frames++;
                else begin
                    $display("  [FAIL] Frame %0d MSE = %0.2f dB", f, mse_db);
                    fail_cnt++;
                end
            end
        end

        if (pass_frames == num_frames && ev_err_cnt == 0) begin
            $display("  [PASS] %s | %0d/%0d Frames PASS | Worst MSE = %0.2f dB | Steady S2MM = %.2f MS/s | Sys = %.2f MS/s",
                     test_name, pass_frames, num_frames, worst_mse, s1_msps, wall_msps);
            pass_cnt++;
        end else begin
            $display("  [FAIL] %s | %0d/%0d Frames PASS | ev_err=%0d", test_name, pass_frames, num_frames, ev_err_cnt);
            fail_cnt++;
        end
    endtask

    initial begin
        $display("=========================================================================");
        $display("  Vivado 2025.2 AXI VIP Scatter-Gather DMA Full-Subsystem Simulation");
        $display("  PS VIP -> axi_dma_0 (SG 64b/64-beat) <-> axi_fft_0 <-> DDR3 VIP");
        $display("=========================================================================");

        mst_agent = new("mst_agent", dut.design_vip_sg_i.axi_vip_mst.inst.IF);
        ddr_agent = new("ddr_agent", dut.design_vip_sg_i.axi_vip_ddr.inst.IF);

        mst_agent.start_master();
        ddr_agent.start_slave();
        ddr_agent.mem_model.set_inter_beat_gap_delay_policy(XIL_AXI_MEMORY_DELAY_FIXED);
        ddr_agent.mem_model.set_inter_beat_gap(0);

        aresetn = 1'b0;
        repeat (20) @(posedge aclk);
        aresetn = 1'b1;
        repeat (20) @(posedge aclk);

        // Configure Slave DDR VIP for true 100% HP0 write throughput (non-blocking after reset!)
        fork
            begin
                axi_ready_gen wready_gen;
                wready_gen = ddr_agent.wr_driver.create_ready("wready_gen");
                wready_gen.set_ready_policy(XIL_AXI_READY_GEN_NO_BACKPRESSURE);
                ddr_agent.wr_driver.send_wready(wready_gen);
            end
            begin
                axi_ready_gen awready_gen;
                awready_gen = ddr_agent.wr_driver.create_ready("awready_gen");
                awready_gen.set_ready_policy(XIL_AXI_READY_GEN_NO_BACKPRESSURE);
                ddr_agent.wr_driver.send_awready(awready_gen);
            end
        join_none
        repeat (5) @(posedge aclk);

        // Test 1: 4-Frame Continuous SG FFT (N=256)
        run_sg_multi_frame_test("1. SG 4-Frame Continuous FFT (N=256, Ideal 0-gap DDR)", 5'd8, 256, 4, 1'b1, 10'h3FF, 0, 1'b0);

        // Test 2: 10-Frame Continuous SG FFT (N=1024 — exact CONT 10 theoretical ceiling!)
        run_sg_multi_frame_test("2. SG 10-Frame Continuous FFT (N=1024, CONT 10, Ideal DDR)", 5'd10, 1024, 10, 1'b1, 10'h3FF, 0, 1'b1);

        // Test 3: 4-Frame Continuous SG IFFT (N=64, FWD_INV=0)
        run_sg_multi_frame_test("3. SG 4-Frame Continuous IFFT (N=64, FWD_INV=0)", 5'd6, 64, 4, 1'b0, 10'h3FF, 1, 1'b0);

        // Test 4: 10-Frame Continuous SG FFT (N=1024) with Realistic DDR3 Random Latency (0..1 gap)
        ddr_agent.mem_model.set_inter_beat_gap_delay_policy(XIL_AXI_MEMORY_DELAY_RANDOM);
        ddr_agent.mem_model.set_inter_beat_gap_range(0, 1);
        run_sg_multi_frame_test("4. SG 10-Frame Continuous FFT (N=1024, Random DDR 0..1 gap)", 5'd10, 1024, 10, 1'b1, 10'h3FF, 0, 1'b1);

        $display("\n=========================================================================");
        $display("  SG AXI VIP SUBSYSTEM SUMMARY: PASS=%0d, FAIL=%0d", pass_cnt, fail_cnt);
        $display("=========================================================================\n");
        $finish;
    end
endmodule
