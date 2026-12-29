#!/bin/bash
echo "=== runtime build (log 2)"
tail -4 /root/runtime_build2.log 2>/dev/null
echo "=== binario"
ls -la /root/PS2Recomp/build_runtime/ps2xRuntime/ps2EntryRunner 2>/dev/null || echo SEM_BINARIO
echo "procs: lto=$(pgrep -c lto1) cc1plus=$(pgrep -c cc1plus) ninja=$(pgrep -c ninja) c++=$(pgrep -c -f '/usr/bin/c\+\+')"
echo "=== eerecomp"
ls -la /root/eerecomp_audit 2>&1 | head -8
