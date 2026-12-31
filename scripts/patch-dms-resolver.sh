#!/bin/bash
# Patch the DMS netdev resolver inside the nic-configuration-daemon pods
# on both workers. Fixes the PFC set->verify failure in switchdev mode:
# the original resolver picks VF representors; the patched one returns
# the physical port netdev.
#
# IMPORTANT: do NOT kill/restart dmsd — the daemon's internal DMS client
# does not reconnect cleanly and every subsequent operation fails with
# "DMS server is not running". dmsd re-reads _lib.sh per-request; patch
# the file and let the next check cycle pick it up.
#
# If the daemon pod was just recreated (fresh container), the patch is
# LOST and must be re-applied. The patch lives in the container's
# writable layer.
#
# Usage: ./scripts/patch-dms-resolver.sh
set -euo pipefail
export KUBECONFIG="${KUBECONFIG:-$HOME/.kube/kubeconfig-b300}"
NS=nvidia-network-operator

# the corrected resolver (from NVIDIA's scripts/dms/iface-from-bdf.sh)
IFACE_SH='iface_from_bdf() {
    local bdf="$1"
    local sysdir="/sys/bus/pci/devices/${bdf}/net"
    local netdev port_name
    for netdev in "$sysdir"/*; do
        [[ -d "$netdev" ]] || continue
        port_name=$(cat "$netdev/phys_port_name" 2>/dev/null) || port_name=""
        # Switchdev representors share the PF'"'"'s PCI directory but cannot
        # service the physical port'"'"'s ip/dcb operations.
        [[ "$port_name" =~ ^(c[0-9]+)?pf[0-9]+((vf|sf)[0-9]+)?$ ]] && continue
        echo "${netdev##*/}"
        return 0
    done
    return 0
}'

for NODE in dgx-b300-1 dgx-b300-2; do
    FULL="${NODE}.bmas-001.lab.rdu2.dc.redhat.com"
    POD=$(oc get pods -n "$NS" -o jsonpath="{range .items[?(@.spec.nodeName==\"$FULL\")]}{.metadata.name}{\"\n\"}{end}" | grep nic-configuration-daemon | head -1)
    echo "=== $NODE (daemon pod: $POD) ==="

    # 1. check the target library exists
    LIB="/opt/mellanox/doca/services/dms/tools/configuration/_lib.sh"
    oc exec -n "$NS" "$POD" -- test -f "$LIB" || { echo "  ERROR: $LIB not found"; continue; }

    # 2. back up the original
    oc exec -n "$NS" "$POD" -- cp "$LIB" "${LIB}.orig" 2>/dev/null || true
    echo "  backed up _lib.sh -> _lib.sh.orig"

    # 3. write the corrected resolver
    oc exec -n "$NS" "$POD" -- bash -c "cat > /tmp/iface-from-bdf.sh << 'INNEREOF'
$IFACE_SH
INNEREOF"

    # 4. patch _lib.sh (awk splice: replace the iface_from_bdf function)
    #    NOTE: dmsd is NOT restarted — it re-reads _lib.sh per-request
    oc exec -n "$NS" "$POD" -- bash -c '
        LIB="'"$LIB"'"
        REPLACEMENT=/tmp/iface-from-bdf.sh
        tmp=$(mktemp)
        awk -v replacement="$REPLACEMENT" '"'"'
            /^iface_from_bdf\(\) *\{/ {
                count++
                replacing = 1
                in_function = 0
                while ((getline line < replacement) > 0) {
                    if (line ~ /^iface_from_bdf\(\)/) in_function = 1
                    if (in_function) print line
                }
                close(replacement)
                next
            }
            replacing && /^}/ { replacing = 0; next }
            !replacing { print }
            END { if (count != 1 || replacing || !in_function) exit 1 }
        '"'"' "$LIB" > "$tmp" && bash -n "$tmp" && cat "$tmp" > "$LIB" && rm -f "$tmp" && echo "  patched OK" || echo "  PATCH FAILED"
    '

    # 5. verify the patch
    oc exec -n "$NS" "$POD" -- bash -c "grep -c 'phys_port_name' $LIB" | xargs -I{} echo "  phys_port_name refs in _lib.sh: {}"

    # 6. test the resolver
    echo "  --- resolver test (BDF 0000:17:00.0):"
    oc exec -n "$NS" "$POD" -- bash -c "
        source $LIB 2>/dev/null
        iface_from_bdf 0000:17:00.0
    " 2>/dev/null | tail -1 | xargs -I{} echo "    resolved netdev: {}"

    # 7. verify dmsd is still running (we do NOT kill it)
    oc exec -n "$NS" "$POD" -- bash -c 'pgrep -f dmsd_binary >/dev/null && echo "  dmsd still running ✓ (not restarted)" || echo "  WARNING: dmsd not running!"' 2>/dev/null

    echo
done

echo "=== done — the next checkDmsParamsApplied cycle will use the corrected resolver ==="
echo "=== verify with: oc logs -f <daemon-pod> -n nvidia-network-operator | grep -iE 'PFC|values do not match' ==="
