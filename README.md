# Spectrum-X Host Configuration on OpenShift 4.22

**Goal**: The goal of this document is to document the configuration steps to make OpenShift worker nodes configured for Spectrum-X Multi Plane.

## Workflow Sections

- [Spectrum-X Host Configuration on OpenShift](#spectrum-x-host-configuration-on-openshift-422)
  - [Environment](#environment)
  - [Pull secrets (quay.io, global cluster, NGC staging)](#pull-secrets-quayio-global-cluster-ngc-staging)
  - [Build the custom node image and Driver Toolkit (Phase 0)](#build-the-custom-node-image-and-driver-toolkit-phase-0)
  - [Set Core User Password for Troubleshooting](#set-core-user-password-for-troubleshooting)
  - [Set Hugepages and IOMMU off](#set-hugepages-and-iommu-off)
  - [NIC Interface Name Template](#nic-interface-name-template)
  - [Selective PCIe ACS policy for GPUDirect (mc-acs-gpudirect)](#selective-pcie-acs-policy-for-gpudirect-mc-acs-gpudirect)
  - [Increase memlock Limit for RDMA](#increase-memlock-limit-for-rdma)
  - [Configuring NFD Operator](#configuring-nfd-operator)
  - [Configuring SRIOV Operator](#configuring-sriov-operator)
  - [Configuring NVIDIA Network Operator](#configuring-nvidia-network-operator)
  - [Configuring NVIDIA Maintenance Operator](#configuring-nvidia-maintenance-operator)
  - [Configuring Nic Firmware](#configuring-nic-firmware)
  - [Nic Configuration Template](#nic-configuration-template)
  - [Configuring NVIDIA GPU Operator](#configuring-nvidia-gpu-operator)
  - [Configuring OVS Offload](#configuring-ovs-offload)
  - [Configuring RDMA and Networking Namespace](#configuring-rdma-and-networking-namespace)
  - [Configure Spectrum-X CNI](#configure-spectrum-x-cni)
  - [Apply the SpectrumXRailPoolConfig (rails)](#apply-the-spectrumxrailpoolconfig-rails)
  - [Deploy the workload DaemonSet (nvidiatools-workload)](#deploy-the-workload-daemonset-nvidiatools-workload)
  - [Validate Spectrum-X Topology](#validate-spectrum-x-topology)
  - [Performance Testing and Troubleshooting](#performance-testing-and-troubleshooting)


## Environment

The host environment for this document was a 3 node cluster where the control plane was SNO and the two worker nodes were GB300 running OpenShift 4.22 .The NFD, SR-IOV, NVIDIA Network operator (The SRIOV and NVIDIA network operator installed are NVIDIA's ones because sriov searches the nvida NNO), NVIDIA Maintenance and NVIDIA GPU operators were all installed but need to be configured.

<img src="spx_multi.png" style="width: 1000px;" border=0/>

### Before you start: cp-7-specific values to adapt

This runbook is the as-built record of cp-7. Reusing it on new hardware
means adapting every value below (each is also flagged in its own section):

| Value | Where it appears | How to adapt |
|---|---|---|
| Node names `compute-tray-3` / `compute-tray-12`, SNO `control-plane-7` | CIDR pool `staticAllocations`, workload DS affinity, NFD/GPU operator subscription `config`, examples | your node names |
| Rail PF PCI addresses (`0000:03`, `0002:03`, `0010:03`, `0012:03`, both `.0`/`.1` planes) | `NicInterfaceNameTemplate.railPciAddresses`, `NicConfigurationTemplate.nicSelector.pciAddresses` | verify per tray with `lspci -d 15b3:` — do not reuse blindly |
| ACS BDFs (`0008`/`0009`/`0018`/`0019` root ports + DSPs) | `config/mc-acs-gpudirect.yaml` | regenerate on your trays: `rdma_topo write-grub-acs -n` from a workload pod |
| Bastion `172.16.0.1` (eth1) + port 8000 (`fw-http.service`) | firmware source URL, NFS PV, peermem distribution | your bastion address |
| Rail CIDRs `172.24.{0,64,128,192}.0/24` (/31 per node) | `config/cidrpools.yaml` | your rail subnets |
| Kernel `6.12.0-265.31.el10nv.aarch64+64k` | hugepages MC, DTK build, `peermem-load-host.sh` (hard-checks it) | whatever your Phase 0 image produces |
| Pinned versions: OCP 4.22.16, GPU driver `620.70.10`, GPU operator `v26.7.3`, NNO/SR-IOV `26.7.1`, NIC FW `40.50.1002`, gds `2.29.4` | Phase 0, subscriptions, ClusterPolicy, firmware | verify a mutually compatible set with NVIDIA |
| Images `quay.io/sdambo/rhcos-gb300-el10nv`, `quay.io/sdambo/driver-toolkit-gb300` (+ digests) | Phase 0 build/push, DTK ImageStream pin | your registry and digests |
| `sdambo-pull-secret` (quay.io robot account) | Pull secrets section, workload DS | your robot account |
| The `ra2.3` Spectrum-X profile configmap | Spectrum-X Ethernet Profile | obtain the current profile from NVIDIA |

## Pull secrets (quay.io, global cluster, NGC staging)

This cluster needs exactly **two** pull secrets. A third (NGC staging) is
**conditional** and NOT used on cp-7.

> **Which side uses which credential:** the Phase 0 build/push uses a local
> `podman login quay.io` on the **build host** (no cluster secret involved);
> the pivot pulls the public quay repos **anonymously** (that is why they
> must be public); the cluster secrets below serve the workload DaemonSet
> (`sdambo-pull-secret`) and all system image pulls (`pull-secret`).

### What cp-7 actually uses

| Secret | Namespace | Authenticates | Used by |
|---|---|---|---|
| `sdambo-pull-secret` | `default` | `quay.io` | The workload DaemonSet — pulls the private image `quay.io/redhat_emp1/ecosys-nvidia/nvidia-tools:el9-arm64-0.3.1` (the only workload referencing it) |
| `pull-secret` | `openshift-config` | `cloud.openshift.com`, `quay.io`, `registry.redhat.io`, `registry.connect.redhat.com` | The global cluster pull secret — all system image pulls (RHCOS layers, operator registry content) |

All NVIDIA operator images (`network-operator`, `spectrum-x-operator`,
`xplane`, `nvidia/driver`, etc.) pull from the **public** `nvcr.io/nvidia/*`
registries without authentication — no NGC secret is needed.

### `sdambo-pull-secret` — quay.io (required)

Create it from a quay.io robot account (quay.io → sdambo → Robot Accounts →
create a robot → copy the token; username format `sdambo+<robotname>`):

```bash
oc delete secret sdambo-pull-secret -n default --ignore-not-found

oc create secret docker-registry sdambo-pull-secret \
  -n default \
  --docker-server=quay.io \
  --docker-username='sdambo+<robotname>' \
  --docker-password='<robot-token>'
```

Or directly from a podman login (no manual token copy):

```bash
podman login quay.io
oc create secret docker-registry sdambo-pull-secret \
  -n default \
  --from-file=.dockerconfigjson=${XDG_RUNTIME_DIR}/containers/auth.json
```

> The workload DaemonSet references it **by exact name**
> (`imagePullSecrets: sdambo-pull-secret`) — keep the name identical. If pods
> were in `ImagePullBackOff`, delete them to force an immediate re-pull.

### Global `pull-secret` — openshift-config (required)

Comes from [console.redhat.com/openshift/downloads](https://console.redhat.com/openshift/downloads)
("Pull Secret" download). To restore/update it:

```bash
oc set data secret/pull-secret -n openshift-config \
  --from-file=.dockerconfigjson=pull-secret.txt
```

> ⚠️ **Never `oc delete` the global pull-secret** — overwriting it with wrong
> or incomplete content breaks cluster-wide image pulls. Always update with
> `oc set data`.

### NGC staging secret — CONDITIONAL (not used on cp-7)

Only needed when pulling pre-release builds from the private
`nvcr.io/nvstaging` registry. All cp-7 operator images come from the public
`nvcr.io/nvidia` registries, so this is skipped. If you ever switch to
staging builds:

```bash
oc create namespace nvidia-network-operator
```
```bash
oc create secret docker-registry ngc-staging-secret \
  -n nvidia-network-operator \
  --docker-server=nvcr.io \
  --docker-username='$oauthtoken' \
  --docker-password='YOUR_NGC_API_KEY'
```
> Replace `<YOUR_NGC_API_KEY>` with your NGC personal API key from
> [https://org.ngc.nvidia.com/setup/api-key](https://org.ngc.nvidia.com/setup/api-key).

Then reference it in the `ofedDriver` spec of `ncp-spectrumx.yaml`:

```yaml
ofedDriver:
  repository: nvcr.io/nvstaging/mellanox
  image: doca-driver
  version: doca3.4.0-26.04-0.5.3.0-0
  imagePullSecrets:
  - ngc-staging-secret
```

> NOTE: on cp-7 the `ofedDriver` stanza is skipped entirely — MOFED is baked
> into the custom OS image (`rhcos-gb300-el10nv`), see `image-build/`.

## Build the custom node image and Driver Toolkit (Phase 0)

Everything in this runbook depends on two custom images — no official
equivalents exist for the Red Hat for NVIDIA (el10nv) 64K kernel on GB300
(aarch64). **This is the first step after the cluster is installed**, before
any operator is configured:

| Image | Purpose |
|---|---|
| **`quay.io/sdambo/rhcos-gb300-el10nv`** | RHCOS 10.2 node image with the el10nv 64K kernel (`6.12.0-265.31.el10nv.aarch64+64k`) + MOFED + OVS-DOCA userspace. The worker pool pivots onto it via a MachineConfig `osImageURL`. The GPU driver is NOT in this image. |
| **`quay.io/sdambo/driver-toolkit-gb300`** | Custom Driver Toolkit with the el10nv `kernel-64k-devel` headers + build tools. The GPU operator compiles the NVIDIA driver (620.70.10) on each tray inside it. |

> The kernel must match **exactly** between the two images. If you change
> one, change both. Full details, gotchas and a rebuild checklist live in
> [image-build/README.md](image-build/README.md); the build files are in
> [image-build/](image-build/) (`Containerfile`, `Containerfile.dtk`,
> `doca.repo`).

### 0. Prerequisites

- **Build host**: x86_64 workstation with `podman >= 4.9` and
  `qemu-user-static` (ARM64 emulation), reaching `packages.redhat.com` +
  `cdn.redhat.com`.
- **cluster-pull-secret.json** — pull access to `quay.io/openshift-release-dev`.
  **Not committed to this repo.** On a fresh install, extract it from the
  cluster (run on the bastion):
  `oc extract secret/pull-secret -n openshift-config --keys=.dockerconfigjson --to=- > cluster-pull-secret.json`.
  Keep it in the build directory next to the Containerfile — both
  `--authfile` and the Containerfile's `COPY doca.repo` resolve from there.
- **Red Hat activation key** with the *RHEL for NVIDIA* subscription.
- **quay.io** account ([Pull secrets](#pull-secrets-quayio-global-cluster-ngc-staging));
  the repositories `rhcos-gb300-el10nv` and
  `driver-toolkit-gb300` must be **public**.

**Verify the cross-arch emulation before you start** — Phase 0 builds
`linux/arm64` images; on an x86_64 build host every build fails at the
first arm64 binary if this is missing. Two checks, both OS-agnostic:

```bash
# 1. is the kernel handler registered? (the source of truth)
$ ls /proc/sys/fs/binfmt_misc/ | grep qemu-aarch64
qemu-aarch64

# 2. does emulation actually work? (the definitive test)
$ podman run --rm --platform linux/arm64 registry.access.redhat.com/ubi9/ubi-minimal:latest uname -m
aarch64
```

If either check fails, install the package and re-register (the mechanism
is distro-specific):

| Build host OS | Install | Registration |
|---|---|---|
| RHEL | `dnf install qemu-user-static` | `systemctl restart systemd-binfmt` (drop-ins in `/usr/lib/binfmt.d/`) |
| Ubuntu / Debian | `apt install qemu-user-static` | automatic via `update-binfmts` (`/usr/share/binfmts/`) |

Package check: `rpm -q qemu-user-static` (RHEL) / `dpkg -l qemu-user-static`
(Ubuntu/Debian). On cp-7 the build host is an **Ubuntu 22.04 x86_64**
bastion running `qemu-user-static 1:6.2+dfsg-2ubuntu6.31` (verified: the
arm64 `ubi9-minimal` container reports `aarch64`). Note the emulation layer
comes from the **build host's own archive** — the
`packages.redhat.com`/`cdn.redhat.com` reachability in the bullet above is
needed by the **container builds themselves** (they install RHEL/DOCA
packages under emulation), not by the emulator.

### 1. Build the node image (`rhcos-gb300-el10nv`)

Resolve the RHCOS base image from the cluster (bastion):

```bash
export KUBECONFIG=~/workspaces/spectrumx/kubeconfig-cp-7
RELEASE_IMAGE="$(oc get clusterversion version -o jsonpath='{.status.desired.image}')"
RHCOS_NODE_IMAGE="$(oc adm release info "${RELEASE_IMAGE}" --image-for=rhel-coreos-10)"
```

> The variable lives in the **bastion** shell but the build runs on the
> **workstation** — carry the literal value across (it is just a
> `quay.io/...@sha256:...` string). An empty `RHCOS_BASE_IMAGE` fails the
> build at the first dnf transaction. Also verify the RHCOS build you get:
> its version string (e.g. `10.2.20261118-0`) is the DTK **tag** the GPU
> operator will later derive from the pivoted nodes.

Build (workstation, ~45-60 min under qemu):

```bash
cd image-build
IMAGE_TAG="quay.io/sdambo/rhcos-gb300-el10nv:4.22.16-rhcos10.2-el10nv-doca-arm64"

podman build --platform linux/arm64 \
  --authfile cluster-pull-secret.json \
  --build-arg "RHCOS_BASE_IMAGE=${RHCOS_NODE_IMAGE}" \
  --build-arg "RH_ORG_ID=<your-org-id>" \
  --build-arg "RH_ACTIVATION_KEY=<your-key>" \
  --tag "${IMAGE_TAG}" \
  --file Containerfile .
```

Publish and take the digest **from the registry** (never from podman):

```bash
podman push "${IMAGE_TAG}"
skopeo inspect "docker://${IMAGE_TAG}" | jq -r '.Digest'
# -> sha256:d8e1a7cc... (verified on cp-7)
```

### 2. Pivot the workers onto the image

The pivot MachineConfig is **`image-build/worker-machineconfig.yaml`**
(`os-layer-gb300-rh4nv`): `osImageURL` + the IOMMU kernel arguments. The
digest in the file is the original cp-7 build (deleted from quay) — swap in
the digest of YOUR build. **Two shells are involved** (same split as the
base image): take the digest on the build host where you pushed, apply on
the bastion where the kubeconfig lives — carry the literal across:

```bash
# ---- build host (where you ran podman push) ----
NEW_DIGEST="$(skopeo inspect "docker://${IMAGE_TAG}" | jq -r .Digest)"
echo "${NEW_DIGEST}"                     # copy this literal value

# ---- bastion ----
export KUBECONFIG=~/workspaces/spectrumx/kubeconfig-cp-7
cd ~/workspaces/spectrumx/gb300-rhcos    # the file also lives here
NEW_DIGEST="sha256:<paste-the-literal>"  # different shell — NOT ${NEW_DIGEST}
sed "s|@sha256:[0-9a-f]*|@${NEW_DIGEST}|" worker-machineconfig.yaml | oc apply -f -
oc get mcp worker          # wait for UPDATED=True (~30-45 min, one node at a time)
```

Verify on a node:

```bash
oc debug node/compute-tray-3 -- chroot /host bash -c 'uname -r; rpm -q doca-openvswitch'
# 6.12.0-265.31.el10nv.aarch64+64k + doca-openvswitch RPM
# No nvidia packages: the driver comes from the GPU operator.
```

### 3. Build the Driver Toolkit (`driver-toolkit-gb300`)

The GPU operator's driver pod compiles the NVIDIA driver on each tray inside
a Driver Toolkit container. Build the custom one on the **build host** (same
place as the node image — only `Containerfile.dtk` is needed in the context;
the base is the public `ubi10/ubi:10.2` and the kernel packages come from
the subscription). It does not depend on the cluster state, so you can
build it while the workers are still pivoting.

> ⚠️ **The tag must equal the RHCOS version of the base you built the node
> image from.** After the pivot the GPU operator derives the DTK tag from
> each node's OS version and requests `driver-toolkit:<that tag>` from the
> ImageStream — a mismatched tag means the driver pod can never start.
> cp-7's original build was `10.2.20260922-0`; the 4.22.25 rebuild sits on
> `10.2.20261118-0`. Confirm from a pivoted node:
> `oc get node compute-tray-3 -o jsonpath='{.status.nodeInfo.osImage}'`.

```bash
DTK_TAG=10.2.20261118-0        # = the RHCOS version of YOUR base
podman build --platform linux/arm64 \
  --build-arg RH_ORG_ID=<your-org-id> \
  --build-arg RH_ACTIVATION_KEY=<your-key> \
  -t quay.io/sdambo/driver-toolkit-gb300:${DTK_TAG} \
  -f Containerfile.dtk .
```

> If the `driver-toolkit-gb300` quay repo doesn't exist yet, the push
> auto-creates it **PRIVATE** — flip it to public immediately (same
> anonymous-pull requirement as the node image; see the gotchas in
> image-build/README.md).

Push **by image ID** (pushing by tag has shipped stale images). The build
itself needs no authfile; for the push and the digest, add
`--authfile ~/.docker/config.json` if that's where your quay login lives
(podman/skopeo fall back to it, but explicit is deterministic):

```bash
ID=$(podman inspect --format '{{.Id}}' quay.io/sdambo/driver-toolkit-gb300:${DTK_TAG})
podman push --authfile ~/.docker/config.json "$ID" docker://quay.io/sdambo/driver-toolkit-gb300:${DTK_TAG}
skopeo inspect --authfile ~/.docker/config.json docker://quay.io/sdambo/driver-toolkit-gb300:${DTK_TAG} | jq -r .Digest
# -> the digest of YOUR build (cp-7's original was sha256:abd897fc...)
```

> ⚠️ **DTK gotchas** (all hit on cp-7 — details in image-build/README.md):
> the kernel-RPM self-link bug (`ln: File exists`), `ln -sfn` vs `ln -sf`,
> vmlinuz validation by dtk-build-driver, and missing `video.ko` from
> `kernel-64k-modules` if only devel is installed.

### 4. Wire the Driver Toolkit into the cluster

This is independent of the GPU operator — do it as soon as the DTK is
pushed; the operator (installed later) only **consumes** the tag. Two
shells again: the digest comes from the build host, the import runs on the
**bastion**:

```bash
# bastion
DTK_TAG=10.2.20261118-0              # = the RHCOS version of your base
DTK_DIGEST="sha256:<literal-from-skopeo-inspect>"
oc import-image driver-toolkit:${DTK_TAG} -n openshift --confirm \
  --from quay.io/sdambo/driver-toolkit-gb300@${DTK_DIGEST}
```

Verify the tag exists and points at your digest:

```bash
$ oc get istag driver-toolkit:${DTK_TAG} -n openshift
NAME                             IMAGE REFERENCE                                          UPDATED
driver-toolkit:10.2.20261118-0   quay.io/sdambo/driver-toolkit-gb300@sha256:<your digest>   ...
```

> If the import fails with `Import failed (Unauthorized): you may not have
> access to the container image`, the repo is still **private** — flip it
> public in quay and re-run the import (it is idempotent). Note that
> `skopeo inspect` on a logged-in build host is NOT a valid public check —
> see the gotchas in image-build/README.md for the reliable one.

How the cluster consumes it: once the GPU operator (below) runs with
`operator.use_ocp_driver_toolkit: true` in the ClusterPolicy, it creates
the driver DaemonSet with an `openshift-driver-toolkit-ctr` sidecar whose
image resolves to `driver-toolkit:${DTK_TAG}` — the tag it derives from
each node's OS version (that is why the tag must match the pivoted nodes).
The NVIDIA driver (620.70.10) compiles inside that container, ~5-15 min
per node after boot.

> ⚠️ **If the trays previously ran a driver-in-OS image**, or you re-pin
> the DTK while the operator is already running: the nodes keep a stale
> `nvidia.com/gpu.deploy.driver` label and the driver pod never
> schedules. Reset it:
>
> ```bash
> for n in compute-tray-3 compute-tray-12; do
>   oc label node $n nvidia.com/gpu.deploy.driver=true --overwrite
> done
> ```

Once both images are built and the workers run the custom kernel, continue
with the operator configuration below.

## Set Core User Password for Troubleshooting

This section is completely optional but might be useful in the event network connectivity is lost to one of the OpenShift nodes.   Here we will configure a password for the core user so we can login via the console if necessary.  

The first step is to assign a hash password to the core user variable using the `mkpasswd` utlity.  In our example we are passing in `password` as the password.  Choose a password that is appropriate for the organizations password policy. 

~~~bash
$ export COREPASS=`mkpasswd -m SHA-512 password`
~~~

Now we can take the COREPASS variable and use it to construct a MachineConfig that we can apply to our nodes which will set the core user pass to our value.  Note that we are only specifying master node here since we are using single node.

~~~bash
$ cat <<EOF > set-core-user-password-machineconfig.yaml
apiVersion: machineconfiguration.openshift.io/v1
kind: MachineConfig
metadata:
  labels:
    machineconfiguration.openshift.io/role: worker
  name: set-core-user-password
spec:
  config:
    ignition:
      version: 3.2.0
    passwd:
      users:
      - name: core 
        passwordHash: $COREPASS
EOF
~~~

Create the MachineConfig on the cluster.  Note that for this MachineConfig the nodes are not required to reboot.

~~~bash
$ oc create -f set-core-user-password-machineconfig.yaml
machineconfig.machineconfiguration.openshift.io/set-core-user-password created
~~~

We can monitor the progress of setting the core user password MachineConfig using the `oc get mcp` command.

~~~bash
$ oc get mcp
NAME     CONFIG                                             UPDATED   UPDATING   DEGRADED   MACHINECOUNT   READYMACHINECOUNT   UPDATEDMACHINECOUNT   DEGRADEDMACHINECOUNT   AGE
master   rendered-master-fefd989a138b206eab4a9a9362f67a03   False     True       False      1              0                   0                     0                      25h
worker   rendered-worker-d853a15275615906b9d23f4a28e007f4   True      False      False      0              0                   0                     0                      25h
~~~

Before completing this section make sure to test that it is possible to login as the core user on the BMC console as the password that was set.

## Set Hugepages and IOMMU off

This MachineConfig sets the per-NUMA-node 2M hugepages and blacklists `irdma`
(the Intel RDMA driver must never bind the NVIDIA NICs). Apply it after the
workers run the custom el10nv image (Phase 0):

~~~bash
$ oc apply -f config/99-machineconfig-kernel-args-hugepages.yaml
machineconfig.machineconfiguration.openshift.io/99-kernel-args-hugepages configured
~~~

This rolls the workers (rebooting one at a time, watch `oc get mcp`).

**What the el10nv kernel requires — do NOT use the classic x86 args:**

- `default_hugepagesz=2M hugepagesz=2M` — the el10nv 64K kernel has **no 1G
  hugepages**; `hugepagesz=1G hugepages=16` is silently ignored and you boot
  with zero pages, which kills OVS-DOCA at EAL init
  (`EAL: Cannot get hugepage information` → ovs-vswitchd fails → kubelet
  never starts → node stuck NotReady).
- `hugepages=0:2048,1:2048` — **per-NUMA allocation**. A plain
  `hugepages=4096` lands every page on node 0; DPDK allocates per socket and
  the NICs on node 1 then fail (`Cannot allocate ethdev shared data`).
- `module_blacklist=irdma` — keep, regardless of architecture.
- ~~`intel_iommu=on iommu=pt pci=realloc=on`~~ — these are x86-only and do
  nothing on aarch64. The IOMMU arguments on this platform come from the
  **`os-layer-gb300-rh4nv`** MachineConfig (shipped with the image layer):

  | Argument | Purpose |
  |---|---|
  | `iommu.passthrough=1` | identity-mapped DMA (GPUDirect path) |
  | `iommu.strict=0` | lazy IOVA unmap for performance |
  | `arm-smmu-v3.disable_bypass=0` | allow SMMU bypass where supported |

  No separate apply is needed for these — they are part of the OS image
  layer MC applied in Phase 0.

**The complete live kernel argument set on a worker** (for verification):

~~~bash
$ oc debug node/compute-tray-3 -- chroot /host cat /proc/cmdline | tr ' ' '\n' | grep -E "hugepages|iommu|irdma|smmu|acs"
module_blacklist=irdma
default_hugepagesz=2M
hugepagesz=2M
hugepages=0:2048,1:2048
iommu.passthrough=1
iommu.strict=0
arm-smmu-v3.disable_bypass=0
~~~

(the `pci=config_acs=...` argument also appears once the ACS policy from the
[Selective PCIe ACS policy for GPUDirect](#selective-pcie-acs-policy-for-gpudirect-mc-acs-gpudirect)
section is applied.)

**Verify the pages landed per node:**

~~~bash
$ oc debug node/compute-tray-3 -- chroot /host bash -c \
  'cat /sys/devices/system/node/node*/hugepages/hugepages-2048kB/nr_hugepages'
2048
2048
~~~

### Unlock hugepage *reservations* (the hugetlb-unlock watcher)

Kernel hugepages are only half the story — **cgroup v2 tracks hugepage
reservations separately from usage**, and `system.slice` starts at **zero**:

~~~bash
$ oc debug node/compute-tray-3 -- chroot /host cat /sys/fs/cgroup/system.slice/hugetlb.2MB.rsvd.max
0
~~~

With `rsvd.max` at 0, `ovs-vswitchd` (a systemd service) cannot *reserve*
hugepage-backed memory for DPDK: every DOCA port attach then fails with
`ETHDEV: Cannot allocate ethdev shared data`, xplane crash-loops
(`Failed to read topology from OVSDB`) and workload pods stick in
`ContainerCreating`.

**A boot-time oneshot is NOT enough** (verified on the Dec 13 reboot): the
cgroup files do not exist until kubelet enables the `+hugetlb` controller,
so a `Before=ovs-vswitchd` oneshot hits ENOENT, fails, and the value later
materializes as 0. The fix deployed on cp-7 is a tiny **watcher daemon**
that converges both 2M limit files to `max` every 2 seconds, forever — it
wins no matter when the value appears.

Deploy it on **each worker**:

~~~bash
$ oc debug node/compute-tray-3  -- chroot /host bash -s < config/hugetlb-unlock/deploy.sh
$ oc debug node/compute-tray-12 -- chroot /host bash -s < config/hugetlb-unlock/deploy.sh
~~~

(files: `config/hugetlb-unlock/{hugetlb-unlock.service,hugetlb-unlock-watch.sh}`;
deployed per-node, not as a MachineConfig — re-run the deploy after any node
reprovision.)

Verify, especially after a reboot:

~~~bash
$ oc debug node/compute-tray-3 -- chroot /host bash -c \
  'systemctl is-active hugetlb-unlock && cat /sys/fs/cgroup/system.slice/hugetlb.2MB.rsvd.max'
active
max
~~~

## Spectrum-X Ethernet Profile

The Spectrum-X Ethernet profile carries every SuperNIC setting that the reference architecture pins: firmware parameters, RoCE and adaptive-routing state, and the congestion-control parameter set.
❗ **Important:** you have to get the file from NVIDIA, either as a customer or as a partner.

~~~bash
cd ~/spc-x-host-configuration/config/ra2.3-spectrumx-profile
oc create -f ra2.3-spectrum-x-k8s-profile-configmap.yaml 
configmap/ra2.3 created
~~~

Verify that it was created and picked up:

~~~bash
oc get configmap -n nvidia-network-operator \
-l network.nvidia.com/operator.nic-configuration.spectrum-x-profile
NAME    DATA   AGE
ra2.3   1      36m
~~~

## Selective PCIe ACS policy for GPUDirect (mc-acs-gpudirect)

ACS (Access Control Services) controls PCIe peer-to-peer. Getting it **wrong**
breaks GPUDirect RDMA: with ACS fully disabled (`0000`, the blunt approach),
the CX8 Data-Direct DMA function and the GB300 GPU end up in **different
IOMMU groups**, and NCCL's dmabuf registration fails:

```
mlx5dv_reg_dmabuf_mr failed with error 524
```

The fix is NVIDIA's **selective** policy (from `rdma_topo`, available inside
the workload pods at `/usr/sbin/rdma_topo`): root ports get `xx111x0`
(Source Validation off so the GPU and its paired DD function share one IOMMU
group) and switch DSPs get `xx110x1`/`xx101x1` — applied as **one quoted
kernelArgument**:

~~~bash
$ oc apply -f config/mc-acs-gpudirect.yaml
machineconfig.machineconfiguration.openshift.io/99-worker-acs-gpudirect created
~~~

This rolls the workers (one at a time). After the rollout, verify from any
workload pod:

~~~bash
$ oc exec -n default <workload-pod> -- rdma_topo check   # expect OK=45 FAIL=0
$ oc exec -n default <workload-pod> -- grep -c "pci=config_acs" /proc/cmdline  # 1
~~~

**Generate the policy for your own trays** (byte-identical on GB300 NVL72
trays, but always verify):

~~~bash
$ oc exec -n default <workload-pod> -- rdma_topo write-grub-acs -n
~~~

The output generated on cp-7's own trays — byte-identical on both, and to
the launchpad reference, which is why the staged MC needs no edits — is
preserved in `config/acs-policy-generated.txt`.

To verify from a **node** (the host image has no `rdma_topo`), use the
bundled script — it checks the cmdline args, the ACS control registers
(`setpci`), and that the CX8 Data-Direct DMA functions share IOMMU groups
with the GPUs:

~~~bash
$ oc debug node/compute-tray-3 -- chroot /host bash -s < config/acs-verify.sh
~~~

> ⚠️ **Do not use the old blunt disable-acs script** (writing ACS control
> `0000` on every device): it produces the IOMMU-group split above and the
> NCCL `error 524` crash. It has been removed from `config/`.
>
> ⚠️ **The quoting matters**: the `pci=config_acs="..."` value MUST stay one
> quoted word. If grub truncates it at the first `;`, the hugepages/iommu
> kernel args are silently dropped → nodes boot without hugepages →
> ovs-vswitchd EAL init fails → kubelet never starts (dark node).

## Increase memlock Limit for RDMA

RDMA workloads need to pin (lock) large amounts of memory. By default CRI-O sets a low `memlock` ulimit on containers, which can cause RDMA applications to fail. Following the [Red Hat OpenShift AI documentation for configuring a cluster for RDMA](https://docs.redhat.com/en/documentation/red_hat_openshift_ai_self-managed/3.5/html/managing_openshift_ai/managing-distributed-workloads_managing-rhoai#configuring-a-cluster-for-rdma_managing-rhoai), we apply a MachineConfig that drops a CRI-O drop-in file setting the default `memlock` ulimit to unlimited (`memlock=-1:-1`) on the worker nodes.

The MachineConfig writes `/etc/crio/crio.conf.d/99-memlock.conf` with the following content:

~~~toml
[crio.runtime]
default_ulimits = [
  "memlock=-1:-1"
]
~~~

We have the yaml file in the config folder in this repository, we can apply it by:

~~~bash
$ oc create -f config/machineconfig-rdma-memlock.yaml
machineconfig.machineconfiguration.openshift.io/99-worker-rdma-memlock created
~~~

This will cause the worker nodes to reboot in a rolling fashion, which can be monitored with `oc get mcp`.

## Configuring NFD Operator

The Node Feature Discovery (NFD) operator manages the detection of hardware features and configuration in an OpenShift Container Platform cluster by labeling the nodes with hardware-specific information. NFD labels the host with node-specific attributes, such as PCI cards, kernel, operating system version, and so on. Everything downstream keys off its labels — the NicClusterPolicy node affinity uses `feature.node.kubernetes.io/pci-15b3.present` and the NicConfigurationTemplate nodeSelector uses `feature.node.kubernetes.io/network-sriov.capable`.

### Install via OLM (redhat-operators catalog)

~~~bash
$ oc apply -f config/nfd-operator-olm.yaml
namespace/openshift-nfd created
operatorgroup.operators.coreos.com/spectrum-x-operators created
subscription.operators.coreos.com/nfd created
~~~

> `installPlanApproval: Manual` requires you to approve the install plan
> before the operator deploys:
>
> ~~~bash
> $ oc get installplan -n openshift-nfd
> NAME            CSV                        APPROVAL   APPROVED
> install-xxxxx   nfd.4.21.0-202611041433    Manual     false
> $ oc patch installplan install-xxxxx -n openshift-nfd --type merge -p '{"spec":{"approved":true}}'
> ~~~
>
> The `config` stanza pins the operator pod to the SNO control plane —
> adapt `kubernetes.io/hostname` for a different cluster (see
> [Environment](#environment)). The nfd-**worker** pods are unaffected:
> they target the arm64 trays via the instance's `workerNodeSelector`
> below.

We need to create the NodeFeatureDiscovery instance custom resource. The settings below match the live instance on cp-7:

~~~bash
$ oc apply -f config/node-feature-discovery.yaml
nodefeaturediscovery.nfd.openshift.io/nfd-instance configured
~~~

~~~yaml
apiVersion: nfd.openshift.io/v1
kind: NodeFeatureDiscovery
metadata:
  name: nfd-instance
  namespace: openshift-nfd
spec:
  instance: ''
  enableTaints: false
  operand:
    servicePort: 12000
    # Restrict workers to the arm64 compute trays - the (amd64) control plane
    # gets no nfd-worker pods.
    workerNodeSelector:
      kubernetes.io/arch: arm64
  prunerOnDelete: false
  topologyUpdater: false
  workerConfig:
    configData: |
      core:
        sleepInterval: 60s
      sources:
        pci:
          deviceClassWhitelist:
            - "02"       # network controllers (covers 0200/0207 - BlueField DPUs)
            - "03"       # display controllers (GPUs)
            - "12"       # processing accelerators (NVIDIA devices)
          deviceLabelFields:
            - "vendor"
~~~

> **`deviceLabelFields: [vendor]` matters** — with the default
> `[vendor, device]` the vendor-only `pci-10de.present` /
> `pci-15b3.present` labels are not produced and nothing downstream
> (SR-IOV operator, NNO daemonsets) can schedule. If labels are missing,
> patch the instance and bounce the workers:
>
> ~~~bash
> $ oc patch nodefeaturediscovery nfd-instance -n openshift-nfd --type=merge -p '
> spec:
>   workerConfig:
>     configData: |
>       core:
>         sleepInterval: 60s
>       sources:
>         pci:
>           deviceClassWhitelist: ["02","03","12"]
>           deviceLabelFields: [vendor]
> '
> $ oc delete pod -n openshift-nfd -l app=nfd-worker   # bounce to relabel
> ~~~

Validate the instance is up and running by looking at the pods under the `openshift-nfd` namespace — with the arm64 selector there are exactly **two** workers (one per compute tray):

~~~bash
$ oc get pods -n openshift-nfd
NAME                                      READY   STATUS    RESTARTS   AGE
nfd-controller-manager-bfd9c9d47-7zflx    1/1     Running   0          28d
nfd-gc-67987569d4-97m95                   1/1     Running   0          28d
nfd-master-f795d7794-2w5wz                1/1     Running   0          28d
nfd-worker-65gcg                          1/1     Running   0          28d
nfd-worker-gxnj8                          1/1     Running   0          28d
~~~

And verify the labels the whole stack depends on:

~~~bash
$ oc get nodes -L feature.node.kubernetes.io/pci-15b3.present
NAME            STATUS   ...   FEATURE.NODE.KUBERNETES.IO/PCI-15B3.PRESENT
compute-tray-3  Ready    ...   true
compute-tray-12 Ready    ...   true
~~~

If everything looks good we can continue onto the next section of the document.

## Configuring SRIOV Operator

On cp-7 the NVIDIA Network Operator and NVIDIA's SR-IOV operator are installed as **two separate helm releases** (both into the `nvidia-network-operator` namespace) from the NGC helm repository. This replaces the OLM-based `openshift-sriov-network-operator` deployment — do NOT use the OLM operator for this cluster.

Add the NGC helm repository:

~~~bash
$ helm repo add nvidia https://helm.ngc.nvidia.com/nvidia
$ helm repo update
~~~

Install the NVIDIA SR-IOV operator (separate from the NNO chart) with the
`nvidia-sriov-values.yaml` values file from this repository. This sets the
image list (all `network-operator-v26.7.0`, including the **DOCA-aware
ovs-cni**), the config-daemon node selector (NFD labels + NIC-config wait
labels), the feature gates, and disables the mellanox plugin (the
Nic-Configuration operator owns NIC config on this stack):

~~~bash
$ helm install sriov-network-operator -n nvidia-network-operator \
    --create-namespace \
    --version 0.1.0 \
    --values nvidia-sriov-values.yaml \
    nvidia/sriov-network-operator
~~~

The values file (`config/nvidia-sriov-values.yaml`):

~~~yaml
images:
  operator: nvcr.io/nvidia/mellanox/sriov-network-operator:network-operator-v26.7.0
  sriovConfigDaemon: nvcr.io/nvidia/mellanox/sriov-network-operator-config-daemon:network-operator-v26.7.0
  sriovDevicePlugin: nvcr.io/nvidia/mellanox/sriov-network-device-plugin:network-operator-v26.7.0
  sriovCni: nvcr.io/nvidia/mellanox/sriov-cni:network-operator-v26.7.0
  ibSriovCni: nvcr.io/nvidia/mellanox/ib-sriov-cni:network-operator-v26.7.0
  ovsCni: nvcr.io/nvidia/mellanox/ovs-cni-plugin:network-operator-v26.7.0
  rdmaCni: nvcr.io/nvidia/mellanox/rdma-cni:network-operator-v26.7.0
  webhook: nvcr.io/nvidia/mellanox/sriov-network-operator-webhook:network-operator-v26.7.0
  sriovDraDriver: nvcr.io/nvidia/mellanox/dra-driver-sriov:network-operator-v26.7.0
  resourcesInjector: ghcr.io/k8snetworkplumbingwg/network-resources-injector:v1.7.0

operator:
  clusterType: openshift
  cniBinPath: /var/lib/cni/bin
  resourcePrefix: nvidia.com

sriovOperatorConfig:
  deploy: true
  configurationMode: daemon
  configDaemonNodeSelector:
    feature.node.kubernetes.io/pci-15b3.sriov.capable: "true"
    network.nvidia.com/operator.mofed.wait: "false"
    network.nvidia.com/operator.nic-configuration.wait: "false"
    node-role.kubernetes.io/worker: ""
  featureGates:
    manageSoftwareBridges: true
  disablePlugins:
  - mellanox
~~~

Validate that the operator pods are running under the `nvidia-network-operator` namespace (not `openshift-sriov-network-operator`):

~~~bash
$ oc get pods -n nvidia-network-operator | grep sriov
sriov-network-operator-6f7db94664-wn4f7   1/1     Running   0          69m
sriov-network-config-daemon-xxxxx         1/1     Running   0          5m
sriov-device-plugin-xxxxx                 1/1     Running   0          5m
~~~

> **Why the helm-based NVIDIA operator?** The DOCA-aware `ovs-cni-plugin`
> (image above) understands `interface_type: doca` in the NetworkAttachmentDefinitions
> — the OLM-based operator ships the plain community ovs-cni which does not.
> The chart also aligns the operator version to the NNO version
> (`network-operator-v26.7.0`) so they deploy as a matched pair.

> **Note on the `imagePullSecrets`**: the values file carries
> `imagePullSecrets: [ngc-secret]` for access to private NGC staging images —
> all the `nvcr.io/nvidia` registries are public, so it works without, but keep
> it if you ever pull from `nvcr.io/nvstaging`.

If everything looks good we can move onto the next section of the document.

## Configuring NVIDIA Network Operator

The NVIDIA Network Operator is installed as a helm release (not OLM) from the
NGC helm repository, into the `nvidia-network-operator` namespace. The
SR-IOV operator chart installs into the same namespace (see the previous
section) — they run as a matched pair with NFD/SR-IOV/maintenance components
**disabled** in the NNO values (those are handled by the dedicated helm
charts and OLM operators on this cluster):

~~~bash
$ helm install network-operator -n nvidia-network-operator \
    --create-namespace \
    --version 26.7.1 \
    --values values.yaml \
    nvidia/network-operator
~~~

The values file (`config/values.yaml`) — everything else is disabled and
deployed separately:

~~~yaml
nfd:
  enabled: false                 # OpenShift NFD operator is used instead
sriovNetworkOperator:
  enabled: false                 # NVIDIA's SR-IOV helm chart is used instead
maintenanceOperator:
  enabled: false                 # OLM maintenance operator is used instead
~~~

> **Why this split?** Each component comes from its canonical source (NFD and
> NMState from OpenShift OLM, SR-IOV from NVIDIA's chart so the DOCA-aware
> ovs-cni ships, maintenance from OLM) while NNO orchestrates the NIC stack
> (NicClusterPolicy, Spectrum-X operator, Nic Configuration operator, nv-ipam).

Verify:

~~~bash
$ helm list -A
NAME                    NAMESPACE                STATUS   CHART
network-operator        nvidia-network-operator  deployed network-operator-26.7.1
sriov-network-operator  nvidia-network-operator  deployed sriov-network-operator-0.1.0

$ oc get pods -n nvidia-network-operator
NAME                                       READY   STATUS    RESTARTS   AGE
network-operator-xxxxx                     1/1     Running   0          5m
nic-configuration-operator-xxxxx           1/1     Running   0          5m
nv-ipam-controller-xxxxx                   1/1     Running   0          5m
spectrum-x-flowcontroller-xxxxx            1/1     Running   0          5m
~~~

With the NVIDIA Network operator up we need to create the NicClusterPolicy custom resource file. The NicClusterPolicy contains all the sub-components that NVIDA Network Operator can deploy.  It is used to deploy DOCA MOFED, Spectrum-X Operator and Nic Configuration Operator.  

Before we can setup our NicClusterPolicy we need to create a persistent volume claim for the Nic firmware to reside which will be referenced in our NicClusterPolicy. The PVC uses an NFS share from the bastion (the same share that serves the firmware HTTP source). The PV/PVC pair uses **no StorageClass** — the PVC binds directly to the PV via `volumeName`.

The combined PV+PVC file is in `config/nfs-pv-pvc.yaml`:

~~~bash
$ oc apply -f config/nfs-pv-pvc.yaml
persistentvolume/nfs-nic-fw-storage created
persistentvolumeclaim/nic-fw-storage-pvc created
~~~

~~~yaml
apiVersion: v1
kind: PersistentVolume
metadata:
  name: nfs-nic-fw-storage
spec:
  capacity:
    storage: 10Gi
  accessModes:
    - ReadWriteMany
  persistentVolumeReclaimPolicy: Retain
  mountOptions:
    - nfsvers=4.1
  nfs:
    server: 172.16.0.1          # the bastion (see firmware-storage section)
    path: /nic-fw-storage       # NFSv4-relative (v4 root = /home/nfs-share on the bastion)
---
apiVersion: v1
kind: PersistentVolumeClaim
metadata:
  name: nic-fw-storage-pvc
  namespace: nvidia-network-operator    # NNO helm-installed namespace
spec:
  accessModes:
    - ReadWriteMany
  resources:
    requests:
      storage: 10Gi
  volumeName: nfs-nic-fw-storage
~~~

> **Adjust for your environment**: `server` must point to your NFS host and
> `path` to the NFS export. The example uses the bastion's secondary
> interface (`172.16.0.1`) which also serves the firmware HTTP source on
> port 8000. The `nfsvers=4.1` mount option is required for the NFSv4
> relative path. Reclaim policy is `Retain` — the firmware data survives
> even if the PVC is deleted.

Validate the PV is in place and the PVC is bound:

~~~bash
$ oc get pv nfs-nic-fw-storage
NAME                 CAPACITY   ACCESS MODES   RECLAIM POLICY   STATUS   CLAIM                                       STORAGECLASS   VOLUMEATTRIBUTESCLASS   REASON   AGE
nfs-nic-fw-storage   10Gi       RWX            Retain           Bound    nvidia-network-operator/nic-fw-storage-pvc                          <unset>                          13s

$ oc get pvc -n nvidia-network-operator
NAME                 STATUS   VOLUME               CAPACITY   ACCESS MODES   STORAGECLASS   VOLUMEATTRIBUTESCLASS   AGE
nic-fw-storage-pvc   Bound    nfs-nic-fw-storage   10Gi       RWX                           <unset>                 13s
~~~

Now we can generate the NicClusterPolicy for our cluster. The file is in `config/nicclusterpolicy.yaml` — it matches the live cluster exactly:

~~~bash
$ oc apply -f config/nicclusterpolicy.yaml
nicclusterpolicy.mellanox.com/nic-cluster-policy created
~~~

~~~yaml
apiVersion: mellanox.com/v1alpha1
kind: NicClusterPolicy
metadata:
  name: nic-cluster-policy
spec:
  global:
    imagePullSecrets:
      - ngc-secret
  nodeAffinity:
    requiredDuringSchedulingIgnoredDuringExecution:
      nodeSelectorTerms:
        - matchExpressions:
            - key: feature.node.kubernetes.io/pci-15b3.present
              operator: In
              values: ["true"]
  nicConfigurationOperator:
    operator:
      image: nic-configuration-operator
      repository: nvcr.io/nvidia/mellanox
      version: network-operator-v26.7.1
    configurationDaemon:
      image: nic-configuration-operator-daemon
      repository: nvcr.io/nvidia/mellanox
      version: network-operator-v26.7.1
    logLevel: info
    nicFirmwareStorage:
      availableStorageSize: 1Gi
      create: false
      pvcName: nic-fw-storage-pvc
  nvIpam:
    image: nvidia-k8s-ipam
    repository: nvcr.io/nvidia/mellanox
    version: network-operator-v26.7.1
    enableWebhook: false
  spectrumXOperator:
    image: spectrum-x-operator
    repository: nvcr.io/nvidia/mellanox
    version: network-operator-v26.7.1
    xPlane:
      image: xplane
      repository: nvcr.io/nvidia/doca
      version: 3.5.0041
~~~

> **CRITICAL — do NOT add `ofedDriver` or `secondaryNetwork` stanzas.**
> MOFED is baked into the node OS image (Phase 0, see `image-build/`) —
> adding an `ofedDriver` stanza makes the NNO try to deploy a DOCA driver
> container that has no DTK for the custom el10nv kernel, which fails and
> blocks ALL other components from deploying. The SR-IOV helm chart already
> provides the CNI plugins (ovs-cni, rdma-cni, etc.).

> **Version alignment**: all `network-operator-v26.7.1` versions match the
> NNO helm chart version (26.7.1 from Phase 4). The `xplane` image
> (3.5.0041) is the DOCA version from `nvcr.io/nvidia/doca` — it programs
> the hardware flows on br-xplane and is managed by the spectrum-x operator.

> **`ngc-secret`** under `imagePullSecrets`: needed only if pulling from
> `nvcr.io/nvstaging` (pre-release). The public `nvcr.io/nvidia` registries
> don't require it. Keep the reference if you have staging builds; remove it
> otherwise.

We can validate the NicClusterPolicy by looking at the running pods.

~~~bash
$ oc get pods -n nvidia-network-operator
NAME                                       READY   STATUS    RESTARTS   AGE
network-operator-xxxxx                     1/1     Running   0          5m
nic-configuration-operator-xxxxx           1/1     Running   0          5m
nv-ipam-controller-xxxxx                   1/1     Running   0          5m
spectrum-x-flowcontroller-xxxxx            1/1     Running   0          5m
xplane-ds-xxxxx                            1/1     Running   0          4m
~~~

~~~bash
$ oc get nicclusterpolicy nic-cluster-policy
NAME                 STATUS
nic-cluster-policy   ready
~~~

## Configuring NVIDIA Maintenance Operator

NVIDIA Maintenance Operator provides Kubernetes API (Custom Resource Definition) to allow node maintenance in a Kubernetes cluster in a coordinated manner. It performs operations to prepare a node for maintenance such as cordoning the node and draining it. The Nic-Configuration Operator creates `NodeMaintenance` CRs when it needs to re-apply NIC configuration; the maintenance operator then reconciles them with the following flow:

* Scheduling of NodeMaintenance, constrained by `maxParallelOperations` and `maxUnavailable`
* Node preparation: cordon + drain
* Mark NodeMaintenance as Ready
* Cleanup on deletion: uncordon

### Install via OLM (certified-operators catalog)

The subscription file is in `config/nmo-subscription.yaml`:

~~~bash
$ oc apply -f config/nmo-subscription.yaml
namespace/nvidia-maintenance-operator created
operatorgroup.operators.coreos.com/spectrum-x-operators created
subscription.operators.coreos.com/nvidia-maintenance-operator created
~~~

~~~yaml
apiVersion: v1
kind: Namespace
metadata:
  name: nvidia-maintenance-operator
---
apiVersion: operators.coreos.com/v1
kind: OperatorGroup
metadata:
  name: spectrum-x-operators
  namespace: nvidia-maintenance-operator
spec:
  targetNamespaces:
  - nvidia-maintenance-operator
---
apiVersion: operators.coreos.com/v1alpha1
kind: Subscription
metadata:
  name: nvidia-maintenance-operator
  namespace: nvidia-maintenance-operator
spec:
  channel: v26.7
  installPlanApproval: Manual
  name: nvidia-maintenance-operator
  source: certified-operators
  sourceNamespace: openshift-marketplace
  startingCSV: nvidia-maintenance-operator.v26.7.1
~~~

> **Version alignment**: `v26.7.1` matches the NNO helm chart (26.7.1). The
> `installPlanApproval: Manual` requires you to approve the install plan
> before the operator deploys:
>
> ~~~bash
> $ oc get installplan -n nvidia-maintenance-operator
> NAME            CSV                                    APPROVAL   APPROVED
> install-xxxxx   nvidia-maintenance-operator.v26.7.1   Manual     false
> $ oc patch installplan install-xxxxx -n nvidia-maintenance-operator --type merge -p '{"spec":{"approved":true}}'
> ~~~

### Configure the MaintenanceOperatorConfig

The config file is in `config/nmo-config.yaml`:

~~~bash
$ oc apply -f config/nmo-config.yaml
maintenanceoperatorconfig.maintenance.nvidia.com/default created
~~~

~~~yaml
apiVersion: maintenance.nvidia.com/v1alpha1
kind: MaintenanceOperatorConfig
metadata:
  name: default
  namespace: nvidia-maintenance-operator
spec:
  logLevel: info
  maxParallelOperations: 1
  maxNodeMaintenanceTimeSeconds: 3600
  maxUnavailable: 1
~~~

> **Live values on cp-7**: `maxNodeMaintenanceTimeSeconds: 3600` (1 hour —
> ample for NIC firmware re-applies that take several minutes per NIC).
> `maxParallelOperations: 1` and `maxUnavailable: 1` ensure only one node
> enters maintenance at a time.

### Verify

~~~bash
$ oc get csv -n nvidia-maintenance-operator
NAME                                  DISPLAY                       VERSION   PHASE
nvidia-maintenance-operator.v26.7.1   NVIDIA Maintenance Operator   26.7.1    Succeeded

$ oc get pods -n nvidia-maintenance-operator
NAME                                                       READY   STATUS    RESTARTS   AGE
maintenance-operator-controller-manager-xxxxx               1/1     Running   0          31d
~~~

### Known behavior on the cluster

The maintenance operator processes the NIC-Configuration operator's
maintenance cycles (cordon → drain → re-apply → uncordon). Two things
we've observed:

1. **The uncordon step sometimes doesn't fire** — the NodeMaintenance CR
   reaches `Ready` but the node stays `SchedulingDisabled`. Fix:
   `oc adm uncordon <node>`.
2. **The `MAX_ACC_OUT_READ` firmware error** (an operator builtin parameter
   unsupported by FW 40.50.1002) triggers maintenance cycles periodically.
   This is benign — the parameter is skipped and the rest of the config
   applies. The node returns to schedulable after the cycle completes (or
   after the manual uncordon above).

## NIC Interface Name Template

Create the NicInterfaceNameTemplate CR to rename the interfaces according to
the Spectrum-X multi-plane naming convention. On cp-7 (GB300 NVL72 trays),
each of the 4 ConnectX-8 SuperNICs carries **2 PFs per NIC** (`pfsPerNic: 2`)
at the PCI addresses `0000:03`, `0002:03`, `0010:03`, `0012:03`.

The file is in `config/nic_interface_name_template/NicInterfaceNameTemplate.yaml`:

~~~bash
$ oc apply -f config/nic_interface_name_template/NicInterfaceNameTemplate.yaml
nicinterfacenametemplate.configuration.net.nvidia.com/nic-rename-for-spectrum-x created
~~~

~~~yaml
apiVersion: configuration.net.nvidia.com/v1alpha1
kind: NicInterfaceNameTemplate
metadata:
  name: nic-rename-for-spectrum-x
  namespace: nvidia-network-operator
spec:
  nodeSelector:
    node-role.kubernetes.io/worker: ""
  pfsPerNic: 2
  rdmaDevicePrefix: "roce_r%rail_id%"
  netDevicePrefix: "eth_r%rail_id%_p%plane_id%"
  railPciAddresses:
    - ["0000:03:00.0"]     # rail0 PF0 — the operator derives PF1 (03:00.1) itself
    - ["0002:03:00.0"]     # rail1 PF0
    - ["0010:03:00.0"]     # rail2 PF0
    - ["0012:03:00.0"]     # rail3 PF0
~~~

With `pfsPerNic: 2` and `netDevicePrefix: eth_r%rail_id%_p%plane_id%`, the
interfaces on both workers are renamed to:

~~~text
  0000:03:00.0 => eth_r0_p0    0000:03:00.1 => eth_r0_p1
  0002:03:00.0 => eth_r1_p0    0002:03:00.1 => eth_r1_p1
  0010:03:00.0 => eth_r2_p0    0010:03:00.1 => eth_r2_p1
  0012:03:00.0 => eth_r3_p0    0012:03:00.1 => eth_r3_p1

  RDMA (first PF only): roce_r0, roce_r1, roce_r2, roce_r3
~~~

> **`railPciAddresses` format** (per NVIDIA guidance): a list of lists — each
> entry is one **rail**, in rail order, holding the **PF0 address only**. The
> operator names both PFs (planes) of a listed card itself via `pfsPerNic: 2`.
> One template covers all workers (identical tray topology on GB300 NVL72) —
> Spectrum-X needs the same names on every worker because the rail pool
> selects PFs by these names.

> **ORDERING (learned the hard way):**
> 1. NFD labels present (`config/node-feature-discovery.yaml` applied)
> 2. NicClusterPolicy status=ready (`config/nicclusterpolicy.yaml`) — the
>    nic-configuration-daemon must be running on the trays or this CR does
>    nothing.
> 3. Only then apply this file.

> **GOTCHAS:**
> - **This CR is deleted if the NicClusterPolicy is deleted** (operator
>    cleanup cascade) — re-apply it after any NCP recreation.
> - **RDMA renames**: the daemon's udev rule (`10-nic-rdma-interface-naming.rules`)
>    calls `/usr/bin/rdma`, which does NOT exist on RHCOS/RHEL 10 (iproute2
>    is `/usr/sbin/rdma`) — the rule silently fails at every boot. The
>    netdev renames use udev `NAME=` and work fine. The durable fix is
>    `config/mc-rdma-rename.yaml` (the boot-time script that rewrites the
>    operator's own mapping into a corrected udev rule + converges existing
>    devices), applied in the OVS Offload section.
> - **Verify PCI addresses per tray** before applying — they are hardware
>    specific. Get them from `mst status -v` or `lspci | grep Mellanox` on
>    a worker node.

## Configuring Nic Firmware

NVIDIA NIC Configuration Operator provides Kubernetes API (Custom Resource
Definition) to allow FW configuration on NVIDIA NICs in a coordinated manner.
It deploys, based on settings in the NicClusterPolicy, a configuration daemon
on each of the desired nodes. The NCO uses the Maintenance Operator to prepare
a node before flashing (cordon → drain → flash → reboot → uncordon).

Two CRs are needed — a **source** (where to get the firmware) and a
**template** (which devices to update with it). Both are in
`config/nicfirmware.yaml`:

~~~bash
$ oc apply -f config/nicfirmware.yaml
nicfirmwaresource.configuration.net.nvidia.com/gb300-connectx8-40-50-1002 created
nicfirmwaretemplate.configuration.net.nvidia.com/gb300-connectx8-fw created
~~~

~~~yaml
# NicFirmwareSource: where to get the firmware
apiVersion: configuration.net.nvidia.com/v1alpha1
kind: NicFirmwareSource
metadata:
  name: gb300-connectx8-40-50-1002
  namespace: nvidia-network-operator
spec:
  binUrlSources:
    - http://172.16.0.1:8000/fw-ConnectX8-rel-40_50_1002-900-9X86E-00CX-ST0_Ax-UEFI-14.43.10-FlexBoot-3.9.101.signed.bin.zip
---
# NicFirmwareTemplate: WHICH devices to update (the missing link)
apiVersion: configuration.net.nvidia.com/v1alpha1
kind: NicFirmwareTemplate
metadata:
  name: gb300-connectx8-fw
  namespace: nvidia-network-operator
spec:
  nicSelector:
    nicType: "1023"             # ConnectX-8 SuperNIC for GB300
  template:
    nicFirmwareSourceRef: gb300-connectx8-40-50-1002
    updatePolicy: Update
~~~

> **The NicFirmwareTemplate is the MISSING LINK.** Without it the NicDevices
> keep an empty firmware spec and the NCO only reports: *"Device firmware
> spec is empty, cannot update firmware"* — nothing ever flashes. The
> template links all `nicType: "1023"` (ConnectX-8) devices to the source.

### Prerequisites (before applying)

1. **Firmware binary** in `/home/nfs-share/nic-fw-storage/` on the bastion
2. **fw-http.service** running on the bastion — a systemd unit serving the
   NFS share on port 8000, bound to `172.16.0.1` (the bastion's **eth1**
   secondary interface, the one the workers reach for firmware downloads):
   ```bash
   sudo tee /etc/systemd/system/fw-http.service <<'EOF'
   [Unit]
   Description=ConnectX-8 firmware HTTP source for the NCO
   After=network.target
   [Service]
   ExecStart=/usr/bin/python3 -m http.server 8000 --directory /home/nfs-share/nic-fw-storage --bind 172.16.0.1
   Restart=always
   [Install]
   WantedBy=multi-user.target
   EOF
   sudo systemctl enable --now fw-http.service
   ```
   Verify the interface exists and the server is reachable from a worker:
   ```bash
   $ ip -o addr show | grep 172.16.0.1
   3: eth1    inet 172.16.0.1/23 brd 172.16.1.255 scope global eth1

   $ oc debug node/compute-tray-3 -- chroot /host curl -sI --max-time 5 \
       http://172.16.0.1:8000/ | head -1
   HTTP/1.0 200 OK
   ```
3. **`nic-fw-storage-pvc` bound** (see `config/nfs-pv-pvc.yaml`) — the NCO
   mounts it at `/nic-firmware` to cache the downloaded firmware

> **GOTCHA**: the fw-http docroot must be `chown 65532:0` (not `root:root`)
> or the NicFirmwareSource provisioning fails with permission errors:
> ```
> sudo chown -R 65532:0 /home/nfs-share/nic-fw-storage
> ```

### Verify

~~~bash
$ oc get nicfirmwaresource gb300-connectx8-40-50-1002 -n nvidia-network-operator
# status.state must be: Success (firmware extracted into the PVC)

$ oc get nicdevices -n nvidia-network-operator -o custom-columns='NAME:.metadata.name,FW:.status.firmwareVersion,MATCH:.status.conditions[?(@.type=="FirmwareConfigMatch")].status'
# FW moves to 40.50.1002 and MATCH to True as the NCO flashes
# (one node at a time, via a Maintenance Operator cycle)
~~~

## Nic Configuration Template

The [`ra2.3` profile configmap](#spectrum-x-ethernet-profile) is the
**switch-side** profile. The host-side half is
the `NicConfigurationTemplate` CR — **manually applied** (the operator does
not generate it; the live CR carries no ownerReferences) — which makes the
nic-configuration-daemon stamp the ra2.3 Spectrum-X config onto the rail
NICs: `spectrumXOptimized` (ra2.3, `hwplb`, 2 planes),
`pciPerformanceOptimized` (`maxReadRequest: 4096`), `numVfs: 1` and
`linkType: Ethernet` on all 8 rail PFs (`nicType: 1023` = ConnectX-8, both
planes per rail):

~~~bash
$ oc apply -f config/nicconfigurationtemplate.yaml
nicconfigurationtemplate.configuration.net.nvidia.com/spectrum-x-configuration created
~~~

**Prerequisites:**

- ConnectX-8 firmware at **40.50.1002** ([Configuring Nic Firmware](#configuring-nic-firmware))
  — on older firmware the NCO logs *"nv config parameter does not work
  properly on this version of FW"* and `FirmwareConfigMatch` stays `False`.
- the `ra2.3` configmap exists ([Spectrum-X Ethernet Profile](#spectrum-x-ethernet-profile)) — the template's
  `spectrumXOptimized.version: "ra2.3"` references it by name.

Verify — the template tracks one NicDevice per rail PF per tray, and every
device reports the firmware config match:

~~~bash
$ oc get nicconfigurationtemplate spectrum-x-configuration \
    -n nvidia-network-operator -o jsonpath='{.status.nicDevices[*]}' | tr ' ' '\n' | wc -l
8

$ oc get nicdevices -n nvidia-network-operator -o custom-columns='NAME:.metadata.name,FW:.status.firmwareVersion,MATCH:.status.conditions[?(@.type=="FirmwareConfigMatch")].status'
NAME                              FW           MATCH
compute-tray-12-1023-0000-03-00   40.50.1002   True
compute-tray-12-1023-0002-03-00   40.50.1002   True
compute-tray-12-1023-0010-03-00   40.50.1002   True
compute-tray-12-1023-0012-03-00   40.50.1002   True
compute-tray-3-1023-0000-03-00    40.50.1002   True
...
~~~

## Configuring NVIDIA GPU Operator

The NVIDIA GPU Operator manages the whole GPU stack — it compiles the driver
on the trays via the custom Driver Toolkit and runs the toolkit, DCGM,
device-plugin and node-status daemons. Install it via OLM first, then create
the GPU ClusterPolicy custom resource.

### Install via OLM (certified-operators catalog)

~~~bash
$ oc apply -f config/gpu-operator-olm.yaml
namespace/nvidia-gpu-operator created
operatorgroup.operators.coreos.com/nvidia-gpu-operator-group created
subscription.operators.coreos.com/gpu-operator-certified created
~~~

> `installPlanApproval: Manual` requires you to approve the install plan
> before the operator deploys:
>
> ~~~bash
> $ oc get installplan -n nvidia-gpu-operator
> NAME            CSV                              APPROVAL   APPROVED
> install-xxxxx   gpu-operator-certified.v26.7.3   Manual     false
> $ oc patch installplan install-xxxxx -n nvidia-gpu-operator --type merge -p '{"spec":{"approved":true}}'
> ~~~
>
> **Version alignment**: CSV `v26.7.3` matches
> `config/gpu-cluster-policy-26.7.3.yaml` and the DTK ImageStream tag
> pinned in the next step. The `config` stanza pins the operator pod to the
> SNO control plane — adapt `kubernetes.io/hostname` for a different
> cluster (see [Environment](#environment)).

### Create the ClusterPolicy

The file is in `config/gpu-cluster-policy-26.7.3.yaml` — it
matches the live cluster exactly:

~~~bash
$ oc apply -f config/gpu-cluster-policy-26.7.3.yaml
clusterpolicy.nvidia.com/gpu-cluster-policy configured
~~~

Key settings on this cluster:

| Setting | Value | Why |
|---|---|---|
| `driver.version` | `620.70.10` | compiled on the trays via the custom DTK (Phase 0) |
| `driver.kernelModuleType` | `open` | open kernel modules for the el10nv kernel |
| `operator.use_ocp_driver_toolkit` | `true` | points at the custom DTK ImageStream tag |
| `gds.version` | `2.29.4` | GPU Direct Storage (nvidia-fs) |
| `gdrcopy.enabled` | `true` | GPUDirect RDMA copy support |
| `mig.strategy` | `single` | no MIG partitioning on GB300 |
| `migManager.config.default` | `all-disabled` | all GPUs available as full devices |
| `daemonsets.rollingUpdate.maxUnavailable` | `1` | one node at a time |

> **The driver is NOT baked into the OS image** — the operator compiles it
> on each tray inside the custom Driver Toolkit container (~5-15 min per
> node after boot). See Phase 0 for the DTK image build.

### Point the operator at the DTK (ImageStream tag)

The ImageStream pin was done in **Phase 0, step 4**. Before applying the
ClusterPolicy, verify the tag is in place and points at your digest — the
operator resolves the driver DaemonSet's toolkit sidecar to
`driver-toolkit:${DTK_TAG}`, the tag it derives from each pivoted node's
OS version (cp-7's original was `10.2.20260922-0`, the 4.22.25 rebuild is
`10.2.20261118-0`):

~~~bash
$ oc get istag driver-toolkit:${DTK_TAG} -n openshift
NAME                             IMAGE REFERENCE                                          UPDATED
driver-toolkit:10.2.20261118-0   quay.io/sdambo/driver-toolkit-gb300@sha256:<your digest>   ...
~~~

### Verify the ClusterPolicy is ready

~~~bash
$ oc get clusterpolicy gpu-cluster-policy
NAME                 STATUS
gpu-cluster-policy   ready
~~~

### Verify the driver pods are running

~~~bash
$ oc get pods -n nvidia-gpu-operator | grep driver
nvidia-driver-daemonset-10.2.20260922-0-c9mzj   4/4     Running   0          9d
nvidia-driver-daemonset-10.2.20260922-0-kwnrr   4/4     Running   0          9d
~~~

> (cp-7's original output — the daemonset name embeds the DTK tag, so on the
> 4.22.25 rebuild the pods are named `nvidia-driver-daemonset-10.2.20261118-0-*`.)

> The `4/4` containers per driver pod: nvidia-driver-ctr + nvidia-fs-ctr +
> nvidia-gdrcopy-ctr + openshift-driver-toolkit-ctr.

### Verify on a worker

~~~bash
$ oc debug node/compute-tray-3 -- chroot /host bash -c 'nvidia-smi -L'
GPU 0: NVIDIA GB300 (UUID: GPU-...)
GPU 1: NVIDIA GB300 (UUID: GPU-...)
GPU 2: NVIDIA GB300 (UUID: GPU-...)
GPU 3: NVIDIA GB300 (UUID: GPU-...)

$ oc debug node/compute-tray-3 -- chroot /host bash -c 'lsmod | grep nvidia'
nvidia_fs             458752  0
nvidia_modeset       1703936  0
nvidia_uvm           2162688  0
nvidia              16842752  73 nvidia_uvm,nvidia_fs,gdrdrv,nvidia_modeset
~~~

> **GOTCHAS (learned on cp-7):**
> - nvidia-peermem is built and loaded by the scripts in
>   [config/nvidia-peermem/](config/nvidia-peermem/) (the driver container never builds it
>   here — no MOFED `peer_mem.h` on the host; mlx5 is the el10nv in-tree
>   backport). Driver DS restarts **unload it** — re-run
>   `config/nvidia-peermem/peermem-load.sh <node>` after any driver pod recreation;
>   the enabled `peermem-load.service` on each node handles reboots (waits
>   up to 15 min for the driver, then loads).
> - Driver version changes require **rebuilding peermem** (the module links
>   against the driver source).
> - After each node reboot the driver takes ~5-15 min to rebuild — pods
>   requesting `nvidia.com/gpu` stay Pending until the driver is loaded.
> - `WITH_WORKLOAD: false` in the validator — we don't run the validator's
>   CUDA test workload (it would fail without the NCCL env overrides).

If everything looks good we can move onto the next section.

## Configuring OVS Offload

OVS-DOCA requires `doca-init=true` in OVSDB so ovs-vswitchd initializes its
DOCA/DPDK datapath. The node OS image already carries the DOCA userspace
(Phase 0); enable the datapath with the drop-in MC and the RDMA device
renames with the rename MC (both verified on cp-7):

~~~bash
$ oc apply -f config/mc-ovs-doca-init.yaml
machineconfig.machineconfiguration.openshift.io/99-worker-spectrum-x-ovs-doca-init created

$ oc apply -f config/mc-rdma-rename.yaml
machineconfig.machineconfiguration.openshift.io/99-worker-spectrum-x-rdma-rename created
~~~

Verify on a worker:

~~~bash
$ oc debug node/compute-tray-3 -- chroot /host ovs-vsctl get Open_vSwitch . other_config
{..., doca-init="true", ...}

$ oc debug node/compute-tray-3 -- chroot /host ls /sys/class/infiniband/
roce_r0 roce_r1 roce_r2 roce_r3 ...        # rail PFs renamed at boot
~~~

> **About `mc-rdma-rename`**: the nic-configuration-operator's own rename
> rule calls `/usr/bin/rdma`, which does not exist on RHCOS (iproute2 is
> `/usr/sbin/rdma`) — so its rule silently never fires. This MC ships a boot
> script that rewrites the operator's own mapping into a corrected udev rule
> (`add|change`, correct binary path) and converges devices that already
> exist. It also covers the missing `[Install]` section in the operator's
> unit (create the wants-symlink manually once if needed).

> **Hugepages are a prerequisite**: OVS-DOCA EAL init needs the per-NUMA 2M
> pages (see [Set Hugepages and IOMMU off](#set-hugepages-and-iommu-off)).

Before we configure OVS Offload let's disable Mellanox plugin.

> **Note**: this is already done by the SR-IOV helm chart values
> (`disablePlugins: [mellanox]` in `config/nvidia-sriov-values.yaml`) — this
> is a no-op if you installed the operator via helm as documented above.
> The namespace reference is also updated to `nvidia-network-operator`.

~~~bash
$ oc patch sriovoperatorconfigs.sriovnetwork.openshift.io -n nvidia-network-operator default --patch '{ "spec": { "disablePlugins": ["mellanox"] } }' --type='merge'
sriovoperatorconfig.sriovnetwork.openshift.io/default patched
~~~

### The SriovNetworkPoolConfig — auto-generated, do NOT create by hand

On this stack (Spectrum-X rail networking) the `SriovNetworkPoolConfig` is
**generated by the spectrum-x operator** when the `SpectrumXRailPoolConfig`
CR is applied (see [Apply the SpectrumXRailPoolConfig (rails)](#apply-the-spectrumxrailpoolconfig-rails)). The operator
injects the OVS hardware offload settings and the RDMA mode into the
generated CR — you never create a `SriovNetworkPoolConfig` manually:

```
SpectrumXRailPoolConfig "rails"  (applied by you)
        ↓ (spectrum-x operator reconciles)
SriovNetworkPoolConfig "rails"   (auto-generated, labeled
                                  spectrumx.nvidia.com/owner-name=rails)
        ↓ (sriov-network-config-daemon applies)
ovs-vsctl other_config on each worker: doca-init=true, hw-offload=true
```

After applying the `SpectrumXRailPoolConfig`, verify the auto-generated CR:

~~~bash
$ oc get sriovnetworkpoolconfig -n nvidia-network-operator
NAME    AGE
rails   5m

$ oc get sriovnetworkpoolconfig rails -n nvidia-network-operator -o yaml | grep -A8 ovsHardwareOffloadConfig
  ovsHardwareOffloadConfig:
    otherConfig:
      doca-init: "true"
      hw-offload: "true"
      hw-offload-ct-size: "0"
      max-idle: "300000"
  rdmaMode: exclusive
~~~

Verify that offload is set to true under other_config on each worker:

~~~bash
$ oc debug node/compute-tray-3 -- chroot /host ovs-vsctl list open_vswitch | grep other_config
other_config        : {..., doca-init="true", hw-offload="true", ...}
~~~

If everything looks good we can move onto the next section.

## Configuring RDMA and Networking Namespace

On this stack the RDMA mode (`rdmaMode: exclusive`) is also injected by the
spectrum-x operator into the auto-generated `SriovNetworkPoolConfig` (see the
section above) — no separate SriovNetworkPoolConfig is needed. Verify it is
present in the generated CR:

~~~bash
$ oc get sriovnetworkpoolconfig rails -n nvidia-network-operator -o jsonpath='{.spec.rdmaMode}'
exclusive
~~~

This means each RDMA device is exclusively allocated to one pod: the rdma CNI
plugin in the NetworkAttachmentDefinitions moves the device into the pod's
network namespace, and the device-plugin advertises each `nvidia.com/railN: 1`.

## Configure Spectrum-X CNI

*(CIDR pools are the only manual step — everything else is auto-generated)*

The Spectrum-X CNI consists of nv-ipam CIDRPool CRs (for IP address
management) and OVSNetwork CRs (for the rail network attachments). On this
stack, **only the CIDR pools are applied manually** — everything else is
auto-generated by the spectrum-x operator from the
`SpectrumXRailPoolConfig`:

```
CIDR pools rail-0..3 (applied by you — this section)
        ↓
SpectrumXRailPoolConfig "rails" (applied by you — references the pools
  via cidrPoolRef; see [Apply the SpectrumXRailPoolConfig (rails)](#apply-the-spectrumxrailpoolconfig-rails))
        ↓ (spectrum-x operator auto-generates)
    ├── OVSNetwork rail0-3 (CNI config: bridge, doca, ipam, rdma QoS)
    ├── SriovNetworkNodePolicy rail0-3 (VF + switchdev config)
    └── SriovNetworkPoolConfig "rails" (OVS offload + rdmaMode)
        ↓ (OVSNetwork controller)
    └── NetworkAttachmentDefinition rail0-3 (in the default ns — what
        the workload pods reference)
```

### 1. Create the CIDR pools (the only manual step)

~~~bash
$ oc apply -f config/cidrpools.yaml
cidrpool.nv-ipam.nvidia.com/rail-0 created
cidrpool.nv-ipam.nvidia.com/rail-1 created
cidrpool.nv-ipam.nvidia.com/rail-2 created
cidrpool.nv-ipam.nvidia.com/rail-3 created
~~~

The pools (4 rails on cp-7 — 172.24.x.0/24 per rail, /31 per node):

~~~yaml
# rail-0 (the others increment the 3rd octet by 64)
apiVersion: nv-ipam.nvidia.com/v1alpha1
kind: CIDRPool
metadata:
  name: rail-0
  namespace: nvidia-network-operator    # nv-ipam watches THIS namespace
spec:
  cidr: 172.24.0.0/24
  gatewayIndex: 1                       # the .1 of each /31 pair
  perNodeNetworkPrefix: 31              # point-to-point /31 per node
  routes:
    - dst: 172.24.0.0/18               # within-rail route (2-Tier)
    - dst: 172.24.0.0/16               # cross-rail route (GB300 2-Tier)
  staticAllocations:
    - nodeName: compute-tray-3
      prefix: 172.24.0.0/31
      gateway: 172.24.0.1
    - nodeName: compute-tray-12
      prefix: 172.24.0.2/31
      gateway: 172.24.0.3
~~~

> **GOTCHA**: the pools MUST live in the `nvidia-network-operator`
> namespace — nv-ipam watches its own namespace. Placing them in
> `network-operator` (the old NNO namespace) results in
> *"pool rail-N not found"* when pods attach.

> **`gatewayIndex: 1`** means each node's /31 pair has the gateway at
> index 1 (the .1 address). `perNodeNetworkPrefix: 31` gives each node
> a point-to-point /31 — no shared subnet, no ARP flux.

### 2. After applying the SpectrumXRailPoolConfig — verify the auto-generated chain

The OVSNetwork CRs, NADs, and SriovNetworkNodePolicies appear
automatically once the SpectrumXRailPoolConfig (next section) is applied
with `cidrPoolRef` pointing to these pools:

~~~bash
$ oc get cidrpools -n nvidia-network-operator
NAME     CIDR              GATEWAY INDEX   PER NODE NETWORK PREFIX
rail-0   172.24.0.0/24     1               31
rail-1   172.24.64.0/24    1               31
rail-2   172.24.128.0/24   1               31
rail-3   172.24.192.0/24   1               31

$ oc get ovsnetwork -n nvidia-network-operator
NAME    AGE
rail0   5m
rail1   5m
rail2   5m
rail3   5m

$ oc get net-attach-def -n default
NAME    AGE
rail0   5m
rail1   5m
rail2   5m
rail3   5m
~~~

### 3. Verify the NAD config (what the workload pods reference)

~~~bash
$ oc get net-attach-def rail0 -n default -o jsonpath='{.spec.config}' | jq .
{
  "cniVersion": "1.0.0",
  "name": "rail0",
  "plugins": [
    {
      "type": "ovs",
      "bridge": "br-rail-rail0",
      "mtu": 9216,
      "interface_type": "doca",
      "ipam": {
        "type": "nv-ipam",
        "poolName": "rail-0",
        "poolType": "cidrpool"
      }
    },
    {
      "type": "rdma",
      "rdmaQoS": {
        "tos": 96,
        "tc": 96
      },
      "args": {
        "cni": {
          "rdmaDeviceName": "rdma_rail0"
        }
      }
    }
  ]
}
~~~

> The **`interface_type: "doca"`** is what makes the ovs-cni create DOCA-type
> ports (hardware-offloaded). The **`type: "rdma"`** plugin moves the RDMA
> device into the pod's network namespace with the QoS settings (tc/tos 96).
> Both come from the auto-generated OVSNetwork — you never write this JSON
> by hand.

## Apply the SpectrumXRailPoolConfig (rails)

This is the CR that drives the entire rail networking — until it is applied
there are no VFs, no switchdev, no bridges, no NADs and no rail resources on
the workers. From this one object the spectrum-x operator generates
everything:

```
SpectrumXRailPoolConfig "rails"    (this section — the ONLY manual rail object)
        ↓ (spectrum-x operator reconciles)
    ├── SriovNetworkNodePolicy rail0-3 + railN-unused (VFs, switchdev, devlink)
    ├── OVSNetwork rail0-3 (→ NetworkAttachmentDefinitions in default)
    ├── SriovNetworkPoolConfig "rails" (OVS offload + rdmaMode: exclusive)
    └── xplane-ds DaemonSet (programs br-xplane and br-rail-railN)
```

### Prerequisites

1. The CIDR pools exist ([Configure Spectrum-X CNI](#configure-spectrum-x-cni))
   — `cidrPoolRef` points at them and nv-ipam watches the same namespace.
2. The interfaces are renamed to `eth_rN_p0` / `eth_rN_p1`
   ([NIC Interface Name Template](#nic-interface-name-template)) — the CR
   selects PFs **by name**.
3. The `xplane` service account + privileged SCC binding exist (below).

### The xplane SCC — apply BEFORE the rail pool

The xplane DaemonSet deployed by this CR runs privileged + hostNetwork. With
the default service account OpenShift SCC admission rejects it, the DOCA
pipelines never program (xplane crash-loops) and no pod can ever attach.
Apply the SA + binding first:

~~~bash
$ oc apply -f config/xplane-scc.yaml
serviceaccount/xplane created
rolebinding.rbac.authorization.k8s.io/xplane-privileged-scc created
~~~

### Apply the CR and patch the xplane DS

~~~bash
$ oc apply -f config/SpectrumXRailPoolConfig.yaml
spectrumxrailpoolconfig.spectrumx.nvidia.com/rails created

$ oc patch ds xplane-ds -n nvidia-network-operator --type merge \
    -p '{"spec":{"template":{"spec":{"serviceAccountName":"xplane"}}}}'
daemonset.apps/xplane-ds patched
~~~

The operator may **revert the DS spec** on later NNO/helm reconciles — after
every upgrade or re-apply, verify and re-patch:

~~~bash
$ oc get ds xplane-ds -n nvidia-network-operator \
    -o jsonpath='{.spec.template.spec.serviceAccountName}'
xplane
~~~

### Verify

~~~bash
$ oc get spectrumxrailpoolconfig rails -n nvidia-network-operator \
    -o jsonpath='{range .status.nodeStates[*]}{.name}{"  "}{.state}{"\n"}{end}'
compute-tray-3    Succeeded
compute-tray-12   Succeeded

$ oc get sriovnetworknodepolicy -n nvidia-network-operator --no-headers | awk '{print $1}' | sort | tr '\n' ' '
rail0 rail0-unused rail1 rail1-unused rail2 rail2-unused rail3 rail3-unused

$ oc get node compute-tray-3 -o json | jq '.status.allocatable | with_entries(select(.key|test("rail$")))'
{
  "nvidia.com/rail0": "1",
  "nvidia.com/rail1": "1",
  "nvidia.com/rail2": "1",
  "nvidia.com/rail3": "1"
}

$ oc debug node/compute-tray-3 -- chroot /host ovs-vsctl list-br | grep -E "rail|xplane"
br-rail-rail0
br-rail-rail1
br-rail-rail2
br-rail-rail3
br-xplane
~~~

Each rail gets one policy per plane: `nvidia.com/railN` (the p0, "used"
plane — the one pods attach to) and `nvidia.com/railN-unused` (the p1
plane). With `numVfs: 1` and `rdmaMode: exclusive`, each node advertises
exactly one allocatable VF per rail resource.

The rail PFs run at **mtu 9266** on the host (the configured 9216 plus 50
bytes of Spectrum-X headroom) while the NAD/pod interfaces get the
configured **9216** — that delta is expected, not a misconfiguration:

~~~bash
$ oc debug node/compute-tray-3 -- chroot /host cat /sys/class/net/eth_r0_p0/mtu
9266
~~~

### GOTCHAS

- **pfNames must list BOTH planes per rail** — `eth_rN_p0` (used) and
  `eth_rN_p1` (unused). A bare `eth_rN` matches no interface and the
  generated policies silently select nothing.
- **mtu: 9216** is NVIDIA's Spectrum-X requirement; the NADs and the VF
  policies inherit it.
- The CR must live in **nvidia-network-operator** — the namespace the whole
  Spectrum-X stack watches (the NADs still land in `networkNamespace:
  default`).
- `maxUnavailable` defaults to 1 — config changes roll one node at a time.
- **Stale `InProgress` after an interrupted node drain** (hit on tray-3,
  fixed 12/22): if a NodeMaintenance drain is interrupted or the node is
  uncordoned manually (see the MAX_ACC_OUT_READ entry in
  [Troubleshooting](#performance-testing-and-troubleshooting)), the node's
  `SriovNetworkNodeState` can stay wedged in its drain state machine —
  `current-state: DrainComplete`, `desired-state: Drain_Required` — and the
  pool reports `InProgress` forever even though every interface is
  configured and all rail resources are advertised. Check the annotations,
  then recycle that node's config-daemon pod; the state machine resets and
  the status goes `Succeeded` within one sync cycle:

  ~~~bash
  $ oc get sriovnetworknodestate compute-tray-3 -n nvidia-network-operator \
      -o jsonpath='{.metadata.annotations}{"\n"}'
  {"sriovnetwork.openshift.io/current-state":"DrainComplete","sriovnetwork.openshift.io/desired-state":"Drain_Required"}

  $ oc get pods -n nvidia-network-operator -o wide | grep sriov-network-config-daemon
  sriov-network-config-daemon-zlk9c   1/1   Running   0   6d3h   compute-tray-3
  sriov-network-config-daemon-hxn4k   1/1   Running   0   6d3h   compute-tray-12

  $ oc delete pod -n nvidia-network-operator sriov-network-config-daemon-zlk9c
  pod "sriov-network-config-daemon-zlk9c" deleted
  ~~~

- **`GetNetDevNodeGUID(): expected just one RDMA device`** errors for the
  `03:00.2` PCI addresses in the config-daemon logs are **benign** — PF2 of
  each ConnectX-8 carries no netdev/RDMA device, and both healthy nodes log
  it on every sync cycle.
- **rail2 initializes slowly at boot** — the 0010 NIC takes ~10 min (dmesg
  shows `roce_r2: Port: 1 Link ACTIVE` around t=595s). Don't panic when
  rail2 resources are missing in the first minutes after a reboot.

## Deploy the workload DaemonSet (nvidiatools-workload)

The test vehicle for validation and performance testing: one privileged pod
per worker that reserves all four GPUs plus the single workload VF of each
rail. ServiceAccount, privileged-SCC RoleBinding and DaemonSet are bundled
in one file:

~~~bash
$ oc apply -f config/nvidiatools-workload-daemonset.yaml
serviceaccount/nvidiatools-workload created
rolebinding.rbac.authorization.k8s.io/nvidiatools-workload-privileged-scc created
daemonset.apps/nvidiatools-workload created
~~~

~~~bash
$ oc get pods -n default -l app=nvidiatools-workload -o wide
NAME                        READY   STATUS    RESTARTS   AGE   IP           NODE
nvidiatools-workload-xxxxx  1/1     Running   0          30s   10.130.0.x   compute-tray-3
nvidiatools-workload-yyyyy  1/1     Running   0          30s   10.131.0.y   compute-tray-12
~~~

What each pod holds (all of it only exists once the
[SpectrumXRailPoolConfig](#apply-the-spectrumxrailpoolconfig-rails) is
applied):

| Resource | Value | Why |
|---|---|---|
| `nvidia.com/gpu` | 4 | all four GB300s on the tray |
| `nvidia.com/rail0..3` | 1 each | the single workload VF per rail (`numVfs: 1`, `rdmaMode: exclusive`) |
| `/dev/shm` | 16Gi (memory-backed) | NCCL shared-memory transport; counts toward the 32Gi container limit |

- The `k8s.v1.cni.cncf.io/networks` annotation attaches `net_r0..net_r3`
  from the auto-generated NADs — each VF gets its /31 address from the
  matching CIDR pool, and its RDMA device moves into the pod as
  `rdma_railN`.
- **The image is private** (anonymous pulls return `unauthorized`) — the
  pods reference `sdambo-pull-secret` in `default` **by exact name**
  ([Pull secrets](#pull-secrets-quayio-global-cluster-ngc-staging)).
- `INSTALL_RDMA_TOOLS=true` installs perftest and friends on start; the
  image also ships `/usr/sbin/rdma_topo` (ACS/fabric verification).
- The pods' sshd listens on **port 20024** — that is what the NCCL mpirun
  command uses.
- Pods restart with a **fresh overlay**: rebuild `all_reduce_perf` in each
  pod after every restart (next section).
- Rank pinning: pair application ranks by GPU PCI address with
  `rdma_railN` — the mapping is documented in the yaml comments.

## Validate Spectrum-X Topology

Once all the configuration is in place — host side and switch side —
validate before running any workload. The workload pods from the previous
section are the vantage point. (An earlier version of this section
referenced NVIDIA's `rcp-tool`; that tool is not part of this stack — it
exists neither on the bastion nor inside the workload image — so every
command below is the cp-7-validated equivalent.)

### 1. The rail pool converged on every node

~~~bash
$ oc get spectrumxrailpoolconfig rails -n nvidia-network-operator \
    -o jsonpath='{range .status.nodeStates[*]}{.name}{"  "}{.state}{"\n"}{end}'
compute-tray-3    Succeeded
compute-tray-12   Succeeded

$ oc get sriovnetworknodestates -n nvidia-network-operator \
    -o custom-columns='NODE:.metadata.name,SYNC:.status.syncStatus'
NODE              SYNC
compute-tray-12   Succeeded
compute-tray-3    Succeeded
~~~

> If a node stays `InProgress` while everything looks configured and all
> rail resources are advertised, it is the wedged drain state machine — see
> the gotcha in [Apply the SpectrumXRailPoolConfig (rails)](#apply-the-spectrumxrailpoolconfig-rails).

### 2. The ACS / GPUDirect topology is healthy

`rdma_topo` ships in the workload image at `/usr/sbin/rdma_topo` — run it
from each pod and expect **45 OK / 0 FAIL**:

~~~bash
$ oc exec -n default <workload-pod> -- /usr/sbin/rdma_topo check | grep -c '^OK'
45
$ oc exec -n default <workload-pod> -- /usr/sbin/rdma_topo check | grep -c '^FAIL'
0
~~~

The final lines confirm what matters for GPUDirect — each CX8 Data-Direct
DMA function shares an IOMMU group with its GPU:

~~~text
OK   Kernel iommu_group for DMA 0008:03:00.0 and GPU 0008:06:00.0 are both 37
OK   Kernel iommu_group for DMA 0019:03:00.0 and GPU 0019:06:00.0 are both 62
OK   Kernel iommu_group for DMA 0018:03:00.0 and GPU 0018:06:00.0 are both 63
~~~

### 3. Each pod holds all four rails with its /31 addresses

~~~bash
$ oc exec -n default <pod-on-tray-3> -- ip -br addr show | grep net_r
net_r0   UP   172.24.0.0/31 ...
net_r1   UP   172.24.64.0/31 ...
net_r2   UP   172.24.128.0/31 ...
net_r3   UP   172.24.192.0/31 ...

$ oc exec -n default <pod-on-tray-12> -- ip -br addr show | grep net_r
net_r0   UP   172.24.0.2/31 ...
net_r1   UP   172.24.64.2/31 ...
net_r2   UP   172.24.128.2/31 ...
net_r3   UP   172.24.192.2/31 ...
~~~

And the RDMA devices moved into the pod under their rail names (the NAD's
`rdmaDeviceName` at work):

~~~bash
$ oc exec -n default <pod> -- rdma link show
net_r0 link rdma_rail0/1
net_r1 link rdma_rail1/1
net_r2 link rdma_rail2/1
net_r3 link rdma_rail3/1
~~~

### 4. Every rail reaches its own /31 gateway (the switch SVI)

~~~bash
$ oc exec -n default <pod-on-tray-3> -- ping -I net_r0 -c2 -W2 172.24.0.1
2 packets transmitted, 2 received, 0% packet loss, time 1015ms
~~~

Repeat for the other rails: tray-3's gateways are `172.24.64.1`,
`172.24.128.1`, `172.24.192.1`; tray-12's are the `.3` of each /31 pair
(`172.24.0.3`, `172.24.64.3`, ...). All four rails on both pods must answer.

> Cross-tray rail traffic is expected to fail until fabric Stage 2 is
> applied (see the note in
> [Performance Testing](#performance-testing-and-troubleshooting)) — a pod
> reaching its own gateways on all four rails is the validated green state.

With 45/0 on `rdma_topo`, all four rails attached and all gateways
reachable, move on to
[Performance Testing](#performance-testing-and-troubleshooting).

## Performance Testing and Troubleshooting

With the workload pods Running we can validate RDMA connectivity and run an
NCCL all_reduce across the two trays. Everything in this section was
validated on cp-7 (GB300 NVL72, 4 GPUs per node, 4 rails).

> **Read this first — the current cross-node limitation:** the fabric does
> not yet route rail traffic **between** trays. Stage 1 of the fabric fix
> (per-rail VLANs) is done on the switches, but Stage 2 (per-rail subnet +
> SVI gateway + export route-map on each leaf) is not applied: pods reach
> their own /31 rail gateways, while pod-to-pod and raw RDMA across trays
> is blackholed (cross-tray perftest `ib_write_bw` crawls at ~0.18 MiB/s).
> Until the fabric team applies Stage 2, run NCCL over socket transport on
> eth0 (`NCCL_IB_DISABLE=1`, ~3-4 GB/s measured). Everything else — Data
> Direct registration, peermem, intra-node NVLink, rail attach — is
> verified healthy. (Reference: `FABRIC-RAIL-ISOLATION.md` in the
> gb300-nvl72-launchpad repo.)

### 1. Rebuild all_reduce_perf in each pod

The 0.3.x nvidia-tools image ships a **broken** `/root/nccl-tests` binary —
rebuild it once per pod (and again after every pod restart — the overlay is
fresh):

~~~bash
$ oc rsh -n default <pod-on-tray-3>
~ $ cd /root/nccl-tests && make -j16 CUDA_HOME=/usr/local/cuda-13.5
~ $ exit
$ oc rsh -n default <pod-on-tray-12>
~ $ cd /root/nccl-tests && make -j16 CUDA_HOME=/usr/local/cuda-13.5
~~~

### 2. Write the hostfile

The pods ssh to each other on port 20024. Build `/root/hostfile` (identical
in both pods) from the pods' eth0 addresses — `config/create-hostfile.sh`
does it for you:

~~~bash
$ ./config/create-hostfile.sh
Adding 10.131.0.60 to hostfile
Adding 10.130.0.90 to hostfile
Copying hostfile to nvidiatools-workload-xxxxx
Copying hostfile to nvidiatools-workload-yyyyy
~~~

or write it by hand into each pod's `/root/hostfile`:

~~~text
10.131.0.60 slots=4     # compute-tray-12 (eth0)
10.130.0.90 slots=4     # compute-tray-3  (eth0)
~~~

> Once fabric Stage 2 lands, switch the hostfile to the **rail0** addresses
> (`172.24.0.2` on tray-12, `172.24.0.0` on tray-3 — verify per pod with
> `ip addr`) and drop `NCCL_IB_DISABLE=1` from the mpirun line.

### 3. Run the NCCL all_reduce

Interim (the validated state of this cluster today) — socket transport over
eth0:

~~~bash
mpirun --allow-run-as-root -np 8 -N 4 \
  --hostfile /root/hostfile --bind-to none \
  --mca plm_rsh_agent "ssh -p 20024" \
  --mca btl tcp,self --mca btl_tcp_if_include eth0 --mca oob_tcp_if_include eth0 \
  -x NCCL_DEBUG=WARN \
  -x NCCL_SOCKET_IFNAME=eth0 \
  -x NCCL_IB_DISABLE=1 \
  -x NCCL_MNNVL_ENABLE=0 \
  -x NCCL_P2P_NET_CHUNKSIZE=262144 \
  -x LD_LIBRARY_PATH=/usr/lib64/nccl_spectrum-x_plugin \
  -x PATH=/usr/sbin:/usr/bin:/sbin:/bin:/usr/lib64/openmpi/bin \
  /root/nccl-tests/build/all_reduce_perf -b 8 -e 64M -f 2 -g 1
~~~

Target state (after fabric Stage 2) — rail transport:

~~~bash
mpirun --allow-run-as-root -np 8 -N 4 \
  --hostfile /root/hostfile --bind-to none \
  --mca plm_rsh_agent "ssh -p 20024" \
  --mca btl tcp,self --mca btl_tcp_if_include net_r0 --mca oob_tcp_if_include net_r0 \
  -x NCCL_DEBUG=WARN \
  -x NCCL_SOCKET_IFNAME=net_r0 \
  -x NCCL_MNNVL_ENABLE=0 \
  -x NCCL_IB_HCA=rdma_rail0,rdma_rail1,rdma_rail2,rdma_rail3 \
  -x NCCL_IB_GID_INDEX=3 \
  -x NCCL_IB_TC=96 \
  -x NCCL_P2P_NET_CHUNKSIZE=262144 \
  -x LD_LIBRARY_PATH=/usr/lib64/nccl_spectrum-x_plugin \
  -x PATH=/usr/sbin:/usr/bin:/sbin:/bin:/usr/lib64/openmpi/bin \
  /root/nccl-tests/build/all_reduce_perf -b 8 -e 64M -f 2 -g 1
~~~

> **Notes (validated on cp-7):**
> - sshd in the pods listens on **port 20024** — the `plm_rsh_agent`
>   override is not optional.
> - `LD_LIBRARY_PATH=/usr/lib64/nccl_spectrum-x_plugin` forces the
>   Spectrum-X NCCL plugin; beware any stray `/usr/local/lib/libnccl-net.so`
>   shadowing it.
> - Per-message sizes above **~8G** hit `REM_ACCESS_ERR` (per-rank buffer
>   registration limits on this stack) — keep `-e` at or below 8G.
> - NCCL must log **`GDR 1`** — that confirms nvidia-peermem is loaded
>   (see [config/nvidia-peermem/](config/nvidia-peermem/)).
> - Data Direct works now that the selective ACS policy is applied
>   (`rdma_topo check` → `OK=45 FAIL=0` on both trays). If a run still
>   fails `mlx5dv_reg_dmabuf_mr ... error 524`, check peermem and
>   `rdma_topo check` first; `-x NCCL_IB_DATA_DIRECT=0` disables the Data
>   Direct path as a last-resort workaround.

### Interpreting the numbers

With the interim socket transport expect **~3-4 GB/s** busbw at large
message sizes (a single eth0 path through OVN). Numbers far below that
usually mean a host problem, not the fabric. Check, in order:

1. `oc exec -n default <pod> -- rdma_topo check` → **OK=45 FAIL=0**
   (ACS topology; `/usr/sbin/rdma_topo` ships in the workload image).
2. `lsmod | grep nvidia_peermem` on the node — driver DS restarts unload it
   (see [config/nvidia-peermem/](config/nvidia-peermem/)).
3. `/proc/cmdline` keeps `pci=config_acs=...` as **one quoted word** — if
   grub truncates at the first `;` the hugepages/iommu args are silently
   dropped and the node comes up dark
   ([Selective PCIe ACS policy](#selective-pcie-acs-policy-for-gpudirect-mc-acs-gpudirect)).
4. `systemctl is-active hugetlb-unlock` and
   `cat /sys/fs/cgroup/system.slice/hugetlb.2MB.rsvd.max` → `max`
   ([Set Hugepages and IOMMU off](#set-hugepages-and-iommu-off)).
5. `grep -i locked /proc/$(pidof ovs-vswitchd)/limits` → unlimited
   ([Increase memlock Limit for RDMA](#increase-memlock-limit-for-rdma)).

### Troubleshooting (every entry below was hit and fixed on cp-7)

| Symptom | Cause → fix |
|---|---|
| NCCL init fails `mlx5dv_reg_dmabuf_mr ... error 524` | nvidia-peermem not loaded, or ACS topology broken → `rdma_topo check`, reload peermem; escape hatch: `NCCL_IB_DATA_DIRECT=0` |
| `ETHDEV: Cannot allocate ethdev shared data`, xplane `Failed to read topology from OVSDB`, pods stuck `ContainerCreating` after a boot | hugetlb `rsvd.max` reverted to 0 → the [hugetlb-unlock watcher](#set-hugepages-and-iommu-off) |
| doca attach `Error attaching ... to DPDK / Invalid argument`, `OF port ... state is not up` persists while xplane is healthy | wedged NIC → PCI remove + rescan (proven on tray-3 rail1 & rail2): `oc debug node/<node> -- chroot /host bash -c "echo 1 > /sys/bus/pci/devices/<BDF>/remove; echo 1 > /sys/bus/pci/rescan"` — the nic-configuration-daemon re-applies and the udev renames fire on re-add |
| Pod attach fails: `multiple rows in Interface table ... identical values (eth_rN_p0_0) for index on column name` | orphaned OVSDB VF-representor rows from failed attaches → on the node: `for n in eth_r0_p0_0 eth_r1_p0_0 eth_r2_p0_0 eth_r3_p0_0; do for b in br-rail-rail0 br-rail-rail1 br-rail-rail2 br-rail-rail3 br-xplane; do sudo ovs-vsctl --if-exists del-port $b $n; done; sudo ovs-vsctl --if-exists destroy Interface $n; done` |
| Node stuck `SchedulingDisabled`; NCO logs `FirmwareError "MAX_ACC_OUT_READ ... skipping it"` | `MAX_ACC_OUT_READ` is an operator builtin unsupported by FW 40.50.1002 — the NodeMaintenance uncordon step doesn't fire → `oc adm uncordon <node>`. Harmless, recurs. It can also wedge the sriov drain state machine (pool `InProgress` forever) → recycle the node's config-daemon pod ([rail pool gotchas](#apply-the-spectrumxrailpoolconfig-rails)) |
| Rail resources missing right after a reboot | rail2 (the 0010 NIC) initializes ~10 min after boot, and the GPU driver rebuilds ~5-15 min — wait, then re-verify |
| `GetNetDevNodeGUID(): expected just one RDMA device` spam in config-daemon logs | benign — PF2 of each CX-8 has no netdev/RDMA device; both healthy nodes log it every cycle |
| RDMA device names lost after a reboot | `mc-rdma-rename` MC not applied → [Configuring OVS Offload](#configuring-ovs-offload) |
| xplane crash-loops on SCC after an NNO upgrade/re-apply | the DS `serviceAccountName` got reverted → re-apply `config/xplane-scc.yaml` and the `oc patch` ([rail pool section](#apply-the-spectrumxrailpoolconfig-rails)) |
| `Pool rail-N not found` when a pod attaches | CIDR pools not in `nvidia-network-operator` → [Configure Spectrum-X CNI](#configure-spectrum-x-cni) |

### After a node reboot (validated Dec 13, real dual-node reboot)

These recover **automatically**: kernel args + per-NUMA hugepages, doca-init,
LimitMEMLOCK, NIC firmware, the hugetlb-unlock watcher, peermem
(`peermem-load.service` waits up to 15 min for the driver), the RDMA
renames, and the xplane / flowcontroller / nic-configuration daemons.

If xplane crash-loops and pods stick (`Failed to read topology from OVSDB`,
`OF port ... state is not up`):

1. Confirm `hugetlb-unlock` is active and `rsvd.max` = `max`.
2. Recycle the node's daemons: delete that node's sriov-network-config-daemon
   and xplane-ds pods (`oc scale ds` does not work for DaemonSets — delete
   the pods).
3. **Livelock**: a stuck pod's doca-attach retries (~30s cadence) create
   transient OVS ports that make xplane's topology read fail, and xplane
   restarting bounces the OpenFlow socket. If not converged in ~10 min,
   delete the **stuck workload pod** (resets its backoff) AND that tray's
   xplane pod, so its fresh start lands in a retry gap. It is OK that the
   other node's pod went Running first.
4. The fresh pods have a clean overlay: rebuild `all_reduce_perf` per pod
   and re-write `/root/hostfile`, then run the mpirun from step 3.
