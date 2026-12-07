# AXI FFT IP Core & Zynq-7000 SoC Evaluation Report (Vivado / Vitis 2025.2)

- **Target Board**: Digilent Zybo Z7-20 (`xc7z020clg400-1`)
- **Tool Version**: AMD Vivado 2025.2 & Vitis 2025.2
- **Architecture**: 10-Stage (5-Pair) Radix-$2^2$ SDF Pipelined Streaming FFT (`N in {64, 256, 1024}`) + Ping-Pong Natural Order Buffer + System ILA (4096-depth)

---

## 1. Fixed-Point Design 성능 (Normalized MSE <= -40 dB)
Zybo Z7-20 실보드에서 ARM Cortex-A9 PS ↔ AXI DMA (HP0) ↔ `axi_fft_0` 루프백으로 측정한 결과입니다 (UART `COM4`, 115200 bps 실측):

| 시나리오 | FFT Size ($N$) | Peak Bin | 실측 Normalized MSE | 기준 | 판정 |
| :--- | :---: | :---: | :---: | :---: | :---: |
| 1. Impulse ($\delta[n]$) | 1024 | 0 | **-59.67 dB** | $\le -40\text{ dB}$ | **PASS** |
| 2. Constant (DC) | 1024 | 0 | **-75.77 dB** | $\le -40\text{ dB}$ | **PASS** |
| 3. 4-Tone Composite (`k=12,35,88,150`) | 1024 | 12 | **-51.60 dB** | $\le -40\text{ dB}$ | **PASS** |
| 4. Complex Gaussian Noise | 1024 | 163 | **-48.96 dB** | $\le -40\text{ dB}$ | **PASS** |
| 5. Variable Gaussian Noise | 256 | 250 | **-55.52 dB** | $\le -40\text{ dB}$ | **PASS** |
| 6. Variable Gaussian Noise | 64 | 39 | **-61.94 dB** | $\le -40\text{ dB}$ | **PASS** |
| 7. Inverse FFT (`FWD_INV=0`) | 64 | 40 | **-53.19 dB** | $\le -40\text{ dB}$ | **PASS** |

> **트위들 ROM 합성 개선**: `twiddle_rom.v`를 1,024-entry 인라인 합성 ROM(`case`)으로 구현하여 OOC 합성 시 외부 `.hex` 누락(`[Synth 8-4445]`)을 원천 차단했습니다.

---

## 2. Throughput 및 파이프라인 성능
- **처리율**: **1 Sample / Clock Cycle** (100% Continuous Streaming, Zero-Bubble)
- **연속 블록 간 정지 시간**: **0 Clock Cycles** (Ping-Pong `bit_reverse_buffer` + `axis_skid_buffer`)
- **실보드 DMA 실행 시간 (@ 100 MHz)**: $N=1024$ 약 `9.92 ~ 10.13 us`, $N=256$ `3.96 us`, $N=64$ `2.18 us`

---

## 3. 최대 동작 가능 클록 (Static Timing Analysis, Vivado 2025.2)
- **Zynq SoC + System ILA (4096-depth) 통합 시스템 (@ 100 MHz, `T=10.0 ns`)**:
  - **WNS (Setup Slack)**: **`+0.383 ns`** (`T_min = 9.617 ns`, `F_max = 103.98 MHz` with 4096-depth ILA)
  - **WHS (Hold Slack)**: **`+0.033 ns`** (Hold 위반 0건)
- **단독 `axi_fft_top` IP 코어 STA**: `F_max = 135.15 MHz` (`WHS = +0.046 ns`)
- 상세 원본 리포트: `reports/timing_summary.rpt`, `reports/utilization_impl.rpt`, `reports/power.rpt`, `reports/drc.rpt`

---

## 4. 사용된 내부 / 외부 인터페이스
- **내부 인터페이스**:
  - **AXI4-Stream Data Slave/Master** (`s_axis_data`, `m_axis_data` with `tuser = xk_index`, `tlast`)
  - **AXI4-Stream Config / Status** (`s_axis_config` via `axi_gpio_0`, `m_axis_status`)
  - **AXI4-Lite** (`M_AXI_GP0` → `axi_gp_smc` → `axi_dma_0`, `axi_gpio_0`)
  - **AXI4 High-Performance 64-bit** (`axi_dma_0` MM2S/S2MM → `axi_smc` → `S_AXI_HP0` DDR3)
  - **System ILA (`system_ila_0`)**: `SLOT_0_AXIS`, `SLOT_1_AXIS`, `probe0..5` (Config & Event flags)
- **외부 인터페이스**:
  - **DDR3L 32-bit** (1 GB, 533.33 MHz), **UART1** (`MIO 48..49`, 115200 bps), **JTAG** (Program & Live ILA Debug)

---

## 5. 실시간 System ILA 캡처 및 AXI VIP 검증 증빙
### 5.1 실시간 System ILA (`ila_capture/fft_live_capture.ila`, `.csv`)
- **4-Tone ($N=1024$) ILA 버스 실측 피크**: `k=12, 35, 88, 150` → `3605`, 대칭 `k=1012, 989, 936, 874` → `3604` (이론값 `3604.4`)
- **실측 파이프라인 지연**: `2,307` cycles (`23.07 us @ 100 MHz`)
- **DDR3 백프레셔 무손실 검증**: S2MM 측 5사이클 `tready=0` stall을 `axis_skid_buffer`가 에러 0건으로 흡수

### 5.2 AXI VIP 전체 서브시스템 Behavioral Simulation (`Testbench/tb_axi_vip_fft.sv`)
- AXI Master VIP + AXI Slave DDR3 VIP + 실제 `axi_dma_0` / `axi_gpio_0` / `axi_fft_0` 통합 검증 **3/3 PASS** (AMBA AXI4 프로토콜 위반 0건):
  - `1. 4-Tone FFT (N=64, Random DDR Latency)`: **-66.85 dB** (PASS)
  - `2. Complex Multi-Tone FFT (N=256)`: **-57.29 dB** (PASS)
  - `3. Inverse FFT (N=64, FWD_INV=0)`: **-53.19 dB** (PASS — 실보드 UART 실측 `-53.19 dB`와 소수점 둘째 자리까지 일치)
