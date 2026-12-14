#include <stdio.h>
#include <stdlib.h>
#include <stdint.h>
#include <string.h>
#include <ctype.h>
#include <math.h>

#include "xil_types.h"
#include "xil_cache.h"
#include "xil_io.h"
#include "xil_printf.h"
#include "xparameters.h"
#include "xiltimer.h"
#include "sleep.h"

extern char inbyte(void);
extern void outbyte(char c);

// Base addresses (Vitis 2025.2 SDT compatible)
#ifdef XPAR_XAXIDMA_0_BASEADDR
#define DMA_BASEADDR  XPAR_XAXIDMA_0_BASEADDR
#else
#define DMA_BASEADDR  0x40400000U
#endif

#ifdef XPAR_XGPIO_0_BASEADDR
#define GPIO_BASEADDR XPAR_XGPIO_0_BASEADDR
#else
#define GPIO_BASEADDR 0x41200000U
#endif

// AXI GPIO Register Offsets
#define GPIO_CH1_DATA 0x00U
#define GPIO_CH1_TRI  0x04U
#define GPIO_CH2_DATA 0x08U
#define GPIO_CH2_TRI  0x0CU

// PG021 AXI DMA v7.1 Scatter-Gather Register Offsets
#define DMA_MM2S_DMACR     0x00U
#define DMA_MM2S_DMASR     0x04U
#define DMA_MM2S_CURDESC   0x08U
#define DMA_MM2S_TAILDESC  0x10U
#define DMA_S2MM_DMACR     0x30U
#define DMA_S2MM_DMASR     0x34U
#define DMA_S2MM_CURDESC   0x38U
#define DMA_S2MM_TAILDESC  0x40U

#define DMACR_RS           0x00000001U
#define DMACR_RESET        0x00000004U
#define DMASR_HALTED       0x00000001U
#define DMASR_IDLE         0x00000002U
#define DMASR_SGINCLD      0x00000008U
#define DMASR_ERR_MASK     0x00004770U

#define BD_CTRL_TXSOF      (1U << 27)
#define BD_CTRL_TXEOF      (1U << 26)
#define BD_CTRL_LEN_MASK   0x007FFFFFU   // c_sg_length_width = 23 (up to 8 MB/BD)
#define BD_STS_CMPLT       (1U << 31)
#define BD_STS_ERR_MASK    0x70000000U

// 64-byte aligned PG021 Scatter-Gather Buffer Descriptor (32-bit Zynq-7000)
typedef struct {
    uint32_t nxtdesc;          // 0x00: Next Descriptor Pointer (64B aligned)
    uint32_t nxtdesc_msb;      // 0x04: Upper 32 bits (0)
    uint32_t buffer_addr;      // 0x08: Data Buffer Physical Address
    uint32_t buffer_addr_msb;  // 0x0C: Upper 32 bits (0)
    uint32_t reserved0;        // 0x10
    uint32_t reserved1;        // 0x14
    uint32_t control;          // 0x18: [27]=TXSOF, [26]=TXEOF, [22:0]=Bytes
    uint32_t status;           // 0x1C: [31]=Cmplt, [30:28]=Err, [22:0]=Xferred
    uint32_t app[5];           // 0x20..0x30: APP0..APP4
    uint32_t pad[3];           // 0x34..0x3C: Pad to 64 bytes
} sg_bd_t;

_Static_assert(sizeof(sg_bd_t) == 64, "PG021 SG BD must be exactly 64 bytes");

#define MAX_N             1024
#define CUSTOM_MAX_FRAMES 16
#define SG_MAX_FRAMES     100

typedef struct {
    int16_t r;
    int16_t i;
} cplx16_t;

static cplx16_t tx_buf[MAX_N]                           __attribute__((aligned(64)));
static cplx16_t flush_buf[MAX_N]                        __attribute__((aligned(64)));
static cplx16_t rx_buf[MAX_N]                           __attribute__((aligned(64)));
static cplx16_t custom_tx[(CUSTOM_MAX_FRAMES + 1) * MAX_N] __attribute__((aligned(64)));
static cplx16_t sg_rx_buf[SG_MAX_FRAMES * MAX_N]        __attribute__((aligned(64)));

static sg_bd_t  sg_mm2s_bds[SG_MAX_FRAMES + 1]          __attribute__((aligned(64)));
static sg_bd_t  sg_s2mm_bds[SG_MAX_FRAMES]              __attribute__((aligned(64)));

static double   ref_r[MAX_N];
static double   ref_i[MAX_N];

static int     active_n = 1024;
static uint8_t active_nfft_code = 10;
static uint32_t last_mm2s_sr = 0;
static uint32_t last_s2mm_sr = 0;

// =========================================================================
// Clock detection from Zynq SLCR registers (PS_CLK = 33.333 MHz on Zybo Z7)
//   XTime (ARM Global Timer) is clocked by CPU_3x2x = CPU_6x4x / 2.
//   FCLK0 (PL fabric clock driving axi_fft_0) = PLL / DIVISOR0 / DIVISOR1.
// =========================================================================
static double g_cpu_hz   = 666666666.7;
static double g_gt_hz    = 333333333.3;
static double g_fclk0_hz = 100000000.0;

static void detect_clocks(void) {
    const double ps_clk = 33333333.3;
    double arm_pll = ps_clk * (double)((Xil_In32(0xF8000100) >> 12) & 0x7F);
    double ddr_pll = ps_clk * (double)((Xil_In32(0xF8000104) >> 12) & 0x7F);
    double io_pll  = ps_clk * (double)((Xil_In32(0xF8000108) >> 12) & 0x7F);

    u32 arm_clk = Xil_In32(0xF8000120);
    u32 a_src   = (arm_clk >> 4) & 0x3;           // 0/1: ARM PLL, 2: DDR PLL, 3: IO PLL
    u32 a_div   = (arm_clk >> 8) & 0x3F;
    double a_pll = (a_src == 2) ? ddr_pll : (a_src == 3) ? io_pll : arm_pll;
    if (a_div) { g_cpu_hz = a_pll / (double)a_div; g_gt_hz = g_cpu_hz / 2.0; }

    u32 f0     = Xil_In32(0xF8000170);
    u32 f_src  = (f0 >> 4) & 0x3;                 // 0/1: IO PLL, 2: ARM PLL, 3: DDR PLL
    u32 f_div0 = (f0 >> 8) & 0x3F;
    u32 f_div1 = (f0 >> 20) & 0x3F;
    double f_pll = (f_src == 2) ? arm_pll : (f_src == 3) ? ddr_pll : io_pll;
    if (f_div0 && f_div1) g_fclk0_hz = f_pll / (double)f_div0 / (double)f_div1;
}

