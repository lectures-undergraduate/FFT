@echo off
setlocal
rem run_xsdb_bringup.bat - one-click Zybo Z7-20 FFT bring-up via XSDB
rem Put this file AND fft_xsdb_bringup.tcl in the submission folder, then:
rem   .\run_xsdb_bringup.bat
rem It finds xsdb.bat in the Vivado install, points FFT_ROOT at the
rem parent of submission\, and runs the Tcl bring-up:
rem   fpga bitstream -> ARM #0 rst -> ps7_init -> ps7_post_config
rem   -> dow fft_hw_test.elf -> con
rem After it finishes: open the UART terminal (115200 8N1), expect
rem FFT[N=1024]> prompt. Then Vivado Hardware Manager > Open Target
rem only (do NOT Program Device) to see hw_ila_1.

set "SCRIPT_DIR=%~dp0"
set "FFT_ROOT=%SCRIPT_DIR%..\.."
set "TCL=%SCRIPT_DIR%fft_xsdb_bringup.tcl"

if not exist "%TCL%" (
  echo [ERROR] fft_xsdb_bringup.tcl not found next to this .bat
  echo         Put both files in the submission folder.
  pause
  exit /b 1
)

set "XSDB="
for %%D in (
  "C:\AMDDesignTools\2025.2\Vivado\bin\xsdb.bat"
  "C:\Xilinx\Vivado\2025.2\bin\xsdb.bat"
  "C:\AMDDesignTools\2025.1\Vivado\bin\xsdb.bat"
  "C:\Xilinx\Vivado\2025.1\bin\xsdb.bat"
) do if exist %%D set "XSDB=%%~D"

if "%XSDB%"=="" (
  where xsdb.bat >nul 2>nul && set "XSDB=xsdb.bat"
)
if "%XSDB%"=="" (
  echo [ERROR] xsdb.bat not found. Check your Vivado install path
  echo         and add it to the list in this .bat.
  pause
  exit /b 1
)

echo XSDB     = %XSDB%
echo FFT_ROOT = %FFT_ROOT%
echo Running bring-up... board must be powered and JTAG connected.
call "%XSDB%" "%TCL%"
echo.
echo Done. Open UART terminal 115200 8N1, expect FFT[N=1024]^> prompt.
pause
endlocal
