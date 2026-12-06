#!/usr/bin/env bash
# Prepares one more namespace for a parallel sustained-rate run: the
# Kubernetes service account "ravel" bound through Workload Identity to the
# same Google service account gcp-up.sh created, and copies of the two Secrets
# (ravel-bench and ravel-maintain-key) from logs-bench. gcp-up.sh does this for
# logs-bench only.
#
# usage: ns-up.sh PROJECT CONTEXT NAMESPACE
set -euo pipefail

if [ $# -ne 3 ]; then
	echo "usage: $0 PROJECT CONTEXT NAMESPACE" >&2
	exit 64
fi
project=$1
context=$2
ns=$3
sa="logsbench-ravel@${project}.iam.gserviceaccount.com"
kc=(kubectl --context "$context")

"${kc[@]}" get namespace "$ns" >/dev/null 2>&1 || "${kc[@]}" create namespace "$ns"
"${kc[@]}" -n "$ns" get serviceaccount ravel >/dev/null 2>&1 || "${kc[@]}" -n "$ns" create serviceaccount ravel
"${kc[@]}" -n "$ns" annotate serviceaccount ravel --overwrite "iam.gke.io/gcp-service-account=$sa" >/dev/null
gcloud --project "$project" --quiet iam service-accounts add-iam-policy-binding "$sa" \
	--role roles/iam.workloadIdentityUser \
	--member "serviceAccount:${project}.svc.id.goog[${ns}/ravel]" >/dev/null
for s in ravel-bench ravel-maintain-key; do
	if ! "${kc[@]}" -n "$ns" get secret "$s" >/dev/null 2>&1; then
		"${kc[@]}" -n logs-bench get secret "$s" -o json |
			python3 -c 'import json,sys; d=json.load(sys.stdin); m=d["metadata"]; d["metadata"]={"name":m["name"]}; print(json.dumps(d))' |
			"${kc[@]}" -n "$ns" apply -f - >/dev/null
	fi
done
echo "namespace $ns ready"
