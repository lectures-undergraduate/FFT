`timescale 1ns / 1ps

// tb_axi_fft_matrix.sv
// Combinatorial Matrix RTL vs C Fixed-Point Verification:
//   - 38 cases covering Phase x Amp x Tone x Impulse x Constant x Random
//   - FFT & IFFT with adaptive scale_sch (0x3FF, 0x155, 0x003)
//   - ALL 9 dynamic N-to-N transitions (1024/256/64 -> 1024/256/64) WITHOUT reset
//   - FFT <-> IFFT direction flips WITHOUT reset
//   - Checks EVERY output sample for 0 LSB exact match, TUSER, TLAST, event errors!

module tb_axi_fft_matrix;
    reg         aclk = 0;
    reg         aresetn = 0;
    reg  [15:0] s_axis_config_tdata = 0;
    reg         s_axis_config_tvalid = 0;
    wire        s_axis_config_tready;

    reg  [31:0] s_axis_data_tdata = 0;
    reg         s_axis_data_tvalid = 0;
    wire        s_axis_data_tready;
    reg         s_axis_data_tlast = 0;

    wire [31:0] m_axis_data_tdata;
    wire [15:0] m_axis_data_tuser;
    wire        m_axis_data_tvalid;
    reg         m_axis_data_tready = 1;
    wire        m_axis_data_tlast;

    wire [7:0]  m_axis_status_tdata;
    wire        m_axis_status_tvalid;
    wire        event_frame_started;
    wire        event_tlast_unexpected;
    wire        event_tlast_missing;
    wire        event_data_in_channel_halt;

    axi_fft_top dut (
        .aclk(aclk), .aresetn(aresetn),
        .s_axis_config_tdata(s_axis_config_tdata),
        .s_axis_config_tvalid(s_axis_config_tvalid),
        .s_axis_config_tready(s_axis_config_tready),
        .s_axis_data_tdata(s_axis_data_tdata),
        .s_axis_data_tvalid(s_axis_data_tvalid),
        .s_axis_data_tready(s_axis_data_tready),
        .s_axis_data_tlast(s_axis_data_tlast),
        .m_axis_data_tdata(m_axis_data_tdata),
        .m_axis_data_tuser(m_axis_data_tuser),
        .m_axis_data_tvalid(m_axis_data_tvalid),
        .m_axis_data_tready(m_axis_data_tready),
        .m_axis_data_tlast(m_axis_data_tlast),
        .m_axis_status_tdata(m_axis_status_tdata),
        .m_axis_status_tvalid(m_axis_status_tvalid),
        .event_frame_started(event_frame_started),
        .event_tlast_unexpected(event_tlast_unexpected),
        .event_tlast_missing(event_tlast_missing),
        .event_data_in_channel_halt(event_data_in_channel_halt)
    );

    always #5 aclk = ~aclk;

    localparam MAX_SAMPLES = 40000;
    reg [31:0] all_in   [0:MAX_SAMPLES-1];
    reg [31:0] all_gold [0:MAX_SAMPLES-1];
    reg [31:0] cap_out  [0:1023];

    integer out_cnt;
    integer cur_n;
    integer event_errs;
    reg     cap_active;

    always @(posedge aclk) begin
        if (!aresetn) begin
            out_cnt <= 0;
            event_errs <= 0;
        end else begin
            if (event_tlast_unexpected || event_tlast_missing || event_data_in_channel_halt)
                event_errs <= event_errs + 1;
            if (cap_active && m_axis_data_tvalid && m_axis_data_tready) begin
                if (out_cnt < cur_n) begin
                    cap_out[out_cnt] <= m_axis_data_tdata;
                    if (m_axis_data_tuser !== out_cnt[15:0])
                        event_errs <= event_errs + 1;
                    if (m_axis_data_tlast !== (out_cnt == cur_n - 1))
                        event_errs <= event_errs + 1;
                end
                out_cnt <= out_cnt + 1;
            end
        end
    end

    task automatic send_config(input integer n, input integer inv, input integer sc);
        reg [4:0] ncode;
        begin
            ncode = (n == 1024) ? 5'd10 : (n == 256) ? 5'd8 : 5'd6;
            @(negedge aclk);
            s_axis_config_tdata  = {ncode, sc[9:0], (inv == 0) ? 1'b1 : 1'b0};
            s_axis_config_tvalid = 1'b1;
            @(posedge aclk);
            while (!s_axis_config_tready) @(posedge aclk);
            @(negedge aclk);
            s_axis_config_tvalid = 1'b0;
        end
    endtask

    task automatic send_frame(input integer offset, input integer n, input bit zero_flush);
        integer i;
        begin
            for (i = 0; i < n; i = i + 1) begin
                @(negedge aclk);
                s_axis_data_tdata  = zero_flush ? 32'd0 : all_in[offset + i];
                s_axis_data_tvalid = 1'b1;
                s_axis_data_tlast  = (i == n - 1);
                @(posedge aclk);
                while (!s_axis_data_tready) @(posedge aclk);
            end
            @(negedge aclk);
            s_axis_data_tvalid = 1'b0;
            s_axis_data_tlast  = 1'b0;
        end
    endtask

    integer fd, num_cases, c, n, inv, sc, rst_b;
    integer prev_n, prev_inv, prev_sc;
    reg     cfg_changed;
    string cname;
    integer base_off, i, max_d, dr, di, gr, gi, er, ei;
    integer pass_cnt, fail_cnt, total_pts;

    initial begin
        $readmemh("matrix_in.hex", all_in);
        $readmemh("matrix_gold.hex", all_gold);
        fd = $fopen("matrix_manifest.txt", "r");
        if (fd == 0) begin
            $display("[FATAL] cannot open matrix_manifest.txt");
            $finish;
        end
        void'($fscanf(fd, "%d", num_cases));

        pass_cnt = 0; fail_cnt = 0; total_pts = 0;
        base_off = 0;
        cap_active = 0;
        prev_n = -1; prev_inv = -1; prev_sc = -1;

        for (c = 0; c < num_cases; c = c + 1) begin
            void'($fscanf(fd, "%d %d %d %d %s", n, inv, sc, rst_b, cname));
            cfg_changed = (c == 0) || (n != prev_n) || (inv != prev_inv) || (sc != prev_sc);
            // If config is unchanged and no reset requested, reset cleanly between isolated flush-ended cases
            // (Group C tests ALL 16 reset-less config transitions without any reset!)
            if (rst_b || !cfg_changed) begin
                aresetn = 1'b0;
                cap_active = 1'b0;
                repeat (8) @(posedge aclk);
                aresetn = 1'b1;
                repeat (4) @(posedge aclk);
            end
            prev_n = n; prev_inv = inv; prev_sc = sc;

            cur_n = n;
            @(negedge aclk);
            out_cnt = 0;
            event_errs = 0;
            cap_active = 1'b1;

            send_config(n, inv, sc);
            // Send data frame + 1 flush frame (pushes output out of ping-pong bit_reverse_buffer)
            send_frame(base_off, n, 1'b0);
            send_frame(base_off, n, 1'b1);

            // Wait for full output frame
            begin : wait_out
                integer w;
                for (w = 0; w < 6000 && out_cnt < n; w = w + 1) @(posedge aclk);
            end
            repeat (4) @(posedge aclk);
            cap_active = 1'b0;

            max_d = 0;
            if (out_cnt < n) max_d = 99999;
            else begin
                for (i = 0; i < n; i = i + 1) begin
                    dr = $signed(cap_out[i][15:0]);
                    di = $signed(cap_out[i][31:16]);
                    gr = $signed(all_gold[base_off + i][15:0]);
                    gi = $signed(all_gold[base_off + i][31:16]);
                    er = dr - gr; if (er < 0) er = -er;
                    ei = di - gi; if (ei < 0) ei = -ei;
                    if (er > max_d) max_d = er;
                    if (ei > max_d) max_d = ei;
                end
            end
            total_pts = total_pts + n;
            if (max_d == 0 && event_errs == 0) begin
                pass_cnt = pass_cnt + 1;
                $display("  [PASS] %2d %-32s N=%4d %4s sc=0x%03X rst=%0d | max_diff=0 LSB | ev_err=0",
                         c, cname, n, inv ? "IFFT" : "FFT", sc, rst_b);
            end else begin
                fail_cnt = fail_cnt + 1;
                $display("  [FAIL] %2d %-32s N=%4d %4s sc=0x%03X rst=%0d | out=%0d/%0d max_diff=%0d LSB ev_err=%0d",
                         c, cname, n, inv ? "IFFT" : "FFT", sc, rst_b, out_cnt, n, max_d, event_errs);
            end
            base_off = base_off + n;
        end
        $fclose(fd);

        $display("=========================================================================");
        $display("  COMBINATORIAL MATRIX RTL SUMMARY: %0d/%0d PASS (FAIL=%0d, %0d pts)",
                 pass_cnt, num_cases, fail_cnt, total_pts);
        $display("=========================================================================");
        $finish;
    end
endmodule
