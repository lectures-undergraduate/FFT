# AXI FFT IP Core & Zynq-7000 SoC Evaluation Report (Vivado / Vitis 2025.2)

- **Target Board**: Digilent Zybo Z7-20 (`xc7z020clg400-1`)
- **Tool Version**: AMD Vivado 2025.2 & Vitis 2025.2
- **Architecture**: 10-Stage (5-Pair) Radix-$2^2$ SDF Pipelined Streaming FFT (`N in {64, 256, 1024}`) + Ping-Pong Natural Order Buffer + Frame-Boundary Config Queueing + Per-Bank Overflow Isolation + AXI DMA (`c_sg_length_width = 23`, up to 8 MB single burst) + System ILA (4096-depth)

---

## 1. Fixed-Point Design 성능 (Normalized MSE <= -40 dB)

Zybo Z7-20 실보드에서 ARM Cortex-A9 PS ↔ AXI DMA (`HP0`, `c_sg_length_width = 23`) ↔ `axi_fft_0` 루프백으로 측정한 결과입니다 (UART `COM4`, 115200 bps 실측, SLCR 클럭 자동 보정: `CPU = 666.67 MHz`, `GlobalTimer = 333.33 MHz`, `FCLK0 = 100.00 MHz`):

| 시나리오 | FFT Size ($N$) | Peak Bin | 실측 Normalized MSE | DMA Wall-Clock | Core Streaming ($N/F_{\text{CLK}}$) | 기준 | 판정 |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: | :---: |
| 1. Impulse ($\delta[n]$) | 1024 | 0 | **-59.67 dB** | 39.74 us | 10.24 us | $\le -40\text{ dB}$ | **PASS** |
| 2. Constant (DC) | 1024 | 0 | **-75.77 dB** | 39.50 us | 10.24 us | $\le -40\text{ dB}$ | **PASS** |
| 3. 4-Tone (`k=12,35,88,150`) | 1024 | 12 | **-51.60 dB** | 39.49 us | 10.24 us | $\le -40\text{ dB}$ | **PASS** |
| 4. Complex Gaussian Noise | 1024 | 163 | **-48.96 dB** | 39.72 us | 10.24 us | $\le -40\text{ dB}$ | **PASS** |
| 5. Variable Gaussian Noise | 256 | 250 | **-55.52 dB** | 15.90 us | 2.56 us | $\le -40\text{ dB}$ | **PASS** |
| 6. Variable Gaussian Noise | 64 | 39 | **-61.94 dB** | 8.83 us | 0.64 us | $\le -40\text{ dB}$ | **PASS** |
| 7. Inverse FFT (`FWD_INV=0`) | 64 | 40 | **-53.19 dB** | 8.88 us | 0.64 us | $\le -40\text{ dB}$ | **PASS** |

- **추가 실시간 대화형 톤 검증 (실보드)**:
  - `TONE 20 100 300 500` (`Config=0x57FF`, FFT): **-60.38 dB** (`MaxErr=1.43 LSB`, `DMA=39.72 us`, `Core=10.24 us`)
  - `ITONE 20 100 300 500` (`Config=0x5006`, IFFT, `scale_sch=0x003`): **-66.14 dB** (`MaxErr=4.12 LSB`, `DMA=39.68 us`, `Core=10.24 us`)
- **원본 로그**: `zybo_z7_20_interactive_demo_log.txt`

---

## 2. Throughput 및 연속 블록 처리 성능

