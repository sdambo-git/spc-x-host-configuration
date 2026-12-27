# DOCA-OVS RHCOS image for the b300 cluster (x86-64)

Build and deploy a DOCA-OVS hardware-offload RHCOS image for the **b300
cluster** (3 control-plane nodes + 2 DGX B300 workers, x86-64, OCP
4.22.22). The workers keep the **stock RHCOS 9.8 kernel** — this is a
userspace-only layer based on
[MarkBramnik/ovs-doca-hardware-offloading](https://github.com/MarkBramnik/ovs-doca-hardware-offloading/tree/mark/spectrum-x/src/doca-layer)
(vendored here): `rpm-ostree override replace` swaps `libibverbs` /
`rdma-core` for DOCA's, and `doca-openvswitch` 3.2.2 replaces the in-box
`openvswitch3.5`. No kernel swap, no MOFED kernel modules — the in-tree
`mlx5` driver stays. Native x86-64 build, no emulation.

## Layout

| Path | What |
|---|---|
| `image/` | the Containerfile template, `build_doca_image.py`, per-OCP properties files |
| `image/doca_3_2_2_os_4_22_22.properties` | **this cluster's values** (all verified live) |
| `image/credentials.properties` | build-time credential paths (auto-loaded by the script) |
| `machine-config/` | `generate-machineconfig.py`, `doca-init.{sh,service}`, and the generated pivot MC |

## 1. Build + push

Build host: any x86-64 machine with `podman`. Credentials live in
`~/.kube/` (never committed):

```bash
# one-time: the cluster pull secret (for the base image pull)
export KUBECONFIG=~/.kube/kubeconfig-b300
oc extract secret/pull-secret -n openshift-config --keys=.dockerconfigjson --to=- > ~/.kube/pull-secret-b300.json

cd <this repo>
python3 image/build_doca_image.py \
  --properties image/doca_3_2_2_os_4_22_22.properties \
  --pull-secret-file ~/.kube/pull-secret-b300.json \
  --quay-user sdambo --quay-password-file ~/.kube/quay-token.txt
```

## 2. Take the digest FROM THE REGISTRY

The script prints the **local** manifest digest — quay recompresses on
push, so the registry digest **differs**. Always:

```bash
skopeo inspect --authfile ~/.docker/config.json \
  "docker://quay.io/sdambo/ovs-doca/custom-coreos-image-doca-3-2-2-os-4-22-22:4.22.22-x86_64" | jq -r .Digest
```

Current build (verified 2026-12-27):
`sha256:ce10b6b6a5476c014644409f2273489e16123ad57637d65b7466f4cad3b184fd`

## 3. Make the quay repo public

A freshly pushed repo is **PRIVATE**, and the node pulls `osImageURL`
anonymously. Quay UI → repo → Settings → **Make Public**. Verify
(200 = public, 401 = still private):

```bash
TOKEN=$(curl -s "https://quay.io/v2/auth?service=quay.io&scope=repository:sdambo/ovs-doca/custom-coreos-image-doca-3-2-2-os-4-22-22:pull" | jq -r .token)
curl -s -o /dev/null -w "%{http_code}\n" \
  -H "Authorization: Bearer ${TOKEN}" \
  -H "Accept: application/vnd.oci.image.manifest.v1+json" \
  "https://quay.io/v2/sdambo/ovs-doca/custom-coreos-image-doca-3-2-2-os-4-22-22/manifests/<registry-digest>"
```

## 4. Pivot

The pivot MachineConfig is generated at
`machine-config/100-doca-ovs-image-layer.yaml`. It carries:
- `osImageURL` pinned to the **registry** digest,
- `kernelArguments` allocating 2M hugepages per NUMA node (the DOCA
  datapath needs them; the stock node boots with **zero**),
- `doca-init.service` seeding the OVS-DOCA config into ovsdb **between
  `ovsdb-server` and `ovs-vswitchd`**, so the daemon boot-starts with
  `doca-init=true` — it never restarts OVS,
- `hugetlb-unlock.service` — a watcher converging
  `system.slice/hugetlb.2MB.rsvd.max` to `max` (it materializes as `0`
  once kubelet enables the +hugetlb controller; with it ovs-vswitchd
  cannot reserve hugepage memory).

**Regenerate after any rebuild** (the digest changes):

```bash
python3 machine-config/generate-machineconfig.py \
  --image-url "quay.io/sdambo/ovs-doca/custom-coreos-image-doca-3-2-2-os-4-22-22@sha256:<registry-digest>" \
  --output machine-config/100-doca-ovs-image-layer.yaml

export KUBECONFIG=~/.kube/kubeconfig-b300
oc apply -f machine-config/100-doca-ovs-image-layer.yaml
oc get mcp worker        # wait for UPDATED=True — workers roll one at a time
```

## 5. Verify on a worker

```bash
oc debug node/dgx-b300-1.bmas-001.lab.rdu2.dc.redhat.com -- chroot /host bash -c \
  'ovs-vsctl get Open_vSwitch . other_config; rpm -q doca-openvswitch; \
   grep HugePages_Total /proc/meminfo; cat /sys/fs/cgroup/system.slice/hugetlb.2MB.rsvd.max'
# expect: doca-init="true", hw-offload="true", ... + doca-openvswitch-3.2.2010-1.el9.x86_64
#         HugePages_Total: 1024 (per NUMA)   and   max
```

## Gotchas (all hit during the first builds)

- **Never restart OVS from `doca-init.service`** (the first-pivot wedge):
  the original design ran `After=openvswitch` + `Requires=openvswitch`
  and called `systemctl restart openvswitch` when the config changed.
  The restart propagates a stop through `Requires=`, SIGTERMs doca-init
  mid-transaction, and leaves `openvswitch` + `doca-init` in
  dependency-failed state — `br-ex` never comes up, kubelet never starts,
  and the node wedges ~40 min into its first layered boot (validated on
  `dgx-b300-2`, recovered via console boot-menu + state-file removal).
  The fix: seed ovsdb *before* `ovs-vswitchd` starts and never restart —
  boot-start with `doca-init=true` is the clean-init path.
- **`/usr/bin` is read-only for day-2 MC updates**: Ignition files must
  go to `/etc`, `/var`, or `/usr/local` (the script lives in
  `/usr/local/bin`).
- **A superseded-but-never-completed MC deadlocks the rollout**: the
  node's `desiredConfig` stayed pinned to the broken first render
  (`cca4f13d…`) even after re-applying the fixed MC — the pool
  controller won't advance the wave while a node is Degraded on it, and
  the MCD keeps retrying the broken config forever. Unstick (validated):
  recycle the node's machine-config-daemon pod, then point the node at
  the fixed render directly:
  `oc annotate node <node> machineconfiguration.openshift.io/desiredConfig=rendered-worker-<fixed-hash> --overwrite`
  — the MCD's retry loop picks it up within one cycle (~60s).
- **Recovering a node that booted the previous deployment after a failed
  pivot**: the MCD loops on `unexpected on-disk state ... expected
  target osImageURL`. With kubelet back up, `oc debug` in and
  `rm /etc/machine-config-daemon/currentconfig` — the MCD falls back to
  the node annotation, converges to the baseline, and uncordons.
- **`unbound` dependency**: the current `doca-openvswitch-3.2.2010`
  hard-requires it, and it is in none of EPEL (policy), UBI (only
  `unbound-libs`) or the DOCA repo. The Containerfile adds the CentOS
  Stream 9 AppStream repo for it (removed again in the cleanup step).
- **Registry vs local digest**: pin the registry one in the MC, or the
  pivot fails with `manifest unknown`.
- **Private repo**: fails the pivot with `rpm-ostree ... unauthorized`.
  Flip public; the MCD retries on its own.
- **Deleting the quay repo resets visibility**: the next push recreates
  it PRIVATE — flip public again.
- **`doca-eswitch-max=8`** is hardcoded in `doca-init.sh` (the upstream
  8-rail assumption) — verify it matches your CX-8 topology.
- **`base_image` drift**: after any OCP upgrade, re-resolve from
  `oc get mcp worker -o jsonpath='{.status.configuration.name}'` → that
  rendered MC's `osImageURL` and rebuild, or the package set drifts.
