# netgraph

CLI that probes `https://www.google.com/` over HTTPS and keeps a local sample history.

## Quick Start

Requires Zig 0.16+.

```bash
zig build
./zig-out/bin/netgraph              # probe; appends to history.jsonl
./zig-out/bin/netgraph --auto --freq 15m
./zig-out/bin/netgraph history      # hourly activity graph (last 7 days, local time)
./zig-out/bin/netgraph history --hourly
./zig-out/bin/netgraph history --hourly --days 5
./zig-out/bin/netgraph history --daily
./zig-out/bin/netgraph history --table
./zig-out/bin/netgraph stats        # mean/median/max/p90/p95 (last 30 days)
```

Samples land in `history.jsonl` (cwd) with UTC timestamps. Success lines: `ts`, `latency_ms` (TTFB), `download_bps`. Failure lines: `ts`, `err`, `attempt`. TUI output shows local time. The default probe retries up to 3 times with jittered backoff and logs each failed attempt.

## Development

```bash
zig build            # build → zig-out/bin/netgraph
zig build run -- history --table
```

Sources under `src/` (`main`, `probe`, `history`, `stats`, plus `history_store` / `tui` helpers). Uses `std.http.Client` (no curl). `history.jsonl` and build artifacts are gitignored.
