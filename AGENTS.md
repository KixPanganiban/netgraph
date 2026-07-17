# AGENTS.md

Zig 0.16 CLI. One binary, one source file (`src/main.zig`). Prefer the smallest change that still compiles and runs.

## Commands

| argv | behavior |
|---|---|
| (none) | HTTPS GET `https://www.google.com/`; append JSONL sample |
| `history` | 7-day samples/hour heatmap |
| `history --daily` | 13-week samples/day heatmap |
| `history --table` | dump `history.jsonl` |
| `stats` | latency + download_bps percentiles, last 30 days |

## Conventions

- Target Zig **0.16** Io/`std.process.Init` APIs — do not regress to 0.13/0.14 patterns.
- HTTP via `std.http.Client` only. No process spawn for probes.
- Latency = time to response head; download speed = decompressed body bytes / body transfer time.
- Fail loud. No silent fallbacks on network/parse/IO errors.
- Keep the surface area flat: no new modules/deps unless the change clearly needs them.
- `history.jsonl` is runtime state (cwd). Never commit it.

## Verify

```bash
zig build
./zig-out/bin/netgraph
./zig-out/bin/netgraph history
./zig-out/bin/netgraph history --daily
./zig-out/bin/netgraph history --table
./zig-out/bin/netgraph stats
```

Exercise the real network path before claiming a probe change works.
