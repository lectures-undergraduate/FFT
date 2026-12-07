# Zybo Z7-20 Real-Hardware Porting, Vitis ARM Verification & Live System ILA Analysis

Digilent **Zybo Z7-20 (`xc7z020clg400-1`)** 실보드 포팅, Vitis 2024.2 ARM Cortex-A9 C 검증 및 실시간 System ILA 캡처 결과물입니다.

## 주요 수정 및 개선 사항
1. **`twiddle_rom.v` 합성 버그 수정**: 기존 `$readmemh("twiddle_1024.hex")`가 OOC 합성 시 누락되어(`CRITICAL WARNING: [Synth 8-4445]`) 모든 트위들 팩터가 `1+j0`로 합성되던 문제를 1,024-entry 인라인 합성 ROM(`case`)으로 수정.
2. **System ILA 통합 Block Design (`design_1`)**: `axi_dma_0` ↔ `axi_fft_0` 양방향 AXI4-Stream (`SLOT_0_AXIS`, `SLOT_1_AXIS`) 및 Config/Event 6개 프로브(4,096-depth) 연결, GPIO Ch2[1]을 통한 소프트웨어 FFT 리셋 경로 추가.
3. **Vitis 2024.2 ARM C 앱 (`vitis/src/main_zybo_hw_test.c`)**:
   - SDF 파이프라인 플러시 데드락 방지를 위한 2-Frame DMA 전송(Frame 1 데이터 + Frame 2 플러시)
   - ARM Cortex-A9 온보드 `double` Cooley-Tukey 레퍼런스 대비 실시간 Normalized MSE(dB) 자동 판정

## 실보드 UART(`COM4`, 115200bps) 검증 결과 — 7/7 PASS
| 시나리오 | 크기 ($N$) | Peak Bin | Normalized MSE | DMA 시간 | 판정 |
| :--- | :---: | :---: | :---: | :---: | :---: |
| 1. Impulse | 1024 | 0 | -59.67 dB | 10.13 us | PASS |
| 2. Constant DC | 1024 | 0 | -75.77 dB | 9.94 us | PASS |
| 3. 4-Tone (`k=12,35,88,150`) | 1024 | 12 | -51.60 dB | 9.92 us | PASS |
| 4. Gaussian Noise | 1024 | 163 | -48.96 dB | 9.97 us | PASS |
| 5. Variable Gaussian | 256 | 250 | -55.52 dB | 3.96 us | PASS |
| 6. Variable Gaussian | 64 | 39 | -61.94 dB | 2.18 us | PASS |
| 7. Inverse FFT (`FWD_INV=0`) | 64 | 40 | -53.19 dB | 2.23 us | PASS |

## 실시간 System ILA 캡처 요약 (`ila_capture/fft_live_capture.ila`)
- **4-Tone ($N=1024$) 실측 스펙트럼 피크**: `k=12, 35, 88, 150` → `3605`, 대칭 `k=1012, 989, 936, 874` → `3604` (이론치 `3604.4`)
- **실측 파이프라인 지연**: `2,307` cycles (`23.07 us @ 100 MHz`)
- **실측 DDR3 백프레셔**: S2MM 측 5사이클 `tready=0` stall 무손실 흡수 확인 (`axis_skid_buffer`)
- **타이밍 클로저 (Post-Route @ 100 MHz)**: `WNS = +0.443 ns`, `WHS = +0.014 ns`

## 포함된 파일
- `axi_fft_zybo_ila_lightweight.zip` (1.63 MB): 불필요한 `.runs`/`.gen` 캐시를 제외한 경량 Vivado 프로젝트 아카이브 (압축 해제 후 `.xpr` → **Open Block Design**으로 전체 다이어그램 즉시 확인 가능)
- `axi_fft_zybo_ila.bit`, `axi_fft_zybo_ila.ltx`, `axi_fft_zybo_ila.xsa`: 실보드 비트스트림, ILA 프로브, 하드웨어 플랫폼
- `timing_summary.rpt`, `utilization.rpt`: Post-Route 타이밍 및 리소스 리포트
- `ila_capture/fft_live_capture.ila`, `ila_capture/fft_live_capture.csv`: 실시간 캡처 ILA 파형 원본 및 CSV
