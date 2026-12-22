# nvidia-peermem (GPU Direct RDMA for NCCL)

NCCL 2.32 on CX-8 fails with "mlx5dv_reg_dmabuf_mr ... error 524" without
nvidia-peermem. The driver container never builds it on this cluster because
MOFED userspace/peer_mem.h is not on the host (mlx5 comes from the el10nv
in-tree DOCA OFED backport). The kernel DOES export the peer-memory interface,
so build peermem inside the driver pod's toolkit container:

    ./peermem-build.sh          # builds + publishes to the fw-http docroot
    ./peermem-load.sh compute-tray-3
    ./peermem-load.sh compute-tray-12

Gotchas discovered the hard way:
- the tree build ("make" in the driver kernel dir) produces a HOLLOW module:
  its conftest can't find ib_register_peer_memory_client in the devel
  Module.symvers (the symbols are exported unlisted there), so the
  registration code is compiled OUT - the module "loads" a useless shell.
- the standalone build needs placeholder symvers lines (trailing TAB!) and a
  stub conftest.h with NV_MLNX_IB_PEER_MEM_SYMBOLS_PRESENT=1
- modpost 6.12 needs 5-field symvers lines; a 4-field line -> "parse error in
  symbol dump file"
- loading needs MODULE_INIT_IGNORE_MODVERSIONS (our placeholder crcs):
  insmod fails with "Invalid parameters"; modprobe -f needs /lib/modules
  which is READ-ONLY on RHCOS -> use fmodload instead
- SELinux: chcon -t modules_object_t the .ko (EPERM otherwise)
- driver DS restarts and node reboots UNLOAD it: re-run peermem-load.sh

Boot persistence:
- peermem-load.service (enabled on both nodes) runs /var/lib/peermem/peermem-load.sh
  at boot: waits for the driver DS to load nvidia+ib_core (up to 15 min),
  then fmodloads the module. Tested end-to-end (rmmod -> systemctl start).
- The service hard-checks the kernel version and refuses a stale .ko:
  rebuild with peermem-build.sh after any OS image / driver version change.
Files on nodes: /var/lib/peermem/{nvidia-peermem.ko,fmodload,peermem-load.sh}
