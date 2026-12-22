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
