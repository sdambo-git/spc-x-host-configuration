#!/usr/bin/bash
# deployed to /var/lib/peermem/peermem-load.sh on each node; called by
# peermem-load.service at boot. Waits for the GPU driver DS to finish
# building/loading nvidia + ib_core, then loads nvidia-peermem via fmodload.
K=$(uname -r)
[ "$K" = "6.12.0-265.31.el10nv.aarch64+64k" ] || { echo "kernel changed ($K) - rebuild nvidia-peermem first"; exit 1; }
[ -d /sys/module/nvidia_peermem ] && { echo already-loaded; exit 0; }
for i in $(seq 1 90); do
  [ -d /sys/module/nvidia ] && [ -d /sys/module/ib_core ] && break
  echo "waiting for nvidia/ib_core..."
  sleep 10
done
[ -d /sys/module/nvidia ] || { echo "nvidia never appeared"; exit 1; }
mkdir -p /var/lib/peermem
[ -f /var/lib/peermem/nvidia-peermem.ko ] || {
  for i in 1 2 3 4 5; do
    curl -sf http://172.16.0.1:8000/nvidia-peermem.ko -o /var/lib/peermem/nvidia-peermem.ko && break
    sleep 10
  done
}
[ -f /var/lib/peermem/fmodload ] || {
  for i in 1 2 3 4 5; do
    curl -sf http://172.16.0.1:8000/fmodload -o /var/lib/peermem/fmodload && break
    sleep 10
  done
}
[ -f /var/lib/peermem/nvidia-peermem.ko ] || { echo "no .ko available"; exit 1; }
chmod 755 /var/lib/peermem/fmodload
chcon -t modules_object_t /var/lib/peermem/nvidia-peermem.ko 2>/dev/null
exec /var/lib/peermem/fmodload /var/lib/peermem/nvidia-peermem.ko
