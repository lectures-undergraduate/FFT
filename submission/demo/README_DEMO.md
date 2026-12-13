# FFT demo layout

Source files stay in their original places:

- `submission/1_High_Level_Simulator/c_model/fft_sim_custom.c`
  — interactive front-end (terminal input, file writing)
- `submission/1_High_Level_Simulator/c_model/fft_r22sdf_fixed_stage.c`
  — fixed-point model with stage dump (the actual computation)
- `submission/2_Vivado_Project/Testbench/tb_axi_fft_custom.sv`
  — behavioral testbench, added as a Vivado simulation source

Demo scripts live in `submission/demo/`:

- `fft_xsdb_bringup.tcl` — board bring-up (XSDB)
- `run_xsdb_bringup.bat` — board bring-up launcher
- `README_DEMO.md` — this file

Generated files all sit in `c_model/`, where `fft_sim_custom.exe`
runs: `custom_input/golden/stage*.hex`, `custom_config.txt` and
`custom_all_points.txt` and `rtl_all_points.txt` are written to
`demo/` (relative path `../../demo/` from `c_model/`), so both
all-points files sit next to the demo scripts. Input,
golden and RTL output are side by side; nothing is copied by hand.

## Demo order

1. Build the C simulator (visible compile, no batch script):

   ```
   cd 1_High_Level_Simulator\c_model
   gcc -O2 -Iinclude src\fft_float_ref.c src\twiddle_gen.c fft_r22sdf_fixed_stage.c fft_sim_custom.c -o fft_sim_custom.exe -lm
   ```

2. Run `.\fft_sim_custom.exe` (or double-click) and type the
   evaluator-chosen values in the terminal: N (1024/256/64),
   continuous frames, fft/ifft, tone positions k, and how the
   signal changes per frame. The variation parameters combine
   freely — phase step, k step and amplitude factor can all be
   non-trivial at once; `0 / 0 / 1 / 0` means identical frames.
   A non-zero random seed switches to per-frame random Gaussian
   (tones/phase/k/amp are then ignored, and the prompt says so).

3. Vivado: Relaunch Simulation, then Run All
   (`tb_axi_fft_custom` as simulation top). The testbench takes
   no input of its own — it reads the files the C program just
   wrote in `c_model/`, so the evaluator's numbers enter exactly
   once. Expect per-frame and per-stage `max_diff 0`, idle gap 0,
   event errors 0, `>>> PASS ... 0 LSB <<<`. A second `run all`
   after `$finish` only trips the watchdog TIMEOUT; that is not
   a failure — Relaunch instead.

4. Board: `cd demo`, `.\run_xsdb_bringup.bat`, then
   UART 115200 8N1, expect the `FFT[N=1024]>` prompt. Hardware
   Manager: Open Target only, do NOT Program Device.

## Checking any point afterwards (in `c_model/`)

No points are pre-selected. `custom_all_points.txt` (C model) and
`rtl_all_points.txt` (RTL) each record every stage, frame and
point, one per line. In VS Code, Ctrl+F finds any of them:

- `[stage2] frame=3 idx=35` — Pair 2, frame 3, sample 35
- `[output] frame=0 idx=20` — final output, frame 0, sample 20
- `[input] frame=1 idx=0` — input (C file only)

The same search string in both files lands on the same point.