static inline double ticks_to_us(XTime t0, XTime t1) {
    return 1.0e6 * (double)(t1 - t0) / g_gt_hz;
}

static inline double core_us(int n) {   // Ideal core streaming time: 1 sample / FCLK0 cycle
    return 1.0e6 * (double)n / g_fclk0_hz;
}

// =========================================================================
// Fast O(N log N) Floating-Point Reference FFT / IFFT (scaled by div_scale)
// =========================================================================
static void compute_ref_fft_scaled(const cplx16_t *in, int n, int fwd_inv, double div_scale, double *out_r, double *out_i) {
    const double pi = 3.14159265358979323846;
    int log2n = 0;
    for (int t = n; t > 1; t >>= 1) log2n++;

    for (int i = 0; i < n; i++) {
        int rev = 0;
        for (int b = 0; b < log2n; b++) {
            if (i & (1 << b)) rev |= (1 << (log2n - 1 - b));
        }
        out_r[rev] = (double)in[i].r;
        out_i[rev] = (double)in[i].i;
    }

    double sign = fwd_inv ? -1.0 : 1.0;
    for (int len = 2; len <= n; len <<= 1) {
        double ang = sign * 2.0 * pi / (double)len;
        double wlen_r = cos(ang);
        double wlen_i = sin(ang);
        for (int i = 0; i < n; i += len) {
            double wr = 1.0, wi = 0.0;
            int half = len >> 1;
            for (int j = 0; j < half; j++) {
                double ur = out_r[i + j];
                double ui = out_i[i + j];
                double vr = out_r[i + j + half] * wr - out_i[i + j + half] * wi;
                double vi = out_r[i + j + half] * wi + out_i[i + j + half] * wr;
                out_r[i + j]        = ur + vr;
                out_i[i + j]        = ui + vi;
                out_r[i + j + half] = ur - vr;
                out_i[i + j + half] = ui - vi;
                double nwr = wr * wlen_r - wi * wlen_i;
                wi = wr * wlen_i + wi * wlen_r;
                wr = nwr;
            }
        }
    }

    for (int i = 0; i < n; i++) {
        out_r[i] /= div_scale;
        out_i[i] /= div_scale;
    }
}

static void compute_ref_fft(const cplx16_t *in, int n, int fwd_inv, double *out_r, double *out_i) {
    compute_ref_fft_scaled(in, n, fwd_inv, (double)n, out_r, out_i);
}

// =========================================================================
// Direct PG021 AXI DMA Reset + Hardware FFT Soft Reset & Config via GPIO
// =========================================================================
static int dma_sg_reset(void) {
    Xil_Out32(DMA_BASEADDR + DMA_MM2S_DMACR, DMACR_RESET);
    int to = 200000;
    while ((Xil_In32(DMA_BASEADDR + DMA_MM2S_DMACR) & DMACR_RESET) && --to > 0) {}
    return (to > 0) ? XST_SUCCESS : XST_FAILURE;
}

static void fft_reset_and_config(uint8_t nfft_code, uint16_t scale_sch, uint8_t fwd_inv) {
    uint16_t cfg_word = ((uint16_t)(nfft_code & 0x1F) << 11) |
                        ((uint16_t)(scale_sch & 0x3FF) << 1) |
                        (uint16_t)(fwd_inv & 0x1);

    // Assert FFT soft reset (GPIO2[1])
    Xil_Out32(GPIO_BASEADDR + GPIO_CH2_DATA, 0x2U);
    usleep(10);
    Xil_Out32(GPIO_BASEADDR + GPIO_CH2_DATA, 0x0U);
    usleep(10);

    // Reset AXI DMA SG engine
    dma_sg_reset();

    // Latch FFT config word (GPIO1 -> s_axis_config_tdata, GPIO2[0] -> tvalid)
    Xil_Out32(GPIO_BASEADDR + GPIO_CH1_DATA, (uint32_t)cfg_word);
    Xil_Out32(GPIO_BASEADDR + GPIO_CH2_DATA, 0x1U);
    usleep(2);
    Xil_Out32(GPIO_BASEADDR + GPIO_CH2_DATA, 0x0U);
    usleep(2);
}

