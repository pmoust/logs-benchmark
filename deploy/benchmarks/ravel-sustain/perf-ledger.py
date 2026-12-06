#!/usr/bin/env python3
"""Sums a perf-node.sh pod log into a CPU ledger by category.

usage: perf-ledger.py NCPU < pod.log

Reads section 2 (flat samples by binary and function) and assigns every line
to the first category whose pattern matches its binary or function. Prints
each category's share of all samples, its share of busy (non-idle) samples
and its cores (share x NCPU), then the unmatched remainder and the largest
unmatched functions, so nothing is hidden in "other". The categories are
leaf (exclusive) time: a function's callees are counted where they land.
"""
import re
import sys

CATS = [
    ("idle", r"pv_native_safe_halt|\bswapper\b|cpuidle|native_safe_halt|default_idle"),
    ("zstd compress", r"ZSTD_compress|ZSTD_encode|ZSTD_build|HUF_compress|HUF_.*[Ee]ncode|FSE_.*[Cc]ompress|FSE_build|ZSTD_.*[Mm]atch|ZSTD_hash|ZSTD_fill|ZSTD_seq|ZSTD_rle|ZSTD_.*CCtx|ZSTD_.*Literals|ZSTD_.*Sequences|ZSTD_opt|ZSTD_update|ZSTD_insert"),
    ("zstd decompress", r"ZSTD_decompress|ZSTD_decode|HUF_decompress|HUF_.*[Dd]ecode|FSE_decompress|ZSTD_.*DCtx|ZSTD_exec|ZSTD_build.*DTable|ZSTD_copy|HUF_read"),
    ("bloom build", r"bloom::|BloomBuilder|insert_text|tokens?::|tokeniz"),
    ("blake3", r"blake3"),
    ("siphash / std hasher", r"sip::Hasher|DefaultHasher|RandomState|hash_one|SipHasher"),
    ("other hash maps", r"hashbrown|foldhash|ahash|BTreeMap|btree::"),
    ("allocator", r"_rjem_|je_arena|je_tcache|je_edata|je_extent|je_bin|rallocx|sdallocx|mallocx|malloc|free\b|realloc|RawVec|finish_grow|do_reserve|alloc::alloc|__rust_alloc|__rust_dealloc|__rdl_"),
    ("drop / dealloc glue", r"drop_glue|drop_in_place"),
    ("libc copies and string ops", r"libc\.so|memcpy|memmove|memset|memcmp|strlen"),
    ("utf8 validation", r"from_utf8|run_utf8_validation|str::validations"),
    ("otlp protobuf decode", r"prost::|opentelemetry_proto|ingest_decode|ChunkedBody"),
    ("otlp normalize", r"ravel_otlp|logs_normalize|label_projection"),
    ("rlog reader / decode", r"ravel_logseg::reader|rebuild_record|RowBlock|ravel_logseg::block::.*[Dd]ecod|rlog_codec::.*decode|decode_|ravel_logseg::gather|ranged::"),
    ("rlog writer / encode", r"ravel_logseg::writer|RlogWriter|BlockEncoder|rlog_codec|ravel_logseg::block|columnar_batch|string_shape|ravel_logseg::|ravel_codec::"),
    ("declared stats", r"DeclaredStatAccum|log_declared_stats|declared"),
    ("merge / compaction logic", r"ravel_maintain|rlog::|level1_worker|level2_worker|PartSink|PartBuilder|estimate_record"),
    ("ingest shard logic", r"ravel_ingest|log_shard|LogTenantBuf"),
    ("catalog / fold", r"ravel_catalog|fold::|ravel_commit"),
    ("sort", r"sort::|smallsort|quicksort|merge_sort|driftsort|ipnsort"),
    ("crc / checksum", r"crc32|crc32c|Crc"),
    ("tls / http / store client", r"rustls|ring::|aws_lc|hyper|h2::|reqwest|object_store|tonic|axum|tower|http::|aes|gcm|chacha|poly1305"),
    ("tokio runtime", r"tokio::|parking_lot|futex|mio::|std::sys::.*thread|crossbeam"),
    ("kernel", r"\[kernel|\[k\]"),
]


def main():
    ncpu = float(sys.argv[1]) if len(sys.argv) > 1 else 8.0
    lines = sys.stdin.read().splitlines()
    try:
        a = next(i for i, l in enumerate(lines) if l.startswith("== 2."))
    except StopIteration:
        sys.exit("perf-ledger: no section 2 in the log")
    b = next((i for i, l in enumerate(lines) if l.startswith("== 3.")), len(lines))
    rows = []
    for l in lines[a + 1:b]:
        m = re.match(r"\s*([0-9.]+)%\s+(\S+)\s+\[(.)\]\s+(.*)$", l)
        if m:
            rows.append((float(m.group(1)), m.group(2), m.group(3), m.group(4).strip()))
    listed = sum(r[0] for r in rows)
    tot = {}
    unmatched = []
    for pct, dso, kind, sym in rows:
        text = f"{dso} [{kind}] {sym}"
        for name, pat in CATS:
            if re.search(pat, text):
                tot[name] = tot.get(name, 0.0) + pct
                break
        else:
            unmatched.append((pct, text))
    idle = tot.get("idle", 0.0)
    busy = 100.0 - idle
    print(f"listed {listed:.1f}% of samples in {len(rows)} functions; below the cut-off: {100 - listed:.1f}%")
    print(f"busy {busy:.1f}% = {busy / 100 * ncpu:.2f} cores of {ncpu:g}")
    print(f"{'category':32s} {'% all':>7s} {'% busy':>7s} {'cores':>6s}")
    for name, pct in sorted(tot.items(), key=lambda kv: -kv[1]):
        if name == "idle":
            continue
        print(f"{name:32s} {pct:7.2f} {pct / busy * 100:7.1f} {pct / 100 * ncpu:6.2f}")
    um = sum(p for p, _ in unmatched)
    print(f"{'unmatched (listed)':32s} {um:7.2f} {um / busy * 100:7.1f} {um / 100 * ncpu:6.2f}")
    print(f"{'below cut-off (not listed)':32s} {100 - listed:7.2f} {(100 - listed) / busy * 100:7.1f} {(100 - listed) / 100 * ncpu:6.2f}")
    print("largest unmatched:")
    for pct, text in sorted(unmatched, reverse=True)[:15]:
        print(f"  {pct:5.2f}%  {text[:150]}")


main()
