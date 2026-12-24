# Building the GB300 custom images (quay.io/sdambo)

Two custom images make this cluster possible — no official equivalents exist
for the Red Hat for NVIDIA (el10nv) 64K kernel on GB300 (aarch64):

| Image | Purpose |
|---|---|
| **`quay.io/sdambo/rhcos-gb300-el10nv`** | RHCOS 10.2 node image with the el10nv 64K kernel + MOFED + OVS-DOCA userspace. Pivots the worker pool onto it via a MachineConfig `osImageURL`. The GPU driver is NOT in this image. |
| **`quay.io/sdambo/driver-toolkit-gb300`** | Custom Driver Toolkit with the el10nv `kernel-64k-devel` headers + build tools. The NVIDIA GPU operator's driver pod compiles the 620.70.10 driver on each tray inside it. |

The kernel must match **exactly** between the two images:
`6.12.0-265.31.el10nv.aarch64+64k`. If you change one, change both.

Verified on cluster cp-7 (OCP 4.22.16) on 2026-12-07.

## Prerequisites

- **Build host**: x86_64 workstation with `podman >= 4.9` and
  `qemu-user-static` (ARM64 emulation), on a network that reaches
  `packages.redhat.com` + `cdn.redhat.com`.
- **cluster-pull-secret.json** — pull access to `quay.io/openshift-release-dev`
  (needed to pull the RHCOS base image).
- **Red Hat activation key** with the *RHEL for NVIDIA* subscription
  (org `11009103`, key `sdambo`).
- **quay.io** account (`sdambo`); the repositories `rhcos-gb300-el10nv` and
  `driver-toolkit-gb300` must be **public** (see "Private repo variant" below).
- Files in this directory: `Containerfile` (OS image), `Containerfile.dtk`
  (DTK image), `doca.repo` (NVIDIA partner repository definitions, GPG keys
  included), plus your `cluster-pull-secret.json` (not committed). On a
  fresh install, extract the pull secret from the cluster (bastion):
  `oc extract secret/pull-secret -n openshift-config --keys=.dockerconfigjson --to=- > cluster-pull-secret.json`.
  All four files must sit together in the directory you build from — both
  `--authfile` and the Containerfile's `COPY doca.repo` resolve from there.

### Emulation check — verify before building

Both images build with `--platform linux/arm64` on an x86_64 host; the
build fails at the first arm64 binary if `qemu-user-static` is missing or
unregistered. Two checks, both distro-agnostic:

    ls /proc/sys/fs/binfmt_misc/ | grep qemu-aarch64      # must list qemu-aarch64
    podman run --rm --platform linux/arm64 \
        registry.access.redhat.com/ubi9/ubi-minimal:latest uname -m      # -> aarch64

If either fails, install and re-register:

- **RHEL**: `dnf install qemu-user-static && systemctl restart
  systemd-binfmt` (drop-ins in `/usr/lib/binfmt.d/`).
- **Ubuntu/Debian**: `apt install qemu-user-static` — registration is
  automatic via `update-binfmts`.

cp-7's build host is an Ubuntu 22.04 x86_64 bastion with
`qemu-user-static 1:6.2+dfsg-2ubuntu6.31` (both checks verified 2026-12-22).
The emulator comes from the **build host's own archive**; the
`packages.redhat.com`/`cdn.redhat.com` reachability above is needed by the
**container builds themselves** (RHEL/DOCA RPM installs under emulation),
not by the emulator.

---

## 1. `rhcos-gb300-el10nv` — the node image

### 1a. Resolve the RHCOS base image (from the bastion)

    export KUBECONFIG=~/workspaces/spectrumx/kubeconfig-cp-7
    RELEASE_IMAGE="$(oc get clusterversion version -o jsonpath='{.status.desired.image}')"
    RHCOS_NODE_IMAGE="$(oc adm release info "${RELEASE_IMAGE}" --image-for=rhel-coreos-10)"

The variable lives in the bastion shell but the build runs on the
workstation — carry the literal `quay.io/...@sha256:...` value across (an
empty `RHCOS_BASE_IMAGE` fails the build at the first dnf transaction).
The base's RHCOS version string (e.g. `10.2.20261118-0`) also matters
later: it is the DTK tag the GPU operator derives from the pivoted nodes.

### 1b. Build (workstation, ~45-60 min under qemu)

    cd <this directory>
    IMAGE_TAG="quay.io/sdambo/rhcos-gb300-el10nv:4.22.16-rhcos10.2-el10nv-doca-arm64"

    podman build --platform linux/arm64 \
      --authfile cluster-pull-secret.json \
      --build-arg "RHCOS_BASE_IMAGE=${RHCOS_NODE_IMAGE}" \
      --build-arg "RH_ORG_ID=11009103" \
      --build-arg "RH_ACTIVATION_KEY=sdambo" \
      --tag "${IMAGE_TAG}" \
      --file Containerfile .

What the build does, in order:
1. Swaps in `kernel-64k 6.12.0-265.31.el10nv` from the subscription repos
   (removing the stock kernel-core).
