#!/usr/bin/bash
# Keep system.slice hugetlb 2M limits unlocked for the DOCA/OVS datapath.
# At boot the cgroup files do not exist until kubelet enables the +hugetlb
# controller, and the value then materializes as 0 — ovs-vswitchd (a systemd
# service in system.slice) cannot RESERVE hugepage memory with rsvd.max=0
# and DOCA/EAL init fails. A one-shot cannot win that race; watch and
# converge, forever. (Same recipe as the GB300 runbook's hugetlb-unlock v2.)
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