- **FFT 코어 이론/RTL 처리율**: **1 Sample / Clock Cycle** (`100.0 MS/s @ 100 MHz`, $N=1024$ 프레임당 `10.24 us`)
- **연속 블록 간 입력 정지 시간**: **0 Clock Cycles** (Ping-Pong `bit_reverse_buffer` + `axis_skid_buffer`, XSim `tb_axi_fft_custom` 및 ILA `ila_cont_pair.csv`로 `idle(valid=0) = 0 cycles` 실측 확인)
- **실보드 10프레임 단일 연속 버스트 실측 (`axi_dma_0 c_sg_length_width = 23`, 11프레임 단일 MM2S 전송)**:
  - **`CONT 10` (FFT, N=1024)**: `10/10 PASS` | `Worst MSE = -51.60 dB` | `1 single-burst transfer (10 data + 1 flush)` | **`DMA total = 173.59 us` (`17.36 us/frame`, `58.99 MS/s`)** | Core `10.24 us/frame (100.0 MS/s)`
  - **`ICONT 10` (IFFT, N=1024)**: `10/10 PASS` | `Worst MSE = -72.80 dB` | `1 single-burst transfer (10 data + 1 flush)` | **`DMA total = 173.09 us` (`17.31 us/frame`, `59.16 MS/s`)** | Core `10.24 us/frame (100.0 MS/s)`
  - *(기존 `c_sg_length_width=14` 5회 분할 `38.77 MS/s` 대비 단일 버스트 확장으로 시스템 실효 처리율 **+52% 향상**)*

---

## 3. 최대 동작 가능 클록 (STA) 및 리소스 사용량 (Vivado 2025.2)

### 3.1 Static Timing Analysis (Post-Implementation Routed)
| 대상 설계 | 제약 클록 | WNS (Setup) | WHS (Hold) | 최소 주기 ($T_{\min}$) | 최대 동작속도 ($F_{\max}$) | 위반 엔드포인트 |
| :--- | :---: | :---: | :---: | :---: | :---: | :---: |
| **단독 `axi_fft_top` 코어** | 150 MHz (`6.667 ns`) | `-2.580 ns` | **`+0.038 ns`** | `9.247 ns` | **108.14 MHz** | Hold 0건 |
| **Zynq SoC + System ILA (4096-depth)** *(Phase 1 최신, `c_sg_length_width=23`)* | 100 MHz (`10.000 ns`) | **`+0.501 ns`** | **`+0.029 ns`** | `9.499 ns` | **105.27 MHz** | **0건 (Setup/Hold/PW 전부 PASS)** |

### 3.2 FPGA 리소스 사용량 비교 (XC7Z020-1CLG400C)
| 리소스 항목 | 가용량 (XC7Z020) | 단독 `axi_fft_top` 코어 | 전체 Zynq SoC (+ DMA + ILA 4096) | 비고 |
| :--- | :---: | :---: | :---: | :--- |
| **Slice LUTs (Total)** | 53,200 | **6,944 (13.05%)** | **14,466 (27.19%)** | 경량 파이프라인 |
| └ LUT as Logic | 53,200 | 4,462 (8.39%) | 10,808 (20.32%) | 인라인 Twiddle ROM 포함 |
| └ LUT as Memory (LUTRAM) | 17,400 | 2,482 (14.26%) | 3,658 (21.02%) | Ping-Pong 비트반전/지연 버퍼 |
| **Slice Registers (FF)** | 106,400 | **1,743 (1.64%)** | **12,954 (12.17%)** | |
| **Block RAM Tile (BRAM)** | 140 | **0 (0.00%)** | **17.5 (12.50%)** | SoC BRAM은 ILA 4096 + DMA FIFO 용도 |
| **DSP48E1 Slices** | 220 | **16 (7.27%)** | **16 (7.27%)** | 4개 복소 곱셈기 × 4 DSP |

- 상세 원본 리포트: `vivado_2025_2_timing_summary_routed.txt`, `vivado_2025_2_utilization_placed.txt`, `vivado_2025_2_axi_fft_top_standalone_sta.txt`, `vivado_2025_2_axi_fft_top_standalone_util.txt`

---

## 4. 사용된 내부 / 외부 인터페이스

- **내부 인터페이스**:
  - **AXI4-Stream Data Slave/Master** (`s_axis_data`, `m_axis_data` — `TDATA={Im,Re}`, `TUSER=xk_index`, `TLAST`, `TVALID/TREADY`)
  - **AXI4-Stream Config / Status** (`s_axis_config` via `axi_gpio_0` + 프레임 경계 안전 큐잉, `m_axis_status` 뱅크별 오버플로 격리)
  - **AXI4-Lite** (`M_AXI_GP0` → `axi_gp_smc` → `axi_dma_0`, `axi_gpio_0`)
  - **AXI4 High-Performance 64-bit** (`axi_dma_0` MM2S/S2MM `c_sg_length_width=23` → `axi_smc` → `S_AXI_HP0` DDR3)
  - **System ILA (`system_ila_0`)**: `SLOT_0_AXIS` (MM2S), `SLOT_1_AXIS` (S2MM), `probe0..5` (Config 워드, Valid 펄스, `event_frame_started`, 에러 이벤트 3종)
