// fft_sim_custom.c
// Interactive front-end for the C fixed-point simulator.
// The evaluator chooses everything at run time. Each frame's signal
// is entered separately as absolute values (not step/change
// amounts): signal type tone / impulse / constant / random, with
// that frame's own k, phase, amplitude, position, value or seed.
// Each frame is generated and run through the fixed-point model
// separately. Files written in the current folder (c_model/):
//   custom_input.hex     frames*N input words
//   custom_golden.hex    frames*N fixed-model output words
//   custom_stageP.hex    frames*N words after Pair P
//   custom_config.txt    "N FRAMES INVERSE"
// And in ../../demo/ (relative, so submission/ can live anywhere):
//   custom_all_points.txt  every stage/frame/point, Ctrl+F searchable
// Build (in submission/1_High_Level_Simulator/c_model):
//   gcc -O2 -Iinclude src/fft_float_ref.c src/twiddle_gen.c
//       fft_r22sdf_fixed_stage.c fft_sim_custom.c -o fft_sim_custom.exe -lm
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <math.h>
#include <stdbool.h>
#include "fft_model.h"
void fft_r22sdf_fixed_simulate_stage_frame(const cplx16_t*, cplx16_t*, int,
                                           uint16_t, bool, const char*, int);

static void append_hex(const char *path, const cplx16_t *data, int n,
                       int first) {
    FILE *f = fopen(path, first ? "w" : "a");
    if (!f) { fprintf(stderr, "cannot write %s\n", path); exit(1); }
    for (int i = 0; i < n; i++) {
        uint32_t raw = ((uint32_t)(uint16_t)data[i].i << 16) |
                       (uint16_t)data[i].r;
        fprintf(f, "%08X\n", raw);
    }
    fclose(f);
}

static void append_section(const char *section, int frame,
                           const cplx16_t *data, int n, int first) {
    FILE *f = fopen("../../demo/custom_all_points.txt", first ? "w" : "a");
    if (!f) {
        fprintf(stderr, "cannot write ../../demo/custom_all_points.txt"
                        " - does the demo/ folder exist?\n");
        exit(1);
    }
    fprintf(f, "[%s] frame=%d\n", section, frame);
    for (int i = 0; i < n; i++) {
        uint32_t raw = ((uint32_t)(uint16_t)data[i].i << 16) |
                       (uint16_t)data[i].r;
        fprintf(f, "[%s] frame=%d idx=%d Re=%d Im=%d hex=%08X\n",
                section, frame, i, data[i].r, data[i].i, raw);
    }
    fclose(f);
}

static int16_t clamp16(long v) {
    if (v > 32767) return 32767;
    if (v < -32768) return -32768;
    return (int16_t)v;
}

static int read_line_trimmed(char *buf, size_t sz) {
    if (!fgets(buf, (int)sz, stdin)) return 0;
    size_t len = strlen(buf);
    while (len > 0 && (buf[len - 1] == '\n' || buf[len - 1] == '\r'))
        buf[--len] = '\0';
    return 1;
}