// =========================================================================
// Autonomous Scatter-Gather AXI DMA Engine (1..SG_MAX_FRAMES in ONE chain)
//   - MM2S BD ring: `frames` data BDs + 1 trailing zero-flush BD (each SOF+EOF)
//   - S2MM BD ring: `frames` output BDs (hardware advances seamlessly, ~5 cyc gap)
//   - Zero CPU polling between frames!
//   - If `tx_same_frame != 0`, all `frames` MM2S BDs gather from `tx_base` (zero-copy).
//     Otherwise, MM2S BD `f` reads `&tx_base[f * n]`.
// =========================================================================
static int run_fft_sg_chain(int n, int frames,
                            const cplx16_t *tx_base, int tx_same_frame,
                            const cplx16_t *flush_frame,
                            cplx16_t *rx_contiguous,
                            double *elapsed_us) {
    if (frames < 1 || frames > SG_MAX_FRAMES) return XST_FAILURE;
    uint32_t frame_bytes = (uint32_t)(n * (int)sizeof(cplx16_t));
    uint32_t rx_total_bytes = (uint32_t)frames * frame_bytes;
    XTime t0, t1;

    // 1. Prepare RX buffer & flush TX/RX data caches so DDR3 is coherent
    memset(rx_contiguous, 0, rx_total_bytes);
    if (tx_same_frame) {
        Xil_DCacheFlushRange((UINTPTR)tx_base, frame_bytes);
    } else {
        Xil_DCacheFlushRange((UINTPTR)tx_base, (uint32_t)frames * frame_bytes);
    }
    Xil_DCacheFlushRange((UINTPTR)flush_frame, frame_bytes);
    Xil_DCacheFlushRange((UINTPTR)rx_contiguous, rx_total_bytes);

    // 2. Build MM2S BD ring: frames data BDs + 1 flush BD (TXSOF|TXEOF per frame)
    int total_mm2s = frames + 1;
    memset(sg_mm2s_bds, 0, (size_t)total_mm2s * sizeof(sg_bd_t));
    for (int f = 0; f < total_mm2s; f++) {
        sg_bd_t *nxt = (f == total_mm2s - 1) ? &sg_mm2s_bds[0] : &sg_mm2s_bds[f + 1];
        const cplx16_t *src;
        if (f < frames) {
            src = tx_same_frame ? tx_base : &tx_base[f * n];
        } else {
            src = flush_frame;
        }
        sg_mm2s_bds[f].nxtdesc     = (uint32_t)(UINTPTR)nxt;
        sg_mm2s_bds[f].buffer_addr = (uint32_t)(UINTPTR)src;
        sg_mm2s_bds[f].control     = BD_CTRL_TXSOF | BD_CTRL_TXEOF | (frame_bytes & BD_CTRL_LEN_MASK);
        sg_mm2s_bds[f].status      = 0U;
    }

    // 3. Build S2MM BD ring: frames output BDs
    memset(sg_s2mm_bds, 0, (size_t)frames * sizeof(sg_bd_t));
    for (int f = 0; f < frames; f++) {
        sg_bd_t *nxt = (f == frames - 1) ? &sg_s2mm_bds[0] : &sg_s2mm_bds[f + 1];
        sg_s2mm_bds[f].nxtdesc     = (uint32_t)(UINTPTR)nxt;
        sg_s2mm_bds[f].buffer_addr = (uint32_t)(UINTPTR)&rx_contiguous[f * n];
        sg_s2mm_bds[f].control     = (frame_bytes & BD_CTRL_LEN_MASK);
        sg_s2mm_bds[f].status      = 0U;
    }

    // Flush both BD rings to DDR3 before arming AXI DMA SG fetchers
    Xil_DCacheFlushRange((UINTPTR)sg_mm2s_bds, (uint32_t)total_mm2s * sizeof(sg_bd_t));
    Xil_DCacheFlushRange((UINTPTR)sg_s2mm_bds, (uint32_t)frames * sizeof(sg_bd_t));

    // 4. Arm S2MM first (CURDESC -> RS=1 -> TAILDESC)
    Xil_Out32(DMA_BASEADDR + DMA_S2MM_CURDESC,  (uint32_t)(UINTPTR)&sg_s2mm_bds[0]);
    Xil_Out32(DMA_BASEADDR + DMA_S2MM_DMACR,    DMACR_RS);
    Xil_Out32(DMA_BASEADDR + DMA_S2MM_TAILDESC, (uint32_t)(UINTPTR)&sg_s2mm_bds[frames - 1]);

    // 5. Arm MM2S (CURDESC -> RS=1 -> Start Timer -> TAILDESC)
    Xil_Out32(DMA_BASEADDR + DMA_MM2S_CURDESC,  (uint32_t)(UINTPTR)&sg_mm2s_bds[0]);
    Xil_Out32(DMA_BASEADDR + DMA_MM2S_DMACR,    DMACR_RS);
    XTime_GetTime(&t0);
    Xil_Out32(DMA_BASEADDR + DMA_MM2S_TAILDESC, (uint32_t)(UINTPTR)&sg_mm2s_bds[total_mm2s - 1]);

    // 6. Wait for both S2MM and MM2S SG chains to reach Idle (autonomous hardware transfer)
    uint32_t s2mm_sr = 0, mm2s_sr = 0;
    int to = 20000000;
    while (--to > 0) {
        s2mm_sr = Xil_In32(DMA_BASEADDR + DMA_S2MM_DMASR);
        mm2s_sr = Xil_In32(DMA_BASEADDR + DMA_MM2S_DMASR);
        if ((s2mm_sr & DMASR_ERR_MASK) || (mm2s_sr & DMASR_ERR_MASK)) {
            last_mm2s_sr = mm2s_sr;
            last_s2mm_sr = s2mm_sr;
            return XST_FAILURE;
        }
        if ((s2mm_sr & DMASR_IDLE) && (mm2s_sr & DMASR_IDLE)) {
            break;
        }
    }
    XTime_GetTime(&t1);
    last_mm2s_sr = mm2s_sr;
    last_s2mm_sr = s2mm_sr;
    if (to == 0) return XST_FAILURE;

    // 7. Invalidate D-cache for S2MM BD statuses & received FFT output frames
    Xil_DCacheInvalidateRange((UINTPTR)sg_s2mm_bds, (uint32_t)frames * sizeof(sg_bd_t));
    Xil_DCacheInvalidateRange((UINTPTR)rx_contiguous, rx_total_bytes);

    for (int f = 0; f < frames; f++) {
        uint32_t st = sg_s2mm_bds[f].status;
        if (!(st & BD_STS_CMPLT) || (st & BD_STS_ERR_MASK) ||
            ((st & BD_CTRL_LEN_MASK) != frame_bytes)) {
            return XST_FAILURE;
        }
    }

    if (elapsed_us) {
        *elapsed_us = ticks_to_us(t0, t1);
    }
    return XST_SUCCESS;
}

static int run_fft_dma_2frame(int n, cplx16_t *data_frame, cplx16_t *flush_frame, cplx16_t *out_frame, double *elapsed_us) {
    return run_fft_sg_chain(n, 1, data_frame, 1, flush_frame, out_frame, elapsed_us);
}

