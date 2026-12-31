#!/bin/bash
# Per-rail Spectrum-X status for the b300 workers.
#
# Shows, per rail (both planes): eswitch mode + VF count, link carrier, MTU
# and the br-rail-railN OVS bridge — plus the node's rail-pool state and the
# allocatable nvidia.com/railN resources.
#
# Usage:
#   ./scripts/rail-status.sh                  # both workers
#   ./scripts/rail-status.sh dgx-b300-1       # a single worker
set -uo pipefail
export KUBECONFIG="${KUBECONFIG:-$HOME/.kube/kubeconfig-b300}"

NODES="${*:-dgx-b300-1 dgx-b300-2}"

for N in $NODES; do
    case $N in
        *.) FULL="$N" ;;
        *bmas-*) FULL="$N" ;;
        *) FULL="${N}.bmas-001.lab.rdu2.dc.redhat.com" ;;
    esac
    echo "══════ $FULL ══════"

    POOL=$(oc get spectrumxrailpoolconfig rails -n nvidia-network-operator \
        -o jsonpath="{range .status.nodeStates[?(@.name==\"$FULL\")]}{.state}{end}" 2>/dev/null)
    NODESTATE=$(oc get node "$FULL" --no-headers 2>/dev/null | awk '{print $2}')

    # host-side per-PF facts, one line per interface:
    #   <iface> <bdf> <mode> <vfs> <carrier> <mtu> <bridge>
    RAW=$(oc debug node/"$FULL" -- chroot /host bash -c '
        for d in /sys/class/net/eth_r*_p?; do
            iface=${d##*/}
            case $iface in *_p0|*_p1) ;; *) continue ;; esac
            bdf=$(basename $(readlink -f /sys/class/net/$iface/device))
            mode=$(devlink dev eswitch show pci/$bdf 2>/dev/null | cut -d" " -f3)
            vfs=$(ls /sys/bus/pci/devices/$bdf/virtfn* 2>/dev/null | wc -l)
            car=$(cat /sys/class/net/$iface/carrier 2>/dev/null)
            mtu=$(cat /sys/class/net/$iface/mtu 2>/dev/null)
            rn=rail${iface#eth_r}; rn=${rn%_p*}
            ovs-vsctl br-exists br-rail-$rn 2>/dev/null && br=yes || br=no
            echo $iface $bdf ${mode:-none} $vfs ${car:-?} ${mtu:-?} $br
        done' 2>/dev/null | grep -vE "^Starting|^To use|^If you|^Removing|^Temporary|^Chrooting")

    declare -A MODE VFS CAR MTU BR
    while read -r iface bdf mode vfs car mtu br; do
        MODE[$iface]=$mode; VFS[$iface]=$vfs; CAR[$iface]=$car; MTU[$iface]=$mtu; BR[$iface]=$br
    done <<< "$RAW"

    RES=$(oc get node "$FULL" -o json 2>/dev/null | python3 -c "
import json, sys
try:
    d = json.load(sys.stdin)
    print(' '.join('%s=%s' % (k.split('/')[-1], v) for k, v
                   in sorted(d['status']['allocatable'].items())
                   if k.startswith('nvidia.com/rail')))
except Exception:
    pass")

    printf "pool: %-12s node: %s\n" "${POOL:-none}" "${NODESTATE:-?}"
    printf "%-6s %-16s %-16s %-5s %-11s %-7s\n" \
        RAIL "P0 mode/vfs" "P1 mode/vfs" LINK "MTU p0/p1" BRIDGE
    for r in 0 1 2 3 4 5 6 7; do
        p0="eth_r${r}_p0"; p1="eth_r${r}_p1"
        link="-"
        if [ "${CAR[$p0]:-?}" = "1" ] && [ "${CAR[$p1]:-?}" = "1" ]; then link="up"; fi
        printf "%-6s %-16s %-16s %-5s %-11s %-7s\n" "rail$r" \
            "${MODE[$p0]:-?}/${VFS[$p0]:-?}" \
            "${MODE[$p1]:-?}/${VFS[$p1]:-?}" \
            "$link" \
            "${MTU[$p0]:-?}/${MTU[$p1]:-?}" \
            "${BR[$p0]:-no}"
    done
    echo "resources: ${RES:-none yet}"
    echo
done