int main(int argc, char **argv) {
    int n, frames;
    bool inverse;
    // Per-frame absolute signal values, entered separately for each
    // frame by the evaluator (not deltas from the previous frame).
    int    frame_num_k[64];
    int    frame_ks[64][4];
    double frame_phase_deg[64];
    double frame_amp[64];
    int    frame_seed[64];
    int    frame_type[64];  // 0 tone, 1 impulse, 2 constant, 3 random
    (void)argc; (void)argv;

    char mode[16], line[256];
    printf("=========================================================\n");
    printf("  C fixed-point FFT simulator (custom signal)\n");
    printf("=========================================================\n");
    printf("FFT size N (1024 / 256 / 64) : ");
    if (!read_line_trimmed(line, sizeof(line)) || sscanf(line, "%d", &n) != 1) return 1;
    printf("Number of continuous frames  : ");
    if (!read_line_trimmed(line, sizeof(line)) || sscanf(line, "%d", &frames) != 1) return 1;
    printf("FFT or IFFT (fft / ifft)     : ");
    if (!read_line_trimmed(line, sizeof(line)) || sscanf(line, "%15s", mode) != 1) return 1;
    inverse = (strcmp(mode, "ifft") == 0 || strcmp(mode, "IFFT") == 0);
    if (!(n == 1024 || n == 256 || n == 64) || frames < 1 || frames > 64) {
        printf("N must be 1024/256/64, frames 1..64\n");
        return 1;
    }
    for (int fr = 0; fr < frames; fr++) {
        char type[16];
        printf("--- Frame %d ---\n", fr);
        printf("  Signal type (tone / impulse / constant / random) : ");
        if (!read_line_trimmed(line, sizeof(line))) return 1;
        if (sscanf(line, "%15s", type) != 1) strcpy(type, "tone");
        frame_seed[fr] = 0;
        frame_num_k[fr] = 0;
        frame_phase_deg[fr] = 0.0;
        frame_amp[fr] = 1.0;
        if (strcmp(type, "impulse") == 0) {
            frame_type[fr] = 1;
            printf("  Impulse position n0 (0..%d) : ", n - 1);
            if (!read_line_trimmed(line, sizeof(line)) || sscanf(line, "%d", &frame_ks[fr][0]) != 1) return 1;
            if (frame_ks[fr][0] < 0 || frame_ks[fr][0] >= n) {
                printf("position out of range\n"); return 1;
            }
            frame_num_k[fr] = 1;
        } else if (strcmp(type, "constant") == 0) {
            frame_type[fr] = 2;
            while (1) {
                printf("  Constant value (-0.999..0.999) : ");
                if (!read_line_trimmed(line, sizeof(line)) || sscanf(line, "%lf", &frame_amp[fr]) != 1) return 1;
                if (frame_amp[fr] >= -0.999 && frame_amp[fr] <= 0.999)
                    break;
                printf("  [invalid] constant must stay in Q1.15 range\n");
            }
        } else if (strcmp(type, "random") == 0) {
            frame_type[fr] = 3;
            printf("  Random Gaussian seed : ");
            if (!read_line_trimmed(line, sizeof(line)) || sscanf(line, "%d", &frame_seed[fr]) != 1) return 1;
            if (frame_seed[fr] == 0) frame_seed[fr] = 1;
        } else {
            frame_type[fr] = 0;
            printf("  Tone positions k (up to 4, space separated)\n");
            printf("    e.g. 20 100 300 500 : ");
            if (!read_line_trimmed(line, sizeof(line))) return 1;
            {
                char *tok = strtok(line, " \t\r\n");
                while (tok && frame_num_k[fr] < 4) {
                    frame_ks[fr][frame_num_k[fr]++] = atoi(tok);
                    tok = strtok(NULL, " \t\r\n");
                }
            }
            if (frame_num_k[fr] == 0) {
                printf("need at least one k for tone frame\n");
                return 1;
            }
            for (int j = 0; j < frame_num_k[fr]; j++)
                if (frame_ks[fr][j] < 0 || frame_ks[fr][j] >= n) {
                    printf("k=%d out of range for N=%d\n",
                           frame_ks[fr][j], n);
                    return 1;
                }
            printf("  Phase of this frame (degrees)      : ");
            if (!read_line_trimmed(line, sizeof(line)) || sscanf(line, "%lf", &frame_phase_deg[fr]) != 1) return 1;
            while (1) {
                printf("  Amplitude scale of this frame      : ");
                if (!read_line_trimmed(line, sizeof(line)) || sscanf(line, "%lf", &frame_amp[fr]) != 1) return 1;
                if (frame_amp[fr] > 0.0 && 0.88 * frame_amp[fr] <= 0.999)
                    break;
                printf("  [invalid] amplitude must be > 0 and <= %.3f"
                       " (0.88*amp must stay below 1.0 in Q1.15)\n",
                       0.999 / 0.88);
            }
        }
    }

    generate_twiddles();
    cplx16_t *in  = malloc(n * sizeof(cplx16_t));
    cplx16_t *out = malloc(n * sizeof(cplx16_t));
    cplx_double_t *f_in  = malloc(n * sizeof(cplx_double_t));
    cplx_double_t *f_out = malloc(n * sizeof(cplx_double_t));
    int has_const = 0, has_rand = 0;
    for (int fr = 0; fr < frames; fr++) {
        if (frame_type[fr] == 2) has_const = 1;
        if (frame_type[fr] == 3) has_rand  = 1;
    }
    uint16_t scale_sch;
    double div_s;
    if (!inverse) {
        scale_sch = 0x3FF; div_s = (double)n;
    } else if (has_const) {
        scale_sch = 0x3FF; div_s = (double)n;          // 1/N full scale (prevents DC IFFT overflow)
    } else if (has_rand) {
        scale_sch = 0x155; div_s = sqrt((double)n);    // 1/sqrt(N) unitary scale (prevents Gaussian IFFT overflow)
    } else {
        scale_sch = 0x003; div_s = 4.0;                // 1/4 scale for sparse tone/impulse IFFT
    }
    {
        FILE *mf = fopen("../../demo/custom_all_points.txt", "w");
        if (mf) {
            fprintf(mf, "# META N=%d frames=%d mode=%s scale_sch=0x%03X div=%.6f\n",
                    n, frames, inverse ? "ifft" : "fft", (unsigned)scale_sch, div_s);
            fclose(mf);
        }
    }
    double worst_mse = -999.0;
    int peak_idx = 0;

    for (int fr = 0; fr < frames; fr++) {
        int num_k = frame_num_k[fr];
        int *ks = frame_ks[fr];
        double phase = frame_phase_deg[fr] * M_PI / 180.0;
        double amp_scale = frame_amp[fr];
        // xorshift32: same PRNG as the board firmware, so a seed
        // reproduces the identical random frame on both sides.
        static uint32_t xs_state;
        if (frame_seed[fr] != 0) xs_state = (uint32_t)frame_seed[fr];

        if (frame_type[fr] == 1) {          // impulse at n0
            for (int i = 0; i < n; i++) {
                double v = (i == ks[0]) ? 0.999 : 0.0;
                f_in[i].r = v; f_in[i].i = 0.0;
                in[i].r = clamp16(llround(v * 32767.0));
                in[i].i = 0;
            }
        } else if (frame_type[fr] == 2) {   // constant (DC)
            for (int i = 0; i < n; i++) {
                f_in[i].r = amp_scale; f_in[i].i = 0.0;
                in[i].r = clamp16(llround(amp_scale * 32767.0));
                in[i].i = 0;
            }
        } else if (frame_type[fr] == 3) {   // random Gaussian
            double sigma = 0.2;
            for (int i = 0; i < n; i++) {
                xs_state ^= xs_state << 13; xs_state ^= xs_state >> 17;
                xs_state ^= xs_state << 5;
                double u1 = (double)(xs_state >> 8) / 16777216.0;
                u1 = u1 * 0.999999 + 0.0000005;
                xs_state ^= xs_state << 13; xs_state ^= xs_state >> 17;
                xs_state ^= xs_state << 5;
                double u2 = (double)(xs_state >> 8) / 16777216.0;
                double radius = sigma * sqrt(-2.0 * log(u1));
                double theta = 2.0 * M_PI * u2;
                f_in[i].r = radius * cos(theta);
                f_in[i].i = radius * sin(theta);
                long vr = llround(f_in[i].r * 32767.0);
                long vi = llround(f_in[i].i * 32767.0);
                in[i].r = clamp16(vr);
                in[i].i = clamp16(vi);
            }
        } else if (!inverse) {
            double amp = 0.88 / num_k * amp_scale;
            for (int i = 0; i < n; i++) {
                double v = 0.0;
                for (int j = 0; j < num_k; j++) {
                    int k = ks[j];
                    v += amp * cos(2.0 * M_PI * k * i / n + phase);
                }
                f_in[i].r = v; f_in[i].i = 0.0;
                in[i].r = clamp16(llround(v * 32767.0));
                in[i].i = 0;
            }
        } else {
            for (int i = 0; i < n; i++) {
                in[i].r = 0; in[i].i = 0;
                f_in[i].r = 0.0; f_in[i].i = 0.0;
            }
            double spike = 16000.0 / num_k * amp_scale;
            for (int j = 0; j < num_k; j++) {
                int k = ks[j];
                // Phase step rotates the spike; the mirror bin gets
                // the conjugate so the time signal stays real.
                double sr = spike * cos(phase), si = spike * sin(phase);
                int m = (n - k) % n;
                in[k].r = clamp16(in[k].r + llround(sr));
                in[k].i = clamp16(in[k].i + llround(si));
                f_in[k].r += sr / 32768.0; f_in[k].i += si / 32768.0;
                if (m != k) {
                    in[m].r = clamp16(in[m].r + llround(sr));
                    in[m].i = clamp16(in[m].i - llround(si));
                    f_in[m].r += sr / 32768.0;
                    f_in[m].i -= si / 32768.0;
                }
            }
        }

        append_section("input", fr, in, n, 0);
        fft_r22sdf_fixed_simulate_stage_frame(in, out, n, scale_sch,
                                              inverse, "custom_stage", fr);
        append_section("output", fr, out, n, 0);
        append_hex("custom_input.hex", in, n, fr == 0);
        append_hex("custom_golden.hex", out, n, fr == 0);

        fft_float_reference(f_in, f_out, n, inverse);
        double sum_sig = 0.0, sum_err = 0.0;
        long long peak_mag = -1;
        for (int i = 0; i < n; i++) {
            double rr = inverse ? f_out[i].r * n / div_s * 32768.0
                                : f_out[i].r / div_s * 32768.0;
            double ri = inverse ? f_out[i].i * n / div_s * 32768.0
                                : f_out[i].i / div_s * 32768.0;
            sum_sig += rr * rr + ri * ri;
            sum_err += (out[i].r - rr) * (out[i].r - rr) +
                       (out[i].i - ri) * (out[i].i - ri);
            long long mag = (long long)out[i].r * out[i].r +
                            (long long)out[i].i * out[i].i;
            if (mag > peak_mag) { peak_mag = mag; peak_idx = i; }
        }
        double mse_db = (sum_sig > 0.0 && sum_err > 0.0)
                            ? 10.0 * log10(sum_err / sum_sig) : -999.0;
        if (mse_db > worst_mse) worst_mse = mse_db;
        printf("  frame %d: peak idx=%d (Re,Im)=(%d,%d) MSE=%.2f dB\n",
               fr, peak_idx, out[peak_idx].r, out[peak_idx].i, mse_db);
    }

    FILE *cfg = fopen("custom_config.txt", "w");
    if (!cfg) { fprintf(stderr, "cannot write custom_config.txt\n"); return 1; }
    fprintf(cfg, "%d %d %d %u\n", n, frames, inverse ? 1 : 0, (unsigned)scale_sch);
    fclose(cfg);

    printf("=========================================================\n");
    printf("  N=%d frames=%d %s scale_sch=0x%03X (div=%.0f)\n",
           n, frames, inverse ? "IFFT" : "FFT", (unsigned)scale_sch, div_s);
    printf("  worst MSE vs float reference = %.2f dB (target <= -40)\n",
           worst_mse);
    printf("  wrote custom_input/golden/stage*.hex, custom_config.txt,\n");
    printf("        ../../demo/custom_all_points.txt (every stage/frame/point)\n");
    printf("  next: Vivado Relaunch Simulation, Run All\n");
    printf("=========================================================\n");
    return 0;
}