static void gen_scenario(int sc, int n, cplx16_t *buf) {
    const double pi = 3.14159265358979323846;
    memset(buf, 0, n * sizeof(cplx16_t));
    if (sc == 0) {
        buf[0].r = 32734; buf[0].i = 0;
    } else if (sc == 1) {
        for (int i = 0; i < n; i++) { buf[i].r = 24575; buf[i].i = 0; }
    } else if (sc == 2) {
        int k1 = (12 * n / 1024);  if (k1 < 1) k1 = 1;
        int k2 = (35 * n / 1024);  if (k2 <= k1) k2 = k1 + 2;
        int k3 = (88 * n / 1024);  if (k3 <= k2) k3 = k2 + 4;
        int k4 = (150 * n / 1024); if (k4 <= k3) k4 = k3 + 6;
        for (int i = 0; i < n; i++) {
            double v = 0.22 * cos(2.0 * pi * k1 * i / n) +
                       0.22 * cos(2.0 * pi * k2 * i / n) +
                       0.22 * cos(2.0 * pi * k3 * i / n) +
                       0.22 * cos(2.0 * pi * k4 * i / n);
            buf[i].r = (int16_t)llround(v * 32767.0);
            buf[i].i = 0;
        }
    } else if (sc == 3) {
        srand(42);
        for (int i = 0; i < n; i++) {
            double u1 = ((double)rand() + 1.0) / ((double)RAND_MAX + 2.0);
            double u2 = ((double)rand() + 1.0) / ((double)RAND_MAX + 2.0);
            double r  = 0.2 * sqrt(-2.0 * log(u1));
            double th = 2.0 * pi * u2;
            buf[i].r = (int16_t)llround(r * cos(th) * 32767.0);
            buf[i].i = (int16_t)llround(r * sin(th) * 32767.0);
        }
    } else if (sc == 4) {
        buf[5].r  = 16384; buf[5].i  = 0;
        buf[19].r = 0;     buf[19].i = 8192;
    }
}

static double calc_mse_and_peak(const cplx16_t *rx, const double *rr, const double *ri, int n, int *peak_bin, double *max_lsb_err) {
    double sum_sig = 0.0, sum_err = 0.0, max_mag = -1.0, max_e = 0.0;
    int pk = 0;
    for (int k = 0; k < n; k++) {
        double dr = (double)rx[k].r;
        double di = (double)rx[k].i;
        double er = dr - rr[k];
        double ei = di - ri[k];
        double em = sqrt(er * er + ei * ei);
        if (em > max_e) max_e = em;
        sum_err += er * er + ei * ei;
        sum_sig += rr[k] * rr[k] + ri[k] * ri[k];
        double mag = dr * dr + di * di;
        if (mag > max_mag) { max_mag = mag; pk = k; }
    }
    if (peak_bin) *peak_bin = pk;
    if (max_lsb_err) *max_lsb_err = max_e;
    return (sum_sig > 1e-12 && sum_err > 1e-12) ? 10.0 * log10(sum_err / sum_sig) : -99.99;
}

static void run_and_verify(const char *name, uint8_t nfft_code, int n, uint8_t fwd_inv, int sc) {
    double elapsed_us = 0.0, max_err = 0.0;
    int peak_bin = 0;
    gen_scenario(sc, n, tx_buf);
    memset(flush_buf, 0, n * sizeof(cplx16_t));

    fft_reset_and_config(nfft_code, 0x3FF, fwd_inv);
    int st = run_fft_dma_2frame(n, tx_buf, flush_buf, rx_buf, &elapsed_us);
    if (st != XST_SUCCESS) {
        printf("  [FAIL] %-28s | SG DMA ERROR (MM2S=0x%08X S2MM=0x%08X)\r\n",
               name, (unsigned)last_mm2s_sr, (unsigned)last_s2mm_sr);
        return;
    }

    compute_ref_fft(tx_buf, n, fwd_inv, ref_r, ref_i);
    double mse_db = calc_mse_and_peak(rx_buf, ref_r, ref_i, n, &peak_bin, &max_err);
    const char *verdict = (mse_db <= -40.0) ? "PASS" : "FAIL";

    printf("  [%s] %-28s | N=%4d | Peak=%4d | MSE=%7.2f dB | SG_DMA=%6.2f us | Core=%5.2f us\r\n",
           verdict, name, n, peak_bin, mse_db, elapsed_us, core_us(n));
}

static void print_time_legend(void) {
    printf("  Clocks (SLCR): CPU=%.2f MHz | GlobalTimer(XTime)=%.2f MHz | FCLK0(PL)=%.2f MHz\r\n",
           g_cpu_hz / 1e6, g_gt_hz / 1e6, g_fclk0_hz / 1e6);
    printf("  SG_DMA = PS wall-clock: MM2S TAILDESC write -> S2MM & MM2S Idle (2-BD SG chain: data+flush)\r\n");
    printf("           (excludes MSE & UART; for sustained streaming throughput run CONT 10 / CONT 100)\r\n");
    printf("  Core   = N / FCLK0 = ideal FFT core streaming time per frame (1 sample/clock)\r\n");
}

static void run_full_7_suite(void) {
    printf("\r\n--- Running 7-Test Hardware Verification Suite (Scatter-Gather DMA) ---\r\n");
    print_time_legend();
    run_and_verify("1. Impulse (N=1024)",          10, 1024, 1, 0);
    run_and_verify("2. Constant DC (N=1024)",      10, 1024, 1, 1);
    run_and_verify("3. 4-Tone (N=1024)",           10, 1024, 1, 2);
    run_and_verify("4. Gaussian Noise (N=1024)",   10, 1024, 1, 3);
    run_and_verify("5. Variable Gaussian (N=256)",  8,  256, 1, 3);
    run_and_verify("6. Variable Gaussian (N=64)",   6,   64, 1, 3);
    run_and_verify("7. Inverse FFT (N=64)",         6,   64, 0, 4);
    printf("--- 7-Test Suite Complete ---\r\n");
}

