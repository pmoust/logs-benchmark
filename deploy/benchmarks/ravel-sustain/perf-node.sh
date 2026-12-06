#!/usr/bin/env bash
# Renders a privileged, host-PID pod that samples every CPU of one node with
# Linux perf and prints where the samples land, by process, binary and
# function. It profiles whatever already runs on the node (a Ravel ingest or
# maintain pod), so no Ravel rebuild is needed: the shipped binaries keep
# their symbol tables. libc, the allocator and the kernel are sampled too,
# which an in-process sampler misses.
#
# usage: perf-node.sh NAME NODE SECONDS [FREQ_HZ] [callgraph]
#   callgraph  any fifth argument adds section 3 below (off by default: on
#              the shipped binaries, built without frame pointers, the DWARF
#              recording has so far reported nothing)
#
# Output (pod log): the node's load average before and after, then
#   1. samples by command (which process burns the CPU),
#   2. samples by binary and function, flat (exclusive leaf time), down to
#      0.02% so perf-ledger.py can sum them into categories,
#   3. a second, shorter recording with DWARF call graphs, reported by
#      function with children (inclusive time).
# The flat table is the exact one: leaf shares need no stack unwinding. The
# inclusive table depends on unwinding through binaries built without frame
# pointers and is a guide, not a ledger.
#
# Sampling perturbs the node slightly (a few percent at 499 Hz). Record in the
# run's notes that a profile was taken during it.
set -euo pipefail

if [ $# -lt 3 ]; then
	echo "usage: $0 NAME NODE SECONDS [FREQ_HZ] [callgraph]" >&2
	exit 64
fi
name=$1
node=$2
secs=$3
freq=${4:-499}
cg=${5:-}
if [ -n "$cg" ]; then
	cgblock='perf record -a -F 99 --call-graph dwarf,16384 -o /tmp/cg.data -- sleep 20 >/dev/null 2>/tmp/rec2.err || { cat /tmp/rec2.err; exit 0; }; echo "== 3. call graphs (DWARF, 99 Hz, 20 s): inclusive by function"; perf report -i /tmp/cg.data --stdio --children --sort symbol -g none --percent-limit 1.5 2>/dev/null | grep -v "^#" | head -120'
else
	cgblock='true'
fi

cat <<EOF
apiVersion: v1
kind: Pod
metadata:
  name: ${name}
  labels:
    ravel-bench/role: perf
spec:
  restartPolicy: Never
  nodeName: ${node}
  hostPID: true
  tolerations:
    - operator: Exists
  containers:
    - name: perf
      image: debian:12
      securityContext:
        privileged: true
      command: ["/bin/bash", "-c"]
      args:
        - |
          set -u
          apt-get update -qq >/dev/null 2>&1 && apt-get install -y -qq linux-perf >/dev/null 2>&1 || { echo "perf install failed"; exit 1; }
          echo "== uname: \$(uname -r)  nproc: \$(nproc)"
          echo "== loadavg before: \$(cat /proc/loadavg)"
          perf record -a -F ${freq} -o /tmp/flat.data -- sleep ${secs} >/dev/null 2>/tmp/rec.err || { cat /tmp/rec.err; exit 1; }
          echo "== loadavg after: \$(cat /proc/loadavg)"
          echo "== 1. samples by command"
          perf report -i /tmp/flat.data --stdio --sort comm --percent-limit 0.5 2>/dev/null | grep -v '^#' | grep -v '^\$' | head -40
          echo "== 2. flat: samples by binary and function"
          perf report -i /tmp/flat.data --stdio --sort dso,symbol --percent-limit 0.02 2>/dev/null | grep -v '^#' | grep -v '^\$' | head -900
          ${cgblock}
          echo "== done"
      resources:
        requests:
          cpu: 100m
          memory: 256Mi
EOF
