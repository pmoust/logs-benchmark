#!/usr/bin/env bash
# Starts the ingest half of one sustained-rate run in a namespace of its own:
# its node pool, namespace, fresh bucket, ingest instance, backlog poller and
# writer, with the querier scaled to zero. The maintain worker is applied
# separately (ravel-maintain-render.sh), once sealed hours are waiting.
#
# usage: run-up.sh NAME RATE HOLD INGEST_CPU_REQUEST
#   NAME                 run name: pool ravel-NAME, namespace logs-bench-NAME,
#                        bucket PROJECT-logsbench-sustain-NAME
#   RATE, HOLD           as config.sh takes them
#   INGEST_CPU_REQUEST   the ingest pod's CPU request (e.g. 4500m): on a node
#                        it shares with a maintain worker this weights the
#                        scheduler by the ingest's measured need
#
# Environment: PROJECT, ZONE, CLUSTER, RAVEL_IMAGE, HARNESS_IMAGE,
# BACKLOG_IMAGE and INGEST_FLAGS must be set (README.md, Run).
set -euo pipefail

if [ $# -ne 4 ]; then
	echo "usage: $0 NAME RATE HOLD INGEST_CPU_REQUEST" >&2
	exit 64
fi
name=$1
rate=$2
hold=$3
req=$4
: "${PROJECT:?}" "${ZONE:?}" "${CLUSTER:?}" "${RAVEL_IMAGE:?}" "${HARNESS_IMAGE:?}" "${BACKLOG_IMAGE:?}" "${INGEST_FLAGS:?}"
here=$(cd "$(dirname "$0")" && pwd)
root=$(cd "$here/../../.." && pwd)
context="gke_${PROJECT}_${ZONE}_${CLUSTER}"
pool="ravel-$name"
ns="logs-bench-$name"
cfg=$(mktemp)
trap 'rm -f "$cfg"' EXIT

cd "$root"
deploy/benchmarks/ravel-gcs/gcp-up.sh "$PROJECT" "$ZONE" "$CLUSTER" "$pool:n2d-standard-8:1"
"$here/ns-up.sh" "$PROJECT" "$context" "$ns"
bucket=$("$here/bucket.sh" "$PROJECT" "$ZONE" "sustain-$name")
echo "BUCKET=$bucket"
RAVEL_CPU_REQUEST=$req make install-ravel POOL="$pool" NS="$ns" CONTEXT="$context" CONFIRMED=1 \
	RAVEL_IMAGE="$RAVEL_IMAGE" RAVEL_BUCKET="$bucket" RAVEL_FLAGS="$INGEST_FLAGS"
kubectl --context "$context" -n "$ns" rollout status "deploy/$pool" --timeout=600s
deploy/systems/ravel-backlog-render.sh "$BACKLOG_IMAGE" "$bucket" 60 --tenant bench |
	kubectl --context "$context" -n "$ns" apply -f -
"$here/config.sh" "$rate" "$hold" "$pool" >"$cfg"
make deploy-bench NS="$ns" CONTEXT="$context" CONFIG="$cfg" CONFIRMED=1 \
	HELM_SET="--set image.repository=${HARNESS_IMAGE%:*} --set image.tag=${HARNESS_IMAGE##*:}"
kubectl --context "$context" -n "$ns" scale deploy/querier --replicas=0
echo "STARTED $name rate=$rate hold=$hold ingest_cpu_request=$req at $(date -u +%FT%TZ)"
