#!/bin/sh
# Helm post-renderer for the Valkey release (minikube-infrastructure/redis.tf). Two fixes to the cloudpirates chart.
# Exits non-zero (and the apply fails) when either line it expects is missing, e.g. after a chart upgrade changed it.
#
# 1. The master-proxy HAProxy has "timeout client/server 30s" and no tunnel timeout, so a connection with no traffic
#    for 30 s is closed: idle Pub/Sub subscribers and blocking reads (BRPOP queues) would be cut over and over.
#    "timeout tunnel" governs an established TCP connection in both directions; 1h matches Envoy's TCP idle timeout.
#
# 2. The valkey-init container builds /tmp/valkey/valkey.conf with "touch" and then only appends (>>) to it. That
#    file is on an emptyDir, which outlives the pod's sandbox: when the node's k3s or containerd restarts, the init
#    container runs again in the same pod and appends a second copy of everything, ACL "user" lines included. Valkey 9
#    refuses a user declared twice ("Duplicate user found") and crash-loops until the pod is deleted (Dec 17, after a
#    cluster apply restarted k3s on the workers). Truncating the file instead of touching it makes every init run
#    write it once.
set -eu
awk '
  /^[[:space:]]*touch \/tmp\/valkey\/valkey\.conf[[:space:]]*$/ {
    match($0, /^[[:space:]]*/)
    indent = substr($0, 1, RLENGTH)
    printf "%s# Start from an empty file: the emptyDir outlives a sandbox restart, and appending twice duplicates users.\n", indent
    printf "%s: > /tmp/valkey/valkey.conf\n", indent
    init++
    next
  }
  { print }
  /^[[:space:]]*timeout server 30s[[:space:]]*$/ {
    match($0, /^[[:space:]]*/)
    printf "%stimeout tunnel 1h\n", substr($0, 1, RLENGTH)
    tunnel++
  }
  END {
    if (tunnel == 0) { print "postrender.sh: \"timeout server 30s\" not found in the rendered chart" > "/dev/stderr"; failed = 1 }
    if (init == 0) { print "postrender.sh: \"touch /tmp/valkey/valkey.conf\" not found in the rendered chart" > "/dev/stderr"; failed = 1 }
    if (failed) exit 1
  }
'
