# Spectrum-X Host Configuration on OpenShift 4.22 — B300 (x86-64)

**Goal**: The goal of this document is to document the configuration steps to make OpenShift worker nodes configured for Spectrum-X Multi Plane — this branch adapts the GB300 runbook for the **b300 cluster** (DGX B300, x86-64).

> **Branch note** (`RA-v2.3.2_B300`): the image-build flow below is
> b300-specific and verified against the live cluster. The operator
> sections further down are inherited from the GB300 as-built (branch
> `RA-v2.3.2_GB300`) and get adapted as the b300 work proceeds — the
> biggest deltas: x86-64 native builds, **no kernel swap** (stock
> `5.14.0-687.65.1.el9_8` + in-tree mlx5 stay), **no MOFED kmods**
> (userspace-only DOCA layer), and Mark's `doca-init.service` replaces
> the `mc-ovs-doca-init` MachineConfig.

## Workflow Sections

- [Spectrum-X Host Configuration on OpenShift](#spectrum-x-host-configuration-on-openshift-422--b300-x86-64)
  - [Environment](#environment)
  - [Pull secrets (quay.io, global cluster, NGC staging)](#pull-secrets-quayio-global-cluster-ngc-staging)
  - [Build the DOCA-OVS layered RHCOS image (Phase 0)](#build-the-doca-ovs-layered-rhcos-image-phase-0)
  - [Set Core User Password for Troubleshooting](#set-core-user-password-for-troubleshooting)
  - [Spectrum-X Ethernet Profile](#spectrum-x-ethernet-profile)
  - [Selective PCIe ACS policy for GPUDirect (mc-acs-gpudirect)](#selective-pcie-acs-policy-for-gpudirect-mc-acs-gpudirect)
  - [Increase memlock Limit for RDMA](#increase-memlock-limit-for-rdma)
  - [Configuring NFD Operator](#configuring-nfd-operator)
  - [Configuring NVIDIA Network Operator](#configuring-nvidia-network-operator)
  - [Configuring NVIDIA Maintenance Operator](#configuring-nvidia-maintenance-operator)
  - [NIC Interface Name Template](#nic-interface-name-template)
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

A 5-node cluster: **3 control-plane nodes + 2 DGX B300 workers**, x86-64,
OpenShift **4.22.22**. The workers run **stock RHCOS 9.8.20261103-0
(Plow)** with kernel `5.14.0-687.65.1.el9_8.x86_64`, ConnectX-8
(dual-PF) + ConnectX-7 NICs. The stock kernel stays — the Spectrum-X
DOCA-OVS layer is **userspace-only** (see Phase 0).

<img src="spx_multi.png" style="width: 1000px;" border=0/>

### Before you start: b300-specific values

| Value | Where it appears | Notes |
|---|---|---|
| kubeconfig | `~/.kube/kubeconfig-b300` (laptop) | all `oc` steps below |
| Workers | `dgx-b300-1/2.bmas-001.lab.rdu2.dc.redhat.com` | |
| Base image | `ocp-v4.0-art-dev@sha256:43f5fc72…` | re-resolve from `oc get mcp worker` → rendered MC `osImageURL` after any OCP upgrade |
| In-box OVS package | `openvswitch3.5-3.5.2-72.el9fdp.3` | the one the layer removes (`openvswitch_version=3.5`) |
| DOCA | `3.5.0` from the public linux.mellanox.com rhel9/x86_64 repo | |
| Layered image | `quay.io/sdambo/ovs-doca/custom-coreos-image-doca-3-5-0-os-4-22-22:4.22.22-x86_64` | |
| **Pivot digest** | `sha256:f9062a30…` | **from the registry** (`skopeo inspect`), NOT the `podman inspect` value the build script prints |

## Pull secrets (quay.io, global cluster, NGC staging)

This cluster needs exactly **two** pull secrets. A third (NGC staging) is
**conditional** and not used on this cluster.

> **Which side uses which credential:** the Phase 0 build/push uses a local
> `podman login quay.io` on the **build host** (no cluster secret involved);
> the pivot pulls the public quay repos **anonymously** (that is why they
> must be public); the cluster secrets below serve the workload DaemonSet
> (`sdambo-pull-secret`) and all system image pulls (`pull-secret`).

### What this cluster actually uses

| Secret | Namespace | Authenticates | Used by |
|---|---|---|---|
| `sdambo-pull-secret` | `default` | `quay.io` | The workload DaemonSet — pulls the private image `quay.io/redhat_emp1/ecosys-nvidia/nvidia-tools:el9-amd64-0.3.1` (the only workload referencing it) |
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

### NGC staging secret — CONDITIONAL (not used on this cluster)

Only needed when pulling pre-release builds from the private
`nvcr.io/nvstaging` registry. All operator images on this cluster come from
the public `nvcr.io/nvidia` registries, so this is skipped. If you ever
switch to staging builds:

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

Then reference it in the NicClusterPolicy (`config/nicclusterpolicy.yaml`)
under `global.imagePullSecrets`:

```yaml
spec:
  global:
    imagePullSecrets:
      - ngc-staging-secret
```

> The as-built NicClusterPolicy deliberately omits `imagePullSecrets` —
> referencing a secret that does not exist breaks the pulls even for public
> images.
## Build the DOCA-OVS layered RHCOS image (Phase 0)

Userspace-only DOCA-OVS layer for the b300 workers (DGX B300, OCP 4.22.22,
stock RHCOS 9.8 kernel). Build files: `image/`, deploy files:
`machine-config/`. Cluster-specific values:
`image/doca_3_5_0_os_4_22_22.properties`.

### 1. Build + push

```bash
export KUBECONFIG=~/.kube/kubeconfig-b300
oc extract secret/pull-secret -n openshift-config --keys=.dockerconfigjson --to=- > ~/.kube/pull-secret-b300.json

python3 image/build_doca_image.py \
  --properties image/doca_3_5_0_os_4_22_22.properties \
  --pull-secret-file ~/.kube/pull-secret-b300.json \
  --quay-user sdambo --quay-password-file ~/.kube/quay-token.txt
```

### 2. Take the digest from the registry

The script prints a LOCAL digest — quay recompresses on push, so the
registry digest differs. Always:

```bash
skopeo inspect --authfile ~/.docker/config.json \
  "docker://quay.io/sdambo/ovs-doca/custom-coreos-image-doca-3-5-0-os-4-22-22:4.22.22-x86_64" | jq -r .Digest
```

### 3. Make the quay repo public

Quay UI → repo → Settings → Make Public (the push auto-creates it
private; the node pulls `osImageURL` anonymously). Verify:

```bash
TOKEN=$(curl -s "https://quay.io/v2/auth?service=quay.io&scope=repository:sdambo/ovs-doca/custom-coreos-image-doca-3-5-0-os-4-22-22:pull" | jq -r .token)
curl -s -o /dev/null -w "%{http_code}\n" \
  -H "Authorization: Bearer ${TOKEN}" \
  -H "Accept: application/vnd.oci.image.manifest.v1+json" \
  "https://quay.io/v2/sdambo/ovs-doca/custom-coreos-image-doca-3-5-0-os-4-22-22/manifests/<digest>"
# 200 = public
```

### 4. Pivot

Two MCs together — `machine-config/99-hugepages-b300.yaml` (the NVIDIA
reference kernelArguments: 16384×2M pages per NUMA, `intel_iommu=on`,
`iommu=pt`, `pci=realloc=on`) and the generated
`machine-config/100-doca-ovs-image-layer.yaml` (the image + the
`doca-init`/`hugetlb-unlock` units — no kernelArguments of its own, the
MCO merges them from all MCs). Apply both, one roll per worker:

```bash
oc apply -f machine-config/99-hugepages-b300.yaml
python3 machine-config/generate-machineconfig.py \
  --image-url "quay.io/sdambo/ovs-doca/custom-coreos-image-doca-3-5-0-os-4-22-22@sha256:<digest>" \
  --output machine-config/100-doca-ovs-image-layer.yaml
oc apply -f machine-config/100-doca-ovs-image-layer.yaml
oc get mcp worker        # wait for UPDATED=True — workers roll one at a time
```

### 5. Verify

```bash
oc debug node/dgx-b300-1.bmas-001.lab.rdu2.dc.redhat.com -- chroot /host bash -c \
  'ovs-vsctl get Open_vSwitch . other_config; rpm -q doca-openvswitch; \
   systemctl is-active ovsdb-server ovs-vswitchd doca-init hugetlb-unlock; \
   grep HugePages_Total /proc/meminfo; cat /sys/fs/cgroup/system.slice/hugetlb.2MB.rsvd.max; \
   ls -la /usr/lib64/libclx_api.so.1'
# expect: doca-init="true", hw-offload="true" | doca-openvswitch-3.5.0052-1.el9.x86_64
#         all four services active | HugePages_Total: 32768 | max
#         /usr/lib64/libclx_api.so.1 -> /usr/lib/opt/mellanox/collectx/lib/...
```

### Notes

- Kernel arguments live ONLY in `99-hugepages-b300` (the MCO merges
  kernelArguments across worker MCs — duplicating them in the pivot MC
  creates conflicts). The pivot MC must keep its `doca-init` seeding unit
  (runs between `ovsdb-server` and `ovs-vswitchd`, never restarts OVS)
  and the `hugetlb-unlock` watcher — the DOCA datapath does not start
  without them.
- **The `/opt/mellanox` + stale-cache trap** (two wedges, fully
  diagnosed): RHCOS strips `/var` at the ostree container commit, so
  DOCA's `/opt/mellanox` tree must be relocated to `/usr/lib/opt` and
  re-exposed via tmpfiles; AND the node's `/etc/ld.so.cache` survives
  deployments (ostree etc-merge) while `ldconfig.service` is
  condition-triggered — so `ovs-vswitchd`'s `libclx_api.so.1` must
  resolve through `/usr/lib64` (the loader's default path) regardless of
  cache state. Both are handled in the Containerfile — if `ovs-vswitchd`
  ever fails with `error while loading shared libraries`, check
  `ls /usr/lib64/libclx_api.so.1` first.
- **Verify the image before pivoting** (a 40-minute boot wedge is an
  expensive test): after every build, run
  `podman run --rm <image> bash -c 'ls /usr/lib64/libclx_api.so.1 && /usr/sbin/ovs-vswitchd --version'`
  — it must print the OVS version.
- After any OCP upgrade, re-resolve `base_image` in the properties file
  from the new release payload's stock OS image (what the workers run
  before any pivot) — NOT from `oc get mcp worker`: after a pivot the
  rendered MC's `osImageURL` points at the layered image, and building on
  top of it breaks the Containerfile's `dnf remove openvswitch3.5`.
- `doca-eswitch-max=8` in `doca-init.sh` — adjust if your NIC topology
  differs.

---

> **Everything below this line is inherited from the GB300 as-built**
> (branch `RA-v2.3.2_GB300`) and has NOT been executed on the b300
> cluster yet — adapt each section as the work proceeds. Key deltas to
> watch: x86-64 (no arm64/qemu), stock kernel (no el10nv), no MOFED
> kmods baked in (peermem/ofedDriver sections may not apply), and the
> pivot MC already embeds `doca-init` + the hugepage recipe.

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

The generated output is preserved in `config/acs-policy-generated.txt`
(byte-identical across nodes and to the launchpad reference, so the staged
MC needs no edits).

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

> **No CSV pin** (matches the live install): the `stable` channel resolves
> to the current CSV (`nfd.4.22.0-202612201748` on this cluster — the
> GB300's `nfd.4.21.0` is NOT in this catalog, do not pin it), and
> `installPlanApproval: Automatic` deploys without a manual install plan
> step. The `config` stanza pins the **operator pod to the workers**
> (`node-role.kubernetes.io/worker: ""` — no tolerations needed, the
> workers are untainted). Verify after applying:
>
> ~~~bash
> $ oc get csv -n openshift-nfd
> NAME                       DISPLAY                        VERSION   PHASE
> nfd.4.22.0-202612201748    Node Feature Discovery Operator 4.22.0   Succeeded
> ~~~

We need to create the NodeFeatureDiscovery instance custom resource. The settings below match the live instance on the b300 (NO `workerNodeSelector` — the GB300's `arch: arm64` pin matches nothing on the amd64 workers):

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
  prunerOnDelete: false
  topologyUpdater: false
  workerConfig:
    configData: |
      core:
        sleepInterval: 60s
      sources:
        pci:
          deviceClassWhitelist:
            - "02"       # network controllers (BlueField DPUs covered by 02)
            - "03"       # display controllers (GPUs)
            - "0200"     # network controller (the live instance lists these
            - "0207"     #  explicitly alongside the 02 prefix)
            - "12"       # processing accelerators (NVIDIA devices)
          deviceLabelFields:
            - vendor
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

Validate the instance is up and running by looking at the pods under the `openshift-nfd` namespace — exactly **two** nfd-worker pods (one per DGX worker):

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
NAME                                        STATUS   ...   FEATURE.NODE.KUBERNETES.IO/PCI-15B3.PRESENT
dgx-b300-1.bmas-001.lab.rdu2.dc.redhat.com Ready    ...   true
dgx-b300-2.bmas-001.lab.rdu2.dc.redhat.com Ready    ...   true
~~~

If everything looks good we can continue onto the next section of the document.

## Configuring NVIDIA Network Operator

The NVIDIA Network Operator is installed as a **single helm release** (not
OLM) from the NGC helm repository, into the `nvidia-network-operator`
namespace (the NVIDIA guide's default is `network-operator` — this cluster
uses `nvidia-network-operator` because the firmware PVC and all the CRs
below live there). The release embeds the SR-IOV Network Operator
(`sriovNetworkOperator.enabled: true`).

> **Prerequisite — remove the OLM SR-IOV operator first.** This cluster
> shipped with the Red Hat OLM SR-IOV operator installed
> (`openshift-sriov-network-operator` ns, CSV `sriov-network-operator.v4.22.0-*`,
> config daemons on both workers). The helm release below REPLACES it — two
> SR-IOV operators cannot coexist: both reconcile the same cluster-scoped
> CRDs and run competing config daemons, and the OLM one ships the plain
> community ovs-cni that does not understand `interface_type: doca`. It is
> idle here (no `SriovNetworkNodePolicy`/`SriovNetwork` CRs), so removal is
> clean (verified on this cluster, 2026-12-29):
>
> ~~~bash
> $ oc delete subscription sriov-network-operator -n openshift-sriov-network-operator
> $ oc delete csv -n openshift-sriov-network-operator \
>     $(oc get csv -n openshift-sriov-network-operator -o jsonpath='{.items[0].metadata.name}')
> $ oc delete validatingwebhookconfiguration sriov-operator-webhook-config --ignore-not-found
> $ oc delete mutatingwebhookconfiguration network-resources-injector-config \
>     sriov-operator-webhook-config --ignore-not-found
> $ oc delete namespace openshift-sriov-network-operator
> ~~~
>
> Three cleanup gotchas hit during this removal on the b300:
>
> - **The namespace hung in `Terminating`**: the operator died before it
>   could clear its own CR finalizer, leaving the `default`
>   SriovOperatorConfig as the only content. Clear it by hand and the
>   namespace finishes in seconds:
>   `oc patch sriovoperatorconfig default -n openshift-sriov-network-operator --type=merge -p '{"metadata":{"finalizers":[]}}'`.
>   Do NOT patch the namespace's own `spec.finalizers` — the cluster removes
>   the `kubernetes` one there once the content is gone.
> - **The webhook configurations survived the CSV deletion** with dead
>   backends (hence the explicit deletes above) — left in place they can
>   block pod creation cluster-wide.
> - **The OLM CRDs stay behind as orphans** (no CRs left) — drop them before
>   the install so the chart ships its own set (incl. the new
>   `sriovnetwork.k8snetworkplumbingwg.io` group):
>   `oc get crd | grep sriov | awk '{print $1}' | xargs oc delete crd`.

Add the NGC helm repository:

~~~bash
$ helm repo add nvidia https://helm.ngc.nvidia.com/nvidia
$ helm repo update
~~~

Install the operator with the values file from this repository:

~~~bash
$ helm install network-operator nvidia/network-operator \
    --namespace nvidia-network-operator --create-namespace \
    --version 26.7.1 \
    --values config/values.yaml \
    --wait
~~~

The values file (`config/values.yaml`):

~~~yaml
nfd:
  enabled: false                   # OpenShift NFD operator (OLM) is used instead
sriovNetworkOperator:
  enabled: true                    # SR-IOV operator embedded in this release
maintenanceOperator:
  enabled: false                   # OLM maintenance operator is used instead
operator:
  cniBinDirectory: /var/lib/cni/bin   # parent-chart default /opt/cni/bin (vanilla k8s)
sriov-network-operator:            # values for the embedded SR-IOV subchart
  operator:
    clusterType: openshift         # subchart default is "kubernetes" (vanilla k8s)
    cniBinPath: /var/lib/cni/bin   # the OpenShift CNI bin dir (default /opt/cni/bin)
  sriovOperatorConfig:
    deploy: true
    configDaemonNodeSelector:
      node-role.kubernetes.io/worker: ""
      feature.node.kubernetes.io/pci-15b3.sriov.capable: "true"
      network.nvidia.com/operator.nic-configuration.wait: "false"
    featureGates:
      manageSoftwareBridges: true
    disablePlugins:
      - mellanox
~~~

The SR-IOV knobs:

- **`manageSoftwareBridges`** lets the SR-IOV Network Operator manage the OVS
  software bridges that the Spectrum-X Ethernet data path needs.
- **`disablePlugins: [mellanox]`** hands SuperNIC firmware, NV config and
  SR-IOV enablement to the NIC Configuration Operator. Leaving the SR-IOV
  operator's own Mellanox plugin enabled would configure the same state
  twice and cause the configuration to flap.
- **`configDaemonNodeSelector`** makes the SR-IOV config daemon wait for the
  NIC Configuration Operator to finish per-node firmware and NIC
  configuration before it touches VFs.

> **GOTCHA — the `mofed.wait` label**: the rendered selector also requires
> `network.nvidia.com/operator.mofed.wait=false` (a chart default; the
> values don't set it on nodes). The NNO's NicClusterPolicy controller sets
> it once the NicClusterPolicy below is applied — **no manual labeling
> needed**; until then the config daemons stay Pending on a fresh cluster
> (here the workers already carried it, so they came up at install time).
> Masters get no label, so the daemon only ever runs on the two DGX
> workers.

> **GOTCHA — OpenShift overrides**: the subchart defaults are
> `clusterType: kubernetes` and `cniBinPath: /opt/cni/bin`, and the parent
> chart's `operator.cniBinDirectory` is `/opt/cni/bin` too (all vanilla
> k8s). On OpenShift the CNI binaries live in `/var/lib/cni/bin` — and
> `/opt/cni` is a symlink on RHCOS, so the `nv-ipam-node` hostPath fails
> with `mkdir /opt/cni: file exists` until the parent-chart override is
> set. Both overrides in the values above are required.

> No image overrides are needed: the embedded subchart defaults to the
> matched `nvcr.io/nvidia/mellanox/...:network-operator-v26.7.1` image set —
> including the **DOCA-aware ovs-cni** that understands `interface_type:
> doca` in the NetworkAttachmentDefinitions. The `nvcr.io/nvidia` registries
> are public — no pull secret needed unless you pull from `nvcr.io/nvstaging`.

Verify the release:

~~~bash
$ helm list -n nvidia-network-operator
NAME               NAMESPACE                STATUS   CHART
network-operator   nvidia-network-operator  deployed network-operator-26.7.1

$ oc get pods -n nvidia-network-operator
NAME                                              READY   STATUS    RESTARTS   AGE
network-operator-xxxxx                            1/1     Running   0          5m
network-operator-sriov-network-operator-xxxxx     1/1     Running   0          4m
sriov-network-config-daemon-xxxxx                 1/1     Running   0          4m
sriov-network-config-daemon-xxxxx                 1/1     Running   0          4m
~~~

One config daemon lands on **each DGX worker** — here they come up at
install time because the workers already carry the wait labels (on a fresh
cluster they stay Pending until the NicClusterPolicy applies — see the
gotcha above). The `sriov-device-plugin` DaemonSet stays empty (0 desired —
it selects `sriovnetwork.openshift.io/device-plugin=Enabled`, which the
operator sets on a node once a policy actually configures VFs). The MOFED
driver DaemonSet, `nic-configuration-operator`, `nv-ipam` and `spectrum-x`
pods appear later — they are deployed by the NicClusterPolicy below.

With the NVIDIA Network operator up we need to create the NicClusterPolicy custom resource file. The NicClusterPolicy contains all the sub-components that the NVIDIA Network Operator can deploy. It is used to deploy the MOFED driver (`ofedDriver`), the Spectrum-X Operator and the Nic Configuration Operator.  

Before we can setup our NicClusterPolicy we need to create a persistent volume claim for the Nic firmware to reside which will be referenced in our NicClusterPolicy. The PVC uses an NFS share from `nvd-srv-39` — the same share that serves the firmware HTTP source on port 8000 (see [Configuring Nic Firmware](#configuring-nic-firmware)). The PV/PVC pair uses **no StorageClass** — the PVC binds directly to the PV via `volumeName`.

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
  nfs:
    server: nvd-srv-39.nvidia.eng.rdu2.dc.redhat.com
    path: /home/nfs-share/nic-fw-storage    # plain export — absolute path (not an fsid=0 relative form)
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
> `path` to the NFS export. Here it is the nvd-srv-39 share that also serves
> the firmware HTTP source on port 8000; this server uses a **plain export**,
> so the path is the absolute `/home/nfs-share/nic-fw-storage` (an `fsid=0`
> NFSv4 root export would need the relative form instead). Reclaim policy is
> `Retain` — the firmware data survives even if the PVC is deleted. The share
> must also be writable by uid 65532 (the NCO controller extracts the
> firmware into it).

Validate the PV is in place and the PVC is bound:

~~~bash
$ oc get pv nfs-nic-fw-storage
NAME                 CAPACITY   ACCESS MODES   RECLAIM POLICY   STATUS   CLAIM                                       STORAGECLASS   VOLUMEATTRIBUTESCLASS   REASON   AGE
nfs-nic-fw-storage   10Gi       RWX            Retain           Bound    nvidia-network-operator/nic-fw-storage-pvc                          <unset>                          13s

$ oc get pvc -n nvidia-network-operator
NAME                 STATUS   VOLUME               CAPACITY   ACCESS MODES   STORAGECLASS   VOLUMEATTRIBUTESCLASS   AGE
nic-fw-storage-pvc   Bound    nfs-nic-fw-storage   10Gi       RWX                           <unset>                 13s
~~~

Now we can generate the NicClusterPolicy for our cluster. The file is in `config/nicclusterpolicy.yaml`:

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
  nodeAffinity:
    requiredDuringSchedulingIgnoredDuringExecution:
      nodeSelectorTerms:
        - matchExpressions:
            - key: feature.node.kubernetes.io/pci-15b3.present
              operator: In
              values: ["true"]
  ofedDriver:
    image: doca-driver
    repository: nvcr.io/nvidia/mellanox
    version: doca3.5.0-26.07-0.7.7.0-1
    forcePrecompiled: false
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

> **Why `ofedDriver` works the regular way here**: the `doca-driver`
> container compiles MOFED kernel modules against the **stock** RHCOS kernel
> via the stock driver-toolkit — the standard NNO flow on OpenShift. The
> version (`doca3.5.0-26.07-0.7.7.0-1`) is DOCA 3.5.0, matching the DOCA
> userspace baked into the Phase 0 image. (Baking MOFED into the OS image —
> as the GB300 did — was a workaround for a custom kernel with no
> driver-toolkit; it does not apply to this cluster.) **`forcePrecompiled`
> must be `false`**: no precompiled tag exists for this stock kernel, and the
> operator falls back to compiling from source with the DTK. Do NOT add a
> `secondaryNetwork` stanza — the embedded SR-IOV operator already provides
> the CNI plugins (ovs-cni, rdma-cni, etc.).

> **Version alignment**: all `network-operator-v26.7.1` versions match the
> NNO helm chart version (26.7.1, installed above). The `ofedDriver` version
> (`doca3.5.0-26.07-0.7.7.0-1`) is the DOCA 3.5.0 driver container: the
> operator appends `-<os><version>-<arch>` from the NFD `system-os_release`
> labels — resolving to `-rhel9.8-amd64` here (tag verified on nvcr.io) —
> and compiles against the stock kernel with the DTK
> (`driver-toolkit:9.8.20261103-0`, verified in the ImageStream). The
> `xplane` image (3.5.0041) is the DOCA version from `nvcr.io/nvidia/doca` —
> it programs the hardware flows on br-xplane and is managed by the
> spectrum-x operator.

> **No `imagePullSecrets`**: needed only if pulling from `nvcr.io/nvstaging`
> (pre-release). The public `nvcr.io/nvidia` registries don't require a
> secret, and referencing one that does not exist breaks the pulls — this
> cluster has no `ngc-secret`, so the stanza is omitted.

We can validate the NicClusterPolicy by looking at the running pods.

~~~bash
$ oc get pods -n nvidia-network-operator
NAME                                       READY   STATUS    RESTARTS   AGE
network-operator-xxxxx                     1/1     Running   0          5m
mofed-rhel9.8-<hash>-ds-xxxxx              2/2     Running   0          5m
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

> **Two dependencies bite right here** (both hit on this cluster):
> the `nic-configuration-operator` mounts the firmware PVC, so the NFS
> export must allow **every node the pod can land on** — including the
> masters, not just the workers (`mount.nfs: access denied by server`
> otherwise); and the `nic-configuration-daemon` crash-loops with
> `timed out waiting for cache to be synced for Kind NodeMaintenance`
> until the **Maintenance Operator** (next section) provides that CRD —
> expect it until the NMO is installed. The `sriov-network-config-daemon`
> pods also disappear while MOFED and NIC configuration deploy (the wait
> labels flip to `true` and the DaemonSet unschedules); they return once
> both labels are `false` again.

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

> **Why these values**: `maxNodeMaintenanceTimeSeconds: 3600` (1 hour —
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
the Spectrum-X multi-plane naming convention. Each ConnectX-8 SuperNIC
carries **2 PFs per NIC** (`pfsPerNic: 2`). The b300 workers carry **8 CX-8
cards each** — one card per rail, 2 planes per card = 16 rail interfaces per
node — at the PCI domains `17, 39, 5f, 70, 97, b9, dc, ed`, verified
identical on both `dgx-b300-1` and `dgx-b300-2`.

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
    - ["0000:17:00.0"]     # rail0 PF0 — the operator derives PF1 (17:00.1) itself
    - ["0000:39:00.0"]     # rail1 PF0
    - ["0000:5f:00.0"]     # rail2 PF0
    - ["0000:70:00.0"]     # rail3 PF0
    - ["0000:97:00.0"]     # rail4 PF0
    - ["0000:b9:00.0"]     # rail5 PF0
    - ["0000:dc:00.0"]     # rail6 PF0
    - ["0000:ed:00.0"]     # rail7 PF0
~~~

With `pfsPerNic: 2` and `netDevicePrefix: eth_r%rail_id%_p%plane_id%`, the
interfaces on both workers are renamed to:

~~~text
  0000:17:00.0 => eth_r0_p0    0000:17:00.1 => eth_r0_p1
  0000:39:00.0 => eth_r1_p0    0000:39:00.1 => eth_r1_p1
  0000:5f:00.0 => eth_r2_p0    0000:5f:00.1 => eth_r2_p1
  0000:70:00.0 => eth_r3_p0    0000:70:00.1 => eth_r3_p1
  0000:97:00.0 => eth_r4_p0    0000:97:00.1 => eth_r4_p1
  0000:b9:00.0 => eth_r5_p0    0000:b9:00.1 => eth_r5_p1
  0000:dc:00.0 => eth_r6_p0    0000:dc:00.1 => eth_r6_p1
  0000:ed:00.0 => eth_r7_p0    0000:ed:00.1 => eth_r7_p1

  RDMA (first PF only): roce_r0 … roce_r7
~~~

> **`railPciAddresses` format** (per NVIDIA guidance): a list of lists — each
> entry is one **rail**, in rail order, holding the **PF0 address only**. The
> operator names both PFs (planes) of a listed card itself via `pfsPerNic: 2`.
> One template covers all workers (identical NIC layout — the BDFs verified
> identical on both DGX workers) — Spectrum-X needs the same names on every
> worker because the rail pool selects PFs by these names.

> **ORDERING (learned the hard way):**
> 1. NFD labels present (`config/node-feature-discovery.yaml` applied)
> 2. NicClusterPolicy status=ready (`config/nicclusterpolicy.yaml`) — the
>    nic-configuration-daemon must be running on the workers or this CR does
>    nothing.
> 3. Only then apply this file.

> **This CR is deleted if the NicClusterPolicy is deleted** (operator cleanup
> cascade) — re-apply it after any NCP recreation. And **verify the rail
> order against the switch cabling** before applying: the BDFs are
> hardware-specific (verified identical on both workers: `17, 39, 5f, 70,
> 97, b9, dc, ed`) and rails 0-7 follow ascending BDF order — get them with
> `lspci | grep CX8` on a worker node.

### The RDMA names (`roce_rN`) need one extra step on RHCOS

The netdev renames above land live (udev `NAME=`). The RDMA renames do not:
the operator's rule (`/etc/udev/rules.d/10-nic-rdma-interface-naming.rules`)
calls `/usr/bin/rdma`, which does not exist on RHCOS (iproute2 is
`/usr/sbin/rdma`) — the rule silently never fires and the RDMA devices keep
their default `mlx5_N` names. This blocks the rails flow: the NicDevice CRs
report `InterfaceNameApplied=False`, the controller keeps
`network.nvidia.com/operator.nic-configuration.wait=true`, and the SR-IOV
daemons unschedule.

Check the gap right after applying the template:

~~~bash
$ oc debug node/<worker> -- chroot /host ls /sys/class/infiniband/
mlx5_0  mlx5_1  mlx5_10  ...  mlx5_9     # default names — RDMA renames didn't fire
~~~

The fix is `config/mc-rdma-rename.yaml`: a worker MachineConfig that ships
the corrected udev rule directly as a static file — one entry per rail
(`/usr/sbin/rdma`, `ACTION=="add|change"`, which also covers the hwplb
re-creations where the per-PF `mlx5_N` devices are later replaced by one
bonded `mlx5_bond_N` per card):

~~~bash
$ oc apply -f config/mc-rdma-rename.yaml
machineconfig.machineconfiguration.openshift.io/99-worker-spectrum-x-rdma-rename created
~~~

The MCO rolls it out worker-by-worker — **each worker reboots once**. Watch
the pool until `UPDATED=2, UPDATING=0` (MOFED and everything else come back
on their own):

~~~bash
$ oc get machineconfigpool worker
NAME    CONFIG              UPDATED   UPDATING   DEGRADED
worker  rendered-worker-…   0         2          False
~~~

After both workers are back, the rail names are in place:

~~~bash
$ oc debug node/<worker> -- chroot /host ls /sys/class/infiniband/ | grep roce
roce_r0  roce_r1  roce_r2  roce_r3  roce_r4  roce_r5  roce_r6  roce_r7
~~~

The CX-7 and BlueField-3 are not part of the template — they keep their
default `mlx5_N` names.

> **The rule is static and independent of the operator**: apply order
> relative to the NicInterfaceNameTemplate does not matter. If the template
> mapping ever changes, update the rule entries in the MC in the same commit
> and re-apply — the MCD's drift monitor owns the shipped file, and manual
> rewrites count as drift. NCP recreation (which deletes the template) does
> not affect it.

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
nicfirmwaresource.configuration.net.nvidia.com/b300-connectx8-40-50-1002 created
nicfirmwaresource.configuration.net.nvidia.com/b300-connectx8-40-51-2014 unchanged
nicfirmwaretemplate.configuration.net.nvidia.com/b300-connectx8-fw configured
~~~

The source version is **40.50.1002** — the version the NCO's support
matrix expects for the CX-8 + MOFED 26.07 (the
`nic-configuration-operator-supported-nic-firmware` configmap maps
`1023 2607.0.100 -> 40.50.1002`). With a version the matrix does not
list, `FirmwareConfigMatch` never becomes True and the maintenance loop
never ends (learned with 40.51.2014 — that source is kept in the file
for the record; repoint `nicFirmwareSourceRef` to reuse it).

~~~yaml
# NicFirmwareSource: where to get the firmware
apiVersion: configuration.net.nvidia.com/v1alpha1
kind: NicFirmwareSource
metadata:
  name: b300-connectx8-40-50-1002
  namespace: nvidia-network-operator
spec:
  binUrlSources:
    - http://nvd-srv-39.nvidia.eng.rdu2.dc.redhat.com:8000/fw-ConnectX8-rel-40_50_1002-P6612_Ax-UEFI-14.43.10-FlexBoot-3.9.101.signed.bin.zip
---
# NicFirmwareTemplate: WHICH devices to update (the missing link)
apiVersion: configuration.net.nvidia.com/v1alpha1
kind: NicFirmwareTemplate
metadata:
  name: b300-connectx8-fw
  namespace: nvidia-network-operator
spec:
  nicSelector:
    nicType: "1023"             # ConnectX-8 SuperNIC (P6612_Ax, B300-integrated)
  template:
    nicFirmwareSourceRef: b300-connectx8-40-50-1002
    updatePolicy: Update
~~~

> **The NicFirmwareTemplate is the MISSING LINK.** Without it the NicDevices
> keep an empty firmware spec and the NCO only reports: *"Device firmware
> spec is empty, cannot update firmware"* — nothing ever flashes. The
> template links all `nicType: "1023"` (ConnectX-8) devices to the source.

### Prerequisites (before applying)

1. **The firmware zip** in `/home/nfs-share/nic-fw-storage/` on
   `nvd-srv-39`:
   `fw-ConnectX8-rel-40_50_1002-P6612_Ax-UEFI-14.43.10-FlexBoot-3.9.101.signed.bin.zip`
   (the P6612 build for the B300-integrated CX8 — PSID `NVD0000000072`)
2. **fw-http.service** running on `nvd-srv-39` — a systemd unit serving the
   NFS share on port 8000 with python's http.server (created and verified
   reachable from the workload pods):
   ```bash
   sudo tee /etc/systemd/system/fw-http.service <<'EOF'
   [Unit]
   Description=ConnectX-8 firmware HTTP source for the NCO
   After=network.target
   [Service]
   ExecStart=/usr/bin/python3 -m http.server 8000 --directory /home/nfs-share/nic-fw-storage --bind 0.0.0.0
   Restart=always
   [Install]
   WantedBy=multi-user.target
   EOF
   sudo systemctl enable --now fw-http.service
   ```
   Verify from a workload pod (the URL that goes into `binUrlSources`):
   ```bash
   $ oc exec -n default ds/nvidiatools-workload -- curl -sI --max-time 5 \
       http://nvd-srv-39.nvidia.eng.rdu2.dc.redhat.com:8000/ | head -1
   HTTP/1.0 200 OK
   ```
3. **`nic-fw-storage-pvc` bound** (see `config/nfs-pv-pvc.yaml`) — the NCO
   mounts it at `/nic-firmware` to cache the downloaded firmware. Note this
   server uses a **plain export** — the PV path is the absolute
   `/home/nfs-share/nic-fw-storage` (the GB300 bastion's fsid=0 root export
   needed the relative form; do not mix them up).

> **GOTCHA**: the share must be writable by **uid 65532** (the NCO
> controller's uid) or the NicFirmwareSource provisioning fails with
> permission errors. Verified on the b300 (2026-12-28):
> ```
> sudo chown -R 65532:0 /home/nfs-share/nic-fw-storage
> # test: setpriv --reuid 65532 --regid 0 --clear-groups touch <share>/.t
> ```

### Verify

~~~bash
# NOTE: the CRD has no printer columns — a bare `oc get` shows only NAME/AGE.
$ oc get nicfirmwaresource b300-connectx8-40-50-1002 -n nvidia-network-operator \
    -o custom-columns='NAME:.metadata.name,STATE:.status.state,VERSIONS:.status.binaryVersions'
NAME                        STATE    VERSIONS
b300-connectx8-40-50-1002   Success  map[40.50.1002:[nvd0000000072]]
# Success = the zip was downloaded from the binUrlSources and extracted into the PVC

$ oc get nicdevices -n nvidia-network-operator -o custom-columns='NAME:.metadata.name,FW:.status.firmwareVersion,UPDATE:.status.conditions[?(@.type=="FirmwareUpdateInProgress")].status,MATCH:.status.conditions[?(@.type=="FirmwareConfigMatch")].status'
# FW moves to 40.50.1002 as the NCO flashes (one node at a time, via a
# Maintenance Operator cycle); UPDATE=True during a node's cycle, MATCH
# flips to True when the device matches the source version
~~~

> **GOTCHA — the FW field oscillates during the cycle**: a device's
> `firmwareVersion` flips between the pending (burned) and running
> (pre-reset) images as the daemon burns, resets, and re-discovers each
> card — it can *look* like a downgrade. The physical state only moves
> forward, and the NicDevice statuses lag the cards by a reconcile pass
> (discovery reads the new version before the controller writes it back).
> When in doubt, ask the card directly: `flint -d <bdf> q` on the node.

## Nic Configuration Template

The [`ra2.3` profile configmap](#spectrum-x-ethernet-profile) is the
**switch-side** profile. The host-side half is
the `NicConfigurationTemplate` CR — **manually applied** (the operator does
not generate it; the live CR carries no ownerReferences) — which makes the
nic-configuration-daemon stamp the ra2.3 Spectrum-X config onto the rail
NICs: `spectrumXOptimized` (ra2.3, `hwplb`, 2 planes),
`pciPerformanceOptimized` (`maxReadRequest: 4096`), `numVfs: 1` and
`linkType: Ethernet` on all 16 rail PFs (`nicType: 1023` = ConnectX-8,
both planes of each of the 8 rails):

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

Verify — the template tracks one NicDevice per listed rail PF address
(16 on this cluster):

~~~bash
# (newline-safe count: the plain jsonpath output has no trailing newline,
#  so 'tr | wc -l' undercounts by one)
$ oc get nicconfigurationtemplate spectrum-x-configuration \
    -n nvidia-network-operator -o jsonpath='{range .status.nicDevices[*]}{.}{"\n"}{end}' | grep -c .
16
~~~

### Checking the config application

The per-device view (the NicDevice command in
[Configuring Nic Firmware](#configuring-nic-firmware)) shows the progress:
`UPDATE`/`CFG` is True while the daemon stamps a device, and `MATCH`
(FirmwareConfigMatch) flips to True when the ra2.3 config is active.

To watch the daemon do the work — find the node in its config window and
follow its logs:

~~~bash
$ oc get nodemaintenance -n nvidia-network-operator   # the Ready row = the active node
$ oc logs -f -n nvidia-network-operator <nic-configuration-daemon-pod> \
    | grep -iE 'nv config|mlxconfig|maintenance'
~~~

What you'll see (verified on this cluster):

- `mlxconfig -d /dev/fwctl/fwctlN query <PARAMETER>` — the per-parameter
  validation sweep (`ESWITCH_HAIRPIN_*`, `MODULE_SPLIT_M0`,
  `HOST_CHAINING_*`…)
- `nv config not yet applied to next boot` — the parameters are **staged**;
  mlxconfig NV changes only activate at boot
- `nv config update required for some devices, scheduling maintenance` —
  the cycle trigger
- `MAX_ACC_OUT_READ ... skipping it` — benign: the parameter is
  unsupported on this FW, the rest of the config still applies

> **GOTCHA — the activation reboot**: if the cycle stalls with devices
> showing `CFG=True`/`MATCH=False` for a long stretch, look for repeated
> `nv config not yet applied to next boot` in the daemon log — the state
> machine is waiting for the node reboot that the maintenance flow does
> not always deliver. Reboot the node (it is already cordoned+drained):
> `oc debug node/<node> -- chroot /host systemctl reboot`. The config
> activates at boot, `MATCH` flips on the daemon's first discovery pass,
> and the cycle completes and uncordons.

## Configuring NVIDIA GPU Operator

The NVIDIA GPU Operator manages the whole GPU stack — it compiles the
driver on the workers via the Driver Toolkit (stock on the b300's kernel)
and runs the toolkit, DCGM, device-plugin and node-status daemons. Install
it via OLM first, then create the GPU ClusterPolicy custom resource.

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
> `config/gpu-cluster-policy-26.7.3.yaml`. The `config` stanza pins the
> operator pod to the workers (`node-role.kubernetes.io/worker: ""` — the
> same placement preference as the NFD operator; the workers are untainted,
> no tolerations needed). Verified live on the b300 (2026-12-30): CSV
> Succeeded, operator Running on a worker.

### Create the ClusterPolicy

The file is in `config/gpu-cluster-policy-26.7.3.yaml` (GB300 as-built —
not yet applied on the b300; adapt when walking):

~~~bash
$ oc apply -f config/gpu-cluster-policy-26.7.3.yaml
clusterpolicy.nvidia.com/gpu-cluster-policy configured
~~~

Key settings on this cluster:

| Setting | Value | Why |
|---|---|---|
| `driver.version` | `620.70.10` | compiled on the workers via the stock DTK |
| `driver.kernelModuleType` | `open` | open kernel modules |
| `operator.use_ocp_driver_toolkit` | `true` | uses the stock `driver-toolkit` ImageStream — no custom pinning on the b300 |
| `gds.version` | `2.29.4` | GPU Direct Storage (nvidia-fs) |
| `gdrcopy.enabled` | `true` | GPUDirect RDMA copy support |
| `mig.strategy` | `single` | no MIG partitioning on GB300 |
| `migManager.config.default` | `all-disabled` | all GPUs available as full devices |
| `daemonsets.rollingUpdate.maxUnavailable` | `1` | one node at a time |

> **The driver is NOT baked into the OS image** — the operator compiles it
> on each worker inside the stock Driver Toolkit container (~5-15 min per
> node after boot).

The operator resolves the DTK itself from the stock
`driver-toolkit` ImageStream (`9.8.20261103-0`, verified in the
ImageStream) — no custom build or pinning on the b300 (the GB300's custom
DTK flow does not apply to the stock kernel).

### Verify the ClusterPolicy is ready

~~~bash
$ oc get clusterpolicy gpu-cluster-policy
NAME                 STATUS
gpu-cluster-policy   ready
~~~

### Verify the driver pods are running

~~~bash
$ oc get pods -n nvidia-gpu-operator | grep driver
nvidia-driver-daemonset-9.8.20261103-0-hvh2l   4/4     Running   0          7m14s
nvidia-driver-daemonset-9.8.20261103-0-mt4sk   4/4     Running   0          7m15s
~~~

> The `4/4` containers per driver pod: nvidia-driver-ctr + nvidia-fs-ctr +
> nvidia-gdrcopy-ctr + openshift-driver-toolkit-ctr.

### Verify on a worker

`nvidia-smi` runs inside the driver container (not on the host):

~~~bash
$ D=$(oc get pods -n nvidia-gpu-operator | grep driver | awk '{print $1}' | head -1)
$ oc exec -n nvidia-gpu-operator $D -- nvidia-smi -L
GPU 0: NVIDIA B300 SXM6 AC (UUID: GPU-dccd17ee-...)
GPU 1: NVIDIA B300 SXM6 AC (UUID: GPU-ae354638-...)
GPU 2: NVIDIA B300 SXM6 AC (UUID: GPU-f3741e7b-...)
GPU 3: NVIDIA B300 SXM6 AC (UUID: GPU-4a149912-...)
GPU 4: NVIDIA B300 SXM6 AC (UUID: GPU-b2a052cc-...)
GPU 5: NVIDIA B300 SXM6 AC (UUID: GPU-ae9c2d2b-...)
GPU 6: NVIDIA B300 SXM6 AC (UUID: GPU-87b24784-...)
GPU 7: NVIDIA B300 SXM6 AC (UUID: GPU-9e9f3415-...)
~~~

The kernel modules on the host:

~~~bash
$ oc debug node/<worker> -- chroot /host bash -c 'lsmod | grep nvidia'
nvidia_fs             319488  0
nvidia_modeset       1581056  0
nvidia_uvm           2482176  0
nvidia              16576512  129 nvidia_uvm,nvidia_fs,gdrdrv,nvidia_modeset
~~~

> **GOTCHAS:**
> - After each node reboot the driver takes ~5-15 min to rebuild — pods
>   requesting `nvidia.com/gpu` stay Pending until the driver is loaded.
> - `WITH_WORKLOAD: false` in the validator — we don't run the validator's
>   CUDA test workload (it would fail without the NCCL env overrides).
> - **nvidia-peermem**: not loaded by the driver container on this stack.
>   MOFED is deployed by the NNO's `doca-driver` container — `peer_mem.h`
>   exists from both the NVIDIA driver source and MOFED headers. The
>   peermem module should be buildable by the driver container, but it is
>   not loaded at the time of writing. The `config/nvidia-peermem/`
>   scripts can be adapted if the automatic build doesn't trigger.

If everything looks good we can move onto the next section.

## Configuring OVS Offload
> **`mc-ovs-doca-init` is already handled** — the Phase 0 pivot MC embeds
> `doca-init.service` (seeds ovsdb between `ovsdb-server` and
> `ovs-vswitchd`, never restarts OVS). Do not apply
> `config/mc-ovs-doca-init.yaml` on top of it (it conflicts with the
> pivot MC's embedded unit).


OVS-DOCA requires `doca-init=true` in OVSDB so ovs-vswitchd initializes its
DOCA/DPDK datapath. On the b300 neither MachineConfig is applied here:
`doca-init` is embedded in the Phase 0 pivot MC (see the banner above), and
the RDMA renames are applied in the
[NIC Interface Name Template](#nic-interface-name-template) section.

Verify on a worker:

~~~bash
$ oc debug node/<worker> -- chroot /host ovs-vsctl get Open_vSwitch . other_config
{..., doca-init="true", ...}

$ oc debug node/<worker> -- chroot /host ls /sys/class/infiniband/ | grep roce
roce_r0 roce_r1 roce_r2 roce_r3 roce_r4 roce_r5 roce_r6 roce_r7
~~~

> **Hugepages are a prerequisite**: OVS-DOCA EAL init needs the per-NUMA 2M
> pages (see [Phase 0](#build-the-doca-ovs-layered-rhcos-image-phase-0)).

The `disablePlugins: [mellanox]` setting (which hands SuperNIC firmware,
NV config and SR-IOV enablement to the NIC Configuration Operator) is
already set at install time by the NNO values — `config/values.yaml`,
embedded SR-IOV subchart. Nothing to patch here.

If everything looks good we can move onto the next section.

## Configuring RDMA and Networking Namespace

Nothing to configure manually here — the RDMA mode (`rdmaMode: exclusive`)
is injected by the spectrum-x operator into the auto-generated
`SriovNetworkPoolConfig` when the rails are applied (see
[The SriovNetworkPoolConfig — auto-generated, do NOT create by hand](#the-sriovnetworkpoolconfig--auto-generated-do-not-create-by-hand)).
`rdmaMode: exclusive` means each RDMA device is exclusively allocated to one
pod: the `rdma` CNI plugin in the NetworkAttachmentDefinitions moves the
device into the pod's network namespace, and the device-plugin advertises
each `nvidia.com/railN: 1`.

The pre-rails check is that the CNI plugins the NADs reference are in the
kubelet CNI bin dir on the workers — the embedded SR-IOV subchart places
`sriov`, `ib-sriov` and `rdma` there at operator install time
(`operator.cniBinDirectory: /var/lib/cni/bin` in `config/values.yaml`):

~~~bash
$ oc debug node/<worker> -- chroot /host bash -c 'ls /var/lib/cni/bin/ | grep -E "^(rdma|sriov|ib-sriov)$"'
ib-sriov
rdma
sriov
~~~

The `rdmaMode` value itself is verified inside the generated CR after the
rails apply — the linked subsection shows it in the same
`ovsHardwareOffloadConfig` output as `doca-init`/`hw-offload`.

## Configure Spectrum-X CNI

*(CIDR pools are the only manual step — everything else is auto-generated)*

The Spectrum-X CNI consists of nv-ipam CIDRPool CRs (for IP address
management) and OVSNetwork CRs (for the rail network attachments). On this
stack, **only the CIDR pools are applied manually** — everything else is
auto-generated by the spectrum-x operator from the
`SpectrumXRailPoolConfig`:

```
CIDR pools rail-0..7 (applied by you — this section)
        ↓
SpectrumXRailPoolConfig "rails" (applied by you — references the pools
  via cidrPoolRef; see [Apply the SpectrumXRailPoolConfig (rails)](#apply-the-spectrumxrailpoolconfig-rails))
        ↓ (spectrum-x operator auto-generates)
    ├── OVSNetwork rail0-7 (CNI config: bridge, doca, ipam, rdma QoS)
    ├── SriovNetworkNodePolicy rail0-7 (VF + switchdev config)
    └── SriovNetworkPoolConfig "rails" (OVS offload + rdmaMode)
        ↓ (OVSNetwork controller)
    └── NetworkAttachmentDefinition rail0-7 (in the default ns — what
        the workload pods reference)
```

### Create the CIDR pools (the only manual step)

~~~bash
$ oc apply -f config/cidrpools.yaml
cidrpool.nv-ipam.nvidia.com/rail-0 created
cidrpool.nv-ipam.nvidia.com/rail-1 created
cidrpool.nv-ipam.nvidia.com/rail-2 created
cidrpool.nv-ipam.nvidia.com/rail-3 created
cidrpool.nv-ipam.nvidia.com/rail-4 created
cidrpool.nv-ipam.nvidia.com/rail-5 created
cidrpool.nv-ipam.nvidia.com/rail-6 created
cidrpool.nv-ipam.nvidia.com/rail-7 created
~~~

The pools (8 rails — one /18 per rail, /31 per node; all eight live as
multi-doc in the file):

~~~yaml
# rail-0 (the others increment the 3rd octet by 64; rails 4-7 are 172.17.x)
apiVersion: nv-ipam.nvidia.com/v1alpha1
kind: CIDRPool
metadata:
  name: rail-0
  namespace: nvidia-network-operator    # nv-ipam watches THIS namespace
spec:
  cidr: 172.16.0.0/18
  gatewayIndex: 1                       # the .1 of each /31 pair
  perNodeNetworkPrefix: 31              # point-to-point /31 per node
  routes:
    - dst: 172.16.0.0/18                # within rail
    - dst: 172.16.0.0/15                # cross rail (all 8: 172.16 + 172.17)
  staticAllocations:
    # SU-00
    - nodeName: dgx-b300-1.bmas-001.lab.rdu2.dc.redhat.com
      prefix: 172.16.0.0/31
      gateway: 172.16.0.1
#    - nodeName: dgx-b300-3.bmas-001.lab.rdu2.dc.redhat.com
#      prefix: 172.16.0.2/31
#      gateway: 172.16.0.3
    # SU-01
    - nodeName: dgx-b300-2.bmas-001.lab.rdu2.dc.redhat.com
      prefix: 172.16.1.0/31
      gateway: 172.16.1.1
#    - nodeName: dgx-b300-4.bmas-001.lab.rdu2.dc.redhat.com
#      prefix: 172.16.1.2/31
#      gateway: 172.16.1.3
~~~

> **GOTCHA**: the pools MUST live in the `nvidia-network-operator`
> namespace — nv-ipam watches its own namespace. Placing them in
> `network-operator` (the old NNO namespace) results in
> *"pool rail-N not found"* when pods attach.

> **`gatewayIndex: 1`** means each node's /31 pair has the gateway at
> index 1 (the .1 address). `perNodeNetworkPrefix: 31` gives each node
> a point-to-point /31 — no shared subnet, no ARP flux.

Verify the pools (live b300 output, 2026-12-31):

~~~bash
$ oc get cidrpools -n nvidia-network-operator
NAME     CIDR              GATEWAY INDEX   PER NODE NETWORK PREFIX
rail-0   172.16.0.0/18     1               31
rail-1   172.16.64.0/18    1               31
rail-2   172.16.128.0/18   1               31
rail-3   172.16.192.0/18   1               31
rail-4   172.17.0.0/18     1               31
rail-5   172.17.64.0/18    1               31
rail-6   172.17.128.0/18   1               31
rail-7   172.17.192.0/18   1               31
~~~

The OVSNetwork CRs and NADs that consume these pools are generated by the
spectrum-x operator only after the rails are applied — their verification
lives in [Apply the SpectrumXRailPoolConfig (rails)](#apply-the-spectrumxrailpoolconfig-rails).

## Apply the SpectrumXRailPoolConfig (rails)

This is the CR that drives the entire rail networking — until it is applied
there are no VFs, no switchdev, no bridges, no NADs and no rail resources on
the workers. From this one object the spectrum-x operator generates
everything:

```
SpectrumXRailPoolConfig "rails"    (this section — the ONLY manual rail object)
        ↓ (spectrum-x operator reconciles)
    ├── SriovNetworkNodePolicy rail0-7 + railN-unused (VFs, switchdev, devlink)
    ├── OVSNetwork rail0-7 (→ NetworkAttachmentDefinitions in default)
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

# xplane-ds does NOT exist yet — wait for it first (see the note below),
# otherwise the patch fails with NotFound:
$ oc wait ds/xplane-ds -n nvidia-network-operator --for=create --timeout=90m
daemonset.apps/xplane-ds condition created

$ oc patch ds xplane-ds -n nvidia-network-operator --type merge \
    -p '{"spec":{"template":{"spec":{"serviceAccountName":"xplane"}}}}'
daemonset.apps/xplane-ds patched
~~~

> **Why the wait**: patching right after the apply fails with
> `Error from server (NotFound): daemonsets.apps "xplane-ds" not found`.
> The operator deploys the DS per node only after that node's
> SriovNetworkNodeState reports every rail PF in `eSwitchMode: switchdev`:
> the configureXPlane path first waits for switchdev, then creates the
> br-xplane / br-rail-railN bridges, and only then renders
> `manifests/state-xplane` (SA + RBAC + the DS). Until the sriov
> config-daemon completes the drain → VF → switchdev cycle on the first
> node, the DS does not exist (source:
> spectrumxrailpoolconfig_host_flows_controller.go @ network-operator-v26.7.1).

> **Why the patch**: the v26.7.1 spectrum-x-operator's DS template
> (`manifests/state-xplane/030-xplane-ds.yaml` @ `network-operator-v26.7.1`)
> sets **no `serviceAccountName`** — the DS would run with the default SA
> and SCC-reject the privileged + hostNetwork pod. Newer operator versions
> hardcode `serviceAccountName: xplane` in the template; the patch becomes
> unnecessary once past 26.7.x. The operator creates its own `xplane` SA +
> RBAC at apply time, but never the OpenShift privileged-SCC binding —
> `config/xplane-scc.yaml` stays a prerequisite.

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
dgx-b300-1.bmas-001.lab.rdu2.dc.redhat.com  Succeeded
dgx-b300-2.bmas-001.lab.rdu2.dc.redhat.com  Succeeded

$ oc get sriovnetworknodepolicy -n nvidia-network-operator --no-headers | awk '{print $1}' | sort | tr '\n' ' '
rail0 rail0-unused rail1 rail1-unused rail2 rail2-unused rail3 rail3-unused rail4 rail4-unused rail5 rail5-unused rail6 rail6-unused rail7 rail7-unused

$ oc get node dgx-b300-1.bmas-001.lab.rdu2.dc.redhat.com -o json | jq '.status.allocatable | with_entries(select(.key|test("rail$")))'
{
  "nvidia.com/rail0": "1",
  "nvidia.com/rail1": "1",
  "nvidia.com/rail2": "1",
  "nvidia.com/rail3": "1",
  "nvidia.com/rail4": "1",
  "nvidia.com/rail5": "1",
  "nvidia.com/rail6": "1",
  "nvidia.com/rail7": "1"
}

$ oc debug node/dgx-b300-1.bmas-001.lab.rdu2.dc.redhat.com -- chroot /host ovs-vsctl list-br | grep -E "rail|xplane"
br-rail-rail0
br-rail-rail1
br-rail-rail2
br-rail-rail3
br-rail-rail4
br-rail-rail5
br-rail-rail6
br-rail-rail7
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
$ oc debug node/dgx-b300-1.bmas-001.lab.rdu2.dc.redhat.com -- chroot /host cat /sys/class/net/eth_r0_p0/mtu
9266
~~~

### The SriovNetworkPoolConfig — auto-generated, do NOT create by hand

On this stack (Spectrum-X rail networking) the `SriovNetworkPoolConfig` is
**generated by the spectrum-x operator** when the `SpectrumXRailPoolConfig`
CR is applied (this section). The operator injects the OVS hardware offload
settings and the RDMA mode into the generated CR — you never create a
`SriovNetworkPoolConfig` manually:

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
$ oc debug node/<worker> -- chroot /host ovs-vsctl list open_vswitch | grep other_config
other_config        : {..., doca-init="true", hw-offload="true", ...}
~~~

### Verify the auto-generated OVSNetworks and NADs

The OVSNetwork CRs and NADs appear automatically from this CR — each rail
entry's `cidrPoolRef` points at the pools created in
[Configure Spectrum-X CNI](#configure-spectrum-x-cni):

~~~bash
$ oc get ovsnetwork -n nvidia-network-operator
NAME    AGE
rail0   5m
rail1   5m
rail2   5m
rail3   5m
rail4   5m
rail5   5m
rail6   5m
rail7   5m

$ oc get net-attach-def -n default
NAME    AGE
rail0   5m
rail1   5m
rail2   5m
rail3   5m
rail4   5m
rail5   5m
rail6   5m
rail7   5m
~~~

### Verify the NAD config (what the workload pods reference)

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

### GOTCHAS

- **The node-config phase is gated on the NCO's wait label**: the
  sriov-network-config-daemon only schedules on nodes labeled
  `network.nvidia.com/operator.nic-configuration.wait: "false"` (the
  sriovOperatorConfig selector). The NCO daemon sets the label to `true`
  when it opens its maintenance window and flips it back to `false` only
  on release — after the node's nic-configuration completes. While a
  node's ra2.3 config is failing (node2's PFC loop) the label stays
  `true`, the config-daemon never schedules there, no
  SriovNetworkNodeState is created, and the pool sits `InProgress`
  indefinitely:

  ~~~bash
  $ oc get node <worker> --show-labels | tr ',' '\n' | grep nic-configuration.wait
  network.nvidia.com/operator.nic-configuration.wait=true
  ~~~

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
section are the vantage point.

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
NCCL all_reduce across the two worker nodes.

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

> **Notes:**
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
   ([Phase 0](#build-the-doca-ovs-layered-rhcos-image-phase-0)).
5. `grep -i locked /proc/$(pidof ovs-vswitchd)/limits` → unlimited
   ([Increase memlock Limit for RDMA](#increase-memlock-limit-for-rdma)).

### Troubleshooting

| Symptom | Cause → fix |
|---|---|
| NCCL init fails `mlx5dv_reg_dmabuf_mr ... error 524` | nvidia-peermem not loaded, or ACS topology broken → `rdma_topo check`, reload peermem; escape hatch: `NCCL_IB_DATA_DIRECT=0` |
| `ETHDEV: Cannot allocate ethdev shared data`, xplane `Failed to read topology from OVSDB`, pods stuck `ContainerCreating` after a boot | hugetlb `rsvd.max` reverted to 0 → the hugetlb-unlock watcher (embedded in the Phase 0 pivot MC) |
| doca attach `Error attaching ... to DPDK / Invalid argument`, `OF port ... state is not up` persists while xplane is healthy | wedged NIC → PCI remove + rescan: `oc debug node/<node> -- chroot /host bash -c "echo 1 > /sys/bus/pci/devices/<BDF>/remove; echo 1 > /sys/bus/pci/rescan"` — the nic-configuration-daemon re-applies and the udev renames fire on re-add |
| Pod attach fails: `multiple rows in Interface table ... identical values (eth_rN_p0_0) for index on column name` | orphaned OVSDB VF-representor rows from failed attaches → on the node: `for n in eth_r0_p0_0 eth_r1_p0_0 eth_r2_p0_0 eth_r3_p0_0; do for b in br-rail-rail0 br-rail-rail1 br-rail-rail2 br-rail-rail3 br-xplane; do sudo ovs-vsctl --if-exists del-port $b $n; done; sudo ovs-vsctl --if-exists destroy Interface $n; done` |
| Node stuck `SchedulingDisabled`; NCO logs `FirmwareError "MAX_ACC_OUT_READ ... skipping it"` | `MAX_ACC_OUT_READ` is an operator builtin unsupported by FW 40.50.1002 — the NodeMaintenance uncordon step doesn't fire → `oc adm uncordon <node>`. Harmless, recurs. It can also wedge the sriov drain state machine (pool `InProgress` forever) → recycle the node's config-daemon pod ([rail pool gotchas](#apply-the-spectrumxrailpoolconfig-rails)) |
| Rail resources missing right after a reboot | rail2 (the 0010 NIC) initializes ~10 min after boot, and the GPU driver rebuilds ~5-15 min — wait, then re-verify |
| `GetNetDevNodeGUID(): expected just one RDMA device` spam in config-daemon logs | benign — PF2 of each CX-8 has no netdev/RDMA device; both healthy nodes log it every cycle |
| RDMA device names lost after a reboot | `mc-rdma-rename` MC not applied → [NIC Interface Name Template](#nic-interface-name-template) |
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
