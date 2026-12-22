#!/usr/bin/bash
# Post-rollout verification for mc-acs-gpudirect (run ON a worker node as root,
# or: oc debug node/<tray> -- chroot /host bash <this script>)
# We do not have rdma_topo on this image, so verify manually:
#   1) /proc/cmdline keeps the full pci=config_acs arg AND hugepages/iommu args
#   2) ACS control registers show the selective policy (xx111x0 / xx110x1 / xx101x1)
#   3) CX8 Data-Direct DMA controllers share IOMMU groups with the GPUs
echo "=== 1) cmdline args ==="
grep -oE 'pci=config_acs="[^"]*"' /proc/cmdline | head -c 120; echo " ...(truncated)"
for a in default_hugepagesz=2M hugepages=0:2048,1:2048 iommu.passthrough=1; do
  grep -q "$a" /proc/cmdline && echo "  OK  $a" || echo "  MISSING! $a"
done
echo
echo "=== 2) ACS control registers (expect xx111x0 roots / xx110x1,xx101x1 DSPs) ==="
for bdf in 0008:00:00.0 0008:02:00.0 0008:02:03.0 0009:00:00.0 0009:02:00.0 \
           0009:02:01.0 0018:00:00.0 0018:02:00.0 0018:02:03.0 0019:00:00.0 \
           0019:02:00.0 0019:02:01.0; do
  v=$(setpci -s $bdf ECAP_ACS+0x6.w 2>/dev/null)
  printf "  %-14s ACS=%s\n" "$bdf" "${v:-none}"
done
echo
echo "=== 3) IOMMU groups: GPUs (10de) vs CX8 Data-Direct (0008/0009/0018/0019 DMA ctrl) ==="
for g in /sys/kernel/iommu_groups/*; do
  devs=$(for d in $g/devices/*; do
    v=$(cat $d/vendor 2>/dev/null); b=$(basename $d)
    [ "$v" = "0x10de" ] && echo "    GPU $b" >> /tmp/.acsmap
    case $b in 0008:*|0009:*|0018:*|0019:*)
      c=$(cat $d/class 2>/dev/null)
      [[ "$c" == *"1018"* ]] && echo "    DD-DMA $b (group $(basename $g))" >> /tmp/.acsmap ;;
    esac
  done)
done
cat /tmp/.acsmap 2>/dev/null; rm -f /tmp/.acsmap
echo
echo "=== 4) NCCL Data-Direct payoff test (after pods are up) ==="
echo "Run all_reduce_perf WITHOUT NCCL_IB_DATA_DIRECT=0 and watch for"
echo "'mlx5dv_reg_dmabuf_mr failed with error 524' - it should be GONE."
