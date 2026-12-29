#!/bin/bash
# Auditoria do EERecomp: clone raso em background (blobless) para ler licenca/README.
rm -rf /root/eerecomp_audit /root/eerecomp_clone.log
setsid bash -c 'git clone --depth 1 --filter=blob:none https://github.com/PS2-Recomp-Tool/EERecomp /root/eerecomp_audit > /root/eerecomp_clone.log 2>&1; echo EXIT=$? >> /root/eerecomp_clone.log' < /dev/null > /dev/null 2>&1 &
sleep 1
echo "clone iniciado"
