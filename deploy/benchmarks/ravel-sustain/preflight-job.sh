#!/usr/bin/env bash
# Renders one preflight compaction Job on stdout, for `kubectl apply -f -`:
# `ravel-cli maintain compact-bucket` over one sealed shard-hour, on a node
# pool of its own, with its scratch directory on the node's local SSD. The
# pod runs alone on its node, so the node's cAdvisor CPU and memory series
# are the compaction's.
#
# usage: preflight-job.sh NAME POOL IMAGE BUCKET SHARD HOUR [compact-bucket flag ...]
#
# The bucket is a copy of one shard-hour of a Run A bucket (preflight-copy in
# README.md). Its commit records were copied after the hour's late-commit
# cutoff, so every arm passes `--late-commit-fence off`; that is the one
# override every preflight records.
set -euo pipefail

if [ $# -lt 6 ]; then
	echo "usage: $0 NAME POOL IMAGE BUCKET SHARD HOUR [compact-bucket flag ...]" >&2
	exit 64
fi
name=$1
pool=$2
image=$3
bucket=$4
shard=$5
hour=$6
shift 6
extra=""
for f in "$@"; do
	case "$f" in
	*\"* | *\\*)
		echo "flag must not contain quotes or backslashes: $f" >&2
		exit 64
		;;
	esac
	extra+="            - \"$f\""$'\n'
done
pool_key=logs-benchmark.victoriametrics.com/system

cat <<EOF
apiVersion: batch/v1
kind: Job
metadata:
  name: ${name}
  labels:
    ravel-bench/role: preflight
spec:
  backoffLimit: 0
  template:
    metadata:
      labels:
        app.kubernetes.io/name: ravel
        ravel-bench/role: preflight
        ravel-bench/arm: ${name}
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
        - name: scratch
          emptyDir: {}
      containers:
        - name: ravel
          image: ${image}
          command: ["/usr/local/bin/ravel-cli"]
          args:
            - "--store"
            - "gcs"
            - "--gcs-bucket"
            - "${bucket}"
            - "--tenant-hash-unkeyed"
            - "maintain"
            - "compact-bucket"
            - "--tenant"
            - "bench"
            - "--signal"
            - "logs"
            - "--shard"
            - "${shard}"
            - "--hour"
            - "${hour}"
            - "--late-commit-fence"
            - "off"
            - "--scratch-dir"
            - "/scratch"
${extra}          envFrom:
            - secretRef:
                name: ravel-bench
          volumeMounts:
            - name: scratch
              mountPath: /scratch
          # Requests most of the node, so no second arm lands beside it.
          resources:
            requests:
              cpu: "${PREFLIGHT_CPU_REQUEST:-30}"
              memory: 4Gi
EOF
