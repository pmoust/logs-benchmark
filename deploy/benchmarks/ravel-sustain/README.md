# Benchmark: Ravel sustained ingest with compaction running, on GCS

This benchmark asks what it takes for Ravel to commit 130,000 log lines/s to
GCS while it compacts the same workload continuously (Ravel issue #3853). It
reuses the GCS ingest benchmark in `../ravel-gcs` (harness revision 336b060,
the published ingest run) and changes only what a sustained, compacting run
needs. It runs Ravel only.

| Run | Deployment | Question |
|---|---|---|
| A | One ingest instance on one n2d-standard-8 | What does ingest alone cost at 130k? |
| B | The same ingest instance, plus a `ravel-server --mode maintain` worker on its own pool | What maintenance capacity keeps the backlog bounded? Start at n2d-standard-32, then size down from a passing run. |
| C | Ingest and the maintain worker share one n2d-standard-8 (8 vCPU, 32 GB) | What sustained rate fits that node? |

## What is pinned

- Ravel image: `ghcr.io/nofireai/ravel-server:0.37.0`, by its index digest
  `sha256:3f5905d90d47ee0a8c451fa4a2501a8c3919b7454ad0404508f8d713c5e261e8`
  (read from ghcr.io on 2026-12-06). A run with a candidate build replaces only
  this line, and its report says so.
- Harness: this branch's commit, built by `gcp-up.sh` (the image tag is the
  commit).
- Machines: one n2d-standard-32 harness node; the ingest pool
  `ravel-ingest` is one n2d-standard-8 with one local SSD; maintain pools are
  n2d-standard-32 (two local SSDs: GCE allows 0, 2, 4, 8, 16 or 24 on that
  shape), -16 or -8. All AMD Milan, in
  us-central1-a.
- Workload: `config.sh` prints the run config. It keeps the published run's
  writer settings (2,000-line batches, 32 workers, 125 hosts x 40 apps =
  5,000 streams, seed 1, drop on a full buffer) and buffered acknowledgement
  mode, and pins the generator count at 32. Only the rate schedule differs: a
  ramp in 2-minute steps from 10k, then one rate held for the run.

## Overrides of Ravel's defaults

The ingest instance takes the published run's flags word for word, for the
reasons `../ravel-gcs/README.md` gives:

```bash
INGEST_FLAGS="--max-ingest-buffer-bytes 4294967296 --max-inflight-flushes-per-tenant 4 \
  --max-flush-delay 250ms --max-flush-delay-idle 40s --min-flush-bytes 262144"
```

plus `--limits-file` with `ingest_bytes_per_sec = "unlimited"` (rendered by
`ravel-render.sh`). It runs in the default mode, `all`, as in the published
run, so it also serves the stored-row count and folds the catalog.

The maintain worker (`ravel-maintain-render.sh`) sets only what
`--mode maintain` requires or the run needs:

| Flag | Default | Here | Why |
|---|---|---|---|
| `--mode` | all | maintain | Only a maintain process compacts. |
| `--maintain-key-file` | unset | the `ravel-maintain-key` Secret | Required by `--mode maintain`. |
| `--maintain-scratch-dir` | unset | `/scratch`, an emptyDir on the node's local SSD | The two-level merge needs it for a many-input shard-hour. Sizing: at 130k over two shards a shard-hour holds about 234M rows, about 17.6 GB stored at 75 B/line; the guide asks for 1.3 times the input of each concurrent unit, so about 23 GB per unit and 92 GB at the default 4 units. One 375 GB local SSD holds that. |

Every other maintain flag stays at its default, including
`--maintain-unit-concurrency` (4), the late-commit fence and the merge memory
budget. A run that changes one records it in its report.

## Counting

- Durable rows: committed rows from the backlog poller, read from the commit
  records in the bucket (`backlog-series.py`). A buffered 2xx comes before the
  commit and is not counted. The harness's own stored-row count is not used:
  the querier runs `count(*)` over `logs` every 15 s through the engine under
  test, and with no compaction that scan reads every L0 object of the hour.
  In the first Run A (2026-12-06, 0.37.0) it took the engine's GETs from 259/s
  to 3,750/s over 90 minutes, raised its CPU from 5.4 to 6.5 cores and made
  it shed lines from 07:50Z. Every run therefore scales `deploy/querier` to
  zero after `make deploy-bench` and records that.
