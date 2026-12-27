FROM $base_image

# Add doca repository
RUN <<EOF cat > /etc/yum.repos.d/doca.repo
[doca]
name=DOCA Online Repo
baseurl=https://linux.mellanox.com/public/repo/doca/$doca_version/rhel$rhel_version/$arch/
enabled=1
gpgcheck=0
EOF

# Add EPEL repository
RUN  dnf install -y https://dl.fedoraproject.org/pub/epel/epel-release-latest-$epel_version.noarch.rpm

# Add CentOS Stream AppStream for RHEL deps that are absent from EPEL/DOCA
# and not shipped in the RHCOS base. Required since doca-openvswitch
# >= 3.2.2010 hard-requires `unbound` (not in UBI, not in EPEL by policy,
# not in the DOCA repo). Removed again in the cleanup step below.
RUN <<EOF cat > /etc/yum.repos.d/cs9-appstream.repo
[cs9-appstream]
name=CentOS Stream AppStream (unbound for doca-openvswitch)
baseurl=https://mirror.stream.centos.org/$rhel_version-stream/AppStream/$arch/os/
enabled=1
gpgcheck=0
EOF

# Create this directory otherwise the doca will fail halfway through
RUN mkdir -p /var/opt
RUN rpm-ostree override replace libibverbs rdma-core --experimental --from repo='doca'
# Remove the already installed openvswitch package
# Installing the full 'doca-all' meta-package is unnecessary. Installing 'doca-openvswitch' is sufficient,
# as drivers are handled by the network operator. The service will restart automatically to utilize them.
# mft is an optional installation - required only to see that there is a mlxconfig tool available
RUN dnf -y remove openvswitch$openvswitch_version && \
    dnf -y install doca-openvswitch && \
    dnf -y install mft && \
    rm -rf /etc/yum.repos.d/doca.repo /etc/yum.repos.d/cs9-appstream.repo

# RHCOS: /opt is a symlink to /var/opt, and the ostree container commit strips
# /var — everything DOCA installs under /opt/mellanox would silently vanish at
# boot. DOCA 3.5's ovs-vswitchd dlopens libclx_api.so.1 from there and dies
# with "error while loading shared libraries" (wedging the whole kubelet boot
# chain via br-ex). Relocate to /usr/lib/opt and re-expose at boot via
# tmpfiles — the GB300-validated recipe.
#
# CRITICAL (learned on the second 3.5 wedge): the node's /etc/ld.so.cache is
# PRESERVED across deployments by the ostree etc-merge, and ldconfig.service
# is condition-triggered (skipped at boot) — so a stale cache without the
# libclx entry made ovs-vswitchd fail even with the file and symlink present.
# The fix: resolve the lib through the loader's DEFAULT path (/usr/lib64) so
# no cache is needed, and repoint the ld config at the real location for any
# future ldconfig run.
RUN mkdir -p /usr/lib/opt && \
    mv /var/opt/mellanox /usr/lib/opt/ && \
    printf '%s\n' 'L+ /opt/mellanox - - - - /usr/lib/opt/mellanox' \
      > /usr/lib/tmpfiles.d/doca-mellanox-opt.conf && \
    sed -i 's|/opt/mellanox|/usr/lib/opt/mellanox|g' /etc/ld.so.conf.d/*.conf 2>/dev/null || true && \
    for f in /usr/lib/opt/mellanox/collectx/lib/*.so*; do ln -sf "$f" /usr/lib64/; done && \
    ldconfig
# RUN mkdir -p /etc/modprobe.d/ && echo "blacklist irdma" > /etc/modprobe.d/blacklist-irdma.conf && echo "blacklist ice" > /etc/modprobe.d/blacklist-ice.conf


RUN ostree container commit