2. Installs DOCA 3.5 + MOFED 26.07 from the public NVIDIA partner
   repositories (`doca.repo`; every stanza is `enabled=0` and each dnf
   transaction opts in explicitly).
3. Relocates `/opt/mellanox` to `/usr/lib/opt` (RHCOS does not preserve
   `/var` across boots) and re-exposes it at boot via tmpfiles.
4. Regenerates the initramfs for the new kernel.
5. Fails closed on a package set without a DOCA datapath (checks
   `doca-openvswitch`, the OFED kver match, and the provider symbols).
6. Unregisters the subscription, scrubs entitlements, runs
   `bootc container lint`.

### 1c. Publish and take the digest

    podman login quay.io
    podman push "${IMAGE_TAG}"
    skopeo inspect "docker://${IMAGE_TAG}" | jq -r '.Digest'
    # -> sha256:d8e1a7cc8d4730d2849250c3a011be4b0d0749f4abda62b72c9cfd39445cc81f
    #    (use the REGISTRY digest, never podman inspect)

### 1d. Apply to the worker pool (bastion)

The pivot MachineConfig is `worker-machineconfig.yaml` in this directory
(`os-layer-gb300-rh4nv`: `osImageURL` + the IOMMU kernel args). The digest
in the file is the original cp-7 build (deleted from quay) — swap in the
digest of YOUR build. Two shells are involved: the digest is taken on the
**build host** (where you pushed), the apply runs on the **bastion**
(where the kubeconfig lives) — carry the literal across:

    # build host
    NEW_DIGEST=$(skopeo inspect "docker://quay.io/sdambo/rhcos-gb300-el10nv:<tag>" | jq -r .Digest)

    # bastion
    export KUBECONFIG=~/workspaces/spectrumx/kubeconfig-cp-7
    cd ~/workspaces/spectrumx/gb300-rhcos
    NEW_DIGEST="sha256:<literal-from-the-build-host>"
    sed "s|@sha256:[0-9a-f]*|@${NEW_DIGEST}|" worker-machineconfig.yaml | oc apply -f -
    oc get mcp worker          # wait for UPDATED=True

### 1e. Verify on a node

    oc debug node/compute-tray-3 -- chroot /host bash -c 'uname -r; rpm -q doca-openvswitch'
    # 6.12.0-265.31.el10nv.aarch64+64k + doca-openvswitch RPM.
    # No nvidia packages: the driver comes from the GPU operator.

---

## 2. `driver-toolkit-gb300` — the Driver Toolkit image

The GPU operator's driver pod compiles the NVIDIA driver on each tray inside
a Driver Toolkit container. No official DTK exists for the el10nv kernel, so
build a custom one. It must contain, for `6.12.0-265.31.el10nv`:
`kernel-64k-core` (vmlinuz — validated by dtk-build-driver),
`kernel-64k-modules` + `-modules-extra` (module deps, e.g. video.ko for
nvidia-modeset), and `kernel-64k-devel` (headers).

### 2a. Build (workstation)

    cd <this directory>

    # TAG RULE: the tag MUST equal the RHCOS version of the node-image base
    # you built from — the GPU operator derives the DTK tag from the pivoted
    # node's OS version (cp-7 original: 10.2.20260922-0; 4.22.25 rebuild:
    # 10.2.20261118-0; confirm: oc get node <worker> -o jsonpath='{.status.nodeInfo.osImage}')
    DTK_TAG=<base-rhcos-version>
    podman build --platform linux/arm64 \
      --build-arg RH_ORG_ID=11009103 \
      --build-arg RH_ACTIVATION_KEY=sdambo \
      -t quay.io/sdambo/driver-toolkit-gb300:${DTK_TAG} \
      -f Containerfile.dtk .

### 2b. Push BY IMAGE ID

Pushing by tag has shipped a stale image more than once — push by ID.
The build needs no authfile (public base); for push/digest add
`--authfile ~/.docker/config.json` if that's where your quay login lives.
If the `driver-toolkit-gb300` repo doesn't exist yet, the push auto-creates
it PRIVATE — flip it to public immediately (same anonymous-pull requirement
as the node image):

    ID=$(podman inspect --format '{{.Id}}' quay.io/sdambo/driver-toolkit-gb300:${DTK_TAG})
    podman push "$ID" docker://quay.io/sdambo/driver-toolkit-gb300:${DTK_TAG}

### 2c. Take the digest FROM THE REGISTRY

    skopeo inspect docker://quay.io/sdambo/driver-toolkit-gb300:${DTK_TAG} | jq -r .Digest
    # -> the digest of YOUR build (cp-7's original was
    #    sha256:abd897fcb4e7f9ff8471725f5610a3ec0cbd612e17c4f48deaac82e03ce62b64)

### 2d. Wire it into the cluster

