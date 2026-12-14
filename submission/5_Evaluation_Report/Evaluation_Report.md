# AXI FFT IP Core & Zynq-7000 SoC Evaluation Report (Vivado / Vitis 2025.2)

- **Target Board**: Digilent Zybo Z7-20 (`xc7z020clg400-1`)
- **Tool Version**: AMD Vivado 2025.2 & Vitis 2025.2
- **Architecture**: 10-Stage (5-Pair) Radix-$2^2$ SDF Pipelined Streaming FFT (`N in {64, 256, 1024}`) + Ping-Pong Natural Order Buffer + Frame-Boundary Config Queueing + Per-Bank Overflow Isolation + **AXI DMA v7.1 Scatter-Gather Mode** (`c_include_sg=1`, 64-bit HP0, `burst=64`, `c_increase_throughput=1`, `sf=0`, `c_sg_length_width=23`, 3-Port SmartConnect `MM2S/S2MM/SG`) + System ILA (4096-depth)

---

## 1. Fixed-Point Design 성능 (Normalized MSE <= -40 dB)

Zybo Z7-20 실보드에서 ARM Cortex-A9 PS ↔ **AXI DMA Scatter-Gather (`HP0`)** ↔ `axi_fft_0` 루프백으로 측정한 결과입니다 (UART `COM4`, 115200 bps 실측, SLCR 클럭 자동 보정: `CPU = 666.67 MHz`, `GlobalTimer = 333.33 MHz`, `FCLK0 = 100.00 MHz`):

| 시나리오 | FFT Size ($N$) | Peak Bin | 실측 Normalized MSE | SG DMA Wall-Clock (Data+Flush) | Core Streaming ($N/F_{\text{CLK}}$) | 기준 | 판정 |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: |
| 1. Impulse ($\delta[n]$) | 1024 | 0 | **-59.67 dB** | 34.88 us | 10.24 us | $\le -40\text{ dB}$ | **PASS** |
| 2. Constant (DC) | 1024 | 0 | **-75.77 dB** | 34.85 us | 10.24 us | $\le -40\text{ dB}$ | **PASS** |
| 3. 4-Tone (`k=12,35,88,150`) | 1024 | 12 | **-51.60 dB** | 34.94 us | 10.24 us | $\le -40\text{ dB}$ | **PASS** |
| 4. Complex Gaussian Noise | 1024 | 163 | **-48.96 dB** | 34.93 us | 10.24 us | $\le -40\text{ dB}$ | **PASS** |
| 5. Variable Gaussian Noise | 256 | 250 | **-55.52 dB** | 12.08 us | 2.56 us | $\le -40\text{ dB}$ | **PASS** |
| 6. Variable Gaussian Noise | 64 | 39 | **-61.94 dB** | 5.95 us | 0.64 us | $\le -40\text{ dB}$ | **PASS** |
| 7. Inverse FFT (`FWD_INV=0`) | 64 | 40 | **-53.19 dB** | 5.90 us | 0.64 us | $\le -40\text{ dB}$ | **PASS** |

- **추가 실시간 대화형 톤 검증 (실보드)**:
  - `TONE 20 100 300 500` (`Config=0x57FF`, FFT): **-60.38 dB** (`MaxErr=1.43 LSB`, `SG_DMA=34.88 us`, `Core=10.24 us`)
  - `ITONE 20 100 300 500` (`Config=0x5006`, IFFT, `scale_sch=0x003`): **-66.14 dB** (`MaxErr=4.12 LSB`, `SG_DMA=34.87 us`, `Core=10.24 us`)
- **원본 로그**: `zybo_z7_20_interactive_demo_log.txt`

---

## 2. Throughput 및 연속 블록 처리 성능 (Scatter-Gather DMA 고도화)

