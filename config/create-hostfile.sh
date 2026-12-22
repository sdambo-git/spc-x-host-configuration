#!/bin/bash
#
# Create hostfile based on ip of the pods
#
# Uses the pods' eth0 (OVN) addresses — the interim transport while the
# fabric does not route rail traffic across trays (see the Performance
# Testing section). Once fabric Stage 2 lands, use the rail0 addresses
# (172.24.0.x) instead.
#

RAILS=4

# Creat hostfile
echo -n > ./hostfile
for IP in $(oc get pods -o wide | awk '/workload/ {print $6}') ;do
    echo "Adding $IP to hostfile"
    echo "$IP slots=$RAILS" >> ./hostfile
done

# Copy hostfile to pods
for POD in $(oc get pods -o wide | awk '/workload/ {print $1}') ;do
    echo "Copying hostfile to $POD"
    oc cp ./hostfile $POD:/root/hostfile
done