- Backlog: the poller (`ravel-backlog-render.sh`) runs `ravel-cli maintain
  backlog --json` every 60 s on the harness node. Per shard and hour it
  reports committed rows, rows superseded by the winning final compaction
  record, eligible rows outstanding and how long the oldest eligible hour has
  been plannable. Each input row counts once, when a published L1 compaction
  supersedes it. It needs a ravel-cli that has `maintain backlog` (Ravel issue
  #4903); its image is built from `deploy/systems/ravel-backlog/`.
- CPU and memory by process: the monitoring stack's cAdvisor series for the
  ingest and maintain containers.
- GCS operations by type and bytes: each server's `/metrics` request ledger,
  less the poller's own requests from its reports.

## Preflight: one sealed shard-hour through the compactor

Before B, each arm compacts the same sealed shard-hour of Run A with
`ravel-cli maintain compact-bucket` on a node of its own
(`preflight-job.sh`), so the compactor's CPU per input row, its route and
its peak memory are measured on real data before the sustained runs.

1. Copy one shard-hour into a fresh bucket per arm: `sys/`, the tenant's
   `l/prov` and `l/admission`, the hour's commit records
   (`l/c/<shard>/<YYYYMMDDTHH>/`) and the L0 objects they name (same
   `<writer>.<epoch>.<seq>` prefix under `l/l0/<shard>/`). Copying one
   shard-hour took about 40 minutes per bucket with `gcloud storage cp -I`.
2. The copies are written after the hour's late-commit cutoff, so every arm
   runs `--late-commit-fence off`; it plans from every listed commit record
   once the bucket seals.
3. Read CPU and peak memory from the node's cAdvisor series over the Job's
   life, and the compactor's own split from the report lines a build with
   Ravel issue #4905 prints.

## Pass rule for B and C

At 130k, 468M rows become eligible per hour. A run passes when, for four
consecutive hourly cycles after warm-up:

- eligible rows outstanding return to 0 before the next hour becomes
  plannable, and the oldest eligible hour stays under 60 minutes past
  plannable, on each shard;
- the stored rate holds the target (at least 99.5%);
- source rows equal committed rows plus drops, and sealed committed rows
  equal superseded rows plus outstanding rows.

A drain after the writer stops is reported separately and does not count
toward a pass.

## Run

```bash
export PROJECT=nofire-production ZONE=us-central1-a CLUSTER=logs-bench-sustain
export RAVEL_IMAGE=ghcr.io/nofireai/ravel-server@sha256:3f5905d90d47ee0a8c451fa4a2501a8c3919b7454ad0404508f8d713c5e261e8
S=deploy/benchmarks/ravel-sustain

# Cluster, harness pool, ingest pool with one local SSD, and harness image.
deploy/benchmarks/ravel-gcs/gcp-up.sh $PROJECT $ZONE $CLUSTER ravel-ingest:n2d-standard-8:1
export CONTEXT=gke_${PROJECT}_${ZONE}_${CLUSTER} HARNESS_IMAGE=<printed by gcp-up.sh>
kubectl --context $CONTEXT -n logs-bench create secret generic ravel-maintain-key \
  --from-literal=key=$(openssl rand -hex 32)
make monitoring-up ravel-scrape-up CONTEXT=$CONTEXT CONFIRMED=1
```

Run A, ingest alone at 130k, held 2 h 30 min:

```bash
BUCKET=$($S/bucket.sh $PROJECT $ZONE sustain-a)
make install-ravel POOL=ravel-ingest CONTEXT=$CONTEXT CONFIRMED=1 \
  RAVEL_IMAGE=$RAVEL_IMAGE RAVEL_BUCKET=$BUCKET RAVEL_FLAGS="$INGEST_FLAGS"
$S/config.sh 130000 2h30m > /tmp/sustain-a.yaml
make deploy-bench CONTEXT=$CONTEXT CONFIG=/tmp/sustain-a.yaml CONFIRMED=1 \
  HELM_SET="--set image.repository=${HARNESS_IMAGE%:*} --set image.tag=${HARNESS_IMAGE##*:}"
kubectl --context $CONTEXT -n logs-bench scale deploy/querier --replicas=0
deploy/systems/ravel-backlog-render.sh $BACKLOG_IMAGE $BUCKET 60 --tenant bench \
  | kubectl --context $CONTEXT -n logs-bench apply -f -
```

Read a window out with `STORED=poller readout.sh $CONTEXT START END` (CPU,
memory, writer counts, GCS operations) and
`kubectl logs deploy/ravel-backlog | backlog-series.py START END --hourly`
(durable and compacted rows, backlog).

Run B, the same ingest instance plus a separate worker. The worker starts
after two warm-up hours, so sealed hours are waiting when it begins, and the
writer holds 130k for 7 h:

```bash
deploy/benchmarks/ravel-gcs/gcp-up.sh $PROJECT $ZONE $CLUSTER ravel-maintain-32:n2d-standard-32:1
BUCKET=$($S/bucket.sh $PROJECT $ZONE sustain-b32)
make install-ravel POOL=ravel-ingest CONTEXT=$CONTEXT CONFIRMED=1 \
  RAVEL_IMAGE=$RAVEL_IMAGE RAVEL_BUCKET=$BUCKET RAVEL_FLAGS="$INGEST_FLAGS"
$S/config.sh 130000 7h > /tmp/sustain-b.yaml
make deploy-bench CONTEXT=$CONTEXT CONFIG=/tmp/sustain-b.yaml CONFIRMED=1 HELM_SET=...
deploy/systems/ravel-backlog-render.sh $BACKLOG_IMAGE $BUCKET 60 --tenant bench \
  | kubectl --context $CONTEXT -n logs-bench apply -f -
# two hours later:
deploy/systems/ravel-maintain-render.sh ravel-maintain ravel-maintain-32 $RAVEL_IMAGE $BUCKET \
  | kubectl --context $CONTEXT -n logs-bench apply -f -
```

Run C, the worker on the ingest node:

```bash
BUCKET=$($S/bucket.sh $PROJECT $ZONE sustain-c-130k)
# install-ravel, the config at the rate under test, deploy-bench and the poller as for B; then:
deploy/systems/ravel-maintain-render.sh ravel-maintain ravel-ingest $RAVEL_IMAGE $BUCKET \
  | kubectl --context $CONTEXT -n logs-bench apply -f -
```

Each run uses a fresh bucket and reinstalls the instances. Between runs:
`make undeploy-bench`, `make uninstall-ravel POOL=ravel-ingest`, and
`kubectl delete deployment ravel-maintain ravel-backlog`.

## Clean up

Nothing stops the runs or the nodes when a run ends. To stop every run and
scale every node pool of the cluster to zero:

```bash
deploy/benchmarks/ravel-sustain/teardown.sh $PROJECT $ZONE $CLUSTER
```

Read its last line. `verified: N pools at 0 nodes` means it read each pool's
node count back and found zero. `NOT torn down: ...` means nodes may still be
billing: exit 69 is a `gcloud` or `kubectl` that could not answer (not logged
in, or a `gcloud` whose Python does not start; `gcloud --version` shows
which), and nothing was changed; exit 1 is a resize that failed or a pool
that still reports nodes. Add `--delete-cluster` to remove the cluster and
its control-plane charge as well.

To remove the pools and the buckets named after them instead:

```bash
deploy/benchmarks/ravel-gcs/gcp-down.sh $PROJECT $ZONE $CLUSTER ravel-ingest ravel-maintain-32
```

`gcp-down.sh` removes the pools and the buckets named after them, not the
per-run `sustain-*` buckets. Those are kept on purpose: their sealed hours are
the corpus the compaction census and preflight read. Remove one with
`gcloud storage rm --recursive gs://<bucket>` and
`gcloud storage buckets delete gs://<bucket>` once its results are published.