// =========================================================================
// Interactive Command 1: Custom Evaluator Tone FFT / IFFT
//   TONE  k1 [k2 k3 k4] : Time-domain cosine synthesis -> Hardware FFT
//   ITONE k1 [k2 k3 k4] : Freq-domain spike synthesis  -> Hardware IFFT
// =========================================================================
static void cmd_custom_tone(int *ks, int num_k, int fwd_inv) {
    const double pi = 3.14159265358979323846;
    int n = active_n;
    double elapsed_us = 0.0, max_err = 0.0;
    int peak_bin = 0;

    memset(tx_buf, 0, n * sizeof(cplx16_t));
    memset(flush_buf, 0, n * sizeof(cplx16_t));

    if (fwd_inv) {
        double amp = 0.88 / (double)num_k;
        for (int i = 0; i < n; i++) {
            double v = 0.0;
            for (int j = 0; j < num_k; j++) {
                v += amp * cos(2.0 * pi * (double)ks[j] * (double)i / (double)n);
            }
            tx_buf[i].r = (int16_t)llround(v * 32767.0);
            tx_buf[i].i = 0;
        }
    } else {
        int16_t spike = (int16_t)(16000 / num_k);
        for (int j = 0; j < num_k; j++) {
            int k = ks[j] % n;
            int m = (n - k) % n;
            tx_buf[k].r += spike;
            if (m != k) tx_buf[m].r += spike;
        }
    }

    uint16_t sc_sch = fwd_inv ? 0x3FFU : 0x003U;
    double   div_s  = fwd_inv ? (double)n : 4.0;
    uint16_t cfg_word = ((uint16_t)(active_nfft_code & 0x1F) << 11) | ((sc_sch & 0x3FFU) << 1) | (uint16_t)(fwd_inv & 1);
    fft_reset_and_config(active_nfft_code, sc_sch, (uint8_t)fwd_inv);
    int st = run_fft_dma_2frame(n, tx_buf, flush_buf, rx_buf, &elapsed_us);
    if (st != XST_SUCCESS) {
        printf("[FAIL] SG DMA transfer error (MM2S=0x%08X S2MM=0x%08X)!\r\n",
               (unsigned)last_mm2s_sr, (unsigned)last_s2mm_sr);
        return;
    }

    compute_ref_fft_scaled(tx_buf, n, fwd_inv, div_s, ref_r, ref_i);
    double mse_db = calc_mse_and_peak(rx_buf, ref_r, ref_i, n, &peak_bin, &max_err);

    printf("\r\n[%s] Custom %s (N=%d, Config=0x%04X, fwd_inv=%d) | MSE=%6.2f dB | MaxErr=%.2f LSB | SG_DMA=%.2f us | Core=%.2f us\r\n",
           (mse_db <= -40.0) ? "PASS" : "FAIL",
           fwd_inv ? "FFT TONE" : "IFFT TONE",
           n, (unsigned)cfg_word, fwd_inv, mse_db, max_err, elapsed_us, core_us(n));

    if (fwd_inv) {
        printf("  Requested k bins & Mirror (N-k) Hardware Outputs (TDATA = {Im, Re}):\r\n");
        for (int j = 0; j < num_k; j++) {
            int k = ks[j] % n;
            int m = (n - k) % n;
            uint32_t tk = ((uint32_t)(uint16_t)rx_buf[k].i << 16) | (uint16_t)rx_buf[k].r;
            uint32_t tm = ((uint32_t)(uint16_t)rx_buf[m].i << 16) | (uint16_t)rx_buf[m].r;
            printf("    k=%4d: Re=%6d Im=%5d (0x%08X) | Mirror %4d: Re=%6d Im=%5d (0x%08X)\r\n",
                   k, rx_buf[k].r, rx_buf[k].i, (unsigned)tk,
                   m, rx_buf[m].r, rx_buf[m].i, (unsigned)tm);
        }
    } else {
        printf("  Time-Domain IFFT Output Samples x[0..7] (HW vs Float Ref):\r\n");
        for (int i = 0; i < 8; i++) {
            printf("    x[%d]: HW=(%6d, %5d) | Ref=(%7.1f, %6.1f)\r\n",
                   i, rx_buf[i].r, rx_buf[i].i, ref_r[i], ref_i[i]);
        }
    }
}

// =========================================================================
// Interactive Command 2: Continuous Multi-Frame Scatter-Gather Streaming
//   CONT  <frames> : 1..100 frames in ONE autonomous SG BD chain (FFT)
//   ICONT <frames> : 1..100 frames in ONE autonomous SG BD chain (IFFT)
// =========================================================================
static void cmd_continuous_frames(int total_frames, int fwd_inv) {
    int n = active_n;
    if (total_frames < 1) total_frames = 1;
    if (total_frames > SG_MAX_FRAMES) total_frames = SG_MAX_FRAMES;

    uint16_t sc_sch = fwd_inv ? 0x3FFU : 0x003U;
    double   div_s  = fwd_inv ? (double)n : 4.0;

    gen_scenario(fwd_inv ? 2 : 4, n, tx_buf);
    memset(flush_buf, 0, n * sizeof(cplx16_t));
    compute_ref_fft_scaled(tx_buf, n, fwd_inv, div_s, ref_r, ref_i);

    double total_us = 0.0;
    fft_reset_and_config(active_nfft_code, sc_sch, (uint8_t)fwd_inv);
    int st = run_fft_sg_chain(n, total_frames, tx_buf, 1, flush_buf, sg_rx_buf, &total_us);
    if (st != XST_SUCCESS) {
        printf("[FAIL] Continuous SG %s DMA error (frames=%d, MM2S=0x%08X S2MM=0x%08X)\r\n",
               fwd_inv ? "FFT" : "IFFT", total_frames,
               (unsigned)last_mm2s_sr, (unsigned)last_s2mm_sr);
        return;
    }

    int pass_frames = 0;
    double worst_mse = -99.99;
    for (int f = 0; f < total_frames; f++) {
        double mse = calc_mse_and_peak(&sg_rx_buf[f * n], ref_r, ref_i, n, NULL, NULL);
        if (mse > worst_mse) worst_mse = mse;
        if (mse <= -40.0) pass_frames++;
    }

    double avg_frame_us    = (total_us > 0.0) ? (total_us / (double)total_frames) : 0.0;
    double throughput_msps = (total_us > 0.0) ? (((double)n * (double)total_frames) / total_us) : 0.0;
    double efficiency_pct  = (g_fclk0_hz > 0.0) ? (100.0 * throughput_msps / (g_fclk0_hz / 1e6)) : 0.0;

    printf("\r\n[%s] Continuous Back-to-Back %s via Scatter-Gather DMA (N=%d, fwd_inv=%d)\r\n",
           (pass_frames == total_frames) ? "PASS" : "FAIL",
           fwd_inv ? "FFT" : "IFFT", n, fwd_inv);
    printf("  Frames : %d/%d PASS | Worst MSE: %6.2f dB | DMASR: MM2S=0x%08X S2MM=0x%08X\r\n",
           pass_frames, total_frames, worst_mse, (unsigned)last_mm2s_sr, (unsigned)last_s2mm_sr);
    printf("  SG Ring: 1 autonomous BD chain (%d MM2S BDs [%d data + 1 flush] + %d S2MM BDs, 0 CPU polls/frame)\r\n",
           total_frames + 1, total_frames, total_frames);
    printf("  System : Total %.2f us | %.2f us/frame | %.2f MS/s (%.1f%% of %.1f MHz FCLK0)\r\n",
           total_us, avg_frame_us, throughput_msps, efficiency_pct, g_fclk0_hz / 1e6);
    printf("  Core   : %.2f us/frame | %.1f MS/s (1 sample/clock @ FCLK0) -- gaps: see ILA slot_0/slot_1\r\n",
           core_us(n), g_fclk0_hz / 1e6);
}

