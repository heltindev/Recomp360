@echo off
wsl.exe -e python3 "/mnt/c/Users/hhhel.DESKTOP-3QIFGGI/Documents/Recomp360/0. PROGRAMA/x360_build.py" || goto fim
wsl.exe -e python3 "/mnt/c/Users/hhhel.DESKTOP-3QIFGGI/Documents/Recomp360/0. PROGRAMA/x360_xex.py"
:fim
pause
