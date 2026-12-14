`timescale 1ns / 1ps
// =====================================================================
// tb_axi_fft_custom.sv
// Professor-chosen signal: C fixed-point simulator vs RTL, 0 LSB check.
//
// Flow (live, in front of the evaluator):
//   1. Build fft_sim_custom.exe visibly, run it with no arguments and
//      type the evaluator-chosen N / frames / fft|ifft / k and the
//      per-frame variation in its terminal. It writes custom_*.hex,
//      custom_config.txt and custom_all_points.txt in c_model/.
//   2. This TB reads those files from c_model/ directly (no copying,
//      no terminal input of its own: the input enters exactly once,
//      in the C program, and both sides read the same files).
//   3. Vivado: Relaunch Simulation, Run All with this TB as top.
//      It writes rtl_all_points.txt next to the custom_* files, so
//      any stage/frame/point can be eyeballed afterwards with
//      Ctrl+F, e.g. "[stage2] frame=3 idx=35".
//
// Checks EVERY sample of EVERY frame against the C-model golden:
//   max_diff must be 0 LSB. Also TUSER/TLAST, input idle gap = 0,
//   event errors = 0. One zero flush frame pushes the last frame out
//   of the ping-pong bit-reversal buffer (not counted as data).
// =====================================================================
module tb_axi_fft_custom;

    localparam int MAX_N = 1024;
    localparam int MAX_FRAMES = 64;

    reg         aclk = 1'b0;
    reg         aresetn;
    reg  [15:0] s_axis_config_tdata;
    reg         s_axis_config_tvalid;
    wire        s_axis_config_tready;
    reg  [31:0] s_axis_data_tdata;
    reg         s_axis_data_tvalid;
    wire        s_axis_data_tready;
    reg         s_axis_data_tlast;
    wire [31:0] m_axis_data_tdata;
    wire [15:0] m_axis_data_tuser;
    wire        m_axis_data_tvalid;
    reg         m_axis_data_tready;
    wire        m_axis_data_tlast;
    wire [7:0]  m_axis_status_tdata;
    wire        m_axis_status_tvalid;
    wire        event_frame_started;
    wire        event_tlast_unexpected;
    wire        event_tlast_missing;
    wire        event_data_in_channel_halt;

    axi_fft_top #(.N(1024), .LOG2_N(10)) dut (
        .aclk                      (aclk),
        .aresetn                   (aresetn),
        .s_axis_config_tdata       (s_axis_config_tdata),
        .s_axis_config_tvalid      (s_axis_config_tvalid),
        .s_axis_config_tready      (s_axis_config_tready),
        .s_axis_data_tdata         (s_axis_data_tdata),
        .s_axis_data_tvalid        (s_axis_data_tvalid),
        .s_axis_data_tready        (s_axis_data_tready),
        .s_axis_data_tlast         (s_axis_data_tlast),
        .m_axis_data_tdata         (m_axis_data_tdata),
        .m_axis_data_tuser         (m_axis_data_tuser),
        .m_axis_data_tvalid        (m_axis_data_tvalid),
        .m_axis_data_tready        (m_axis_data_tready),
        .m_axis_data_tlast         (m_axis_data_tlast),
        .m_axis_status_tdata       (m_axis_status_tdata),
        .m_axis_status_tvalid      (m_axis_status_tvalid),
        .event_frame_started       (event_frame_started),
        .event_tlast_unexpected    (event_tlast_unexpected),
        .event_tlast_missing       (event_tlast_missing),
        .event_data_in_channel_halt(event_data_in_channel_halt)
    );

    always #5 aclk = ~aclk;   // 100 MHz

    integer cfg_n, cfg_frames, cfg_inverse, cfg_scale;
    string stage_base;
    reg [31:0] in_frame [0:MAX_FRAMES-1][0:MAX_N-1];
    reg [31:0] golden   [0:MAX_FRAMES-1][0:MAX_N-1];
    reg [31:0] captured [0:MAX_FRAMES-1][0:MAX_N-1];

    // Waveform-friendly status signals
    integer frame_in_cnt, frame_out_cnt;
    // Stage (Pair) capture: every frame, stream order
    reg [31:0] stage_cap [0:4][0:MAX_FRAMES-1][0:MAX_N-1];
    reg [31:0] stage_gold [0:MAX_FRAMES-1][0:MAX_N-1];
    integer stage_cnt [0:4];
    integer stage_max_diff [0:4];
    integer stage_fd;
    integer stage_total [0:4];
    integer in_idle_gap_cycles, event_error_cnt, total_errors;
    integer max_diff_lsb;
    integer out_idx;
    reg     capture_en;
    integer gap_counting;

    always @(posedge aclk) begin
        if (!aresetn) begin
            out_idx <= 0; frame_out_cnt <= 0; event_error_cnt <= 0;
        end else begin
            if (event_tlast_unexpected || event_tlast_missing ||
                event_data_in_channel_halt)
                event_error_cnt <= event_error_cnt + 1;
            if (capture_en && m_axis_data_tvalid && m_axis_data_tready) begin
                if (frame_out_cnt < cfg_frames) begin
                    captured[frame_out_cnt][out_idx] <= m_axis_data_tdata;
                    if (m_axis_data_tuser !== out_idx[15:0]) begin
                        $display("  [ERROR] frame %0d tuser exp %0d got %0d",
                                 frame_out_cnt, out_idx, m_axis_data_tuser);
                        total_errors = total_errors + 1;
                    end
                    if (m_axis_data_tlast !== (out_idx == cfg_n-1)) begin
                        $display("  [ERROR] frame %0d tlast wrong at %0d",
                                 frame_out_cnt, out_idx);
                        total_errors = total_errors + 1;
                    end
                end
                if (out_idx == cfg_n-1) begin
                    out_idx <= 0;
                    frame_out_cnt <= frame_out_cnt + 1;
                end else out_idx <= out_idx + 1;
            end
        end
    end

    always @(posedge aclk) begin
        if (!aresetn) begin
            frame_in_cnt <= 0; in_idle_gap_cycles <= 0; gap_counting <= 0;
        end else if (s_axis_data_tvalid && s_axis_data_tready) begin
            if (gap_counting == 1) gap_counting <= 0;
            if (s_axis_data_tlast) begin
                frame_in_cnt <= frame_in_cnt + 1;
                if (frame_in_cnt < cfg_frames-1) gap_counting <= 1;
            end
        end else if (gap_counting == 1) begin
            in_idle_gap_cycles <= in_idle_gap_cycles + 1;
        end
    end

    // Capture Pair 0..4 output streams (first cfg_n valid samples each).
    // Hierarchical references into the DUT core; bypassed pairs stay idle.
    always @(posedge aclk) begin
        if (!aresetn) begin
            stage_cnt[0] <= 0; stage_cnt[1] <= 0; stage_cnt[2] <= 0;
            stage_cnt[3] <= 0; stage_cnt[4] <= 0;
        end else if (capture_en) begin
            if (dut.u_r22sdf_core.p0_valid && stage_total[0] < cfg_frames*cfg_n) begin
                stage_cap[0][stage_total[0]/cfg_n][stage_total[0]%cfg_n] <=
                    {dut.u_r22sdf_core.p0_imag, dut.u_r22sdf_core.p0_real};
                stage_cnt[0] <= stage_cnt[0] + 1;
            end
            if (dut.u_r22sdf_core.p0_valid &&
                stage_total[0] < cfg_frames*cfg_n) begin
                if (stage_fd != 0 && cfg_n == 1024)
                    $fwrite(stage_fd,
                            "[stage0] frame=%0d idx=%0d Re=%0d Im=%0d hex=%08X\n",
                            stage_total[0] / cfg_n,
                            stage_total[0] % cfg_n,
                            $signed(dut.u_r22sdf_core.p0_real),
                            $signed(dut.u_r22sdf_core.p0_imag),
                            {dut.u_r22sdf_core.p0_imag,
                              dut.u_r22sdf_core.p0_real});
                stage_total[0] <= stage_total[0] + 1;
            end
            if (dut.u_r22sdf_core.p1_valid && stage_total[1] < cfg_frames*cfg_n) begin
                stage_cap[1][stage_total[1]/cfg_n][stage_total[1]%cfg_n] <=
                    {dut.u_r22sdf_core.p1_imag, dut.u_r22sdf_core.p1_real};
                stage_cnt[1] <= stage_cnt[1] + 1;
            end
            if (dut.u_r22sdf_core.p1_valid &&
                stage_total[1] < cfg_frames*cfg_n) begin
                if (stage_fd != 0 && cfg_n >= 256)
                    $fwrite(stage_fd,
                            "[stage%0d] frame=%0d idx=%0d Re=%0d Im=%0d hex=%08X\n",
                            1 - ((cfg_n == 1024) ? 0 : 1),
                            stage_total[1] / cfg_n,
                            stage_total[1] % cfg_n,
                            $signed(dut.u_r22sdf_core.p1_real),
                            $signed(dut.u_r22sdf_core.p1_imag),
                            {dut.u_r22sdf_core.p1_imag,
                              dut.u_r22sdf_core.p1_real});
                stage_total[1] <= stage_total[1] + 1;
            end
            if (dut.u_r22sdf_core.p2_valid && stage_total[2] < cfg_frames*cfg_n) begin
                stage_cap[2][stage_total[2]/cfg_n][stage_total[2]%cfg_n] <=
                    {dut.u_r22sdf_core.p2_imag, dut.u_r22sdf_core.p2_real};
                stage_cnt[2] <= stage_cnt[2] + 1;
            end
            if (dut.u_r22sdf_core.p2_valid &&
                stage_total[2] < cfg_frames*cfg_n) begin
                if (stage_fd != 0)
                    $fwrite(stage_fd,
                            "[stage%0d] frame=%0d idx=%0d Re=%0d Im=%0d hex=%08X\n",
                            2 - ((cfg_n == 1024) ? 0 : (cfg_n == 256) ? 1 : 2),
                            stage_total[2] / cfg_n,
                            stage_total[2] % cfg_n,
                            $signed(dut.u_r22sdf_core.p2_real),
                            $signed(dut.u_r22sdf_core.p2_imag),
                            {dut.u_r22sdf_core.p2_imag,
                              dut.u_r22sdf_core.p2_real});
                stage_total[2] <= stage_total[2] + 1;
            end
            if (dut.u_r22sdf_core.p3_valid && stage_total[3] < cfg_frames*cfg_n) begin
                stage_cap[3][stage_total[3]/cfg_n][stage_total[3]%cfg_n] <=
                    {dut.u_r22sdf_core.p3_imag, dut.u_r22sdf_core.p3_real};
                stage_cnt[3] <= stage_cnt[3] + 1;
            end
            if (dut.u_r22sdf_core.p3_valid &&
                stage_total[3] < cfg_frames*cfg_n) begin
                if (stage_fd != 0)
                    $fwrite(stage_fd,
                            "[stage%0d] frame=%0d idx=%0d Re=%0d Im=%0d hex=%08X\n",
                            3 - ((cfg_n == 1024) ? 0 : (cfg_n == 256) ? 1 : 2),
                            stage_total[3] / cfg_n,
                            stage_total[3] % cfg_n,
                            $signed(dut.u_r22sdf_core.p3_real),
                            $signed(dut.u_r22sdf_core.p3_imag),
                            {dut.u_r22sdf_core.p3_imag,
                              dut.u_r22sdf_core.p3_real});
                stage_total[3] <= stage_total[3] + 1;
            end
            if (dut.u_r22sdf_core.dout_valid && stage_total[4] < cfg_frames*cfg_n) begin
                stage_cap[4][stage_total[4]/cfg_n][stage_total[4]%cfg_n] <=
                    {dut.u_r22sdf_core.dout_imag, dut.u_r22sdf_core.dout_real};
                stage_cnt[4] <= stage_cnt[4] + 1;
            end
            if (dut.u_r22sdf_core.dout_valid &&
                stage_total[4] < cfg_frames*cfg_n) begin
                if (stage_fd != 0)
                    $fwrite(stage_fd,
                            "[stage%0d] frame=%0d idx=%0d Re=%0d Im=%0d hex=%08X\n",
                            4 - ((cfg_n == 1024) ? 0 : (cfg_n == 256) ? 1 : 2),
                            stage_total[4] / cfg_n,
                            stage_total[4] % cfg_n,
                            $signed(dut.u_r22sdf_core.dout_real),
                            $signed(dut.u_r22sdf_core.dout_imag),
                            {dut.u_r22sdf_core.dout_imag,
                              dut.u_r22sdf_core.dout_real});
                stage_total[4] <= stage_total[4] + 1;
            end
        end
    end

    task automatic stream_frame(input bit flush_zero, input integer fr);
        integer i;
        begin
            for (i = 0; i < cfg_n; i = i + 1) begin
                @(negedge aclk);
                s_axis_data_tvalid = 1'b1;
                s_axis_data_tdata  = flush_zero ? 32'd0 : in_frame[fr][i];
                s_axis_data_tlast  = (i == cfg_n-1);
                do @(posedge aclk); while (!s_axis_data_tready);
            end
        end
    endtask

    initial begin
        #10000000;
        $display("[FAIL] TIMEOUT frame_in=%0d frame_out=%0d",
                 frame_in_cnt, frame_out_cnt);
        $finish;
    end

    initial begin
        string input_path, golden_path, config_path;
        integer fd, code, f, i;
        reg [4:0] nfft_code;
        reg [15:0] cfg_word;
        reg signed [15:0] gr, gi, dr, di;
        integer diff_r, diff_i, frame_max;

        total_errors = 0; max_diff_lsb = 0; capture_en = 1'b0;
        // Find the folder holding custom_* files. c_model/ comes
        // FIRST: a stale copy left in the XSim folder from an earlier
        // manual copy must never shadow the files the C program just
        // wrote. XSim cwd is only a last-resort fallback.
        // Relative path: xsim/ up 5 = submission/.
        begin
            string bases [0:3];
            string cand;
            integer bi, tfd;
            bases[0] = "../../../../../1_High_Level_Simulator/c_model/";
            bases[1] = "C:/Users/junsp/Downloads/FFT-main_1212/FFT-main/submission/1_High_Level_Simulator/c_model/";
            bases[2] = "../../../../1_High_Level_Simulator/c_model/";
            bases[3] = "";
            config_path = "";
            for (bi = 0; bi < 4; bi = bi + 1) begin
                if (config_path == "") begin
                    cand = {bases[bi], "custom_config.txt"};
                    tfd = $fopen(cand, "r");
                    if (tfd != 0) begin
                        $fclose(tfd);
                        config_path = cand;
                        input_path  = {bases[bi], "custom_input.hex"};
                        golden_path = {bases[bi], "custom_golden.hex"};
                        stage_base  = bases[bi];
                    end
                end
            end
            if (config_path == "") begin
                $display("[FAIL] custom_config.txt not found anywhere.");
                $display("       Run first: cd submission\\1_High_Level_Simulator\\c_model");
                $display("       then: .\\fft_sim_custom.exe  (type the numbers)");
                $finish;
            end
            $display("  custom files: %s", config_path);
        end

        fd = $fopen(config_path, "r");
        if (fd == 0) begin
            $display("[FAIL] cannot open %s - run fft_sim_custom.exe first,",
                     config_path);
            $display("       (files belong in c_model/, no copying)");
            $finish;
        end
        cfg_scale = -1;
        code = $fscanf(fd, "%d %d %d %d", cfg_n, cfg_frames, cfg_inverse, cfg_scale);
        $fclose(fd);
        if (code < 3) begin
            $display("[FAIL] %s is empty or malformed (read %0d values).",
                     config_path, code);
            $display("       Re-run fft_sim_custom.exe in c_model/");
            $finish;
        end
        if (code < 4 || cfg_scale < 0)
            cfg_scale = cfg_inverse ? 10'h003 : 10'h3FF;
        begin
            reg [31:0] tmp_in [0:MAX_FRAMES*MAX_N-1];
            reg [31:0] tmp_gold [0:MAX_FRAMES*MAX_N-1];
            $readmemh(input_path, tmp_in);
            $readmemh(golden_path, tmp_gold);
            for (integer ff = 0; ff < cfg_frames; ff++)
                for (integer ii = 0; ii < cfg_n; ii++) begin
                    in_frame[ff][ii] = tmp_in[ff*cfg_n + ii];
                    golden[ff][ii]   = tmp_gold[ff*cfg_n + ii];
                end
        end

        for (integer pi = 0; pi < 5; pi = pi + 1) stage_total[pi] = 0;
        stage_fd = $fopen({stage_base, "../../demo/rtl_all_points.txt"}, "w");
        if (stage_fd != 0)
            $fwrite(stage_fd, "[rtl] N=%0d frames=%0d %s\n",
                    cfg_n, cfg_frames, cfg_inverse ? "IFFT" : "FFT");
        nfft_code = (cfg_n == 1024) ? 5'd10 :
                    (cfg_n == 256)  ? 5'd8  : 5'd6;
        cfg_word = {nfft_code, cfg_scale[9:0], cfg_inverse ? 1'b0 : 1'b1};

        $display("=========================================================");
        $display("  Custom signal: N=%0d frames=%0d %s config=0x%04X",
                 cfg_n, cfg_frames, cfg_inverse ? "IFFT" : "FFT", cfg_word);
        $display("  RTL vs C fixed-point simulator golden, every sample");
        $display("=========================================================");

        aresetn = 1'b0;
        s_axis_config_tvalid = 1'b0; s_axis_config_tdata = 16'h0000;
        s_axis_data_tvalid = 1'b0; s_axis_data_tdata = 32'd0;
        s_axis_data_tlast = 1'b0; m_axis_data_tready = 1'b1;
        repeat (10) @(posedge aclk);
        @(negedge aclk); aresetn = 1'b1;
        repeat (5) @(posedge aclk);

        @(negedge aclk);
        s_axis_config_tdata = cfg_word;
        s_axis_config_tvalid = 1'b1;
        do @(posedge aclk); while (!s_axis_config_tready);
        @(negedge aclk); s_axis_config_tvalid = 1'b0;
        repeat (4) @(posedge aclk);

        capture_en = 1'b1;
        for (f = 0; f < cfg_frames; f = f + 1) stream_frame(1'b0, f);
        stream_frame(1'b1, 0);   // flush
        @(negedge aclk);
        s_axis_data_tvalid = 1'b0; s_axis_data_tlast = 1'b0;

        wait (frame_out_cnt >= cfg_frames);
        repeat (10) @(posedge aclk);
        capture_en = 1'b0;

        $display("  frame | samples | max_diff vs C golden (LSB)");
        for (f = 0; f < cfg_frames; f = f + 1) begin
            frame_max = 0;
            for (i = 0; i < cfg_n; i = i + 1) begin
                gr = golden[f][i][15:0];     gi = golden[f][i][31:16];
                dr = captured[f][i][15:0];   di = captured[f][i][31:16];
                diff_r = dr - gr; if (diff_r < 0) diff_r = -diff_r;
                diff_i = di - gi; if (diff_i < 0) diff_i = -diff_i;
                if (diff_r > frame_max) frame_max = diff_r;
                if (diff_i > frame_max) frame_max = diff_i;
            end
            if (frame_max > max_diff_lsb) max_diff_lsb = frame_max;
            $display("  %5d |  %4d   | %0d", f, cfg_n, frame_max);
        end

        // ---- Stage-by-stage comparison vs C model Pair dumps ----
        // C model Pair p maps to RTL Pair (p + offset):
        // N=1024 offset 0, N=256 offset 1 (Pair0 bypassed),
        // N=64 offset 2 (Pair0/1 bypassed).
        begin
            integer num_pairs, offset, pp, rtl_pair, sfd;
            string stage_path;
            num_pairs = (cfg_n == 1024) ? 5 : (cfg_n == 256) ? 4 : 3;
            offset = 5 - num_pairs;
            $display("  stage | RTL Pair | samples | max_diff vs C stage (LSB)");
            for (pp = 0; pp < num_pairs; pp = pp + 1) begin
                rtl_pair = pp + offset;
                stage_path = $sformatf("%scustom_stage%0d.hex", stage_base, pp);
                sfd = $fopen(stage_path, "r");
                if (sfd == 0) begin
                    $display("  [ERROR] cannot open %s", stage_path);
                    total_errors = total_errors + 1;
                    stage_max_diff[pp] = -1;
                end else begin
                    $fclose(sfd);
                    begin
                        reg [31:0] tmp_stage [0:MAX_FRAMES*MAX_N-1];
                        $readmemh(stage_path, tmp_stage);
                        for (integer ff = 0; ff < cfg_frames; ff++)
                            for (integer ii = 0; ii < cfg_n; ii++)
                                stage_gold[ff][ii] = tmp_stage[ff*cfg_n + ii];
                    end
                    frame_max = 0;
                    for (integer ff = 0; ff < cfg_frames; ff++)
                    for (i = 0; i < cfg_n; i = i + 1) begin
                        gr = stage_gold[ff][i][15:0]; gi = stage_gold[ff][i][31:16];
                        dr = stage_cap[rtl_pair][ff][i][15:0];
                        di = stage_cap[rtl_pair][ff][i][31:16];
                        diff_r = dr - gr; if (diff_r < 0) diff_r = -diff_r;
                        diff_i = di - gi; if (diff_i < 0) diff_i = -diff_i;
                        if (diff_r > frame_max) frame_max = diff_r;
                        if (diff_i > frame_max) frame_max = diff_i;
                    end
                    stage_max_diff[pp] = frame_max;
                    if (frame_max != 0) total_errors = total_errors + 1;
                    if (stage_total[rtl_pair] != cfg_frames*cfg_n)
                        total_errors = total_errors + 1;
                end
                $display("  Pair%0d |    %0d     |  %4d   | %0d",
                         pp, rtl_pair, stage_total[rtl_pair],
                         stage_max_diff[pp]);
            end
        end
        $display("  input idle gap : %0d cycles (must be 0)",
                 in_idle_gap_cycles);
        $display("  event errors   : %0d (must be 0)", event_error_cnt);
        // [output] section of the same single rtl_all_points.txt,
        // written next to the custom_* files.
        begin
            integer rfd, ff, ii;
            string rtl_path;
            rtl_path = {stage_base, "../../demo/rtl_all_points.txt"};
            rfd = stage_fd;
            if (rfd != 0) begin
                for (ff = 0; ff < cfg_frames; ff = ff + 1) begin
                    for (ii = 0; ii < cfg_n; ii = ii + 1) begin
                        dr = captured[ff][ii][15:0];
                        di = captured[ff][ii][31:16];
                        $fwrite(rfd,
                                "[output] frame=%0d idx=%0d Re=%0d Im=%0d hex=%08X\n",
                                ff, ii, dr, di, captured[ff][ii]);
                    end
                end
                $fclose(rfd);
                $display("  wrote %s (all stages/frames/points)", rtl_path);
            end
        end
        $display("  MAX_DIFF       : %0d LSB (must be 0)", max_diff_lsb);
        if (in_idle_gap_cycles != 0) total_errors = total_errors + 1;
        if (event_error_cnt != 0)    total_errors = total_errors + 1;
        if (max_diff_lsb != 0)       total_errors = total_errors + 1;

        if (total_errors == 0)
            $display("  >>> PASS: RTL == C fixed-point simulator, 0 LSB <<<");
        else
            $display("  >>> FAIL: %0d errors <<<", total_errors);
        $finish;
    end
endmodule