### 2.1 FFT 코어 및 AXI VIP Scatter-Gather 이론적 Throughput 검증
- **FFT 코어 이론/RTL 처리율**: **1 Sample / Clock Cycle** (`100.0 MS/s @ 100 MHz`, $N=1024$ 프레임당 `10.24 us`)
- **연속 블록 간 입력 정지 시간**: **0 Clock Cycles** (Ping-Pong `bit_reverse_buffer` + `axis_skid_buffer`)
- **Vivado 2025.2 AXI VIP Scatter-Gather 시뮬레이션 (`tb_axi_vip_fft_sg.sv`, `xsim_axi_vip_sg_report.txt`, 4/4 PASS)**:
  - Simple Mode에서는 S2MM 프레임 종료마다 CPU가 AXI-Lite로 다음 프레임을 재무장해야 해 **프레임당 ~488 cycles stall**이 발생했습니다.
  - **Scatter-Gather Mode (`c_include_sg=1`, `64-bit`, `burst=64`, `sf=0`, `c_increase_throughput=1`)**로 전환하여 64-byte PG021 BD 링을 DDR에 사전 체이닝한 결과, 프레임 간 S2MM stall이 **5 cycles (50 ns)**로 **97배 감소**하며 이론적 Steady-State **`99.56 MS/s`** (99.6% of 100 MHz) 및 10프레임 End-to-End **`81.19 MS/s`** (`126.12 us`)을 달성했습니다.

### 2.2 Simple Mode vs Scatter-Gather Mode 실측 비교 (Zybo Z7-20 @ `FCLK0 = 100.00 MHz`)

| 측정 항목 ($N=1024$) | Simple Mode (분할 `len=14`) | Simple Mode (단일 `len=23`) | **VIP SG Sim (이론)** | **Zybo Z7-20 실보드 (SG DMA)** | 개선율 / 효율 |
| :--- | :---: | :---: | :---: | :---: | :---: |
| **`CONT 10` (10-Frame FFT)** | `264.1 us` (`38.77 MS/s`) | `173.59 us` (`58.99 MS/s`) | `126.12 us` (**`81.19 MS/s`**) | **`127.77 us` (`80.14 MS/s`)** | Simple 대비 **+35.9%** (VIP 대비 98.7% 일치) |
| **`ICONT 10` (10-Frame IFFT)** | `264.0 us` (`38.79 MS/s`) | `173.09 us` (`59.16 MS/s`) | — | **`128.40 us` (`79.75 MS/s`)** | Worst MSE `-72.80 dB` (`10/10 PASS`) |
| **`CONT 100` (100-Frame FFT)** | — | — | — | **`1,058.61 us` (`96.73 MS/s`)** | **`96.7%` of 100 MHz FCLK0** (`100/100 PASS`) |
| **`ICONT 100` (100-Frame IFFT)** | — | — | — | **`1,058.62 us` (`96.73 MS/s`)** | **`96.7%` of 100 MHz FCLK0** (`100/100 PASS`) |
| **Steady-State 프레임당 처리율** | — | — | **`99.56 MS/s`** (`5 cyc` stall) | **`99.01 MS/s`** (`10.34 us/frame`) | **이론 한계(100 MS/s)의 `99.0%` 달성** |
| **`CONT 100` (`N=256` FFT)** | — | — | `98.56 MS/s` (steady) | **`275.04 us` (`93.08 MS/s`)** | **`93.1%` of FCLK0** (`100/100 PASS`, `-57.64 dB`) |
| **단일 프레임 `RUN7` (`N=1024`)** | `47.5 us` | `39.49 us` | — | **`34.88 us`** | CPU 재무장 오버헤드 제거 |

- 모든 연속 SG 체인에서 `MM2S_DMASR = 0x0001100A`, `S2MM_DMASR = 0x0001100A` (`Idle=1, SGIncld=1, IOC_Irq=1`, 오류 0건, 프레임 간 CPU 폴링 0회) 확인.

---

## 3. 최대 동작 가능 클록 (STA) 및 리소스 사용량 (Vivado 2025.2)