Digest-pin the `openshift/driver-toolkit` ImageStream tag with the digest
(two shells: digest from the build host, import on the bastion — the full
sequence with verification is in the cluster runbook's Phase 0, step 4):

    oc import-image driver-toolkit:${DTK_TAG} -n openshift --confirm \
      --from quay.io/sdambo/driver-toolkit-gb300@${DTK_DIGEST}

Then apply the GPU operator ClusterPolicy (see the cluster runbook's GPU
operator section). If the trays previously ran a driver-in-OS image, or
you re-pin the DTK while the operator is running, reset the stale node
labels so the driver pod schedules:

    for n in <worker1> <worker2>; do
      oc label node $n nvidia.com/gpu.deploy.driver=true --overwrite
    done

Let the driver DaemonSet rebuild the driver (~5-15 min per node).

---

## DTK gotchas (all hit on cp-7)

- A kernel RPM scriptlet follows the kernel-64k-core `build` symlink during
  the dnf install and plants a nested self-link
  (`<kver> -> /usr/src/kernels/<kver>`) inside the devel tree. The
  Containerfile.dtk removes it — otherwise dtk-build-driver dies with
  `ln: ... File exists`.
- Use `ln -sfn`, never `ln -sf`, when (re)creating `/lib/modules/<kver>/build`.
- dtk-build-driver validates `/lib/modules/$(uname -r)/vmlinuz` inside the
  DTK — `kernel-64k-core` must be installed in it.
- Without `kernel-64k-modules` the driver still builds, but nvidia-modeset
  fails to load at runtime: `Unknown symbol acpi_video_register_backlight`
  (video.ko comes from kernel-64k-modules).

## General gotchas

- **`MachineConfigPool.spec` has no `osImageURL`** — the MachineConfig is
  the mechanism; do not patch the pool.
- **Pool `spec.osImageStream` and an MC `osImageURL` are mutually exclusive.**
- **The el10nv 64K kernel has no 1G hugepages** — use 2M pages.
- **ignition storage.links are rejected** by the MCO render controller.
- **`/usr` is read-only at MCD apply time** — files can only go to `/etc`,
  `/var`, or `/usr/local` (= `/var/usrlocal`).
- The image is arm64-only: worker pool only, never the (amd64) master.
- OFED is baked into the OS image — skip `ofedDriver` in the Network
  Operator's NicClusterPolicy. The GPU driver is NOT in the OS — the GPU
  operator compiles it via this DTK.
- **The doca-mofed repo is a moving candidate stream** — never leave an
  `mlnx-ofa_kernel*` spec unpinned. After the December build NVIDIA
  published 2610.0.60/2610.0.77 packages built for the standard `el10_2`/
  `el10_3` kernels; dnf's best candidate for an unpinned
  `mlnx-ofa_kernel-modules-64k` then resolves to those and the transaction
  dies on missing `kernel(...)` symbols. Pin BOTH the kmod and the modules
  package to `${ofed_release}`; the failsafe check verifies both installed
  NEVRAs carry the el10nv kver. (The DOCA userspace has no such problem —
  the `ovs-doca-3.5` stream repo is version-pinned by its URL.)
- Keep the quay repositories **public** during build/push/apply. If they must
  be private, mirror the images into the OpenShift internal registry first.
  Newly created quay repos default to **PRIVATE** — flip visibility right
  after the first push. Two validated failure signatures of forgetting:
  - the **pivot**: `NodeDegraded`, MCD log `rpm-ostree rebase ...
    Fetching manifest: ... unauthorized` (the node pulls `osImageURL`
    anonymously). The MCD retries the rebase on its own once the image
    becomes pullable.
  - the **ImageStream import**: `oc import-image` fails with
    `Import failed (Unauthorized): you may not have access to the
    container image` — flip the repo and re-run the import (idempotent).
  ⚠️ Verifying visibility is subtle: `skopeo inspect` without `--authfile`
  is NOT anonymous — it silently falls back to `~/.docker/config.json` and
  succeeds for a private repo while you are logged in (this produced a
  false "public" verdict during the rebuild). The reliable check is a
  manifest fetch with an anonymous token (200 = public, 401 = private;
  validated on both cp-7 repos):

        curl -s -o /dev/null -w "%{http_code}\n" \
          -H "Authorization: Bearer $(curl -s "https://quay.io/v2/auth?service=quay.io&scope=repository:sdambo/<repo>:pull" | jq -r .token)" \
          -H "Accept: application/vnd.oci.image.manifest.v1+json" \
          "https://quay.io/v2/sdambo/<repo>/manifests/<digest>"

## Rebuild checklist (when the kernel or driver version changes)

1. Rebuild and publish BOTH images (kernel must match exactly).
2. Update the worker MachineConfig's `osImageURL` digest -> workers roll.
3. Update the `openshift/driver-toolkit` ImageStream tag digest.
4. Bump the ClusterPolicy driver version if it changed.
5. After the driver pods rebuild: **nvidia-peermem must be rebuilt**
   (`config/nvidia-peermem/peermem-build.sh`) — it links against the new driver
   source, and the old module refuses to load against a new kernel.
6. Re-verify: `uname -r`, `rpm -q doca-openvswitch`, `nvidia-smi -L`,
   `lsmod | grep nvidia_peermem`.