// =========================================================================
// CUSTOM: evaluator-chosen per-frame signals, autonomous SG DMA, all-points
// UART dump. Mirrors fft_sim_custom.c so board output matches demo/custom_all_points.txt
// with 0 LSB difference via compare_points.py.
// =========================================================================
static int read_uart_line(char *buf, int maxlen);

static void prompt_line(const char *prompt, char *buf, int maxlen) {
    printf("%s", prompt);
    read_uart_line(buf, maxlen);
}

static int16_t clamp16_fw(long v) {
    if (v > 32767) return 32767;
    if (v < -32768) return -32768;
    return (int16_t)v;
}

static uint32_t xs_state;
static double xs_uniform(void) {
    xs_state ^= xs_state << 13;
    xs_state ^= xs_state >> 17;
    xs_state ^= xs_state << 5;
    return (double)(xs_state >> 8) / 16777216.0;
}

static void cmd_custom_interactive(void) {
    const double pi = 3.14159265358979323846;
    char line[128];
    int n;

    while (1) {
        prompt_line("FFT size N (1024 / 256 / 64): ", line, sizeof(line));
        n = atoi(line);
        if (n == 1024 || n == 256 || n == 64) break;
        printf("[invalid] N must be 1024, 256 or 64\r\n");
    }
    active_n = n;
    active_nfft_code = (n == 1024) ? 10 : (n == 256) ? 8 : 6;

    prompt_line("Frames (1..16): ", line, sizeof(line));
    int frames = atoi(line);
    if (frames < 1 || frames > CUSTOM_MAX_FRAMES) {
        printf("[invalid] frames must be 1..%d\r\n", CUSTOM_MAX_FRAMES);
        return;
    }
    prompt_line("FFT or IFFT (fft / ifft): ", line, sizeof(line));
    for (char *p = line; *p; p++) *p = (char)tolower((unsigned char)*p);
    int fwd_inv = (strstr(line, "ifft") != NULL) ? 0 : 1;

    int has_const = 0, has_rand = 0;
    memset(custom_tx, 0, (size_t)(frames + 1) * (size_t)n * sizeof(cplx16_t));
    for (int fr = 0; fr < frames; fr++) {
        cplx16_t *buf = &custom_tx[fr * n];
        printf("--- Frame %d ---\r\n", fr);
        prompt_line("  Signal type (tone / impulse / constant / random): ",
                    line, sizeof(line));
        for (char *p = line; *p; p++) *p = (char)tolower((unsigned char)*p);

        if (strstr(line, "impulse") != NULL) {
            prompt_line("  Impulse position n0: ", line, sizeof(line));
            int n0 = atoi(line);
            if (n0 < 0 || n0 >= n) {
                printf("[invalid] position out of range\r\n");
                return;
            }
            buf[n0].r = clamp16_fw(llround(0.999 * 32767.0));
        } else if (strstr(line, "constant") != NULL) {
            has_const = 1;
            double v = 0.0;
            while (1) {
                prompt_line("  Constant value (-0.999..0.999): ",
                            line, sizeof(line));
                v = strtod(line, NULL);
                if (v >= -0.999 && v <= 0.999) break;
                printf("  [invalid] constant must stay in Q1.15 range\r\n");
            }
            for (int i = 0; i < n; i++)
                buf[i].r = clamp16_fw(llround(v * 32767.0));
        } else if (strstr(line, "random") != NULL) {
            has_rand = 1;
            prompt_line("  Random Gaussian seed: ", line, sizeof(line));
            int seed = atoi(line);
            xs_state = seed ? (uint32_t)seed : 1U;
            double sigma = 0.2;
            for (int i = 0; i < n; i++) {
                double u1 = xs_uniform() * 0.999999 + 0.0000005;
                double u2 = xs_uniform();
                double radius = sigma * sqrt(-2.0 * log(u1));
                double theta = 2.0 * pi * u2;
                buf[i].r = clamp16_fw(llround(radius * cos(theta) * 32767.0));
                buf[i].i = clamp16_fw(llround(radius * sin(theta) * 32767.0));
            }
        } else {
            int ks[4], num_k = 0;
            prompt_line("  Tone positions k (up to 4, space separated): ",
                        line, sizeof(line));
            char *tok = strtok(line, " \t");
            while (tok && num_k < 4) {
                int k = atoi(tok);
                if (k < 0 || k >= n) {
                    printf("[invalid] k=%d out of range for N=%d\r\n", k, n);
                    return;
                }
                ks[num_k++] = k;
                tok = strtok(NULL, " \t");
            }
            if (num_k == 0) {
                printf("[invalid] need at least one k\r\n");
                return;
            }
            prompt_line("  Phase of this frame (degrees): ",
                        line, sizeof(line));
            double phase = strtod(line, NULL) * pi / 180.0;
            double amp_scale = 1.0;
            while (1) {
                prompt_line("  Amplitude scale of this frame: ",
                            line, sizeof(line));
                amp_scale = strtod(line, NULL);
                if (amp_scale > 0.0 && 0.88 * amp_scale <= 0.999) break;
                printf("  [invalid] amplitude must be > 0 and <= 1.135\r\n");
            }
            if (fwd_inv) {
                double amp = 0.88 / num_k * amp_scale;
                for (int i = 0; i < n; i++) {
                    double v = 0.0;
                    for (int j = 0; j < num_k; j++)
                        v += amp * cos(2.0 * pi * ks[j] * i / n + phase);
                    buf[i].r = clamp16_fw(llround(v * 32767.0));
                    buf[i].i = 0;
                }
            } else {
                double spike = 16000.0 / num_k * amp_scale;
                for (int j = 0; j < num_k; j++) {
                    int k = ks[j];
                    int m = (n - k) % n;
                    buf[k].r = clamp16_fw(buf[k].r + llround(spike * cos(phase)));
                    buf[k].i = clamp16_fw(buf[k].i + llround(spike * sin(phase)));
                    if (m != k) {
                        buf[m].r = clamp16_fw(buf[m].r + llround(spike * cos(phase)));
                        buf[m].i = clamp16_fw(buf[m].i - llround(spike * sin(phase)));
                    }
                }
            }
        }
    }

    uint16_t sc_sch;
    double div_s;
    if (fwd_inv) {
        sc_sch = 0x3FF; div_s = (double)n;
    } else if (has_const) {
        sc_sch = 0x3FF; div_s = (double)n;
    } else if (has_rand) {
        sc_sch = 0x155; div_s = sqrt((double)n);
    } else {
        sc_sch = 0x003; div_s = 4.0;
    }
    fft_reset_and_config(active_nfft_code, sc_sch, (uint8_t)fwd_inv);

    double dma_us = 0.0;
    int st = run_fft_sg_chain(n, frames, custom_tx, 0, &custom_tx[frames * n], sg_rx_buf, &dma_us);
    if (st != XST_SUCCESS) {
        printf("[FAIL] CUSTOM SG DMA failed (MM2S=0x%08X S2MM=0x%08X)\r\n",
               (unsigned)last_mm2s_sr, (unsigned)last_s2mm_sr);
        return;
    }

    double avg_us   = dma_us / (double)frames;
    double sys_msps = ((double)n * (double)frames) / dma_us;
    uint16_t cfg_word = ((uint16_t)(active_nfft_code & 0x1F) << 11) |
                        ((sc_sch & 0x3FFU) << 1) | (uint16_t)(fwd_inv & 1);

    printf("\r\n=========================================================================\r\n");
    printf("  [CUSTOM] N=%d | Frames=%d | %s | Config=0x%04X (scale=0x%03X)\r\n",
           n, frames, fwd_inv ? "FFT" : "IFFT", (unsigned)cfg_word, (unsigned)sc_sch);
    printf("  System : SG DMA total %.2f us | %.2f us/frame | %.2f MS/s (1 autonomous SG chain)\r\n",
           dma_us, avg_us, sys_msps);
    printf("  Core   : %.2f us/frame | %.1f MS/s (1 sample/clock @ FCLK0=%.2f MHz)\r\n",
           core_us(n), g_fclk0_hz / 1e6, g_fclk0_hz / 1e6);
    printf("-------------------------------------------------------------------------\r\n");
    printf("  Frame | PeakIdx |  Peak (Re, Im)    |   MSE (dB)  | MaxErr(LSB) | Status\r\n");
    printf("-------------------------------------------------------------------------\r\n");

    int pass_cnt = 0;
    double worst_mse = -999.0;
    for (int fr = 0; fr < frames; fr++) {
        int pk = 0;
        double max_e = 0.0;
        compute_ref_fft_scaled(&custom_tx[fr * n], n, fwd_inv, div_s, ref_r, ref_i);
        double mse_db = calc_mse_and_peak(&sg_rx_buf[fr * n], ref_r, ref_i, n, &pk, &max_e);
        if (mse_db > worst_mse) worst_mse = mse_db;
        int ok = (mse_db <= -40.0);
        if (ok) pass_cnt++;
        printf("  %5d | %7d | (%6d, %6d) | %10.2f | %11.2f | [%s]\r\n",
               fr, pk, sg_rx_buf[fr * n + pk].r, sg_rx_buf[fr * n + pk].i,
               mse_db, max_e, ok ? "PASS" : "FAIL");
    }
    printf("=========================================================================\r\n");
    printf("  Summary: %d/%d PASS | Worst MSE = %.2f dB (target <= -40.00 dB)\r\n",
           pass_cnt, frames, worst_mse);
    printf("=========================================================================\r\n");

    prompt_line("Dump all points over UART for file compare? (y/n): ", line, sizeof(line));
    if (tolower((unsigned char)line[0]) != 'y') {
        printf("[CUSTOM] Skipped UART point dump.\r\n");
        return;
    }

    printf("[CUSTOM] dumping %d lines, about %d s at 115200 baud...\r\n",
           2 * frames * n, (2 * frames * n * 46) / 11520 + 1);
    printf("----- BEGIN BOARD ALL POINTS -----\r\n");
    printf("# META N=%d frames=%d mode=%s scale_sch=0x%03X div=%.6f\r\n",
           n, frames, fwd_inv ? "fft" : "ifft", (unsigned)sc_sch, div_s);
    for (int fr = 0; fr < frames; fr++) {
        for (int i = 0; i < n; i++) {
            cplx16_t v = custom_tx[fr * n + i];
            uint32_t raw = ((uint32_t)(uint16_t)v.i << 16) | (uint16_t)v.r;
            printf("[input] frame=%d idx=%d Re=%d Im=%d hex=%08X\r\n",
                   fr, i, v.r, v.i, (unsigned)raw);
        }
    }
    for (int fr = 0; fr < frames; fr++) {
        for (int i = 0; i < n; i++) {
            cplx16_t v = sg_rx_buf[fr * n + i];
            uint32_t raw = ((uint32_t)(uint16_t)v.i << 16) | (uint16_t)v.r;
            printf("[output] frame=%d idx=%d Re=%d Im=%d hex=%08X\r\n",
                   fr, i, v.r, v.i, (unsigned)raw);
        }
    }
    printf("----- END BOARD ALL POINTS -----\r\n");
}

