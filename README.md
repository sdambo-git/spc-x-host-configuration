# DOCA-OVS RHCOS image for the b300 cluster (x86-64)

Userspace-only DOCA-OVS layer for the b300 workers (DGX B300, OCP 4.22.22,
stock RHCOS 9.8 kernel). Build files: `image/`, deploy files:
`machine-config/`. Cluster-specific values:
`image/doca_3_2_2_os_4_22_22.properties`.

## 1. Build + push

```bash
export KUBECONFIG=~/.kube/kubeconfig-b300
oc extract secret/pull-secret -n openshift-config --keys=.dockerconfigjson --to=- > ~/.kube/pull-secret-b300.json

python3 image/build_doca_image.py \
  --properties image/doca_3_2_2_os_4_22_22.properties \
  --pull-secret-file ~/.kube/pull-secret-b300.json \
  --quay-user sdambo --quay-password-file ~/.kube/quay-token.txt
```

## 2. Take the digest from the registry

The script prints a LOCAL digest — quay recompresses on push, so the
registry digest differs. Always:

```bash
skopeo inspect --authfile ~/.docker/config.json \
  "docker://quay.io/sdambo/ovs-doca/custom-coreos-image-doca-3-2-2-os-4-22-22:4.22.22-x86_64" | jq -r .Digest
```

## 3. Make the quay repo public

Quay UI → repo → Settings → Make Public (the push auto-creates it
private; the node pulls `osImageURL` anonymously). Verify:

```bash
TOKEN=$(curl -s "https://quay.io/v2/auth?service=quay.io&scope=repository:sdambo/ovs-doca/custom-coreos-image-doca-3-2-2-os-4-22-22:pull" | jq -r .token)
curl -s -o /dev/null -w "%{http_code}\n" \
  -H "Authorization: Bearer ${TOKEN}" \
  -H "Accept: application/vnd.oci.image.manifest.v1+json" \
  "https://quay.io/v2/sdambo/ovs-doca/custom-coreos-image-doca-3-2-2-os-4-22-22/manifests/<digest>"
# 200 = public
```

## 4. Pivot

The generated MC carries everything in one — `osImageURL` +
`kernelArguments` (2M hugepages per NUMA node) + the `doca-init` and
`hugetlb-unlock` units. One MC, one reboot per worker; no separate
hugepages MC is needed.

```bash
python3 machine-config/generate-machineconfig.py \
  --image-url "quay.io/sdambo/ovs-doca/custom-coreos-image-doca-3-2-2-os-4-22-22@sha256:<digest>" \
  --output machine-config/100-doca-ovs-image-layer.yaml

oc apply -f machine-config/100-doca-ovs-image-layer.yaml
oc get mcp worker        # wait for UPDATED=True — workers roll one at a time
```

## 5. Verify

```bash
oc debug node/dgx-b300-1.bmas-001.lab.rdu2.dc.redhat.com -- chroot /host bash -c \
  'ovs-vsctl get Open_vSwitch . other_config; rpm -q doca-openvswitch; \
   grep HugePages_Total /proc/meminfo; cat /sys/fs/cgroup/system.slice/hugetlb.2MB.rsvd.max'
# expect: doca-init="true", hw-offload="true" | doca-openvswitch-3.2.2010-1.el9.x86_64
#         HugePages_Total: 2048 (1024 per NUMA) | max
```

## Notes

- The pivot MC must keep its `kernelArguments` (2M hugepages), the
  `doca-init` seeding unit (runs between `ovsdb-server` and
  `ovs-vswitchd`, never restarts OVS), and the `hugetlb-unlock` watcher —
  the DOCA datapath does not start without them.
- After any OCP upgrade, re-resolve `base_image` in the properties file
  from the new release payload's stock OS image (what the workers run
  before any pivot) — NOT from `oc get mcp worker`: after a pivot the
  rendered MC's `osImageURL` points at the layered image, and building on
  top of it breaks the Containerfile's `dnf remove openvswitch3.5`.
- `doca-eswitch-max=8` in `doca-init.sh` — adjust if your NIC topology
  differs.
