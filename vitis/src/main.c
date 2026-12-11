#include "xaxidma_fft.h"
#ifdef __arm__
#include "xil_io.h"
#include "sleep.h"
#endif

// AXI GPIO Base Address (Zybo Z7-20 design_1: Ch1=config_tdata[15:0], Ch2[0]=tvalid, Ch2[1]=soft_rst)
#ifndef XPAR_AXI_GPIO_0_BASEADDR
#define XPAR_AXI_GPIO_0_BASEADDR 0x41200000U
#endif
#define GPIO_CH1_DATA (XPAR_AXI_GPIO_0_BASEADDR + 0x00U)
#define GPIO_CH1_TRI  (XPAR_AXI_GPIO_0_BASEADDR + 0x04U)
#define GPIO_CH2_DATA (XPAR_AXI_GPIO_0_BASEADDR + 0x08U)
#define GPIO_CH2_TRI  (XPAR_AXI_GPIO_0_BASEADDR + 0x0CU)

static void fft_config_runtime(int n, uint16_t scale_sch, int fwd_inv) {
#ifdef __arm__
    uint32_t nfft_code = (n == 64) ? 6U : (n == 256) ? 8U : 10U;
    uint32_t cfg_word  = ((nfft_code & 0x1FU) << 11) |
                         (((uint32_t)scale_sch & 0x3FFU) << 1) |
                         ((uint32_t)(fwd_inv & 1));
    Xil_Out32(GPIO_CH1_TRI,  0x00000000U);
    Xil_Out32(GPIO_CH2_TRI,  0x00000000U);
    // Soft reset pulse on GPIO2[1] then latch config on GPIO2[0]
    Xil_Out32(GPIO_CH2_DATA, 0x00000002U);
    usleep(10);
    Xil_Out32(GPIO_CH2_DATA, 0x00000000U);
    usleep(10);
    Xil_Out32(GPIO_CH1_DATA, cfg_word);
    Xil_Out32(GPIO_CH2_DATA, 0x00000001U);
    usleep(2);
    Xil_Out32(GPIO_CH2_DATA, 0x00000000U);
#else
    (void)n; (void)scale_sch; (void)fwd_inv;
#endif
}

int main() {
    printf("=========================================================================\n");
    printf("  Term Project: Zynq-7000 AXI FFT & DMA Evaluation Driver\n");
    printf("  Target Platform: Digilent Zybo Z7 (XC7Z020-1CLG400C)\n");
    printf("  Core Architecture: 1024-Point R2^2SDF AXI FFT IP (1 sample/cycle)\n");
    printf("=========================================================================\n\n");

    // Initialize AXI DMA
    if (init_fft_dma_system() != XST_SUCCESS) {
        printf("[FATAL] DMA Initialization failed!\n");
        return -1;
    }

    int test_sizes[] = {1024, 256, 64};
    int num_sizes = 3;

    cplx16_t *tx_buffer     = (cplx16_t *)(uintptr_t)TX_BUFFER_BASE;
    cplx16_t *rx_buffer     = (cplx16_t *)(uintptr_t)RX_BUFFER_BASE;
    cplx16_t *golden_buffer = (cplx16_t *)(uintptr_t)GOLDEN_BUFFER_BASE;

    const char *scenario_names[] = {
        "Scenario 1: Impulse (Delta)",
        "Scenario 2: Constant (DC)",
        "Scenario 3: 4-Tone Composite",
        "Scenario 4: Complex Gaussian Noise"
    };

    int total_pass = 0;
    int total_fail = 0;

    for (int s = 0; s < num_sizes; s++) {
        int n = test_sizes[s];
        fft_config_runtime(n, 0x3FF, 1); // Configure FFT size N (1024/256/64), Forward, full scaling
        printf("\n*************************************************************************\n");
        printf(" >>> RUNNING DMA EVALUATION FOR FFT SIZE N = %d\n", n);
        printf("*************************************************************************\n");

        for (int sc = 0; sc < 4; sc++) {
            prepare_test_vector((fft_scenario_t)sc, n, tx_buffer, golden_buffer);

#ifdef __arm__
            XTime t_start, t_end;
            XTime_GetTime(&t_start);
#endif

            // Trigger AXI DMA loopback transfer
            int status = run_fft_dma_transfer(n, TX_BUFFER_BASE, RX_BUFFER_BASE);

#ifdef __arm__
            XTime_GetTime(&t_end);
            double elapsed_us = 1.0 * (t_end - t_start) / (COUNTS_PER_SECOND / 1000000);
            double throughput_msps = (double)n / elapsed_us; // Mega-samples per second
#else
            double elapsed_us = (double)n * 0.01; // 100 MHz simulated
            double throughput_msps = 100.0;
#endif

            if (status != XST_SUCCESS) {
                printf("[ERROR] DMA Transfer failed for %s!\n", scenario_names[sc]);
                total_fail++;
                continue;
            }

            double mse_db = evaluate_normalized_mse(rx_buffer, golden_buffer, n);
            int pass = (mse_db <= -40.0);
            if (pass) total_pass++; else total_fail++;

            printf("  [%s]\n", scenario_names[sc]);
            printf("    DMA Transfer:   %d samples (%d bytes)\n", n, n * BYTES_PER_SAMPLE);
            printf("    Execution Time: %.2f us\n", elapsed_us);
            printf("    DMA Throughput: %.2f MSamples/s (%.2f MB/s)\n", 
                   throughput_msps, throughput_msps * 4.0);
            printf("    Normalized MSE: %.2f dB (Target <= -40.0 dB) | Status: %s\n",
                   mse_db, pass ? "PASS" : "FAIL");
        }
    }

    printf("\n=========================================================================\n");
    printf("  DMA DRIVER SUMMARY: PASS=%d, FAIL=%d\n", total_pass, total_fail);
    printf("=========================================================================\n");

    return (total_fail == 0) ? 0 : -1;
}