static void print_help(void) {
    printf("\r\n================ Interactive Zybo Z7-20 FFT Demo Console ================\r\n");
    printf("  TONE  k1 [k2 k3 k4]  : Custom k Forward FFT (e.g. TONE 20 100 300 500)\r\n");
    printf("  ITONE k1 [k2 k3 k4]  : Custom k Inverse FFT (e.g. ITONE 20 100 300 500)\r\n");
    printf("  CONT  <1..100>       : Autonomous SG DMA continuous FFT  (e.g. CONT 10 / CONT 100)\r\n");
    printf("  ICONT <1..100>       : Autonomous SG DMA continuous IFFT (e.g. ICONT 10 / ICONT 100)\r\n");
    printf("  SIZE  <1024|256|64>  : Switch active FFT size N (current N=%d)\r\n", active_n);
    printf("  RUN7                 : Re-run full 7-test hardware verification suite\r\n");
    printf("  BEACON               : Run 10x 4-Tone FFT pulses for live ILA trigger\r\n");
    printf("  CUSTOM               : Evaluator-chosen per-frame signals, all-points dump\r\n");
    printf("  HELP                 : Show this command menu\r\n");
    printf("=========================================================================\r\n");
}

static int read_uart_line(char *buf, int maxlen) {
    int idx = 0;
    while (1) {
        char c = inbyte();
        if (c == '\r' || c == '\n') {
            outbyte('\r');
            outbyte('\n');
            buf[idx] = '\0';
            return idx;
        } else if ((c == '\b' || c == 0x7F) && idx > 0) {
            idx--;
            outbyte('\b'); outbyte(' '); outbyte('\b');
        } else if (c >= 0x20 && c < 0x7F && idx < maxlen - 1) {
            buf[idx++] = c;
            outbyte(c);
        }
    }
}

