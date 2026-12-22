#!/usr/bin/env bash
# usage: peermem-load.sh <node>   (e.g. compute-tray-3)
set -euo pipefail
export KUBECONFIG=${KUBECONFIG:-$HOME/workspaces/spectrumx/kubeconfig-cp-7}
oc debug node/$1 -- chroot /host bash -c '
  mkdir -p /var/lib/peermem
  curl -sf http://172.16.0.1:8000/nvidia-peermem.ko -o /var/lib/peermem/nvidia-peermem.ko
  curl -sf http://172.16.0.1:8000/fmodload -o /var/lib/peermem/fmodload
  chmod 755 /var/lib/peermem/fmodload
  chcon -t modules_object_t /var/lib/peermem/nvidia-peermem.ko
  if lsmod | grep -q nvidia_peermem; then
    echo "already loaded"
  else
    /var/lib/peermem/fmodload /var/lib/peermem/nvidia-peermem.ko
  fi
  lsmod | grep nvidia_peermem || { echo "LOAD FAILED"; exit 1; }
' 2>&1 | grep -vE "^Starting|^To use|^If you|^Removing|^Temporary"
