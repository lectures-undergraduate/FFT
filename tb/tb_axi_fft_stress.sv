`timescale 1ns / 1ps

// Comprehensive Stress & Corner-Case Testbench for axi_fft_top
// Covers gaps missing from tb_axi_fft.v and uvm_tb:
//   1. Output Backpressure (random + burst tready stalls) & AXI-Stream stability check
//   2. Simultaneous Input Bubbles (sparse tvalid) + Output Backpressure
//   3. Inverse FFT (FWD_INV = 0) verified against exact SV IDFT reference
//   4. Corner-Case Data (-32768 / +32767) & Unscaled Saturation (SCALE_SCH = 0)
//   5. Event Flags (event_frame_started, event_tlast_unexpected, event_tlast_missing, halt)
//   6. Dynamic cfg_nfft Switching WITHOUT Hardware Reset (N=256 -> N=64)
//   7. Mid-Frame Reset Recovery
module tb_axi_fft_stress;

    parameter CLK_PERIOD = 10; // 100 MHz

    reg         aclk;
    reg         aresetn;

    // Config Channel
    reg  [15:0] s_axis_config_tdata;
    reg         s_axis_config_tvalid;
    wire        s_axis_config_tready;

    // Data In Channel
    reg  [31:0] s_axis_data_tdata;
    reg         s_axis_data_tvalid;
    wire        s_axis_data_tready;
    reg         s_axis_data_tlast;

    // Data Out Channel
    wire [31:0] m_axis_data_tdata;
    wire [15:0] m_axis_data_tuser;
    wire        m_axis_data_tvalid;
    reg         m_axis_data_tready;
    wire        m_axis_data_tlast;

    // Status & Events
    wire [7:0]  m_axis_status_tdata;
    wire        m_axis_status_tvalid;
    wire        event_frame_started;
    wire        event_tlast_unexpected;
    wire        event_tlast_missing;
    wire        event_data_in_channel_halt;

    axi_fft_top #(
        .N     (1024),
        .LOG2_N(10)
    ) dut (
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

    initial begin
        aclk = 1'b0;
        forever #(CLK_PERIOD / 2) aclk = ~aclk;
    end

    // =========================================================================
    // Continuous Protocol & X-Check Monitors (SVA-style behavioral checks)
    // =========================================================================
    integer proto_errors = 0;
    integer x_errors     = 0;
    reg        prev_m_stall;
    reg [31:0] prev_m_tdata;
    reg [15:0] prev_m_tuser;
    reg        prev_m_tlast;

    // Event counters (cleared per test)
    integer cnt_ev_frame_started;
    integer cnt_ev_tlast_unexpected;
    integer cnt_ev_tlast_missing;
    integer cnt_ev_in_halt;
    integer cnt_status_valid;
    integer cnt_status_nonzero;
    reg [7:0] status_hist [0:15];

    always @(posedge aclk) begin
        if (!aresetn) begin
            prev_m_stall <= 1'b0;
            prev_m_tdata <= 32'd0;
            prev_m_tuser <= 16'd0;
            prev_m_tlast <= 1'b0;
        end else begin
            // AXI4-Stream stability rule: if stalled on previous cycle, output must remain stable
            if (prev_m_stall) begin
                if (!m_axis_data_tvalid ||
                    m_axis_data_tdata !== prev_m_tdata ||
                    m_axis_data_tuser !== prev_m_tuser ||
                    m_axis_data_tlast !== prev_m_tlast) begin
                    if (proto_errors < 10)
                        $display("  [PROTO_ERR @ %0t] m_axis_data changed during tready=0 stall! valid=%b data=%h(exp %h) user=%0d(exp %0d) last=%b(exp %b)",
                                 $time, m_axis_data_tvalid, m_axis_data_tdata, prev_m_tdata,
                                 m_axis_data_tuser, prev_m_tuser, m_axis_data_tlast, prev_m_tlast);
                    proto_errors = proto_errors + 1;
                end
            end

            // No X/Z on valid output payload
            if (m_axis_data_tvalid) begin
                if (^m_axis_data_tdata === 1'bx || ^m_axis_data_tuser === 1'bx || m_axis_data_tlast === 1'bx) begin
                    if (x_errors < 10)
                        $display("  [X_ERR @ %0t] Unknown (X/Z) detected on m_axis_data!", $time);
                    x_errors = x_errors + 1;
                end
            end

            prev_m_stall <= (m_axis_data_tvalid && !m_axis_data_tready);
            prev_m_tdata <= m_axis_data_tdata;
            prev_m_tuser <= m_axis_data_tuser;
            prev_m_tlast <= m_axis_data_tlast;

            // Count events
            if (event_frame_started)        cnt_ev_frame_started    <= cnt_ev_frame_started + 1;
            if (event_tlast_unexpected)     cnt_ev_tlast_unexpected <= cnt_ev_tlast_unexpected + 1;
            if (event_tlast_missing)        cnt_ev_tlast_missing    <= cnt_ev_tlast_missing + 1;
            if (event_data_in_channel_halt) cnt_ev_in_halt          <= cnt_ev_in_halt + 1;
            if (m_axis_status_tvalid) begin
                if (cnt_status_valid < 16)
                    status_hist[cnt_status_valid] <= m_axis_status_tdata;
                cnt_status_valid <= cnt_status_valid + 1;
                if (m_axis_status_tdata !== 8'h00)
                    cnt_status_nonzero <= cnt_status_nonzero + 1;
            end
        end
    end

    // =========================================================================
    // Backpressure Generator (controlled by bp_mode)
    //   0: always ready
    //   1: random 30% stall + periodic 32-cycle burst stall
    // =========================================================================
    integer bp_mode = 0;
    integer bp_seed = 32'h12345678;
    integer bp_burst_cnt = 0;
    integer bp_cycle_cnt = 0;

    always @(posedge aclk) begin
        if (!aresetn || bp_mode == 0) begin
            m_axis_data_tready <= 1'b1;
            bp_burst_cnt       <= 0;
            bp_cycle_cnt       <= 0;
        end else begin
            bp_cycle_cnt <= bp_cycle_cnt + 1;
            if (bp_burst_cnt > 0) begin
                m_axis_data_tready <= 1'b0;
                bp_burst_cnt       <= bp_burst_cnt - 1;
            end else if ((bp_cycle_cnt % 200) == 150) begin
                // Trigger a 32-cycle long burst stall
                m_axis_data_tready <= 1'b0;
                bp_burst_cnt       <= 31;
            end else begin
                // ~70% ready, ~30% stalled
                m_axis_data_tready <= (($urandom(bp_seed) % 10) >= 3);
            end
        end
    end

    // =========================================================================
    // Capture Buffer & Helpers
    // =========================================================================
    reg [31:0] test_in    [0:1023];
    reg [31:0] golden_ref [0:1023];
    reg [31:0] captured   [0:1023];

    integer cur_N = 1024;
    integer captured_cnt = 0;
    integer cap_meta_errors = 0;
    reg     capture_active = 1'b0;

    always @(posedge aclk) begin
        if (!aresetn) begin
            captured_cnt <= 0;
        end else if (m_axis_data_tvalid && m_axis_data_tready && capture_active) begin
            if (captured_cnt < cur_N) begin
                captured[captured_cnt] <= m_axis_data_tdata;
                if (m_axis_data_tuser !== captured_cnt[15:0]) begin
                    if (cap_meta_errors < 5)
                        $display("  [META_ERR] tuser mismatch at sample %0d: Exp %0d, Got %0d",
                                 captured_cnt, captured_cnt, m_axis_data_tuser);
                    cap_meta_errors = cap_meta_errors + 1;
                end
                if (captured_cnt == cur_N - 1 && !m_axis_data_tlast) begin
                    $display("  [META_ERR] m_axis_data_tlast missing at sample %0d!", captured_cnt);
                    cap_meta_errors = cap_meta_errors + 1;
                end
                if (captured_cnt < cur_N - 1 && m_axis_data_tlast) begin
                    if (cap_meta_errors < 5)
                        $display("  [META_ERR] m_axis_data_tlast asserted early at sample %0d!", captured_cnt);
                    cap_meta_errors = cap_meta_errors + 1;
                end
            end
            captured_cnt <= captured_cnt + 1;
        end
    end

    integer pass_cnt = 0;
    integer fail_cnt = 0;

    task clear_event_counters();
        begin
            cnt_ev_frame_started    = 0;
            cnt_ev_tlast_unexpected = 0;
            cnt_ev_tlast_missing    = 0;
            cnt_ev_in_halt          = 0;
            cnt_status_valid        = 0;
            cnt_status_nonzero      = 0;
        end
    endtask

    task apply_reset();
        begin
            capture_active       = 1'b0;
            bp_mode              = 0;
            aresetn              = 1'b0;
            s_axis_config_tvalid = 1'b0;
            s_axis_config_tdata  = 16'h0000;
            s_axis_data_tvalid   = 1'b0;
            s_axis_data_tdata    = 32'd0;
            s_axis_data_tlast    = 1'b0;
            #(CLK_PERIOD * 10);
            @(posedge aclk);
            aresetn = 1'b1;
            #(CLK_PERIOD * 5);
            clear_event_counters();
        end
    endtask

    task send_config(input [4:0] nfft_code, input [9:0] scale_sch, input fwd_inv);
        begin
            @(posedge aclk);
            #1;
            s_axis_config_tdata  = {nfft_code, scale_sch, fwd_inv};
            s_axis_config_tvalid = 1'b1;
            @(posedge aclk);
            while (!s_axis_config_tready) @(posedge aclk);
            #1;
            s_axis_config_tvalid = 1'b0;
            #(CLK_PERIOD * 2);
        end
    endtask

    // Drive `num_frames` copies of test_in[0..num_points-1], optionally with random input bubbles
    task stream_frames(input integer num_points, input integer num_frames, input integer sparse_in);
        integer f, i;
        integer in_seed;
        begin
            in_seed = 32'hCAFEBABE;
            for (f = 0; f < num_frames; f = f + 1) begin
                for (i = 0; i < num_points; i = i + 1) begin
                    if (sparse_in) begin
                        while (($urandom(in_seed) % 10) < 3) begin
                            @(posedge aclk);
                            #1;
                            s_axis_data_tvalid = 1'b0;
                            s_axis_data_tlast  = 1'b0;
                        end
                    end
                    @(posedge aclk);
                    #1;
                    s_axis_data_tvalid = 1'b1;
                    s_axis_data_tdata  = test_in[i];
                    s_axis_data_tlast  = (i == num_points - 1);
                    while (!s_axis_data_tready) @(posedge aclk);
                end
            end
            @(posedge aclk);
            #1;
            s_axis_data_tvalid = 1'b0;
            s_axis_data_tlast  = 1'b0;
        end
    endtask

    task check_against_golden(
        input integer num_points,
        input integer lsb_tol,
        input string  test_name,
        output integer is_pass
    );
        reg signed [15:0] gr, gi, dr, di;
        integer diff_r, diff_i, max_diff, mismatches, i;
        real sum_sig, sum_err, mse_db;
        begin
            sum_sig    = 0.0;
            sum_err    = 0.0;
            mismatches = 0;
            max_diff   = 0;

            for (i = 0; i < num_points; i = i + 1) begin
                gr = golden_ref[i][15:0];
                gi = golden_ref[i][31:16];
                dr = captured[i][15:0];
                di = captured[i][31:16];

                diff_r = (dr > gr) ? (dr - gr) : (gr - dr);
                diff_i = (di > gi) ? (di - gi) : (gi - di);
                if (diff_r > max_diff) max_diff = diff_r;
                if (diff_i > max_diff) max_diff = diff_i;

                sum_sig = sum_sig + (real'(gr) * real'(gr) + real'(gi) * real'(gi));
                sum_err = sum_err + (real'(diff_r) * real'(diff_r) + real'(diff_i) * real'(diff_i));

                if (diff_r > lsb_tol || diff_i > lsb_tol) begin
                    if (mismatches < 5)
                        $display("  [MISMATCH] idx=%0d: Exp (%0d, %0d), Got (%0d, %0d)", i, gr, gi, dr, di);
                    mismatches = mismatches + 1;
                end
            end

            mse_db = (sum_sig > 1.0 && sum_err > 0.0) ? (10.0 * $log10(sum_err / sum_sig)) : -999.0;

            if (mismatches == 0 && cap_meta_errors == 0) begin
                $display("  [PASS] %s | max_diff=%0d LSB, MSE=%0.2f dB, halt_ev=%0d",
                         test_name, max_diff, mse_db, cnt_ev_in_halt);
                pass_cnt = pass_cnt + 1;
                is_pass  = 1;
            end else begin
                $display("  [FAIL] %s | mismatches=%0d/%0d, meta_err=%0d, max_diff=%0d LSB, MSE=%0.2f dB",
                         test_name, mismatches, num_points, cap_meta_errors, max_diff, mse_db);
                fail_cnt = fail_cnt + 1;
                is_pass  = 0;
            end
        end
    endtask

    // =========================================================================
    // Main Stress Test Sequence
    // =========================================================================
    integer ok, i, k, n_idx;
    real pi, angle, sr, si;
    integer timeout_cnt;

    initial begin
        pi = 3.14159265358979323846;
        $display("=========================================================================");
        $display("  AXI FFT Comprehensive Stress & Corner-Case Verification Suite");
        $display("=========================================================================");

        // ---------------------------------------------------------------------
        // TEST 1: Output Backpressure (Random + 32-cycle Burst Stall) on N=1024
        // ---------------------------------------------------------------------
        $display("\n[TEST 1] Output Backpressure (Random + Burst Stalls, N=1024 Gaussian)");
        apply_reset();
        cur_N = 1024;
        cap_meta_errors = 0;
        captured_cnt = 0;
        $readmemh("data/input_gaussian.hex", test_in);
        $readmemh("data/golden_gaussian.hex", golden_ref);
        send_config(5'd10, 10'h3FF, 1'b1);

        bp_mode = 1; // Enable random + burst backpressure
        capture_active = 1'b1;
        stream_frames(1024, 3, 0); // 3 frames so output backpressure overlaps with input streaming
        wait(captured_cnt >= 1024);
        capture_active = 1'b0;
        bp_mode = 0;
        #(CLK_PERIOD * 5);
        check_against_golden(1024, 5, "TEST 1: Backpressure N=1024", ok);

        // ---------------------------------------------------------------------
        // TEST 2: Sparse Input Bubbles + Output Backpressure Simultaneously (N=256)
        // ---------------------------------------------------------------------
        $display("\n[TEST 2] Simultaneous Sparse Input + Output Backpressure (N=256 Gaussian)");
        apply_reset();
        cur_N = 256;
        cap_meta_errors = 0;
        captured_cnt = 0;
        $readmemh("data/input_gaussian_256.hex", test_in);
        $readmemh("data/golden_gaussian_256.hex", golden_ref);
        send_config(5'd8, 10'h3FF, 1'b1);

        bp_mode = 1;
        capture_active = 1'b1;
        stream_frames(256, 2, 1); // sparse_in = 1
        wait(captured_cnt >= 256);
        capture_active = 1'b0;
        bp_mode = 0;
        #(CLK_PERIOD * 5);
        check_against_golden(256, 5, "TEST 2: Sparse In + Backpressure N=256", ok);

        // ---------------------------------------------------------------------
        // TEST 3: Inverse FFT (FWD_INV = 0) on N=64
        //   Input spectrum: X[5] = 16384 + j*0, X[19] = 0 + j*8192
        //   Expected IDFT (scaled by 1/64 via scale_sch=0x3FF):
        //     x[n] = (1/64) * sum_k X[k] * exp(+j*2*pi*k*n/64)
        // ---------------------------------------------------------------------
        $display("\n[TEST 3] Inverse FFT (FWD_INV=0, N=64, Dual-Bin Complex Spectrum)");
        apply_reset();
        cur_N = 64;
        cap_meta_errors = 0;
        captured_cnt = 0;
        for (i = 0; i < 64; i = i + 1) test_in[i] = 32'd0;
        test_in[5]  = {16'sd0,    16'sd16384};
        test_in[19] = {16'sd8192, 16'sd0};

        // Exact floating-point IDFT reference (scaled by 1/64)
        for (n_idx = 0; n_idx < 64; n_idx = n_idx + 1) begin
            sr = 0.0;
            si = 0.0;
            for (k = 0; k < 64; k = k + 1) begin
                reg signed [15:0] xr, xi;
                xr = test_in[k][15:0];
                xi = test_in[k][31:16];
                angle = 2.0 * pi * real'(k) * real'(n_idx) / 64.0; // +2pi for IFFT
                sr = sr + (real'(xr) * $cos(angle) - real'(xi) * $sin(angle));
                si = si + (real'(xr) * $sin(angle) + real'(xi) * $cos(angle));
            end
            sr = sr / 64.0;
            si = si / 64.0;
            begin
                reg signed [15:0] ref_r16, ref_i16;
                ref_r16 = $rtoi(sr >= 0 ? sr + 0.5 : sr - 0.5);
                ref_i16 = $rtoi(si >= 0 ? si + 0.5 : si - 0.5);
                golden_ref[n_idx] = {ref_i16, ref_r16};
            end
        end

        send_config(5'd6, 10'h3FF, 1'b0); // FWD_INV = 0 (IFFT)
        capture_active = 1'b1;
        stream_frames(64, 2, 0);
        wait(captured_cnt >= 64);
        capture_active = 1'b0;
        #(CLK_PERIOD * 5);
        check_against_golden(64, 6, "TEST 3: Inverse FFT (FWD_INV=0) N=64", ok);

        // ---------------------------------------------------------------------
        // TEST 4: Corner-Case Extreme Values (-32768) & Unscaled Saturation
        // ---------------------------------------------------------------------
        $display("\n[TEST 4] Extreme Data (-32768) & Unscaled Saturation (SCALE_SCH=0, N=64)");
        apply_reset();
        cur_N = 64;
        cap_meta_errors = 0;
        captured_cnt = 0;
        for (i = 0; i < 64; i = i + 1) begin
            // Constant (-32768, -32768) to stress negation and saturation
            test_in[i] = {16'sh8000, 16'sh8000};
        end
        send_config(5'd6, 10'h000, 1'b1); // Unscaled -> guaranteed saturation on DC bin 0
        capture_active = 1'b1;
        stream_frames(64, 2, 0);
        wait(captured_cnt >= 64);
        capture_active = 1'b0;
        #(CLK_PERIOD * 5);
        begin
            reg signed [15:0] dc_r, dc_i;
            dc_r = captured[0][15:0];
            dc_i = captured[0][31:16];
            $display("  [INFO] Unscaled DC bin[0] = (%0d, %0d) [expected saturated -32768,-32768], m_axis_status nonzero=%0d/%0d",
                     dc_r, dc_i, cnt_status_nonzero, cnt_status_valid);
            if (dc_r == -16'sd32768 && dc_i == -16'sd32768 && cap_meta_errors == 0 && cnt_status_nonzero > 0) begin
                $display("  [PASS] TEST 4: Extreme -32768 Saturation & Overflow Status Verified (status_nonzero=%0d/%0d)",
                         cnt_status_nonzero, cnt_status_valid);
                pass_cnt = pass_cnt + 1;
            end else begin
                $display("  [FAIL] TEST 4: Saturation/status mismatch! Got (%0d, %0d), status_nonzero=%0d",
                         dc_r, dc_i, cnt_status_nonzero);
                fail_cnt = fail_cnt + 1;
            end
        end

        // ---------------------------------------------------------------------
        // TEST 5: Event Flags (early tlast -> unexpected, missing tlast -> missing)
        // ---------------------------------------------------------------------
        $display("\n[TEST 5] Event Flags Verification (tlast_unexpected, tlast_missing, frame_started)");
        apply_reset();
        cur_N = 64;
        send_config(5'd6, 10'h3FF, 1'b1);
        for (i = 0; i < 64; i = i + 1) begin
            @(posedge aclk);
            #1;
            s_axis_data_tvalid = 1'b1;
            s_axis_data_tdata  = 32'h00001000;
            // Assert tlast early at i==10, and omit it at i==63!
            s_axis_data_tlast  = (i == 10);
            while (!s_axis_data_tready) @(posedge aclk);
        end
        @(posedge aclk);
        #1;
        s_axis_data_tvalid = 1'b0;
        s_axis_data_tlast  = 1'b0;
        #(CLK_PERIOD * 5);
        if (cnt_ev_frame_started == 1 && cnt_ev_tlast_unexpected == 1 && cnt_ev_tlast_missing == 1) begin
            $display("  [PASS] TEST 5: Events triggered as expected (started=%0d, unexpected=%0d, missing=%0d)",
                     cnt_ev_frame_started, cnt_ev_tlast_unexpected, cnt_ev_tlast_missing);
            pass_cnt = pass_cnt + 1;
        end else begin
            $display("  [FAIL] TEST 5: Event mismatch (started=%0d, unexpected=%0d, missing=%0d)",
                     cnt_ev_frame_started, cnt_ev_tlast_unexpected, cnt_ev_tlast_missing);
            fail_cnt = fail_cnt + 1;
        end

        // ---------------------------------------------------------------------
        // TEST 6: Dynamic cfg_nfft Switching WITHOUT Hardware Reset (N=256 -> N=64)
        // ---------------------------------------------------------------------
        $display("\n[TEST 6] Dynamic cfg_nfft Switching WITHOUT Reset (N=256 -> N=64)");
        apply_reset();
        // Phase A: Run N=256
        cur_N = 256;
        cap_meta_errors = 0;
        captured_cnt = 0;
        $readmemh("data/input_gaussian_256.hex", test_in);
        $readmemh("data/golden_gaussian_256.hex", golden_ref);
        send_config(5'd8, 10'h3FF, 1'b1);
        capture_active = 1'b1;
        stream_frames(256, 2, 0);
        wait(captured_cnt >= 256);
        capture_active = 1'b0;
        #(CLK_PERIOD * 5);
        $display("  [INFO] Phase A (N=256) completed before reset-less switch.");

        // Phase B: Switch to N=64 WITHOUT calling apply_reset()!
        cur_N = 64;
        cap_meta_errors = 0;
        captured_cnt = 0;
        $readmemh("data/input_gaussian_64.hex", test_in);
        $readmemh("data/golden_gaussian_64.hex", golden_ref);
        send_config(5'd6, 10'h3FF, 1'b1); // Reconfigure to N=64 dynamically
        capture_active = 1'b1;
        stream_frames(64, 3, 0); // Stream 3 frames to flush and observe output
        timeout_cnt = 0;
        while (captured_cnt < 64 && timeout_cnt < 500) begin
            @(posedge aclk);
            timeout_cnt = timeout_cnt + 1;
        end
        capture_active = 1'b0;
        #(CLK_PERIOD * 5);
        if (captured_cnt < 64) begin
            $display("  [FAIL] TEST 6: Timeout waiting for N=64 output after reset-less switch (captured=%0d/64)", captured_cnt);
            fail_cnt = fail_cnt + 1;
        end else begin
            check_against_golden(64, 5, "TEST 6: Reset-less N=256->64 Switch", ok);
        end

        // ---------------------------------------------------------------------
        // TEST 7: Mid-Frame Reset Recovery (N=64)
        // ---------------------------------------------------------------------
        $display("\n[TEST 7] Mid-Frame Reset Recovery (N=64 Gaussian)");
        apply_reset();
        send_config(5'd6, 10'h3FF, 1'b1);
        // Feed 20 junk samples then abruptly reset
        for (i = 0; i < 20; i = i + 1) begin
            @(posedge aclk);
            #1;
            s_axis_data_tvalid = 1'b1;
            s_axis_data_tdata  = 32'h7FFF8000;
            s_axis_data_tlast  = 1'b0;
        end
        apply_reset(); // Mid-frame reset!
        cur_N = 64;
        cap_meta_errors = 0;
        captured_cnt = 0;
        $readmemh("data/input_gaussian_64.hex", test_in);
        $readmemh("data/golden_gaussian_64.hex", golden_ref);
        send_config(5'd6, 10'h3FF, 1'b1);
        capture_active = 1'b1;
        stream_frames(64, 2, 0);
        wait(captured_cnt >= 64);
        capture_active = 1'b0;
        #(CLK_PERIOD * 5);
        check_against_golden(64, 5, "TEST 7: Mid-Frame Reset Recovery N=64", ok);

        // ---------------------------------------------------------------------
        // TEST 8: Mid-Frame Config Switching (send N=64 config during N=256 frame)
        //   Current N=256 frame must complete cleanly with 0 TLAST errors,
        //   then N=64 config applies at frame boundary and produces clean N=64 output!
        // ---------------------------------------------------------------------
        $display("\n[TEST 8] Mid-Frame Config Switching (N=256 -> N=64 queued mid-frame)");
        apply_reset();
        cur_N = 256;
        send_config(5'd8, 10'h3FF, 1'b1);
        $readmemh("data/input_gaussian_256.hex", test_in);
        // Send N=256 frame, injecting N=64 config on sample 100!
        for (i = 0; i < 256; i = i + 1) begin
            @(posedge aclk);
            #1;
            s_axis_data_tvalid = 1'b1;
            s_axis_data_tdata  = test_in[i];
            s_axis_data_tlast  = (i == 255);
            if (i == 100) begin
                s_axis_config_tvalid = 1'b1;
                s_axis_config_tdata  = {5'd6, 10'h3FF, 1'b1};
            end else begin
                s_axis_config_tvalid = 1'b0;
            end
            while (!s_axis_data_tready) @(posedge aclk);
        end
        @(posedge aclk);
        #1;
        s_axis_data_tvalid   = 1'b0;
        s_axis_data_tlast    = 1'b0;
        s_axis_config_tvalid = 1'b0;
        #(CLK_PERIOD * 2);

        // Now stream N=64 frames (no reset, no second config!) and verify exact N=64 output
        cur_N = 64;
        cap_meta_errors = 0;
        captured_cnt = 0;
        $readmemh("data/input_gaussian_64.hex", test_in);
        $readmemh("data/golden_gaussian_64.hex", golden_ref);
        capture_active = 1'b1;
        stream_frames(64, 2, 0);
        timeout_cnt = 0;
        while (captured_cnt < 64 && timeout_cnt < 500) begin
            @(posedge aclk);
            timeout_cnt = timeout_cnt + 1;
        end
        capture_active = 1'b0;
        #(CLK_PERIOD * 5);
        if (cnt_ev_tlast_unexpected == 0 && cnt_ev_tlast_missing == 0 && captured_cnt >= 64) begin
            check_against_golden(64, 5, "TEST 8: Mid-Frame Config Switch N=256->64", ok);
        end else begin
            $display("  [FAIL] TEST 8: Mid-frame switch error (unexp=%0d, miss=%0d, cap=%0d)",
                     cnt_ev_tlast_unexpected, cnt_ev_tlast_missing, captured_cnt);
            fail_cnt = fail_cnt + 1;
        end

        // ---------------------------------------------------------------------
        // TEST 9: Back-to-Back Per-Frame Overflow Isolation (No Cross-Frame Leakage)
        //   Stream 4 consecutive N=64 unscaled frames:
        //     Frame 0: quiet (1, 0)       -> status MUST be 0x00
        //     Frame 1: overflow (-32768)  -> status MUST be 0x01
        //     Frame 2: quiet (1, 0)       -> status MUST be 0x00
        //     Frame 3: dummy flush frame
        // ---------------------------------------------------------------------
        $display("\n[TEST 9] Back-to-Back Per-Frame Overflow Isolation (status=[0, 1, 0])");
        apply_reset();
        cur_N = 64;
        send_config(5'd6, 10'h000, 1'b1); // Unscaled
        for (k = 0; k < 4; k = k + 1) begin
            for (i = 0; i < 64; i = i + 1) begin
                @(posedge aclk);
                #1;
                s_axis_data_tvalid = 1'b1;
                s_axis_data_tdata  = (k == 1) ? {16'sh8000, 16'sh8000} : {16'sd0, 16'sd1};
                s_axis_data_tlast  = (i == 63);
                while (!s_axis_data_tready) @(posedge aclk);
            end
        end
        @(posedge aclk);
        #1;
        s_axis_data_tvalid = 1'b0;
        s_axis_data_tlast  = 1'b0;
        timeout_cnt = 0;
        while (cnt_status_valid < 3 && timeout_cnt < 500) begin
            @(posedge aclk);
            timeout_cnt = timeout_cnt + 1;
        end
        #(CLK_PERIOD * 5);
        $display("  [INFO] Back-to-back frame status sequence: [%02h, %02h, %02h] (total=%0d)",
                 status_hist[0], status_hist[1], status_hist[2], cnt_status_valid);
        if (cnt_status_valid >= 3 && status_hist[0] == 8'h00 && status_hist[1] == 8'h01 && status_hist[2] == 8'h00) begin
            $display("  [PASS] TEST 9: Per-Frame Overflow Isolation Verified (zero cross-frame leakage)");
            pass_cnt = pass_cnt + 1;
        end else begin
            $display("  [FAIL] TEST 9: Cross-frame overflow leakage! Expected [00, 01, 00], got [%02h, %02h, %02h]",
                     status_hist[0], status_hist[1], status_hist[2]);
            fail_cnt = fail_cnt + 1;
        end

        // =====================================================================
        // Summary
        // =====================================================================
        $display("\n=========================================================================");
        $display("  STRESS VERIFICATION SUMMARY: PASS=%0d, FAIL=%0d, PROTO_ERR=%0d, X_ERR=%0d",
                 pass_cnt, fail_cnt, proto_errors, x_errors);
        $display("=========================================================================\n");
        $finish;
    end

endmodule
