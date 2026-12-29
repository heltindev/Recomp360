#!/bin/bash
# Relanca o link do runtime PC em background no WSL (setsid: sobrevive ao fim do wsl.exe).
cd /root/PS2Recomp || exit 1
setsid bash -c 'cd /root/PS2Recomp && cmake --build build_runtime -j 6 > /root/runtime_build2.log 2>&1; echo EXIT=$? >> /root/runtime_build2.log' < /dev/null > /dev/null 2>&1 &
sleep 2
ls -la /root/runtime_build2.log 2>&1
pgrep -c ninja
