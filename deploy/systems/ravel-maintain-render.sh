#!/usr/bin/env bash
# Renders one Ravel maintenance worker (ravel-server --mode maintain) on
# stdout, for `kubectl apply -f -`. It compacts, folds and sweeps the same
# GCS bucket an ingest instance writes, and serves no ingest or query route.
#
# usage: ravel-maintain-render.sh NAME POOL IMAGE BUCKET [ravel-server flag ...]
#
# NAME is the Deployment and pod label. POOL is the node pool it is pinned to:
# a pool of its own for a separate worker (run B), or the ingest instance's
# pool for a shared node (run C). The scratch directory is an emptyDir, which
# GKE backs with the node's local SSD when the pool was created with
# --ephemeral-storage-local-ssd (gcp-up-sustain.sh does this). The Secret
# ravel-maintain-key holds the maintain key file; ravel-bench holds the audit
# token key, as for the ingest instance.
set -euo pipefail

if [ $# -lt 4 ]; then
	echo "usage: $0 NAME POOL IMAGE BUCKET [ravel-server flag ...]" >&2
	exit 64
fi
name=$1
pool=$2
image=$3
bucket=$4
shift 4
for v in "$name" "$pool"; do
	if ! printf '%s' "$v" | grep -Eq '^[a-z0-9]([a-z0-9-]{0,51}[a-z0-9])?$'; then
		echo "NAME and POOL must be lowercase RFC-1123 labels (got '$v')" >&2
		exit 64
	fi
done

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

# The node pools carry this label and taint (gcp-up.sh).
pool_key=logs-benchmark.victoriametrics.com/system

cat <<EOF
apiVersion: apps/v1
kind: Deployment
metadata:
  name: ${name}
  labels:
    app.kubernetes.io/name: ravel
    app.kubernetes.io/component: maintain
    ravel-bench/role: ${name}
spec:
  replicas: 1
  strategy:
    type: Recreate
  selector:
    matchLabels:
      app.kubernetes.io/name: ravel
      ravel-bench/role: ${name}
  template:
    metadata:
      labels:
        app.kubernetes.io/name: ravel
        app.kubernetes.io/component: maintain
        ravel-bench/role: ${name}
    spec:
      serviceAccountName: ravel
      nodeSelector:
        ${pool_key}: ${pool}
      tolerations:
        - key: ${pool_key}
          operator: Equal
          value: ${pool}
          effect: NoSchedule
      volumes:
        - name: maintain-key
          secret:
            secretName: ravel-maintain-key
        - name: scratch
          emptyDir: {}
      containers:
        - name: ravel
          image: ${image}
          args:
            - "--mode"
            - "maintain"
            - "--store"
            - "gcs"
            - "--gcs-bucket"
            - "${bucket}"
            - "--tenant-hash-unkeyed"
            - "--tenant-token"
            - "bench=bench"
            - "--listen-http"
            - "0.0.0.0:4318"
            - "--listen-health"
            - "0.0.0.0:8081"
            - "--maintain-key-file"
            - "/etc/ravel-maintain/key"
            - "--maintain-scratch-dir"
            - "/scratch"
${extra}          envFrom:
            - secretRef:
                name: ravel-bench
          volumeMounts:
            - name: maintain-key
              mountPath: /etc/ravel-maintain
              readOnly: true
            - name: scratch
              mountPath: /scratch
          ports:
            - name: http
              containerPort: 4318
            - name: health
              containerPort: 8081
          readinessProbe:
            httpGet:
              path: /readyz
              port: health
            periodSeconds: 5
          livenessProbe:
            httpGet:
              path: /healthz
              port: health
            periodSeconds: 10
            failureThreshold: 6
          # No limits: on a pool of its own the worker gets the whole node,
          # and on a shared node it competes with ingest as a co-located
          # deployment would.
          resources:
            requests:
              cpu: "${RAVEL_CPU_REQUEST:-250m}"
              memory: 512Mi
EOF
