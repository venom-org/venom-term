# Authoritative VT throughput

venomx's first raw-attach benchmark spent roughly a second of daemon CPU
on an 8 MiB transfer. The product polled pane titles by encoding a full VT
snapshot after every PTY read. That serializes retained history and formats
the screen even when the title is unchanged.

`Vt.title()` now reads the title metadata directly. Its slice is borrowed
until the next mutation. The product compares and copies it when publishing
a title change; it no longer parses an OSC from a screen replay.

The feed path hands text to libghostty-vt in large slices, so its bulk
ASCII and UTF-8 paths run. A run of text (anything but ESC, plus complete
SGR sequences) is one write. It ends early only where a cheap, vectorised
upper bound on the rows it can scroll would push the tracked row anchor
deeper into history than libghostty can trim. libghostty trims whole
pages, oldest first: one page each time a new page would pass the byte
limit, or, when no byte limit is set, past the line limit. So the anchor
survives as many new pages as fit under the byte limit plus the pages above
it, less one, at half a page's rows each; without a byte limit, the line
limit less its row within its page. The anchor is
then read once per bound or per feed, not once per row. Every other escape sequence is written
on its own and libghostty's parser (`vt_write_until`) finds where it ends, so
screen switches, resets and history erasure are still observed one by one,
and the count of bytes since ground stays exact. Host query colours are lent
only from an OSC start to the end of the feed. `src/vt/feed.zig` states the
bound and its invariant.

## Reproduce

Keep the release install separate from default Debug builds:

```sh
zig build -Dheadless=true -Doptimize=ReleaseFast --prefix zig-out/release
zig-out/release/bin/feed-bench 100 8388608 snapshot 30
zig-out/release/bin/feed-bench 100 8388608 title 30
zig-out/release/bin/feed-bench 284 8388608 snapshot 69
zig-out/release/bin/feed-bench 284 8388608 title 69
```

The benchmark generates 79 printable bytes plus CRLF per line, feeds 16 KiB
chunks, and polls the selected metadata after each feed. `none` measures
feeding alone. An optional final repeat count runs several passes through
the same terminal, useful for profiling steady-state behavior. There is no
socket, PTY, renderer or product callback.

## Measurements

2026-11-07; Ryzen 7 9800X3D, Linux 7.3.1, Zig 0.17.0, ReleaseFast;
8,388,608 bytes; three runs per configuration:

| Size | Snapshot polling | Direct title polling | Ratio of medians |
|---|---:|---:|---:|
| 100 × 30 | 235.0–249.0 ms | 17.64–18.28 ms | 13.2× |
| 284 × 69 | 332.7–337.4 ms | 36.13–37.85 ms | 9.0× |

Before the feed changes, the same 100 × 30 workload with direct title polling
needed 29.2 ms. The optimized feed/title path measures 18.1 ms, about 1.6×
faster. Product throughput also depends on ring copies, scheduling, transport,
tokenization and the host terminal; these numbers alone do not establish
venomx's 10% end-to-end budget for raw attach.

Two debugger samples of the ReleaseFast steady-state workload (100 passes,
interrupted after two seconds) landed in Ghostty's `printSliceStoreRun`,
called through `printSliceAscii`. These samples identify remaining backend
cell writing; they do not quantify its percentage of total time. Optimizing
or replacing the pinned Ghostty backend is outside this wrapper change.

## Large slices

2026-12-18; Ryzen 7 9800X3D, Linux 7.3.9, Zig 0.17.1, ReleaseFast, CPU
governor `powersave`; `feed-bench 200 16777216 none 50 1 <pattern>` (16 KiB
feeds, 200 × 50, default 10,000 lines of history); three runs each:

| Pattern | One write per row | Large slices |
|---|---:|---:|
| `ascii` (201 columns per line: every line wraps) | 303.6–313.6 MiB/s | 544.7–579.7 MiB/s |
| `sgr` (an SGR pair per word) | 180.1–182.0 MiB/s | 181.5–185.3 MiB/s |
| `crlf` (79 columns and CRLF) | 263.5–270.0 MiB/s | 444.9–462.3 MiB/s |
| `yes` (6-byte lines, LF only) | 21.0–21.2 MiB/s | 36.0–36.3 MiB/s |

Styled text is bound by libghostty's own style handling, not the wrapper.

## Correctness checks

Tests compare complete VT replays and row metadata with bytewise feeding
through pending wraps, CRLF, horizontal and vertical margins, disabled wrapping,
resets, one-row terminals and zero retained scrollback, and check that one
feed scrolling past the screen and the whole history keeps every retained
row's number, on both screens. Existing erasure,
pruning, Unicode, snapshot, callback and allocation-failure tests remain in
the suite. The title test covers empty state, OSC 0/2, split sequences,
Unicode and reset. No renderer, worker or idle polling was added.
