#!/usr/bin/env bash
# Deploys the hugetlb-unlock watcher (v2) on ONE worker node.
# Usage (from the repo root, with KUBECONFIG set):
#   oc debug node/compute-tray-3  -- chroot /host bash -s < config/hugetlb-unlock/deploy.sh
#   oc debug node/compute-tray-12 -- chroot /host bash -s < config/hugetlb-unlock/deploy.sh
# Idempotent: re-running refreshes the files and re-enables the service.
# This is deployed per-node (not a MachineConfig) — re-run after any node
# reprovision.
set -euxo pipefail

cat > /etc/hugetlb-unlock-watch.sh <<'WATCH'
#!/usr/bin/bash
# Keep system.slice hugetlb 2M limits unlocked for DPDK/DOCA (ovs doca ports).
# At boot the cgroup files do not exist until kubelet enables the +hugetlb
# controller, and the value then materializes as 0. A one-shot cannot win that
# race (runs too early -> ENOENT -> unit failed -> value reverts to 0 -> all
# doca port attaches get ENOMEM, xplane crashes, pods stuck ContainerCreating).
# So: watch and converge, forever.
while true; do
  for f in /sys/fs/cgroup/system.slice/hugetlb.2MB.rsvd.max \
           /sys/fs/cgroup/system.slice/hugetlb.2MB.max; do
    if [ -e "$f" ]; then
      v=$(cat "$f" 2>/dev/null)
      if [ "$v" != "max" ]; then
        if echo max > "$f" 2>/dev/null; then
          logger -t hugetlb-unlock "set $f = max (was $v)"
        fi
      fi
    fi
  done
  sleep 2
done
WATCH
chmod 755 /etc/hugetlb-unlock-watch.sh

cat > /etc/systemd/system/hugetlb-unlock.service <<'UNIT'
[Unit]
Description=Keep system.slice hugetlb 2M limits unlocked (DPDK/DOCA-OVS watcher)
# v2: watcher daemon. The v1 oneshot ran too early at boot (before kubelet
# enables the +hugetlb controller) and failed, letting rsvd.max revert to 0.

[Service]
Type=simple
ExecStart=/usr/bin/bash /etc/hugetlb-unlock-watch.sh
Restart=always
RestartSec=2

[Install]
WantedBy=multi-user.target
UNIT

systemctl daemon-reload
systemctl enable --now hugetlb-unlock.service
systemctl is-active hugetlb-unlock
