@echo off
wsl.exe -e python3 "/mnt/c/Users/hhhel.DESKTOP-3QIFGGI/Documents/Recomp360/0. PROGRAM/x360_build.py" || goto end
wsl.exe -e python3 "/mnt/c/Users/hhhel.DESKTOP-3QIFGGI/Documents/Recomp360/0. PROGRAM/x360_xex.py"
:end
pause
