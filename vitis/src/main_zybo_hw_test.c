#include <stdio.h>
#include <stdlib.h>
#include <stdint.h>
#include <string.h>
#include <math.h>

#include "xil_types.h"
#include "xil_cache.h"
#include "xil_io.h"
#include "xil_printf.h"
#include "xparameters.h"
#include "xaxidma.h"
#include "xiltimer.h"
#include "sleep.h"

// Base addresses (Vitis 2024.2 SDT compatible)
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

// DDR Buffers (16-byte aligned, well inside 1GB DDR3)
#define MAX_N 1024
typedef struct {
    int16_t r;
    int16_t i;
} cplx16_t;

static cplx16_t tx_buf[MAX_N]    __attribute__((aligned(64)));
static cplx16_t flush_buf[MAX_N] __attribute__((aligned(64)));
static cplx16_t rx_buf[MAX_N]    __attribute__((aligned(64)));
static double   ref_r[MAX_N];
static double   ref_i[MAX_N];

static XAxiDma AxiDma;

// =========================================================================
// Fast O(N log N) Floating-Point Reference FFT / IFFT (scaled by 1/N)
// =========================================================================
static void compute_ref_fft(const cplx16_t *in, int n, int fwd_inv, double *out_r, double *out_i) {
    const double pi = 3.14159265358979323846;
    int log2n = 0;
    for (int t = n; t > 1; t >>= 1) log2n++;

    // Bit-reversal copy
    for (int i = 0; i < n; i++) {
        int rev = 0;
        for (int b = 0; b < log2n; b++) {
            if (i & (1 << b)) rev |= (1 << (log2n - 1 - b));
        }
        out_r[rev] = (double)in[i].r;
        out_i[rev] = (double)in[i].i;
    }

    // Iterative Cooley-Tukey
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

    // Scale by 1/N (matching scale_sch = 0x3FF)
    for (int i = 0; i < n; i++) {
        out_r[i] /= (double)n;
        out_i[i] /= (double)n;
    }
}

// =========================================================================
// Hardware FFT Soft Reset + Dynamic Configuration via AXI GPIO
//   GPIO Ch1[15:0] : s_axis_config_tdata = {nfft[4:0], scale_sch[9:0], fwd_inv[0]}
//   GPIO Ch2[0]    : s_axis_config_tvalid
//   GPIO Ch2[1]    : fft_soft_reset (active high -> inverted into axi_fft_0/aresetn)
// =========================================================================
static void fft_reset_and_config(uint8_t nfft_code, uint16_t scale_sch, uint8_t fwd_inv) {
    uint16_t cfg_word = ((uint16_t)(nfft_code & 0x1F) << 11) |
                        ((uint16_t)(scale_sch & 0x3FF) << 1) |
                        (uint16_t)(fwd_inv & 0x1);

    // 1. Assert FFT soft reset (bit 1 = 1)
    Xil_Out32(GPIO_BASEADDR + GPIO_CH2_DATA, 0x2U);
    usleep(10);
    // 2. Release FFT soft reset (bit 1 = 0)
    Xil_Out32(GPIO_BASEADDR + GPIO_CH2_DATA, 0x0U);
    usleep(10);

    // 3. Reset AXI DMA engine cleanly as well
    XAxiDma_Reset(&AxiDma);
    int to = 100000;
    while (!XAxiDma_ResetIsDone(&AxiDma) && --to > 0) {}

    // 4. Write FFT config word and pulse s_axis_config_tvalid (bit 0 = 1 -> 0)
    Xil_Out32(GPIO_BASEADDR + GPIO_CH1_DATA, (uint32_t)cfg_word);
    Xil_Out32(GPIO_BASEADDR + GPIO_CH2_DATA, 0x1U);
    usleep(2);
    Xil_Out32(GPIO_BASEADDR + GPIO_CH2_DATA, 0x0U);
    usleep(2);
}