int main(void) {
    setvbuf(stdout, NULL, _IONBF, 0);

    printf("\r\n=============================================================================\r\n");
    printf("  Zybo Z7-20 Real-Hardware AXI FFT (Radix-2^2 SDF) + Scatter-Gather DMA\r\n");
    printf("  ARM Cortex-A9 PS <-> AXI DMA SG (HP0) <-> axi_fft_0 + System ILA\r\n");
    printf("=============================================================================\r\n");

    Xil_Out32(GPIO_BASEADDR + GPIO_CH1_TRI, 0x0U);
    Xil_Out32(GPIO_BASEADDR + GPIO_CH2_TRI, 0x0U);

    if (dma_sg_reset() != XST_SUCCESS) {
        printf("[FATAL] AXI DMA reset timeout!\r\n");
        return -1;
    }
    uint32_t m_sr = Xil_In32(DMA_BASEADDR + DMA_MM2S_DMASR);
    uint32_t s_sr = Xil_In32(DMA_BASEADDR + DMA_S2MM_DMASR);
    if (!(m_sr & DMASR_SGINCLD) || !(s_sr & DMASR_SGINCLD)) {
        printf("[FATAL] AXI DMA Scatter-Gather not enabled in bitstream (MM2S=0x%08X S2MM=0x%08X)!\r\n",
               (unsigned)m_sr, (unsigned)s_sr);
        return -1;
    }

    printf("[OK] AXI DMA (Scatter-Gather Mode, SGIncld=1) & AXI GPIO initialized.\r\n");
    detect_clocks();
    run_full_7_suite();
    print_help();

    char line[128];
    while (1) {
        printf("\r\nFFT[N=%d]> ", active_n);
        int len = read_uart_line(line, sizeof(line));
        if (len == 0) continue;

        char *tok = strtok(line, " \t");
        if (!tok) continue;
        for (char *p = tok; *p; p++) *p = (char)toupper((unsigned char)*p);

        if (strcmp(tok, "TONE") == 0 || strcmp(tok, "ITONE") == 0) {
            int fwd = (strcmp(tok, "TONE") == 0) ? 1 : 0;
            int ks[4], cnt = 0;
            char *arg;
            while (cnt < 4 && (arg = strtok(NULL, " \t")) != NULL) {
                int k = atoi(arg);
                if (k >= 0 && k < active_n) ks[cnt++] = k;
            }
            if (cnt == 0) {
                printf("Usage: %s <k1> [k2] [k3] [k4] (0..%d)\r\n", tok, active_n - 1);
            } else {
                cmd_custom_tone(ks, cnt, fwd);
            }
        } else if (strcmp(tok, "CONT") == 0 || strcmp(tok, "ICONT") == 0) {
            int fwd = (strcmp(tok, "CONT") == 0) ? 1 : 0;
            char *arg = strtok(NULL, " \t");
            int frames = arg ? atoi(arg) : 10;
            cmd_continuous_frames(frames, fwd);
        } else if (strcmp(tok, "SIZE") == 0) {
            char *arg = strtok(NULL, " \t");
            int ns = arg ? atoi(arg) : 1024;
            if (ns == 64) { active_n = 64; active_nfft_code = 6; }
            else if (ns == 256) { active_n = 256; active_nfft_code = 8; }
            else { active_n = 1024; active_nfft_code = 10; }
            printf("[OK] Active FFT size set to N=%d (nfft_code=%d)\r\n", active_n, active_nfft_code);
        } else if (strcmp(tok, "RUN7") == 0) {
            run_full_7_suite();
        } else if (strcmp(tok, "BEACON") == 0) {
            printf("[OK] Sending 10x 4-Tone N=%d FFT pulses (500 ms interval) for ILA...\r\n", active_n);
            gen_scenario(2, active_n, tx_buf);
            memset(flush_buf, 0, active_n * sizeof(cplx16_t));
            for (int iter = 0; iter < 10; iter++) {
                double dt = 0.0;
                fft_reset_and_config(active_nfft_code, 0x3FF, 1);
                run_fft_dma_2frame(active_n, tx_buf, flush_buf, rx_buf, &dt);
                usleep(500000);
            }
            printf("[DONE] Beacon complete.\r\n");
        } else if (strcmp(tok, "CUSTOM") == 0) {
            cmd_custom_interactive();
        } else if (strcmp(tok, "HELP") == 0) {
            print_help();
        } else {
            printf("Unknown command '%s'. Type HELP for commands.\r\n", tok);
        }
    }
    return 0;
}