### 3.1 Static Timing Analysis (Post-Implementation Routed)
| 대상 설계 | 제약 클록 | WNS (Setup) | WHS (Hold) | 최소 주기 ($T_{\min}$) | 최대 동작속도 ($F_{\max}$) | 위반 엔드포인트 |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: |
| **단독 `axi_fft_top` 코어** | 150 MHz (`6.667 ns`) | `-2.580 ns` | **`+0.038 ns`** | `9.247 ns` | **108.14 MHz** | Hold 0건 |
| **Zynq SoC + Simple DMA + ILA 4096** *(참고: 이전 빌드)* | 100 MHz (`10.000 ns`) | `+0.501 ns` | `+0.029 ns` | `9.499 ns` | 105.27 MHz | 0건 |
| **Zynq SoC + Scatter-Gather DMA + ILA 4096** *(최종 빌드)* | 100 MHz (`10.000 ns`) | **`+0.331 ns`** | **`+0.019 ns`** | `9.669 ns` | **103.42 MHz** | **0건 (58,429 endpoints 전부 PASS)** |

### 3.2 FPGA 리소스 사용량 비교 (XC7Z020-1CLG400C)
| 리소스 항목 | 가용량 (XC7Z020) | 단독 `axi_fft_top` 코어 | Simple DMA SoC (+ ILA) | **Scatter-Gather DMA SoC (+ ILA)** | 비고 |
| :--- | :---: | :---: | :---: | :---: | :--- |
| **Slice LUTs (Total)** | 53,200 | **6,944 (13.05%)** | 14,466 (27.19%) | **16,372 (30.77%)** | SG 엔진 + 3-Port SmartConnect `+1,906 LUT` |
| └ LUT as Logic | 53,200 | 4,462 (8.39%) | 10,808 (20.32%) | 12,460 (23.42%) | 인라인 Twiddle ROM 포함 |
| └ LUT as Memory (LUTRAM) | 17,400 | 2,482 (14.26%) | 3,658 (21.02%) | 3,912 (22.48%) | Ping-Pong 비트반전/지연 버퍼 |
| **Slice Registers (FF)** | 106,400 | **1,743 (1.64%)** | 12,954 (12.17%) | **16,125 (15.16%)** | |
| **Block RAM Tile (BRAM)** | 140 | **0 (0.00%)** | 17.5 (12.50%) | **21.5 (15.36%)** | SoC BRAM은 ILA 4096 + SG DMA FIFO 용도 |
| **DSP48E1 Slices** | 220 | **16 (7.27%)** | 16 (7.27%) | **16 (7.27%)** | 4개 복소 곱셈기 × 4 DSP |

- 상세 원본 리포트: `vivado_2025_2_timing_summary_routed.txt`, `vivado_2025_2_utilization_placed.txt`, `vivado_2025_2_axi_fft_top_standalone_sta.txt`, `vivado_2025_2_axi_fft_top_standalone_util.txt`, `xsim_axi_vip_sg_report.txt`

---

## 4. 사용된 내부 / 외부 인터페이스

- **내부 인터페이스**:
  - **AXI4-Stream Data Slave/Master** (`s_axis_data`, `m_axis_data` — `TDATA={Im,Re}`, `TUSER=xk_index`, `TLAST`, `TVALID/TREADY`)
  - **AXI4-Stream Config / Status** (`s_axis_config` via `axi_gpio_0` + 프레임 경계 안전 큐잉, `m_axis_status` 뱅크별 오버플로 격리)
  - **AXI4-Lite** (`M_AXI_GP0` → `axi_gp_smc` → `axi_dma_0`, `axi_gpio_0`)
  - **AXI4 High-Performance 64-bit Scatter-Gather** (`axi_dma_0` `M_AXI_MM2S` + `M_AXI_S2MM` + **`M_AXI_SG`** → 3-Port `axi_smc` → `S_AXI_HP0` DDR3)
  - **System ILA (`system_ila_0`)**: `SLOT_0_AXIS` (MM2S), `SLOT_1_AXIS` (S2MM), `probe0..5` (Config 워드, Valid 펄스, `event_frame_started`, 에러 이벤트 3종)
- **외부 인터페이스**:
  - **DDR3L 32-bit** (1 GB, 533.33 MHz), **UART1** (`MIO 48..49`, 115200 bps 대화형 콘솔), **JTAG** (XSDB 브링업 & 실시간 ILA 디버그), **SD Card** (`BOOT.bin` 독립 부팅)

---

## 5. 기본 규격 충족 확인