- **외부 인터페이스**:
  - **DDR3L 32-bit** (1 GB, 533.33 MHz), **UART1** (`MIO 48..49`, 115200 bps 대화형 콘솔), **JTAG** (XSDB 브링업 & 실시간 ILA 디버그), **SD Card** (`BOOT.bin` 독립 부팅)

---

## 5. 기본 규격 충족 확인

- **최대 FFT Size**: `1024-point` 지원
- **가변 FFT Size 런타임 전환**: `1024 / 256 / 64` (하드웨어 리셋 없이 프레임 경계에서 안전 전환 — `tb_axi_fft_stress` TEST 6/8 `0 LSB` 검증 완료)
- **FFT / IFFT 양방향 지원**: `FWD_INV` 비트로 실시간 전환
- **출력 순서**: **Natural Order** (Ping-Pong `bit_reverse_buffer` 내장, `TUSER = 0..N-1`)

---

## 6. 전 테스트벤치 및 실보드 3자 0 LSB 교차 검증 증빙

### 6.1 RTL Behavioral Simulation 전체 회귀 (Vivado 2025.2 XSim)
| 테스트벤치 | 검증 범위 | 결과 |
| :--- | :--- | :---: |
| **`tb_axi_fft.v`** | 6종 기본 시나리오 (Impulse, DC, 4-Tone, Gaussian N=1024/256/64) | **6/6 PASS** (Bit-Accurate) |
| **`tb_axi_fft_stress.sv`** | 9종 스트레스 (백프레셔, 희소 입력, IFFT, `-32768` 포화/오버플로, 이벤트, 리셋 없는 전환, 프레임 중간 설정 전환, 뱅크별 오버플로 격리) | **9/9 PASS** (`FAIL=0, PROTO_ERR=0, X_ERR=0`) |
| **`tb_axi_fft_custom.sv`** | 4프레임 복합 (`tone` + `random` + `impulse` + `constant`, $N=1024$, FFT & IFFT) 전 스테이지(Pair 0~4) + 출력 | **PASS (`24,576 / 24,576` pts `0 LSB`, idle gap `0`, event error `0`)** |
| **`tb_axi_fft_matrix.sv`** | 38개 조합 매트릭스 (Phase `0..270°` × Amp `0.1..0.999` × Tone `DC~Nyquist~1023` × FFT/IFFT × **무리셋 $N$ 전환 9종 전수 + FFT↔IFFT 전환**) | **38/38 PASS (`23,360` pts 전부 `0 LSB`, `ev_err=0`)** |
| **`tb_axi_vip_fft.sv`** | AXI Master/Slave VIP + 실제 `axi_dma_0`/`axi_gpio_0`/`axi_fft_0` 통합 서브시스템 | **3/3 PASS** (AMBA AXI4 위반 0건) |

### 6.2 실보드 4프레임 `CUSTOM` 모드 0 LSB 교차 검증 (`demo/compare_points.py`)
- 동일 4프레임 입력 (`N=1024`, Frame 0: `tone 50 200 150 96`, Frame 1: `random seed 1`, Frame 2: `impulse n0=0`, Frame 3: `constant 0.5`)을 C 시뮬레이터(`fft_sim_custom.exe`), Vivado RTL(`tb_axi_fft_custom.sv`), Zybo Z7-20 실보드(`CUSTOM` 모드, 단일 버스트 `DMA = 83.22 us`)에서 각각 실행:
  - **C 모델 vs XSim RTL (`custom_all_points.txt` vs `rtl_all_points.txt`)**: `output` + `stage0..4` 총 **24,576 포인트 `MAX_DIFF 0 LSB -> PASS`**
  - **C 모델 vs 실보드 Zybo Z7-20 (`custom_all_points.txt` vs `board_all_points.txt`)**: `input` 4,096 + `output` 4,096 = 총 **8,192 포인트 `MAX_DIFF 0 LSB -> PASS`**
