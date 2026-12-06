#!/usr/bin/env bash
# Reads one window of a sustained-rate run out of the monitoring stack and
# prints one JSON object: the stored (durable) rate, the writer's sent,
# dropped and retried lines, CPU cores and peak memory per Ravel container,
# and each Ravel pod's object-store calls and bytes by operation, as
# ravel_store_calls_total and ravel_store_bytes_total count them.
#
# usage: readout.sh CONTEXT START END [INSTANCE]
#   START, END  RFC 3339 UTC times bounding the window (e.g. 2026-12-06T06:30:00Z)
#   INSTANCE    the ingest instance's system name (default ravel-ingest)
#
# Each figure is checked: a series that is missing, or present more than
# once where one is expected, fails the readout (exit 1) rather than printing
# a partial result. The stored rate is the stored-row count's change over the
# window divided by its length, not an average of a derivative, which lags a
# rate change (method note 1 of the published ingest run).
#
# NS (default logs-bench) is the run's namespace and PODS (default .*) an
# extended regex over its Ravel pod names. Every per-pod figure is limited to
# both, and the readout fails unless the CPU series name exactly the pods
# EXPECT_PODS lists (a space-separated list of name prefixes) when it is set,
# so a preflight or drain pod in the same namespace cannot leak into a run's
# figures.
#
# The writer's own target rate (its minimum over the window) and the lines
# every writer generated are reported too: sent lines short of the target with
# no drops means the harness, not the engine, fell short.
#
# STORED=poller skips the stored-row series: a run with the querier scaled to
# zero counts durable rows from commit records instead (backlog-series.sh),
# because the querier's count(*) is served by the engine under test and its
# cost grows with every uncompacted L0 object of the hour.
set -euo pipefail

if [ $# -lt 3 ]; then
	echo "usage: $0 CONTEXT START END [INSTANCE]" >&2
	exit 64
fi
context=$1
start=$2
end=$3
instance=${4:-ravel-ingest}

to_epoch() { date -u -j -f '%Y-%m-%dT%H:%M:%SZ' "$1" +%s 2>/dev/null || date -u -d "$1" +%s; }
t0=$(to_epoch "$start")
t1=$(to_epoch "$end")
if [ "$t1" -le "$t0" ]; then
	echo "END must be after START" >&2
	exit 64
fi
w=$((t1 - t0))

port=18429
kubectl --context "$context" -n logs-bench-monitoring port-forward \
	svc/vmsingle-vms-victoria-metrics-k8s-stack "$port:8428" >/dev/null 2>&1 &
pf=$!
trap 'kill $pf 2>/dev/null || true' EXIT
for _ in $(seq 1 30); do
	curl -sf "http://127.0.0.1:$port/health" >/dev/null 2>&1 && break
	sleep 1
done

q() { # q TIME PROMQL -> the raw JSON result array
	curl -sf "http://127.0.0.1:$port/api/v1/query" --data-urlencode "time=$1" --data-urlencode "query=$2" |
		python3 -c 'import sys,json; r=json.load(sys.stdin); assert r["status"]=="success", r; print(json.dumps(r["data"]["result"]))'
}

sys="system=\"$instance\""
# kubelet exports the container series twice, from /metrics/cadvisor and
# /metrics/resource; summing both doubles every figure.
ns=${NS:-logs-bench}
podre=${PODS:-.*}
pods="namespace=\"$ns\",pod=~\"$podre\",container=\"ravel\",metrics_path=\"/metrics/cadvisor\""
storesel="namespace=\"$ns\",pod=~\"$podre\""

if [ "${STORED:-querier}" = poller ]; then
	stored0='[{"value":[0,"0"]}]'
	stored1=$stored0
else
	stored0=$(q "$t0" "logbench_stored_rows{$sys}")
	stored1=$(q "$t1" "logbench_stored_rows{$sys}")
fi
sent=$(q "$t1" "increase(logbench_lines_sent_total{$sys}[${w}s])")
dropped=$(q "$t1" "increase(logbench_lines_dropped_total{$sys}[${w}s])")
retries=$(q "$t1" "increase(logbench_send_retries_total{$sys}[${w}s])")
errors=$(q "$t1" "increase(logbench_send_line_errors_total{$sys}[${w}s])")
generated=$(q "$t1" "sum(increase(logbench_lines_generated_total{namespace=\"$ns\"}[${w}s]))")
target=$(q "$t1" "min(min_over_time(logbench_target_rate{namespace=\"$ns\"}[${w}s]))")
cpu=$(q "$t1" "sum by (pod) (increase(container_cpu_usage_seconds_total{$pods}[${w}s])) / $w")
mem=$(q "$t1" "max by (pod) (max_over_time(container_memory_working_set_bytes{$pods}[${w}s]))")
calls=$(q "$t1" "sum by (pod, op) (increase(ravel_store_calls_total{$storesel}[${w}s]))")
bytes=$(q "$t1" "sum by (pod, op) (increase(ravel_store_bytes_total{$storesel}[${w}s]))")

python3 - "$start" "$end" "$w" "$instance" "${STORED:-querier}" "${EXPECT_PODS:-}" <<EOF
import json, sys
start, end, w, inst, stored_from, expect = sys.argv[1], sys.argv[2], int(sys.argv[3]), sys.argv[4], sys.argv[5], sys.argv[6].split()
def one(name, raw):
    r = json.loads(raw)
    if len(r) != 1:
        sys.exit(f"readout: {name}: want exactly one series, got {len(r)}")
    return float(r[0]["value"][1])
def by(raw, *keys):
    out = {}
    for s in json.loads(raw):
        k = "/".join(s["metric"].get(x, "") for x in keys)
        out[k] = float(s["value"][1])
    if not out:
        sys.exit(f"readout: no series for {keys}")
    return out
s0 = one("stored rows at start", '''$stored0''')
s1 = one("stored rows at end", '''$stored1''')
cpu_pods = sorted(by('''$cpu''', "pod"))
if expect:
    unmatched = [p for p in cpu_pods if not any(p.startswith(e) for e in expect)]
    missing = [e for e in expect if not any(p.startswith(e) for p in cpu_pods)]
    if unmatched or missing:
        sys.exit(f"readout: pod set {cpu_pods} does not match EXPECT_PODS {expect}")
rep = {
    "window": {"start": start, "end": end, "seconds": w},
    "instance": inst,
    "stored_from": stored_from,
    "stored_rows_added": None if stored_from == "poller" else s1 - s0,
    "stored_rate": None if stored_from == "poller" else (s1 - s0) / w,
    "lines_sent": one("lines sent", '''$sent'''),
    "lines_dropped": one("lines dropped", '''$dropped'''),
    "send_retries": one("send retries", '''$retries'''),
    "send_line_errors": one("send line errors", '''$errors'''),
    "lines_generated": one("lines generated", '''$generated'''),
    "target_rate_min": one("target rate", '''$target'''),
    "cpu_cores_by_pod": by('''$cpu''', "pod"),
    "peak_working_set_bytes_by_pod": by('''$mem''', "pod"),
    "store_calls_by_pod_op": by('''$calls''', "pod", "op"),
    "store_bytes_by_pod_op": by('''$bytes''', "pod", "op"),
}
print(json.dumps(rep, indent=1, sort_keys=True))
EOF
