# B300 (x86-64): DOCA-OVS layered RHCOS image

Build a DOCA-OVS RHCOS image for the **b300 cluster** (DGX B300 workers,
x86_64, OCP 4.22.22, stock RHCOS 9.8.20261103-0, kernel
`5.14.0-687.65.1.el9_8.x86_64`, ConnectX-8 NICs).

This is a **different, lighter approach** than the GB300 build in
[image-build/](../image-build/): userspace-only. No kernel swap, no MOFED
kernel modules, no subscription build-args — the stock el9_8 kernel and
its in-tree `mlx5` driver stay; `rpm-ostree override replace` swaps
`libibverbs`/`rdma-core` for DOCA's versions and `doca-openvswitch` (3.2.2,
public linux.mellanox.com repo) replaces the in-box `openvswitch3.5`.
Because the target is x86_64, the build runs **natively** on the build
host — no qemu-user-static emulation needed.

The build machinery lives in Mark Bramnik's repo
(`MarkBramnik/ovs-doca-hardware-offloading`, branch `mark/spectrum-x`,
`src/doca-layer/`): the Containerfile template, `build_doca_image.py`,
and `machine-config/generate-machineconfig.py` + `doca-init.service`
(the boot-time `hw-offload=true` + `doca-init=true` — the equivalent of
the GB300 runbook's `mc-ovs-doca-init`). This directory contributes the
**cluster-specific properties file**.

## Verified against the live cluster (2026-12-24)

| Property | Value | How it was verified |
|---|---|---|
| `base_image` | `ocp-v4.0-art-dev@sha256:43f5fc72…` | the workers' current `osImageURL` (rendered worker MachineConfig) |
| `openvswitch_version` | `3.5` | workers run `openvswitch3.5-3.5.2-72.el9fdp.3` |
| `doca_version` / `rhel_version` | `3.2.2` / `9` | repo alive; `doca-openvswitch-3.2.2010`, `rdma-core-2510.0.11` ≫ in-box `61.0` — the override succeeds |
| `arch` | `x86_64` | native build, no emulation |
| Tag produced | `:4.22.22-x86_64` | `build_doca_image.py` appends `${os_version_tag}-${arch}` |

## Build

```bash
# 1. clone Mark's repo (anywhere)
git clone -b mark/spectrum-x https://github.com/MarkBramnik/ovs-doca-hardware-offloading.git
cd ovs-doca-hardware-offloading/src/doca-layer/image

# 2. your own credentials (Mark's committed credentials.properties points
#    at HIS paths — override with a credentials file or the CLI flags below)
export KUBECONFIG=~/.kube/kubeconfig-b300
oc extract secret/pull-secret -n openshift-config --keys=.dockerconfigjson --to=- > pull-secret-b300.json
#    put your quay token in a file, e.g.:  echo -n '<quay-token>' > quay-token.txt

# 3. build + push (renders, builds natively, pushes, prints the digest)
python3 build_doca_image.py \
  --properties <this-dir>/image/doca_3_2_2_os_4_22_22.properties \
  --pull-secret-file pull-secret-b300.json \
  --quay-user sdambo --quay-password-file quay-token.txt

# 4. ⚠️ MAKE THE QUAY REPO PUBLIC before pivoting — the push auto-creates
#    it PRIVATE and the node pulls osImageURL anonymously (same failure
#    mode as the GB300 images: 'rpm-ostree ... unauthorized').
```

The `base_image` digest is pinned to what the cluster runs **now** — after
any OCP upgrade, re-resolve it from the rendered worker MachineConfig's
`osImageURL` and rebuild, or the `dnf remove openvswitch3.5` step drifts
from reality.

## Pivot + doca-init

```bash
# generate the MachineConfig (osImageURL + embedded doca-init.service)
python3 ../machine-config/generate-machineconfig.py --image-url <digest-pinned ref>

# apply on the b300 cluster — workers pivot + reboot one at a time
export KUBECONFIG=~/.kube/kubeconfig-b300
oc apply -f <generated MC>
oc get mcp worker          # wait for UPDATED=True

# verify on a worker
oc debug node/<b300-worker> -- chroot /host bash -c \
  "ovs-vsctl get Open_vSwitch . other_config; rpm -q doca-openvswitch"
# expect: doca-init="true", hw-offload="true", doca-openvswitch-3.2.2010-1.el9
```

## cp-7 lessons that transfer

- **Public repo before pivot** — the anonymous-pull failure signature and
  the reliable visibility check are in
  [image-build/README.md](../image-build/README.md) (the gotchas section).
- **Pin the digest** in the MachineConfig (the generator takes the
  digest-pinned `--image-url`; use the registry digest the build prints).
- **If doca port attach later fails** with `ETHDEV: Cannot allocate ethdev
  shared data` / ENOMEM — that is the hugepage issue from the GB300
  runbook's hugepages section (per-NUMA 2M pages + the cgroup
  `hugetlb.2MB.rsvd.max` watcher). This image does not configure
  hugepages; treat those sections as the fix if it appears.
