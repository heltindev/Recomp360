@echo off
for /f "delims=" %%i in ('wsl.exe wslpath -a "%~dp0x360_build.py"') do set BUILD=%%i
wsl.exe -e python3 "%BUILD%" || goto end
for /f "delims=" %%i in ('wsl.exe wslpath -a "%~dp0x360_xex.py"') do set XEX=%%i
wsl.exe -e python3 "%XEX%"
:end
pause
