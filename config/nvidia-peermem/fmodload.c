/* Load a kernel module with MODULE_INIT_IGNORE_MODVERSIONS/VERMAGIC
 * (same as modprobe -f, but works straight from a file path). Needed for
 * nvidia-peermem.ko on el10nv: the ib peer-memory symbols are missing from
 * kernel-devel's Module.symvers, so the .ko is built with placeholder crcs.
 * Build: gcc -O2 -o fmodload fmodload.c   (aarch64, in the driver-toolkit ctr)
 */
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
    long rc = syscall(SYS_finit_module, fd, params,
                      MODULE_INIT_IGNORE_MODVERSIONS | MODULE_INIT_IGNORE_VERMAGIC);
    if (rc != 0) { fprintf(stderr, "finit_module failed: %s\n", strerror(errno)); return 1; }
    fprintf(stderr, "fmodload: OK (%s)\n", argv[1]);
    return 0;
}
