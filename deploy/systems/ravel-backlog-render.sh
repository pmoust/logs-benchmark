#!/usr/bin/env bash
# Renders the compaction backlog poller on stdout, for `kubectl apply -f -`.
# Every INTERVAL seconds it runs `ravel-cli maintain backlog --json` against
# BUCKET and prints the report as one line, prefixed with the poll's unix
# time. The lines are the run's backlog series: committed rows, rows a
# published final L1 compaction superseded, eligible rows outstanding and the
# oldest eligible hour per shard, all read from commit and compaction records
# in the bucket, never from a server's own counters.
#
# usage: ravel-backlog-render.sh IMAGE BUCKET INTERVAL [ravel-cli backlog flag ...]
#
# IMAGE is the poller image built from ravel-backlog/ (ravel-cli on a base with
# a shell); the Ravel server image itself has no shell to run the loop.
#
# It runs on the harness pool, so its CPU and memory stay outside the engine
# budget. Its own store requests are in each report's requests object, so
# they can be subtracted from the bucket's GCS operation counts. The cache
# file (--cache-file) keeps a repeat poll to the records that are new since
# the last one; it lives in an emptyDir, so a restarted poller starts cold.
set -euo pipefail

if [ $# -lt 3 ]; then
	echo "usage: $0 IMAGE BUCKET INTERVAL [ravel-cli backlog flag ...]" >&2
	exit 64
fi
image=$1
bucket=$2
interval=$3
shift 3
case "$interval" in '' | *[!0-9]*)
	echo "INTERVAL must be whole seconds (got '$interval')" >&2
	exit 64
	;;
esac

extra=""
for f in "$@"; do
	case "$f" in
	*\"* | *\\* | *\'*)
		echo "flag must not contain quotes or backslashes: $f" >&2
		exit 64
		;;
	esac
	extra+=" $f"
done

cat <<EOF
apiVersion: apps/v1
kind: Deployment
metadata:
  name: ravel-backlog
  labels:
    ravel-bench/role: backlog
spec:
  replicas: 1
  strategy:
    type: Recreate
  selector:
    matchLabels:
      ravel-bench/role: backlog
  template:
    metadata:
      labels:
        ravel-bench/role: backlog
    spec:
      serviceAccountName: ravel
      volumes:
        - name: cache
          emptyDir: {}
      containers:
        - name: poll
          image: ${image}
          command: ["/bin/sh", "-c"]
          args:
            - |
              while :; do
                t=\$(date +%s)
                if out=\$(/usr/local/bin/ravel-cli --store gcs --gcs-bucket ${bucket} maintain backlog --json --cache-file /cache/backlog.json${extra} 2>/tmp/err); then
                  printf '%s %s\n' "\$t" "\$(printf '%s' "\$out" | tr -d '\n')"
                else
                  printf '%s ERROR %s\n' "\$t" "\$(tr '\n' ' ' </tmp/err)"
                fi
                sleep ${interval}
              done
          envFrom:
            - secretRef:
                name: ravel-bench
          volumeMounts:
            - name: cache
              mountPath: /cache
          resources:
            requests:
              cpu: 250m
              memory: 512Mi
EOF
