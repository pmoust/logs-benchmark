# Benchmark: Ravel on GCS

Ravel is a telemetry database that keeps no data on local disk. Object
storage is its only durable store. Here that store is a GCS bucket, used
natively (`--store gcs`) and reached through GKE Workload Identity, so no key
exists.

This benchmark runs the ingest ramp of `all-systems` for three instances:

- `victorialogs`, installed exactly as in `all-systems`. Its ceiling shows
  whether this cluster reproduces the published one.
- `ravel`, with Ravel's default acknowledgement, which is buffered from
  v0.39.0: a 2xx from `/v1/logs` means the lines are in memory, and Ravel
  commits them to the bucket afterwards. A crash can lose lines it already
  answered, about the last 2 s at the default flush settings.
- `ravel-strict`, the same install, where the writer sends the request header
  `x-ravel-ingest-mode: strict`: a 2xx means the lines are committed to the
  bucket. This is Ravel's setting for no loss in a crash.

For both Ravel instances the stored rows are counted with a SQL `count(*)`
over `logs`, which sees only committed rows.

## What differs from all-systems

- **Storage.** The other engines store on a disk attached to their node.
  Ravel stores in a bucket, so its read and write requests to the bucket are
  a cost the other engines do not have. The run exports the request counts by
  operation from Ravel's own `/metrics`.
- **Disk.** A Ravel node has one 500 GiB pd-balanced disk, its boot disk,
  and no volume. Compaction writes temporary files there.
- **Compaction timing.** Ravel compacts one hour of data at a time, about two
  hours after that hour ends. The ramp lasts three hours, so most of its data
  is compacted after the load stops. Keep the instances running after the
  ramp until the compaction backlog is empty, and read the bucket size then.
  CPU and memory at one ramp step do not include the compaction of that
  step's data.
- **Pools.** The node pools use Workload Identity (`--workload-metadata
  GKE_METADATA`), which the Ravel pods need to reach the bucket.

## Machines

- Harness: one n2d-standard-32, as in `all-systems`.
- One n2d-standard-8 for each instance (24 N2D vCPUs).
- VictoriaLogs stores on a 500 GiB pd-balanced volume.

## Ravel configuration

Ravel runs as one `ravel-server` process in its default mode, which ingests,
compacts and serves queries. No flag changes a default that affects
performance. `deploy/systems/ravel-render.sh` passes only what a single
instance needs to start and to accept the load:

| Flag | Why |
|---|---|
| `--store gcs --gcs-bucket <bucket>` | Selects the bucket. Ravel has no default store. |
| `--tenant-hash-unkeyed` | Lets a new bucket start without a tenant hash key. |
| `--tenant-token bench=bench` | Maps the writer's bearer token to one tenant. |
| `--listen-http`, `--listen-grpc`, `--listen-health` | Listen on all interfaces, so the Service can reach the pod. |
| `--limits-file` with `ingest_bytes_per_sec = "unlimited"` | Ravel limits each tenant to 32 MiB/s of ingest by default, about 30k lines/s of this load. No other engine here has a limit for each tenant, and the limit would reject the load. |

## Run

```bash
export PROJECT=<project> ZONE=us-central1-a CLUSTER=logs-bench-ravel
export BENCH=deploy/benchmarks/ravel-gcs

deploy/benchmarks/ravel-gcs/gcp-up.sh $PROJECT $ZONE $CLUSTER \
  victorialogs ravel ravel-strict
export CONTEXT=gke_${PROJECT}_${ZONE}_${CLUSTER} HARNESS_IMAGE=<printed by gcp-up.sh>

make install-victorialogs POOL=victorialogs CONTEXT=$CONTEXT BENCH=$BENCH CONFIRMED=1
make install-ravel POOL=ravel CONTEXT=$CONTEXT CONFIRMED=1 RAVEL_VERSION=0.39.0
make install-ravel POOL=ravel-strict CONTEXT=$CONTEXT CONFIRMED=1 RAVEL_VERSION=0.39.0
make monitoring-up ravel-scrape-up CONTEXT=$CONTEXT CONFIRMED=1
make status CONTEXT=$CONTEXT

make deploy-bench CONTEXT=$CONTEXT BENCH=$BENCH RUN=ingest-ramp CONFIRMED=1 \
  HELM_SET="--set image.repository=${HARNESS_IMAGE%:*} --set image.tag=${HARNESS_IMAGE##*:}"
```

`gcp-up.sh` builds the harness image on Cloud Build with `cloudbuild.yaml`
and prints its name. `RAVEL_IMAGE` replaces `RAVEL_VERSION` for an image that
is not a released tag. Before 0.39.0 the default was strict, so `ravel` on an
older version measures strict too.

The run config `ingest-ramp.yaml` has the writer settings of
`all-systems/ingest.yaml`: 10k lines/s, plus 10k every 10 minutes, up to 180k.

## Read the results

The "Logs Benchmark" dashboard panels apply as in `all-systems`, with two
exceptions for Ravel:

- The two disk space panels read volumes, and Ravel has none. Its disk space
  is the size of its bucket, `gcloud storage du -s gs://<bucket>`, divided by
  its stored rows. Read it after the compaction backlog is empty
  (`ravel_maintain_compaction_backlog_buckets` is 0).
- "Disk write by system" shows what Ravel writes to its boot disk, which is
  compaction's temporary files. It does not show the bytes written to the
  bucket. Those, and the request counts, come from Ravel's `/metrics`.

## Clean up

```bash
deploy/benchmarks/ravel-gcs/gcp-down.sh $PROJECT $ZONE $CLUSTER \
  victorialogs ravel ravel-strict
```
