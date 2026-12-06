#!/usr/bin/env bash
# Renders a Job that copies one compaction's published L1 parts from a bucket
# to the node's local SSD and runs rlog_writer_path_ab over them (Ravel issue
# #4929): each part re-encoded through the row, columnar and dictionary-shaped
# columnar writer paths, with bytes asserted equal and encode CPU per record
# reported. The pod runs alone on its node pool.
#
# usage: writer-ab-job.sh NAME POOL IMAGE GS_PREFIX REPETITIONS
#   GS_PREFIX  gs:// prefix that holds the .rseg parts of one compaction; a
#              comma-separated list of prefixes copies each (gcloud storage does
#              not expand [] wildcards, so a subset is several prefixes)
set -euo pipefail

if [ $# -ne 5 ]; then
	echo "usage: $0 NAME POOL IMAGE GS_PREFIX REPETITIONS" >&2
	exit 64
fi
name=$1
pool=$2
image=$3
prefix=$4
reps=$5
pool_key=logs-benchmark.victoriametrics.com/system

cat <<EOF
apiVersion: batch/v1
kind: Job
metadata:
  name: ${name}
spec:
  backoffLimit: 0
  template:
    metadata:
      labels:
        app.kubernetes.io/name: ravel
        ravel-bench/role: writer-ab
    spec:
      restartPolicy: Never
      serviceAccountName: ravel
      nodeSelector:
        ${pool_key}: ${pool}
      tolerations:
        - key: ${pool_key}
          operator: Equal
          value: ${pool}
          effect: NoSchedule
      volumes:
        - name: parts
          emptyDir: {}
      initContainers:
        - name: fetch
          image: ${image}
          command: ["/bin/sh", "-c"]
          args: ["for p in \$(echo '${prefix}' | tr ',' ' '); do gcloud storage cp \"\$p*.rseg\" /parts/ || exit 1; done; ls /parts | wc -l"]
          volumeMounts:
            - name: parts
              mountPath: /parts
      containers:
        - name: ravel
          image: ${image}
          command: ["/usr/local/bin/rlog_writer_path_ab"]
          args: ["--parts-dir", "/parts", "--repetitions", "${reps}"]
          volumeMounts:
            - name: parts
              mountPath: /parts
          resources:
            requests:
              cpu: "6"
              memory: 8Gi
EOF