// =========================================================================
// Deadlock-Free 2-Frame AXI DMA Transfer (Frame 1: Data, Frame 2: Flush)
// =========================================================================
static int run_fft_dma_2frame(int n, cplx16_t *data_frame, cplx16_t *flush_frame, cplx16_t *out_frame, double *elapsed_us) {
    int bytes = n * (int)sizeof(cplx16_t);
    int status;
    XTime t0, t1;

    memset(out_frame, 0, bytes);
    Xil_DCacheFlushRange((UINTPTR)data_frame, bytes);
    Xil_DCacheFlushRange((UINTPTR)flush_frame, bytes);
    Xil_DCacheFlushRange((UINTPTR)out_frame, bytes);

    XTime_GetTime(&t0);

    // Arm S2MM first to receive 1 full Natural-Order FFT output frame
    status = XAxiDma_SimpleTransfer(&AxiDma, (UINTPTR)out_frame, bytes, XAXIDMA_DEVICE_TO_DMA);
    if (status != XST_SUCCESS) {
        printf("  [ERR] S2MM submit failed (%d)\r\n", status);
        return XST_FAILURE;
    }

    // Frame 1: actual input data
    status = XAxiDma_SimpleTransfer(&AxiDma, (UINTPTR)data_frame, bytes, XAXIDMA_DMA_TO_DEVICE);
    if (status != XST_SUCCESS) {
        printf("  [ERR] MM2S Frame 1 submit failed (%d)\r\n", status);
        return XST_FAILURE;
    }
    int to = 2000000;
    while (XAxiDma_Busy(&AxiDma, XAXIDMA_DMA_TO_DEVICE) && --to > 0) {}
    if (to == 0) { printf("  [ERR] MM2S Frame 1 timeout!\r\n"); return XST_FAILURE; }

    // Frame 2: flush frame to drain SDF pipeline + Ping-Pong bit-reversal buffer
    status = XAxiDma_SimpleTransfer(&AxiDma, (UINTPTR)flush_frame, bytes, XAXIDMA_DMA_TO_DEVICE);
    if (status != XST_SUCCESS) {
        printf("  [ERR] MM2S Frame 2 submit failed (%d)\r\n", status);
        return XST_FAILURE;
    }
    to = 2000000;
    while (XAxiDma_Busy(&AxiDma, XAXIDMA_DMA_TO_DEVICE) && --to > 0) {}
    if (to == 0) { printf("  [ERR] MM2S Frame 2 timeout!\r\n"); return XST_FAILURE; }

    // Wait for S2MM output frame completion
    to = 2000000;
    while (XAxiDma_Busy(&AxiDma, XAXIDMA_DEVICE_TO_DMA) && --to > 0) {}
    if (to == 0) { printf("  [ERR] S2MM timeout!\r\n"); return XST_FAILURE; }

    XTime_GetTime(&t1);
    Xil_DCacheInvalidateRange((UINTPTR)out_frame, bytes);

    if (elapsed_us) {
        *elapsed_us = 1.0e6 * (double)(t1 - t0) / (double)COUNTS_PER_SECOND;
    }
    return XST_SUCCESS;
}

static void gen_scenario(int sc, int n, cplx16_t *buf) {
    const double pi = 3.14159265358979323846;
    memset(buf, 0, n * sizeof(cplx16_t));
    if (sc == 0) {
        // Impulse
        buf[0].r = 32734;
        buf[0].i = 0;
    } else if (sc == 1) {
        // Constant DC
        for (int i = 0; i < n; i++) { buf[i].r = 24575; buf[i].i = 0; }
    } else if (sc == 2) {
        // 4-Tone Composite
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
        // Complex Gaussian Noise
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
        // Dual-bin spectrum for IFFT test
        buf[5].r  = 16384; buf[5].i  = 0;
        buf[19].r = 0;     buf[19].i = 8192;
    }
}