- **최대 FFT Size**: `1024-point` 지원
- **가변 FFT Size 런타임 전환**: `1024 / 256 / 64` (하드웨어 리셋 없이 프레임 경계에서 안전 전환 — `tb_axi_fft_stress` TEST 6/8 및 `tb_axi_fft_matrix` 9종 전수 `0 LSB` 검증 완료)
- **FFT / IFFT 양방향 지원**: `FWD_INV` 비트로 실시간 전환
- **출력 순서**: **Natural Order** (Ping-Pong `bit_reverse_buffer` 내장, `TUSER = 0..N-1`)

---

## 6. 전 테스트벤치 및 실보드 3자 0 LSB 교차 검증 증빙

### 6.1 RTL & AXI VIP Behavioral Simulation 전체 회귀 (Vivado 2025.2 XSim)
| 테스트벤치 | 검증 범위 | 결과 |
| :--- | :--- | :---: |
| **`tb_axi_fft.v`** | 6종 기본 시나리오 (Impulse, DC, 4-Tone, Gaussian N=1024/256/64) | **6/6 PASS** (Bit-Accurate) |
| **`tb_axi_fft_stress.sv`** | 9종 스트레스 (백프레셔, 희소 입력, IFFT, `-32768` 포화/오버플로, 이벤트, 리셋 없는 전환, 프레임 중간 설정 전환, 뱅크별 오버플로 격리) | **9/9 PASS** (`FAIL=0, PROTO_ERR=0, X_ERR=0`) |
| **`tb_axi_fft_custom.sv`** | 4프레임 복합 (`tone` + `random` + `impulse` + `constant`, $N=1024$, FFT & IFFT) 전 스테이지(Pair 0~4) + 출력 | **PASS (`24,576 / 24,576` pts `0 LSB`, idle gap `0`, event error `0`)** |
| **`tb_axi_fft_matrix.sv`** | 38개 조합 매트릭스 (Phase `0..270°` × Amp `0.1..0.999` × Tone `DC~Nyquist~1023` × FFT/IFFT × **무리셋 $N$ 전환 9종 전수 + FFT↔IFFT 전환**) | **38/38 PASS (`23,360` pts 전부 `0 LSB`, `ev_err=0`)** |
| **`tb_axi_vip_fft.sv`** | AXI Master/Slave VIP + Simple DMA 서브시스템 | **3/3 PASS** (AMBA AXI4 위반 0건) |
| **`tb_axi_vip_fft_sg.sv`** | **AXI VIP PS + AXI DMA Scatter-Gather (`M_AXI_SG/MM2S/S2MM`) + `axi_fft_0` + DDR3 VIP** (4-Fr `N=256` FFT, 10-Fr `N=1024` FFT, 4-Fr `N=64` IFFT, Random DDR Backpressure) | **4/4 PASS (`99.56 MS/s` steady S2MM, `81.19 MS/s` 10-fr wall-clock, `5 cyc` inter-frame stall, 오류 0건)** |

### 6.2 실보드 `CUSTOM` 모드 0 LSB & 독립 Double-Precision DFT 교차 검증
- **3자 `0 LSB` Bit-Exact 일치 (`demo/compare_points.py`)**: C 시뮬레이터(`fft_sim_custom.exe`), Vivado RTL(`tb_axi_fft_custom.sv`), Zybo Z7-20 실보드(`CUSTOM`) 간 전 스테이지/전 프레임/전 포인트 **`MAX_DIFF 0 LSB -> PASS`**
- **독립 Double-Precision DFT 검증 (`demo/verify_mse.py`)**: SG 실보드 `CUSTOM` 2-Frame `N=256` IFFT (`tone 10 40` + `random seed 2`) 검증 결과 Frame 0 `-59.49 dB`, Frame 1 `-73.37 dB` (**PASS**)
- **SG 실보드 `CUSTOM` 4-Frame `N=1024` FFT**: 단일 자율 SG 체인 `66.01 us` (`62.05 MS/s`), Tone `-60.38 dB`, Gaussian `-49.48 dB`, DC `-99.99 dB (0.00 LSB)`
