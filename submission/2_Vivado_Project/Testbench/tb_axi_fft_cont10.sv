`timescale 1ns / 1ps
// =====================================================================
// tb_axi_fft_cont10.sv
// Behavioral-simulation equivalent of the PS firmware CONT 10 / ICONT 10.
//
// What it proves (and the old main/stress TBs did not):
//   * 10 FFT frames streamed back-to-back, ZERO idle cycles between
//     input frames, and ALL 10 output frames captured and checked
//     (old TBs streamed 2-3 frames and checked only the first).
//   * Same for 10 IFFT frames.
//   * Per frame: TUSER = 0..1023 in order, TLAST only on sample 1023,
//     output bit-identical to output frame 0 (ping-pong bank reuse),
//     peak bin at an expected tone position.
//   * event_tlast_unexpected / event_tlast_missing /
//     event_data_in_channel_halt stay 0 for the whole run.
//
// One zero flush frame is streamed after the 10 data frames to push
// the last frame out of the ping-pong bit-reversal buffer (same reason
// the PS CONT sends flush frames). It is not counted as a data frame.
//
// No hex files needed: tones are generated in the TB, same formula as
// the PS firmware TONE command: amp = 0.88/num_k, x[n] = sum amp*cos().
//
// GUI demo: set this file as simulation top, Run Behavioral Simulation,
// Run All, read the Tcl Console table, then zoom the waveform to a
// frame boundary (see the signal list at the bottom of this file).
// =====================================================================
module tb_axi_fft_cont10;

    localparam int N        = 1024;
    localparam int FRAMES   = 10;
    localparam int CLK_PER  = 10;              // 100 MHz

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

    always #(CLK_PER/2) aclk = ~aclk;

    // ---------------- waveform-friendly status signals ----------------
    // Add these to the waveform in the GUI: they tell the whole story.
    integer frame_in_cnt;        // input data frames completed (TLAST seen)
    integer frame_out_cnt;       // output frames completed
    integer in_idle_gap_cycles;  // idle cycles between input data frames
    integer event_error_cnt;     // unexpected/missing TLAST + halt events
    integer total_errors;

    reg [31:0] in_frame  [0:N-1];
    reg [31:0] captured  [0:FRAMES-1][0:N-1];
    integer    out_idx;
    reg        capture_en;
    reg        in_frame_active;
    integer    gap_counting;

    // ---------------- output capture + protocol check ------------------
    always @(posedge aclk) begin
        if (!aresetn) begin
            out_idx         <= 0;
            frame_out_cnt   <= 0;
            event_error_cnt <= 0;
        end else begin
            if (event_tlast_unexpected || event_tlast_missing ||
                event_data_in_channel_halt)
                event_error_cnt <= event_error_cnt + 1;

            if (capture_en && m_axis_data_tvalid && m_axis_data_tready) begin
                if (frame_out_cnt < FRAMES) begin
                    captured[frame_out_cnt][out_idx] <= m_axis_data_tdata;
                    if (m_axis_data_tuser !== out_idx[15:0]) begin
                        $display("  [ERROR] frame %0d tuser exp %0d got %0d",
                                 frame_out_cnt, out_idx, m_axis_data_tuser);
                        total_errors = total_errors + 1;
                    end
                    if (m_axis_data_tlast !== (out_idx == N-1)) begin
                        $display("  [ERROR] frame %0d tlast wrong at idx %0d",
                                 frame_out_cnt, out_idx);
                        total_errors = total_errors + 1;
                    end
                end
                if (out_idx == N-1) begin
                    out_idx       <= 0;
                    frame_out_cnt <= frame_out_cnt + 1;
                end else begin
                    out_idx <= out_idx + 1;
                end
            end
        end
    end

    // ---------------- input idle-gap monitor ---------------------------
    // Counts cycles with no input handshake between data frames.
    // Back-to-back streaming must give in_idle_gap_cycles == 0.
    always @(posedge aclk) begin
        if (!aresetn) begin
            frame_in_cnt       <= 0;
            in_idle_gap_cycles <= 0;
            gap_counting       <= 0;
        end else if (s_axis_data_tvalid && s_axis_data_tready) begin
            if (gap_counting == 1) begin
                // first sample of next frame arrived; gap was counted below
                gap_counting <= 0;
            end
            if (s_axis_data_tlast) begin
                frame_in_cnt <= frame_in_cnt + 1;
                if (frame_in_cnt < FRAMES-1)
                    gap_counting <= 1;   // only between data frames
            end
        end else if (gap_counting == 1) begin
            in_idle_gap_cycles <= in_idle_gap_cycles + 1;
        end
    end

    // ---------------- stimulus helpers ---------------------------------
    task automatic send_config(input [15:0] cfg);
        begin
            @(negedge aclk);
            s_axis_config_tdata  = cfg;
            s_axis_config_tvalid = 1'b1;
            do @(posedge aclk); while (!s_axis_config_tready);
            @(negedge aclk);
            s_axis_config_tvalid = 1'b0;
            repeat (4) @(posedge aclk);
        end
    endtask

    // Stream one frame. tvalid stays high across the frame boundary,
    // so consecutive calls are truly back-to-back (0 idle cycles).
    task automatic stream_frame(input bit flush_zero);
        integer i;
        begin
            for (i = 0; i < N; i = i + 1) begin
                @(negedge aclk);
                s_axis_data_tvalid = 1'b1;
                s_axis_data_tdata  = flush_zero ? 32'd0 : in_frame[i];
                s_axis_data_tlast  = (i == N-1);
                do @(posedge aclk); while (!s_axis_data_tready);
            end
        end
    endtask

    task automatic stop_stream;
        begin
            @(negedge aclk);
            s_axis_data_tvalid = 1'b0;
            s_axis_data_tlast  = 1'b0;
            s_axis_data_tdata  = 32'd0;
        end
    endtask

    task automatic do_reset;
        begin
            capture_en           = 1'b0;
            aresetn              = 1'b0;
            s_axis_config_tvalid = 1'b0;
            s_axis_config_tdata  = 16'h0000;
            s_axis_data_tvalid   = 1'b0;
            s_axis_data_tdata    = 32'd0;
            s_axis_data_tlast    = 1'b0;
            m_axis_data_tready   = 1'b1;
            repeat (10) @(posedge aclk);
            @(negedge aclk);
            aresetn = 1'b1;
            repeat (5) @(posedge aclk);
        end
    endtask

    // FFT input: same tones as PS "TONE 20 100 300 500"
    task automatic gen_fft_tone_frame;
        integer n, j;
        real x;
        integer ks [0:3];
        begin
            ks[0] = 20; ks[1] = 100; ks[2] = 300; ks[3] = 500;
            for (n = 0; n < N; n = n + 1) begin
                x = 0.0;
                for (j = 0; j < 4; j = j + 1)
                    x = x + 0.22 * $cos(2.0*3.14159265358979*ks[j]*n/N);
                in_frame[n] = {16'd0, 16'($rtoi(x*32767.0))};
            end
        end
    endtask

    // IFFT input: same symmetric spikes as PS "ITONE 20 100 300 500"
    // spike = 16000/4 = 4000 at k and N-k, real only.
    task automatic gen_ifft_spike_frame;
        integer n, j;
        integer ks [0:3];
        begin
            ks[0] = 20; ks[1] = 100; ks[2] = 300; ks[3] = 500;
            for (n = 0; n < N; n = n + 1) in_frame[n] = 32'd0;
            for (j = 0; j < 4; j = j + 1) begin
                in_frame[ks[j]]     = {16'd0, 16'd4000};
                in_frame[N-ks[j]]   = {16'd0, 16'd4000};
            end
        end
    endtask

    // Check all 10 captured frames: identical to frame 0 + peak position.
    task automatic check_frames(input bit is_ifft, input string name);
        integer f, i, mism, peak_idx;
        reg signed [15:0] re, im;
        integer mag, peak_mag;
        begin
            $display("  frame | samples | identical to frame 0 | peak");
            for (f = 0; f < FRAMES; f = f + 1) begin
                mism = 0;
                peak_idx = 0; peak_mag = -1;
                for (i = 0; i < N; i = i + 1) begin
                    if (captured[f][i] !== captured[0][i]) mism = mism + 1;
                    re = captured[f][i][15:0];
                    im = captured[f][i][31:16];
                    mag = re*re + im*im;
                    if (mag > peak_mag) begin
                        peak_mag = mag;
                        peak_idx = i;
                    end
                end
                if (mism != 0) total_errors = total_errors + 1;
                $display("  %5d |  %4d   | %s (%0d mismatches) | idx %0d",
                         f, N, (mism == 0) ? "YES" : "NO ", mism, peak_idx);
                if (f == 0) begin
                    if (!is_ifft &&
                        !(peak_idx == 20 || peak_idx == 100 ||
                          peak_idx == 300 || peak_idx == 500 ||
                          peak_idx == N-20 || peak_idx == N-100 ||
                          peak_idx == N-300 || peak_idx == N-500)) begin
                        $display("  [ERROR] %s peak bin %0d not a tone/mirror bin",
                                 name, peak_idx);
                        total_errors = total_errors + 1;
                    end
                    if (is_ifft && peak_idx != 0) begin
                        $display("  [ERROR] %s peak sample %0d, expected 0",
                                 name, peak_idx);
                        total_errors = total_errors + 1;
                    end
                end
            end
        end
    endtask

    task automatic run_cont(input bit is_ifft, input string name);
        integer f, err_before;
        begin
            err_before = total_errors;
            $display("\n=========================================================");
            $display("  %s : %0d frames back-to-back (N=%0d)", name, FRAMES, N);
            $display("=========================================================");
            do_reset();
            if (is_ifft) begin
                gen_ifft_spike_frame();
                send_config(16'h5006);   // N=1024, scale 0x003, IFFT
            end else begin
                gen_fft_tone_frame();
                send_config(16'h57FF);   // N=1024, scale 0x3FF, FFT
            end
            capture_en = 1'b1;
            for (f = 0; f < FRAMES; f = f + 1)
                stream_frame(1'b0);      // 10 data frames, no idle gap
            stream_frame(1'b1);          // 1 zero flush frame
            stop_stream();

            wait (frame_out_cnt >= FRAMES);
            repeat (10) @(posedge aclk);
            capture_en = 1'b0;

            $display("  input data frames : %0d (+1 flush)", FRAMES);
            $display("  output frames     : %0d", frame_out_cnt);
            $display("  input idle gap    : %0d cycles (must be 0)",
                     in_idle_gap_cycles);
            $display("  event errors      : %0d (must be 0)", event_error_cnt);
            if (in_idle_gap_cycles != 0) total_errors = total_errors + 1;
            if (event_error_cnt != 0)    total_errors = total_errors + 1;
            if (frame_out_cnt != FRAMES) total_errors = total_errors + 1;

            check_frames(is_ifft, name);
            if (total_errors == err_before)
                $display("  [PASS] %s %0d/%0d frames", name, FRAMES, FRAMES);
            else
                $display("  [FAIL] %s", name);
        end
    endtask

    // Watchdog: 10+1 frames in + pipeline, far below this limit.
    initial begin
        #5000000;
        $display("[FAIL] TIMEOUT frame_in=%0d frame_out=%0d",
                 frame_in_cnt, frame_out_cnt);
        $finish;
    end

    initial begin
        total_errors = 0;
        capture_en   = 1'b0;
        $display("=========================================================");
        $display("  CONT 10 / ICONT 10 behavioral simulation");
        $display("  PS firmware equivalent, all output frames checked");
        $display("=========================================================");

        run_cont(1'b0, "CONT 10  (FFT)");
        run_cont(1'b1, "ICONT 10 (IFFT)");

        $display("\n=========================================================");
        if (total_errors == 0)
            $display("  >>> CONT 10 + ICONT 10 ALL PASS <<<");
        else
            $display("  >>> FAIL: %0d errors <<<", total_errors);
        $display("=========================================================");
        $finish;
    end

endmodule

// =====================================================================
// GUI waveform signal list (add these, in this order):
//   tb_axi_fft_cont10/frame_in_cnt        input frames done
//   tb_axi_fft_cont10/frame_out_cnt       output frames done
//   tb_axi_fft_cont10/in_idle_gap_cycles  must stay 0
//   tb_axi_fft_cont10/event_error_cnt     must stay 0
//   dut/s_axis_data_tvalid, dut/s_axis_data_tready, dut/s_axis_data_tlast
//   dut/m_axis_data_tvalid, dut/m_axis_data_tready, dut/m_axis_data_tlast
//   dut/m_axis_data_tuser                 0..1023 repeating per frame
//   dut/event_frame_started               1 pulse per input frame
// Zoom to an input TLAST: next frame's first sample is the very next
// clock (tvalid never drops) - that is the zero-bubble evidence.
// =====================================================================