static void run_and_verify(const char *name, uint8_t nfft_code, int n, uint8_t fwd_inv, int sc) {
    double elapsed_us = 0.0;
    gen_scenario(sc, n, tx_buf);
    memset(flush_buf, 0, n * sizeof(cplx16_t));

    fft_reset_and_config(nfft_code, 0x3FF, fwd_inv);
    int st = run_fft_dma_2frame(n, tx_buf, flush_buf, rx_buf, &elapsed_us);
    if (st != XST_SUCCESS) {
        printf("  [FAIL] %-28s | DMA ERROR\r\n", name);
        return;
    }

    compute_ref_fft(tx_buf, n, fwd_inv, ref_r, ref_i);

    double sum_sig = 0.0, sum_err = 0.0;
    double max_mag = -1.0;
    int peak_bin = 0;
    for (int k = 0; k < n; k++) {
        double dr = (double)rx_buf[k].r;
        double di = (double)rx_buf[k].i;
        double er = dr - ref_r[k];
        double ei = di - ref_i[k];
        sum_err += er * er + ei * ei;
        sum_sig += ref_r[k] * ref_r[k] + ref_i[k] * ref_i[k];
        double mag = dr * dr + di * di;
        if (mag > max_mag) { max_mag = mag; peak_bin = k; }
    }
    double mse_db = (sum_sig > 1e-12 && sum_err > 1e-12) ? 10.0 * log10(sum_err / sum_sig) : -99.99;
    const char *verdict = (mse_db <= -40.0) ? "PASS" : "FAIL";

    printf("  [%s] %-28s | N=%4d | Peak=%4d | MSE=%7.2f dB | Time=%6.2f us\r\n",
           verdict, name, n, peak_bin, mse_db, elapsed_us);
}

int main(void) {
    printf("\r\n=============================================================================\r\n");
    printf("  Zybo Z7-20 Real-Hardware AXI FFT (Radix-2^2 SDF) + DMA Verification\r\n");
    printf("  ARM Cortex-A9 PS <-> AXI DMA (HP0) <-> axi_fft_0 + System ILA\r\n");
    printf("=============================================================================\r\n");

    // Set GPIO channels to output
    Xil_Out32(GPIO_BASEADDR + GPIO_CH1_TRI, 0x0U);
    Xil_Out32(GPIO_BASEADDR + GPIO_CH2_TRI, 0x0U);

    // Initialize AXI DMA
    XAxiDma_Config *cfg = XAxiDma_LookupConfig(DMA_BASEADDR);
    if (!cfg) {
        printf("[FATAL] XAxiDma_LookupConfig(0x%08x) failed!\r\n", (unsigned)DMA_BASEADDR);
        return -1;
    }
    if (XAxiDma_CfgInitialize(&AxiDma, cfg) != XST_SUCCESS) {
        printf("[FATAL] XAxiDma_CfgInitialize failed!\r\n");
        return -1;
    }
    XAxiDma_IntrDisable(&AxiDma, XAXIDMA_IRQ_ALL_MASK, XAXIDMA_DMA_TO_DEVICE);
    XAxiDma_IntrDisable(&AxiDma, XAXIDMA_IRQ_ALL_MASK, XAXIDMA_DEVICE_TO_DMA);

    printf("[OK] AXI DMA & AXI GPIO initialized. Running Hardware FFT Suite...\r\n\r\n");

    run_and_verify("1. Impulse (N=1024)",          10, 1024, 1, 0);
    run_and_verify("2. Constant DC (N=1024)",      10, 1024, 1, 1);
    run_and_verify("3. 4-Tone (N=1024)",           10, 1024, 1, 2);
    run_and_verify("4. Gaussian Noise (N=1024)",   10, 1024, 1, 3);
    run_and_verify("5. Variable Gaussian (N=256)",  8,  256, 1, 3);
    run_and_verify("6. Variable Gaussian (N=64)",   6,   64, 1, 3);
    run_and_verify("7. Inverse FFT (N=64)",         6,   64, 0, 4);

    printf("\r\n=============================================================================\r\n");
    printf("  ALL HARDWARE FFT TESTS FINISHED! Entering ILA trigger beacon loop...\r\n");
    printf("=============================================================================\r\n");

    // Continuous beacon: re-run N=1024 4-Tone FFT every 500 ms so ILA can trigger & capture live!
    gen_scenario(2, 1024, tx_buf);
    memset(flush_buf, 0, 1024 * sizeof(cplx16_t));
    for (int iter = 0; iter < 120; iter++) {
        double dt = 0.0;
        fft_reset_and_config(10, 0x3FF, 1);
        run_fft_dma_2frame(1024, tx_buf, flush_buf, rx_buf, &dt);
        usleep(500000);
    }
    printf("[DONE] ILA beacon loop finished.\r\n");
    return 0;
}
