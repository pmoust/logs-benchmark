#!/usr/bin/env bash
# Stops every sustained-rate run and scales every node pool of the cluster to
# zero, so nothing keeps billing once the runs are over. Buckets are kept:
# delete them separately once their results are published.
#
# usage: teardown.sh PROJECT ZONE CLUSTER [--delete-cluster]
#   --delete-cluster  delete the whole cluster instead of scaling pools to 0
#
# Scaling to zero keeps the cluster, its namespaces, Secrets and Workload
# Identity bindings, so a later run only scales a pool back up. The cluster's
# control plane still bills while it exists; --delete-cluster removes that too.
set -uo pipefail

if [ $# -lt 3 ]; then
	echo "usage: $0 PROJECT ZONE CLUSTER [--delete-cluster]" >&2
	exit 64
fi
project=$1
zone=$2
cluster=$3
mode=${4:-}
gc=(gcloud --project "$project" --quiet)

if [ "$mode" = --delete-cluster ]; then
	"${gc[@]}" container clusters delete "$cluster" --zone "$zone"
	exit $?
fi

context="gke_${project}_${zone}_${cluster}"
for ns in $(kubectl --context "$context" get ns -o name | sed 's|namespace/||' | grep '^logs-bench'); do
	[ "$ns" = logs-bench-monitoring ] && continue
	helm --kube-context "$context" -n "$ns" uninstall bench >/dev/null 2>&1 || true
	kubectl --context "$context" -n "$ns" delete deploy,job --all --wait=false >/dev/null 2>&1 || true
	echo "stopped workloads in $ns"
done
rc=0
for pool in $("${gc[@]}" container node-pools list --cluster "$cluster" --zone "$zone" --format='value(name)'); do
	if "${gc[@]}" container clusters resize "$cluster" --node-pool "$pool" --num-nodes 0 --zone "$zone" >/dev/null 2>&1; then
		echo "pool $pool scaled to 0"
	else
		echo "pool $pool: resize FAILED" >&2
		rc=1
	fi
done
exit $rc
