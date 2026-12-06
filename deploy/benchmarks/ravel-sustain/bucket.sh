#!/usr/bin/env bash
# Creates one fresh GCS bucket for one sustained-rate run, with the same
# settings gcp-up.sh gives an instance bucket: single region next to the
# cluster, STANDARD class, uniform access, no public access, no soft delete,
# and roles/storage.objectAdmin for the Ravel service account. Every run gets
# its own bucket, so runs start from equivalent isolated data. Refuses a
# bucket that already exists, so a run never inherits another run's objects.
#
# usage: bucket.sh PROJECT ZONE NAME
#   creates gs://PROJECT-logsbench-NAME
set -euo pipefail

if [ $# -ne 3 ]; then
	echo "usage: $0 PROJECT ZONE NAME" >&2
	exit 64
fi
project=$1
zone=$2
name=$3
region=${zone%-*}
sa="logsbench-ravel@${project}.iam.gserviceaccount.com"
bucket="${project}-logsbench-${name}"
gc=(gcloud --project "$project" --quiet)

if "${gc[@]}" storage buckets describe "gs://$bucket" >/dev/null 2>&1; then
	echo "gs://$bucket already exists; a run needs a fresh bucket" >&2
	exit 1
fi
"${gc[@]}" storage buckets create "gs://$bucket" --location "$region" \
	--default-storage-class STANDARD --uniform-bucket-level-access \
	--public-access-prevention --soft-delete-duration 0
"${gc[@]}" storage buckets add-iam-policy-binding "gs://$bucket" \
	--member "serviceAccount:$sa" --role roles/storage.objectAdmin >/dev/null
echo "$bucket"
