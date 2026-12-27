#!/bin/bash
set -euo pipefail
log() { echo "[doca-init] $*" ; }

# Seed the OVS-DOCA configuration into ovsdb BEFORE ovs-vswitchd starts.
# The unit ordering (After=ovsdb-server.service, Before=ovs-vswitchd.service)
# makes ovs-vswitchd boot-start with doca-init=true — the validated clean
# DOCA/EAL init path. NEVER restart ovs-vswitchd from here: the old design's
# `systemctl restart openvswitch` propagated a stop through Requires= and
# killed this unit mid-transaction, wedging the whole boot chain.

# Belt & suspenders: wait for ovsdb-server to accept commands.
for i in $(seq 1 30); do
    ovs-vsctl --no-wait get Open_vSwitch . external_ids:ovs-uuid >/dev/null 2>&1 && break
    log "waiting for ovsdb-server..."
    sleep 2
done

log "Seeding OVS-DOCA config (applied when ovs-vswitchd starts)"
# --no-wait is REQUIRED: ovs-vswitchd is not running yet; a plain `set`
# waits for it to acknowledge and would hang this unit forever.
ovs-vsctl --no-wait set Open_vSwitch . other_config:hw-offload=true
ovs-vsctl --no-wait set Open_vSwitch . other_config:doca-init=true
ovs-vsctl --no-wait set Open_vSwitch . other_config:hw-offload-ct-size=0
ovs-vsctl --no-wait set Open_vSwitch . other_config:max-idle=300000
ovs-vsctl --no-wait set Open_vSwitch . other_config:doca-eswitch-max=8
log "Done."
