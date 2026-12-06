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
#
# It fails closed. A gcloud or kubectl that cannot answer (not installed, not
# logged in, a broken Python under gcloud) stops the script with exit 69
# before anything is changed, instead of looping over an empty list and
# exiting 0 with every node still billing. After the resize it reads each
# pool's node count back and exits 1 unless every pool reports 0. The last
# line says which: "verified: N pools at 0 nodes" or "NOT torn down".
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
context="gke_${project}_${zone}_${cluster}"

could_not_ask() {
	echo "NOT torn down: $1" >&2
	echo "Nothing was changed. Fix the tool, then run this again." >&2
	exit 69
}

pools=$("${gc[@]}" container node-pools list --cluster "$cluster" --zone "$zone" --format='value(name)' 2>/tmp/teardown.$$.err) ||
	could_not_ask "gcloud could not list the node pools: $(tail -n 2 /tmp/teardown.$$.err | tr '\n' ' ')"
rm -f /tmp/teardown.$$.err
[ -n "$pools" ] || could_not_ask "gcloud listed no node pools for cluster $cluster in $zone"

if [ "$mode" = --delete-cluster ]; then
	"${gc[@]}" container clusters delete "$cluster" --zone "$zone" || {
		echo "NOT torn down: cluster delete failed" >&2
		exit 1
	}
	if "${gc[@]}" container clusters describe "$cluster" --zone "$zone" >/dev/null 2>&1; then
		echo "NOT torn down: cluster $cluster still exists" >&2
		exit 1
	fi
	echo "verified: cluster $cluster deleted"
	exit 0
fi

namespaces=$(kubectl --context "$context" get ns -o name 2>/tmp/teardown.$$.err) ||
	could_not_ask "kubectl could not list namespaces: $(tail -n 2 /tmp/teardown.$$.err | tr '\n' ' ')"
rm -f /tmp/teardown.$$.err

for ns in $(echo "$namespaces" | sed 's|namespace/||' | grep '^logs-bench'); do
	[ "$ns" = logs-bench-monitoring ] && continue
	helm --kube-context "$context" -n "$ns" uninstall bench >/dev/null 2>&1 || true
	kubectl --context "$context" -n "$ns" delete deploy,job --all --wait=false >/dev/null 2>&1 || true
	echo "stopped workloads in $ns"
done

rc=0
for pool in $pools; do
	if "${gc[@]}" container clusters resize "$cluster" --node-pool "$pool" --num-nodes 0 --zone "$zone" >/dev/null 2>&1; then
		echo "pool $pool resized to 0"
	else
		echo "pool $pool: resize FAILED" >&2
		rc=1
	fi
done

# Read the result back: a resize that returned 0 is not a node count.
checked=0
for pool in $pools; do
	groups=$("${gc[@]}" container node-pools describe "$pool" --cluster "$cluster" --zone "$zone" --format='value(instanceGroupUrls)' 2>/dev/null) || {
		echo "pool $pool: could not read its instance groups" >&2
		rc=1
		continue
	}
	nodes=0
	for url in $(echo "$groups" | tr ';' ' '); do
		group=${url##*/}
		gzone=$(echo "$url" | sed -n 's|.*/zones/\([^/]*\)/.*|\1|p')
		n=$("${gc[@]}" compute instance-groups managed describe "$group" --zone "$gzone" --format='value(targetSize)' 2>/dev/null) || {
			echo "pool $pool: could not read the size of $group" >&2
			rc=1
			n=0
		}
		nodes=$((nodes + ${n:-0}))
	done
	if [ "$nodes" -ne 0 ]; then
		echo "pool $pool: still $nodes nodes" >&2
		rc=1
	fi
	checked=$((checked + 1))
done

if [ "$rc" -eq 0 ]; then
	echo "verified: $checked pools at 0 nodes"
else
	echo "NOT torn down: see the lines above; nodes may still be billing" >&2
fi
exit $rc
