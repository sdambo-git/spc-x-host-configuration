#!/usr/bin/env bash
# Build nvidia-peermem.ko (for the running el10nv kernel) + fmodload, publish
# both to the fw-http docroot. Run on the bastion. Driver pod must be Running.
set -euo pipefail
export KUBECONFIG=${KUBECONFIG:-$HOME/workspaces/spectrumx/kubeconfig-cp-7}
N=nvidia-gpu-operator
DP=$(oc get pods -n $N -o wide --no-headers | grep nvidia-driver-daemonset | grep -m1 compute-tray | awk '{print $1}')
TK=openshift-driver-toolkit-ctr
DP="${DP%%[[:space:]]*}"

oc exec -n $N $DP -c nvidia-driver-ctr -- bash -c \
  "mkdir -p /mnt/shared-nvidia-driver-toolkit/pm-src && cp /usr/src/nvidia-*/kernel-open/nvidia-peermem/* /mnt/shared-nvidia-driver-toolkit/pm-src/"

oc exec -i -n $N $DP -c $TK -- bash -s <<'INNER'
set -e
KVT=$(uname -r)
KTREE=/mnt/shared-nvidia-driver-toolkit/drivers/NVIDIA-Linux-aarch64-620.70.10/kernel
B=/tmp/pmbuild
rm -rf $B && mkdir -p $B
cp /mnt/shared-nvidia-driver-toolkit/pm-src/nvidia-peermem.c \
   /mnt/shared-nvidia-driver-toolkit/pm-src/nv-p2p.h \
   /mnt/shared-nvidia-driver-toolkit/pm-src/peer_mem.h $B/
printf '#ifndef __NV_STUB__\n#define __NV_STUB__\n#define NV_MLNX_IB_PEER_MEM_SYMBOLS_PRESENT 1\n#endif\n' > $B/conftest.h
printf 'obj-m := nvidia-peermem.o\nccflags-y := -I%s -DNV_VERSION_STRING=\\"620.70.10\\" -UDEBUG -U_DEBUG -DNDEBUG\n' "$B" > $B/Makefile
# extern-only symvers: nvidia tree + placeholder entries (NOTE the trailing tab
# - modpost 6.12 requires 5 fields) for the two ib peer-memory symbols
grep -v '^$' $KTREE/Module.symvers > /tmp/pm-extra.symvers
printf "0x00000000\tib_register_peer_memory_client\tib_core\tEXPORT_SYMBOL\t\n" >> /tmp/pm-extra.symvers
printf "0x00000000\tib_unregister_peer_memory_client\tib_core\tEXPORT_SYMBOL\t\n" >> /tmp/pm-extra.symvers
make -C /lib/modules/$KVT/build M=$B KBUILD_EXTRA_SYMBOLS=/tmp/pm-extra.symvers modules
ls -la $B/nvidia-peermem.ko
# loader tool
cat > /tmp/fmodload.c
#include <fcntl.h>
#include <stdio.h>
#include <errno.h>
#include <string.h>
#include <unistd.h>
#include <sys/syscall.h>
#ifndef MODULE_INIT_IGNORE_MODVERSIONS
#define MODULE_INIT_IGNORE_MODVERSIONS 0x2
#endif
#ifndef MODULE_INIT_IGNORE_VERMAGIC
#define MODULE_INIT_IGNORE_VERMAGIC 0x1
#endif
int main(int argc, char **argv) {
    const char *params = (argc > 2) ? argv[2] : "";
    int fd = open(argv[1], O_RDONLY | O_CLOEXEC);
    if (fd < 0) { perror("open"); return 2; }
    long rc = syscall(SYS_finit_module, fd, params, MODULE_INIT_IGNORE_MODVERSIONS | MODULE_INIT_IGNORE_VERMAGIC);
    if (rc != 0) { fprintf(stderr, "finit_module failed: %s\n", strerror(errno)); return 1; }
    fprintf(stderr, "fmodload: OK (%s)\n", argv[1]);
    return 0;
}
CEOF
gcc -O2 -o /tmp/fmodload /tmp/fmodload.c
INNER

echo "extracting artifacts..."
oc exec -n $N $DP -c $TK -- base64 -w0 /tmp/pmbuild/nvidia-peermem.ko > /tmp/pm.ko.b64
oc exec -n $N $DP -c $TK -- base64 -w0 /tmp/fmodload > /tmp/fmodload.b64
base64 -d /tmp/pm.ko.b64 > /tmp/nvidia-peermem.ko
base64 -d /tmp/fmodload.b64 > /tmp/fmodload
sudo -n cp /tmp/nvidia-peermem.ko /home/nfs-share/nic-fw-storage/nvidia-peermem.ko
sudo -n cp /tmp/fmodload /home/nfs-share/nic-fw-storage/fmodload
sudo -n chmod 644 /home/nfs-share/nic-fw-storage/nvidia-peermem.ko
sudo -n chmod 755 /home/nfs-share/nic-fw-storage/fmodload
ls -la /tmp/nvidia-peermem.ko
curl -sI http://172.16.0.1:8000/nvidia-peermem.ko | head -1
curl -sI http://172.16.0.1:8000/fmodload | head -1
echo "DONE - now run: nvidia-peermem/peermem-load.sh <node> for each worker"
