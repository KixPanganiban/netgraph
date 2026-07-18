# AGENTS.md

Zig 0.16 CLI. One binary; commands and shared helpers under `src/`. Prefer the smallest change that still compiles and runs.

## Layout

| file | role |
|---|---|
| `src/main.zig` | argv dispatch |
| `src/probe.zig` | default HTTPS probe command |
| `src/history.zig` | `history` command (hourly/daily/table) |
| `src/stats.zig` | `stats` command |
| `src/history_store.zig` | `history.jsonl` load/append + timestamp helpers |
| `src/tui.zig` | shared terminal printing (glyphs, formatting, metrics) |

## Commands

| argv | behavior |
|---|---|
| (none) | HTTPS GET `https://www.google.com/`; 3 tries w/ jittered backoff; append ok/fail JSONL samples |
| `--auto --freq <Ns|Nm|Nh>` | probe forever at the given interval; Ctrl+C to stop |
| `history` | 7-day samples/hour heatmap (local time) |
| `history --hourly` | 3-day samples/hour heatmap, every hour labeled (local time) |
| `history --hourly --days N` | same as `--hourly` over the last N days (N ≥ 1) |
| `history --daily` | 13-week samples/day heatmap (local time) |
| `history --table` | dump `history.jsonl` (local time) |
| `stats` | latency + download_bps percentiles, last 30 days |

## Conventions

- Always run `zig fmt` on changed Zig sources before every push. Formatting is mandatory; use `zig fmt --check .` to verify.
- Target Zig **0.16** Io/`std.process.Init` APIs — do not regress to 0.13/0.14 patterns.
- HTTP via `std.http.Client` only. No process spawn for probes.
- Latency = time to response head; download speed = decompressed body bytes / body transfer time.
- Probe retries: 3 attempts, full-jitter backoff (`random(0, 500ms * 2^(attempt-1))`) between failures; every failed attempt is appended to `history.jsonl` and printed; exit 1 if all fail.
- Fail loud. No silent fallbacks on network/parse/IO errors.
- Keep the surface area flat: no new modules/deps unless the change clearly needs them.
- TUI timestamps and heatmap buckets use local time; `history.jsonl` still stores UTC (`...Z`).
- `history.jsonl` is runtime state (cwd). Never commit it.

## Verify

```bash
zig fmt .
zig fmt --check .
zig build
./zig-out/bin/netgraph
./zig-out/bin/netgraph --auto --freq 15m
./zig-out/bin/netgraph history
./zig-out/bin/netgraph history --hourly
./zig-out/bin/netgraph history --hourly --days 5
./zig-out/bin/netgraph history --daily
./zig-out/bin/netgraph history --table
./zig-out/bin/netgraph stats
```

Exercise the real network path before claiming a probe change works.
