# venom-term API v0

Zig 0.17.1 (`.zigversion`). The pins in the README define the backend and snapshot versions.
Products import only venom-term modules and use Venom types. No Ghostty or
libvaxis handle, cell, event, or writer type is required by the public API.
The normal Zig standard-library allocator, I/O, and writer types are shared.

## Build and imports

```zig
const term = b.dependency("venom_term", .{ .target = target, .optimize = optimize });
app.addImport("venom-term", term.module("venom-term"));
```

The full module exports `Surface`, `Input`, `Host`, `Vt`, `VtView`, `widgets`,
`theme`, `chrome`, `pane_stream`, `Cell`, `Style`, `Color`, and `Region`. A
daemon requests only the headless module:

```zig
const term = b.dependency("venom_term", .{
    .target = target, .optimize = optimize, .headless = true,
});
daemon.addImport("vt", term.module("vt"));
```

`@import("vt").Vt` links the pinned Ghostty C library, with no libvaxis
import, renderer, TTY, or event loop. `zig build -Dheadless=true` builds the
Vt-only smoke binary. `zig build test` runs it and a separate dependent
package that explicitly checks the renderer module was not registered.

## Ownership and execution

`Vt.init(allocator, options)` allocates a terminal. Pair it with `deinit()`.
The allocator also backs Ghostty allocations through a private bridge, so
`std.testing.allocator` checks backend allocation lifetimes in unit tests.
Vt is an owning handle: do not independently deinitialize copies. Its private
implementation stays at a stable address; moving the handle is allowed.

Serialize **all** access to one Vt. It has no worker threads, timers, I/O,
TTY, or automatic scheduling. Separate Vts can run on separate threads.

Surface also owns its cells and renderer. Do not copy it or edit its fields
directly. `Surface.deinit(writer)` frees memory and writes libvaxis terminal
restoration when presentation has been used. Keep the output writer usable
until deinit. Flush the caller's writer as appropriate for the transport.

## Vt: headless terminal

Options select nonzero `cols`/`rows`, approximate `scrollback_lines`
(default 10,000), nonzero `continuation_bytes` (default 1 MiB), callbacks,
`replies` and `cell`. `scrollback_lines` is a floor: once output has filled
it, history holds at least that many rows, and up to about a tenth plus two
pages (a few hundred rows each) more, because Ghostty trims a whole page at a
time. The Vt trims by bytes: it sets a byte limit of enough whole pages for
the floor, counting on 90% of a plain page's rows per page (measured for the
current width and set again on `resize` and `restore`), so Ghostty reuses
the oldest page in place rather than erasing it and faulting in fresh memory
for the next. Plain text and colourful output keep the floor; pages crowded
with graphemes or hyperlinks hold fewer rows, and history then holds
proportionally less. The line limit Ghostty sees is the configured one plus
2^48, so it never trims, and carries the configured value in snapshots. Zero
keeps Ghostty's own minimum of up to one page. Grapheme clustering (DEC mode 2027) is on in a new Vt and after a
full reset (`grapheme_clustering_default`).

- `feed(bytes)` feeds arbitrary PTY chunks, including partial UTF-8 and
  escape sequences. Ghostty validates untrusted VT input.
- `resize(cols, rows)` changes dimensions; zero dimensions fail. An identical
  size is a no-op. Successful dimension changes start a new row epoch.
- `title()` returns the current OSC 0/2 title as a borrowed UTF-8 slice,
  valid until the next mutation of that Vt. It reads metadata directly;
  callers polling titles must not encode snapshots or inspect VT replay.
- `pwd()` returns the last working directory reported by OSC 7 (a raw
  `file://host/path` URI, percent-encoding kept), OSC 9;9 or OSC 1337
  CurrentDir (usually a bare path), stored as the program sent it and not
  decoded. Callers must handle both forms. It is borrowed until the next
  mutation of that Vt (feed, resize, reset), so copy it to keep it. It is null
  when unset or cleared by an empty OSC 7.
- `focusReports()` and `colorSchemeReports()` say whether the program turned
  on focus reports (DEC mode 1004) or colour scheme reports (DEC mode 2031).
  The host sends those reports (CSI I / CSI O, CSI ? 997 ; 1|2 n) itself; the
  modes survive a snapshot and restore.
- `size()` and `cursor()` return cell dimensions and cursor coordinates and
  visibility. Cursor coordinates are relative to the active area.
- `cursorShape()` returns the DECSCUSR shape the program asked for (`kind`
  `default`, `block`, `underline` or `bar`, and `blink`); `default` means
  leave the host's own cursor. It folds row damage like `changes()`.
- `syncOutput()` says whether the program is inside a synchronized-output
  frame (DEC mode 2026), so a renderer can keep the last picture until it ends.
- `setReplies(.{ .xtversion, .terminfo_name, .color_scheme })` sets what the
  terminal says about itself: the XTVERSION answer (at most 64 bytes; empty
  keeps libghostty's), the XTGETTCAP `TN` answer (the `TERM` the embedder
  sets; empty gives none) and the `CSI ? 996 n` answer (null ignores it). Like
  the query colours, replies are local and not kept in a snapshot.
- `setCellSize(.{ .width, .height })` sets one cell's size in pixels without
  changing the grid, for XTWINOPS and mode 2048 size reports; `cellSize()`
  reads it. Zero means unknown.
- `rows()` returns `{epoch, oldest, end, active}`. The retained interval is
  `[oldest,end)`; `active` is the absolute row of the active area's first row.
- `readCell(allocator, epoch, row, col)` returns a Cell with allocated UTF-8
  text. Free `cell.text` with that allocator. Width 2 is a wide glyph; width
  0 is its continuation. Combining characters remain in the grapheme. It
  never fails on what a pane wrote and never returns a control character: a
  control in a cell reads as a space, keeping its column, and a value UTF-8
  cannot encode reads as U+FFFD, the same as `exportRows`.
- `readCellBuf(&buf, epoch, row, col)` is readCell without allocating: the
  text borrows a caller `Vt.CellBuffer`. It returns null for a grapheme too
  long for the buffer; read that cell with readCell.
- `readLink(&buf, epoch, row, col)` returns a cell's OSC 8 hyperlink URI,
  borrowing a `Vt.LinkBuffer`; empty for no link, a URI longer than the
  buffer, or one holding a control character. `rowHasLinks(epoch, row)` says
  whether a row may hold links at all, so rows without them skip `readLink`.
- `changes()` returns `{generation, rows}`: for each active row, the
  generation in which it last changed. Rows that moved (scrolling) count as
  changed. It folds libghostty-vt's render-state row damage, creating that
  state on the first call, and consumes the terminal's dirty flags, so
  nothing else may. Any number of views can use it; generations are unique
  across all Vts.
- `exportRows(allocator, epoch, start, end)` exports physical rows in
  `[start,end)` as allocated UTF-8 with a newline after each row. Blank
  columns remain spaces, styles are omitted, and wide tails are skipped.
  Free the returned slice with the same allocator. It does not unwrap lines.
  It reads cells without allocating per cell, so bulk ranges are cheap.
- `screen()` returns `.primary` or `.alternate`: the screen whose rows
  `rows()` and `exportRows` address. The alternate screen (`?1049h`,
  `?1047h`, `?47h`) has no history, so `oldest == active` while it is active.

Absolute physical row addresses stay stable as old pages are pruned.
Pruned rows and wrong epochs return `StaleRows`, rather than substituting
new rows. Full reset, clearing retained history, switching primary/alternate
screens, and dimension changes start a new epoch. Edits that move the anchor
forward also invalidate the epoch conservatively. These are physical grid
addresses, not immutable logical-line identifiers. In-place text edits can
change content at an existing address.

`feed` batches printable ASCII at parser ground, bounded to one row's
width so the tracked anchor survives even a large input. Ground-state CRLF
pairs and non-wrapping printable CRLF lines are bounded row operations too;
horizontal margins disable the line optimization. Other controls, UTF-8,
and unfinished escape sequences are observed byte by byte. Reanchoring
after each chunk distinguishes pruning from history erasure, including
when one feed contains erasure and later output. Cell reads use Ghostty
grid references. Neither path should be polled on a frame timer; draw only
after changes. A future optimized render iterator can preserve the API.

### Images

A Vt can store the images programs send with the Kitty graphics protocol.
`Options.image_bytes` is how many bytes of pixels it keeps for each of the two
screens; the oldest images go first. Zero, the default, turns the protocol off.
`setImageLimit(bytes)` changes it later, and zero then deletes every image.

- Programs send pixels in the command itself, as RGB, RGBA or PNG. Files,
  temporary files and shared memory are refused with an error.
- A PNG is refused before memory for its pixels is allocated when it does not
  fit the limit or has a side over 10,000 pixels. Other data is bounded while
  it is read: a feed never allocates a byte buffer over one and a half times
  the limit, or 96 MiB if that is more.
- A Vt holds about 4,096 images and as many placements at most, whatever their
  size. A program that goes over loses all its images.
- `setImageReplies(false)` holds back the answers to graphics commands, the
  query included, while images are still stored. Use it while nothing can show
  them.
- Images need the pane's cell size (`Options.cell`, `setCellSize`): it decides
  how many cells one covers. Without it they cover none. A changed cell size
  starts no epoch.
- `imagePlacements(allocator, epoch, top)` returns the images in the rows from
  absolute row `top` on, as many rows as the screen has, in drawing order. Pass
  `rows().active` for the live view, an older row for a view scrolled back, or
  a later one for a view that shows only the lower part of the live view.
  A `Placement`'s `row` counts from `top` and is negative when the image starts
  above it. Placeholder cells that a program prints count as placements too,
  one for each run in a row, with `part` set: which cells of the image they are.
- `image(id)` returns the size, format and pixels of one image, borrowed until
  the Vt changes. Its `generation` changes with its pixels and is unique in the
  process, so it can name a copy kept elsewhere.
- `imageGeneration()` changes whenever the live view's placements may have.
- Animations show their current frame and do not play.

A snapshot carries the images, and `restore` keeps them and the limit. A
streamed one brings the pixels with the history chunks; until they arrive
`image` returns null and `imagePlacements` leaves the image out. Set
`DecoderOptions.image_bytes`, or `PaneStream.image_bytes`, to receive them.

### Snapshots

`snapshot(allocator)` returns an owning `{bytes, epoch, oldest,
continuation_bytes, image_bytes}` Snapshot.
Release it with `snapshot.deinit(allocator)`. `Vt.restore(allocator, snapshot,
callbacks)` creates an independent owning Vt and copies/decodes state. It
retains no reference to the Snapshot, so the Snapshot may be freed immediately.
A failed restore leaves the original Vt unchanged.

Snapshots preserve styles, screens, history, cursor, terminal modes, and an
unfinished parser continuation. Continuation tracking is enabled before the
first input. If a sequence exceeds the configured continuation limit,
encoding can fail; callers must retry at a later usable boundary.

The bytes are an opaque, **unstable**, pinned Ghostty snapshot format.
The epoch, oldest-row, continuation-limit and image-limit metadata must travel
alongside the bytes. Restore takes the cell size from the bytes. It retains continuation tracking and compresses decoded history.
For streaming to clients use the pane-stream API below. There is no persistent
on-disk format. Only restore snapshots from a trusted peer using the same pin.
Do not use this decoder as an unrestricted upload endpoint.

### Streaming snapshots

This is the API behind venomx's pane stream (`SNAPSHOT`, `READY`,
`SCROLLBACK`). venom-term is the only code that reads ghostty snapshot bytes;
products see byte chunks plus row labels.

**Format names.** `Vt.ghostty_format` is the snapshot format name, e.g.
`ghostty/1@0fa3d577a561`: the envelope version and the first 12 hex digits of
the ghostty commit of the pinned libghostty-vt release (`Vt.ghostty_pin`;
1.0.0 is tag `vt-1.0.0`, set as `ghostty_commit` in `build.zig`). Snapshot
bytes are not covered by libghostty-vt's 1.x C ABI promise, so the commit,
not the release version, names the format. It is
derived at build time, so bumping the pin renames the format and mixed
builds fall back to `Vt.vt_format` (`"vt"`). Offer the ghostty format only
when the names match exactly.

**Encode (server).** `vt.streamSnapshot(allocator)` returns an owning
`SnapshotStream`; release it with `deinit(allocator)`. It is taken at once
(call it between feeds, on the pane's thread) and does not change as the Vt
moves on.

- `prefix`: the opaque bytes up to and including ghostty's READY record.
  Send them as `SNAPSHOT` chunks split anywhere.
- `ready`: `{epoch, oldest, top, active, cols, rows}` for the `READY` frame.
  `top` is the absolute row of the first row in the prefix (the active area
  plus any history sharing its first page). History is `[oldest, top)`.
- `nextHistory(max_bytes)` returns the next `HistoryChunk` `{bytes, end_row,
  rows, last, on_screen}` or null after the last one. Chunks are split at record
  boundaries, newest first. Each covers absolute rows
  `[end_row - rows, end_row)`: the first has `end_row = top`, each next one
  `end_row` = previous `end_row - rows`. `bytes` borrows the stream. A chunk
  holds whole records up to `max_bytes`; one record larger than that comes
  alone, so `max_bytes` is a target, not a cap. The stream always ends with
  a `last` chunk (it carries FINISH and may have zero rows).
- Row counts come from each PAGE record's plain header without decoding
  cells, and only pages of the active screen count. With the alternate
  screen active, primary-screen history still flows (so the client can
  restore it) but carries 0 rows, and `top == oldest`.
- `streamSnapshot` returns `error.Unavailable` inside an escape sequence longer
  than `Options.continuation_bytes`, such as an image sent in one piece. Try
  again after more output.
- `on_screen` marks a chunk that holds only pixels of images on screen. These
  come first and never share a chunk with history: send them whatever history
  the client asked for. `later_images` on the stream says that pixels of other
  images follow, so a stream cut short loses more than rows.
- To honour `ATTACH.history`, call `limitHistory(allocator, max_rows,
  max_page_bytes)` before `nextHistory`, also for 0 rows. The stream then stops
  at the first page that would pass the limit, or that is too large to send,
  and ends with the pixels that the client still needs: of images on any row
  sent, and of images on no row, which a program may place later. Images only on
  rows left out are left out. Don't stop calling `nextHistory` early instead:
  pixels can come long after the rows that show them. The `last` chunk may be
  empty.
- If the epoch changes mid-backfill, stop and send `LAST|ABORTED`.

**Decode (emulating client).**

```zig
// No write_pty: an emulating client never answers terminal queries.
var dec = try Vt.Decoder.init(gpa, .{});
errdefer dec.deinit();
try dec.feedPrefix(snapshot_chunk);      // for each SNAPSHOT frame
var vt = try dec.ready(ready_frame);     // consumes dec; paint now
_ = try vt.feedHistory(scrollback_bytes); // for each SCROLLBACK frame
```

`Decoder.ready(meta)` checks that the prefix ends exactly at READY and
matches `meta`, then returns a live Vt whose `rows()` is
`{epoch, oldest = top, end, active}`. On success the decoder belongs to the
Vt; on failure the caller still owns it and must `deinit()` it.
`feed()` and `resize()` work between history chunks.

`vt.feedHistory(bytes)` returns the rows it added above the screen;
`rows().oldest` drops by the same amount, so the rows sit exactly at their
chunk labels. ghostty peeks at the record after a page before applying it,
so the final page of a chunk is applied when the next chunk arrives. After
the `last` chunk every row is applied, `rows()` equals the server's at
snapshot time (plus live output), and `historyPending()` is false. After an
epoch change, such as a resize, `feedHistory` returns `StaleRows` and stops.
In that case the rows already restored stay. On `LAST` call
`finishHistory()`: when the sender stopped before the snapshot's end, it applies
the final page and returns its rows. `abandonHistory()` stops on `ABORTED`.
`Vt.deinit` frees any pending decoder.

**`vt` replay (raw clients, pin mismatch).** `vt.vtSnapshot(allocator,
.{ .history = n })` returns an owning `VtReplay` `{bytes, unfinished,
history_rows}`. Write `bytes` to a freshly reset terminal of the pane's
size. It restores:

- the screen text with styles, wide characters, graphemes and OSC 8 links;
- the OSC 133 prompt rows (A at the start of each prompt row, `k=c` for a
  continuation, C after it), so `rowPrompt` on the replayed terminal agrees
  with the source; it is per row, not per cell;
- up to `n` primary history rows written first, oldest first, so they
  scroll into the host's scrollback;
- with the alternate screen active, the primary screen first and then
  `?1049h` and the alternate screen;
- cursor position, visibility, pending wrap and DECSCUSR shape, and the
  saved cursor (primary screen only);
- modes, including mouse, bracketed paste, focus and synchronized output;
- kitty keyboard flags and modifyOtherKeys;
- scrolling region, the title (OSC 2) and cwd (OSC 7);
- tab stops, OSC 4 palette entries and OSC 10/11/12 colours, but only the ones
  the program changed. A raw client forwards `bytes` to the user's terminal,
  which keeps its own values for everything else.

Kitty graphics are omitted.

`unfinished` is the number of input bytes since the parser was last at
ground (an incomplete escape sequence or UTF-8 character). The replay shows
the state before those bytes, so label it with pane offset
`current - unfinished` and start the first `PTY` frame there. One
known gap: a C0 control inside an unfinished sequence has already run, and
it runs again when those bytes are replayed. To keep this count, `feed()`
asks ghostty whether it is at ground after any byte that is not printable
ASCII at ground.

### Literal plain text

For durable archives, `Vt.PlainText` holds literal cell text: `cols`, `rows`,
`history` (oldest first) and `screen` (exactly `rows` rows). Each string is
one physical row of UTF-8 cell text, with no styles, controls, CR/LF or
width-zero continuation cells, rendered like `pane.capture` (blank cells and
tab stops are spaces). It is format-independent: no ghostty snapshot bytes.
`exportPlain` and `exportRows` never fail on what a pane wrote: the emulator
stores a DEL from the PTY in a cell, and a control character in a cell renders
as a space, keeping its column. A cell value UTF-8 cannot encode renders as
U+FFFD.

`vt.exportPlain(allocator, .{ .max_rows, .max_bytes })` exports the primary
screen and its history. While a full-screen program has the alternate screen
active, that screen is skipped and the primary screen underneath (with the
shell's history) is exported from a scratch copy; the live Vt is not
changed. Restore hydrates the primary screen, and the alternate screen is
transient program UI. Rows and bytes count screen and history together;
history is clipped by dropping its oldest rows first. It returns null (text
omitted) when a limit is zero or the screen alone does not fit. Free the
result with `deinit(allocator)`.

A row of printable ASCII costs about 0.3 µs to export and other text about
2 µs, or about 16 µs when clusters such as ZWJ emoji make its width hard to
guess. A row holding a DEL is read cell by cell at about 55 µs for 200 columns.
See [exportPlain cost](plain-export-cost.md) and [non-ASCII rows](plain-export-non-ascii.md).

`Vt.fromPlainReport(allocator, text, options)` returns `vt`, a fresh reset Vt of that
size with the rows as literal cells: default styles, primary screen, cursor
home, autowrap on, row epoch 1 with `oldest = 0`. Before allocating anything
it rejects (`InvalidValue`) invalid UTF-8, any C0, DEL or C1 character (so
ESC, CR, LF and TAB too), a wrong screen row count, and inputs over
`max_rows`/`max_bytes` (capped at `plain_max_rows` = 100000 and
`plain_max_bytes` = 16 MiB) or with more history than `scrollback_lines`.
The wrapper then writes only the re-encoded printable characters, plus its
own line moves with autowrap off, so saved text cannot form an escape
sequence, query reply or OSC observation. Each row must read back
identically; a row too wide for `cols` or starting with a combining mark is
rejected. `options.callbacks` is installed only after hydration succeeds.
`cut_rows` counts the rows kept cut at the last column because no single
layout rebuilt them (zero for text from a pane that never switched mode 2027
midway through a row).
A failure frees everything. Streaming snapshots, history backfill and `vt`
replay of a hydrated Vt work as for any other Vt.


### Callbacks

`Options.callbacks` (or the callbacks passed to restore) contains a context
pointer and optional functions. Callbacks run synchronously during feed.
All strings are borrowed only for the callback duration; copy to retain.
Callbacks must not reenter any API on the same Vt.

- `write_pty(context, bytes)` carries terminal query replies in stream order.
  Wire this to the pane's serialized PTY writer so terminal queries work.
  Without an image limit (see [Images](#images)) a graphics query gets no
  reply: a program that sends it with DA1 sees only the DA1 reply and knows
  images are unsupported.
- `program_status(context, report)` receives validated OSC 7501 observations:
  state, kind, optional progress, id, app, title, message. `failed` represents
  the protocol's `error` state; `clear` requests record removal.
- `semantic_prompt(context, event)` receives OSC 133 prompt/input/output/end
  steps, prompt kind, optional exit code, decoded command and error message.
- `rowPrompt(epoch, row)` returns `none`, `start` (an OSC 133 A row) or
  `continuation` for any absolute row in `rows()`, scrollback included.
  `prevPromptRow(epoch, row)` / `nextPromptRow(epoch, row)` return the nearest
  `start` row strictly above / below `row`, or null. A client `Vt` built from a
  `ghostty/1` snapshot plus history, or from a `vt` replay, flags the same rows
  as the source. Each call walks to its row, so scanning a long
  history is linear per call.
- `bell(context)` fires once per BEL (0x07) in program output. A BEL that
  terminates an OSC or DCS string is not a bell. Plain-text hydration and
  snapshot restore never ring it.
- `notification(context, n)` receives an OSC 9 (`ESC ] 9 ; body`) or OSC 777
  (`ESC ] 777 ; notify ; title ; body`) desktop notification: `title` (empty
  for OSC 9) and `body`. OSC 9;4 is a progress report and does not fire it.
  Plain-text hydration and snapshot restore never fire it.
- `clipboard_write(context, .{ selection, data })` receives a clipboard
  write: OSC 52 (`selection` from its letter: `c`, `p` or `s`; `data`
  base64-decoded, empty to clear), OSC 1337 Copy, or the text of an OSC 5522
  write. Only with it set does the DA1 reply claim OSC 52 (`?62;22;52c`,
  else `?62;22c`).
- `clipboard_read(context, .{ selection })` reports an OSC 52 read (`?`).
  The Vt never answers it; the embedder may answer later through the PTY.
  Without it a read is ignored. OSC 5522 reads are refused.

Malformed supported sequences do not produce reports. Observations grant no
capability and never invoke a verb. The product owns record lifetime, event
conversion, grants, and JSON escaping. Snapshot restore and `vt` replay never
fire the clipboard callbacks. Restoring a snapshot installs the supplied local
callbacks; it does not replay historical OSC observations.

## Surface: cells and writer presentation

`Surface.init(allocator, width, height)` creates an owned cell grid.
`put(x,y,cell)` copies text and link; `get(x,y)` borrows a cell until
mutation/deinit. `Cell` has text, width, Style and `link` (an OSC 8 URI, empty
for none). `Color` is default, palette index, or RGB.
Style supports foreground/background/underline colors, underline variants,
bold, dim, italic, blink, reverse, invisible and strikethrough.

`Region` is `{x,y,width,height}` in cells. `clear(region,style)` clips to the
surface. `text(region,value,style)` draws a single UTF-8 line by grapheme,
clips whole glyphs at the right edge, and owns its bytes. It does not wrap.
The low-level put API expects one grapheme per cell and consistent widths:
a wide head must have a following width-0 tail. Use text or VtView for
automatic placement. Regions can be used directly for pane composition;
`widgets` draws boxes, lists and inputs into them.

Cell content never fails a draw. In `put`, text that is not valid UTF-8 or
holds CR, LF or ESC becomes U+FFFD (keeping its width), a cell wider than 2
becomes U+FFFD of width 1, and a link holding a control character is dropped.
In `text`, ill-formed UTF-8 becomes U+FFFD, and a grapheme holding CR, LF or
ESC, or wider than 2, becomes U+FFFD of width 1. A cell read with `get` can be
restyled and put back.

`resize` preserves the overlapping rectangle and damages the full new grid.
`damage` is the union of changed cells, or null. `setCursor(?{x,y,shape})`
selects the visible cursor and its DECSCUSR shape (default: the host's own);
null hides it. A cursor change damages no cells but still
makes the next present run. Only the client decides which pane owns the
terminal cursor.

`present(io, environment_map, writer)` lazily creates the private libvaxis
renderer and writes a diff to any `*std.Io.Writer`. It never opens `/dev/tty`.
An unchanged surface skips rendering entirely and emits zero bytes. Only
the damaged rectangle is rewritten into the renderer, so a one-cell change
costs one cell. Damage is cleared after successful presentation. The renderer emits synchronized
output framing. Use one Surface per client terminal and compose all pane
regions into it. `setDepth(mode)` (default `truecolor`) names the colour
depth of the terminal: present downsamples colours it cannot show (see
`theme.Mode.downsample`) and leaves the stored cells as drawn.
`setDefaults(.{ .fg, .bg })` gives the colours that cells with a `.default`
fg or bg present as, so a product can own its ground; set both. Stored cells
keep `.default`, and the default `.default` leaves the terminal's own colours
(a transparent ground). Present writes cell links as OSC 8. The caller owns
raw mode, alternate screen, capability negotiation, input buffering, resize
events, and transport lifecycle.

### Images on a surface

`setImages(true)` lets a `VtView` draw its Vt's images. It is off at first:
turn it on only for a terminal that has the Kitty graphics protocol with
Unicode placeholders (kitty and Ghostty have them, WezTerm does not). The
surface does not ask the terminal. With a depth below `truecolor` no image is
drawn either, because a cell's colour says which image it shows. Then the text
under the image shows.

- The next `present` sends an image's pixels, once, and the cells it covers
  become cells like any other: what is drawn over them hides the image there,
  and a moved or scrolled view sends no pixels again.
- `Cell.image` marks such a cell. Its text reads as a space. Restyling the
  cell (`get`, change `style`, `put`) leaves the image as it is.
- The image keeps its aspect ratio and is centred in its cells. An image over
  297 cells wide or high is drawn smaller, to fit in that many.
- Text shows over an image with a negative z-index; other images cover it.
  Where images overlap, a cell shows the topmost one only.
- An image out of view stays on the terminal, so it comes back without being
  sent. `releaseImages(vts)` has the next present delete those that no Vt of
  the list holds; call it after drawing. At most 256 MiB of pixels are on the
  terminal at a time, and 4,096 images, where each crop counts as one: images out of
  view make room, and one that still does not fit is not drawn.
- `forgetImages()` says that the terminal may have lost its images, and
  `deleteImages(writer)` deletes them before another program gets the
  terminal. After either, draw every view again before `present`: the pixels
  come from the Vt, and until then the cells are blank. `Host` calls these
  itself around a suspend and a `run`. `deinit` deletes what was sent.
- The surface picks the ids on the terminal, so images of two Vts never meet.
  A placeholder that a program prints itself never reaches the terminal as
  such; it shows the program's own image.

## Input: normalized events

An `Input = .{}` parses caller-buffered bytes. `parse(bytes)` returns
`{consumed,event}`. Keep any unconsumed suffix and append more bytes. Empty
or incomplete input consumes zero bytes. Invalid UTF-8 can return an error;
the caller must discard invalid input to make progress. A lone ESC emits
immediately: apply the terminal's ESC timeout before parsing it if needed.

Key text borrows the caller's input or private parser scratch until the next
parse. Key fields include codepoint, optional text/shifted/base-layout
codepoints, modifiers, and press/release. Named navigation/F1–F12 keys have
Venom-owned values in `Input.NamedKey`; compare using `@backingInt`.
The pinned backend cannot distinguish repeat from press. Other backend
function keys are outside v0's named-key set.

Mouse events contain zero-based cell coordinates, action, button, and
modifiers. Focus, mouse leave, bracketed paste boundaries, and in-band resize
are normalized too. Capability reports are consumed internally. OSC clipboard
paste is ignored; callers own bracketed-paste text assembly.

Call `beginProbe()` before sending startup probes; the DA1 reply ends probing,
or call `endProbe()` explicitly on timeout. During this interval unmodified
F3 presses are discarded to filter the CPR ambiguity found in the
[libvaxis spike](spikes/libvaxis.md). Real F3 presses in the probe window can
also be discarded. Afterwards F3 works.

## Host: a small full-screen program's terminal

`Host.init(gpa, io, env, options)` takes over the terminal on stdin and
stdout (or `options.input` and `options.output`): raw mode, the alternate
screen, Kitty keyboard flags (`kitty_flags`, default 1, disambiguate), and
optionally SGR mouse reports, bracketed paste and focus events. Draw into
`host.surface` and call `present()`. `next(timeout_ms)` waits for an event:
`key`, `mouse`, `mouse_leave`, `focus`, paste markers, `resize` (the surface
is already resized) or `quit` (with its cause: `terminate`, `hangup`,
`interrupt` or `closed`), and returns null on timeout.
`nextWith(timeout_ms, fds)` also wakes for input on up to `max_wake` (6) other
descriptors, such as a server connection, and returns `ready` with the
descriptor after the terminal's own events; one at end of file stays ready, so
stop passing it. Key text is borrowed until
the next call. SIGTERM, SIGHUP and SIGINT, and end of input, arrive as
`quit`; return and let `deinit()` put back the modes and termios. Ctrl+Z
(unless `suspend_key = false`) and SIGTSTP put the terminal back and stop the
job; once continued, `next` takes the terminal again and returns `continued`
(or `resize`), and the next `present` repaints everything. Without Kitty
flags a lone Esc waits `escape_ms` (default 50) for the rest of a sequence
split across reads before it counts as the Escape key. A panic restores the
terminal when the program's root file has `pub const panic = term.Host.panic;`
(a custom handler can call `Host.restoreTerminal()`). One Host may be active
per process: it owns the handlers for those signals, SIGCONT and SIGWINCH
while it lives. It connects to nothing. `Host.rawMode(termios)` returns the
raw-mode settings it uses (as `cfmakeraw` makes them), for a program that
drives its terminal without a Host. Call a Host from one thread only.

**Another program on the terminal.** `run(.{ .argv = &.{ "vim", path } })`
gives the whole terminal to another full-screen program and returns once it has
started, or with the reason why it cannot (`error.FileNotFound` when there is no
such program; the Host then has the terminal back). `argv` is started without a
shell; `cwd` and `env` are optional. Go on calling `next` or `nextWith`: they
still wait, time out and return `ready` and `quit`, but the Host reads no input,
and `present` writes nothing. When the program has ended, whatever way it did,
`next` returns `ended` with its `std.process.Child.Term`:

```zig
host.run(.{ .argv = &.{ "vim", path } }) catch |err| return report(err);
// ... in the event loop, which goes on meanwhile:
.ended => |how| if (how.success()) try readBack(path),
```

By then the Host has turned off what the program may have left on, has its own
modes again and `surface` has the terminal's size. A `resize` event follows if
that changed, and the next `present` repaints everything. Input that was read
before `run` but not yet returned is dropped, because it was typed for the
program, and so is input that the program left unread. The program belongs to the same job, so Ctrl+Z in it stops both and the
shell continues both, whatever `suspend_key` says. While it runs, SIGINT and
SIGQUIT are for the program alone and the Host has the handler for SIGCHLD.
`deinit()` and the panic hook end a program that still has the terminal (SIGTERM,
and SIGKILL after a second), then restore the terminal. A shell or other job that
the program leaves behind in the terminal's foreground is ended as well (SIGHUP,
then SIGKILL), so `next` can take up to two seconds to return `ended` then. When
the terminal closes while the program has it, a `quit` follows `ended`, unless
`next` returned it before.

**The clipboard.** `copy(data)` writes the host terminal's clipboard with OSC 52,
which works over SSH too. The data is sent as base64, so any bytes are safe. It
writes nothing and fails with `error.ClipboardTooLarge` above `clipboard_max`
bytes (default 100,000; many terminals silently drop more), with
`error.ClipboardUnsupported` when `host.clipboard` is `no`, and with
`error.TerminalLent` while another program has the terminal. `clipboard` is `no`
on the Linux console, a `dumb` terminal and Apple's Terminal; `yes` when the
terminal said so (see below); otherwise `unknown`: many terminals that take a
write do not say so, and none confirms one. In tmux the write is sent both plain
and in tmux's wrapper, since either may be the one that is allowed; tmux passes
on neither unless `set-clipboard` or `allow-passthrough` is `on`.

**What the keyboard can do.** With `probe = true` the Host asks the terminal when
it starts, and `next` returns `probed` once it has answered. Then
`host.keyboard` is `kitty` when all of `kitty_flags` are active, or `legacy`:
there Ctrl+Enter is the same byte as Enter, and Ctrl+H the same as Backspace, so
offer other keys. Until then, and without `probe`, it is `unknown`. The same
answer can turn `host.clipboard` into `yes`.

`zig build example-host` runs the smallest program on it
([examples/host.zig](../examples/host.zig)); `zig build test-host` drives
that program, and one that hands over the terminal, on a pty.

## VtView: per-client viewport

A `VtView = .{}` follows the active area's top row. `scrollTo(vt,absolute_row)`
sets a fixed top row in that terminal's current epoch; `follow()` resumes
following. `draw(vt,surface,region)` copies visible cells, styles and OSC 8
links into the region, clearing uncovered cells and clipping incomplete wide
glyphs.
`drawChanged(vt,surface,region)` is the incremental form: when the
view's previous draw followed the active area of the same Vt, epoch, size,
region and palette, it rewrites only the rows `Vt.changes()` reports changed since;
otherwise it draws in full. The caller guarantees the region on the surface
still holds that previous draw (nothing was drawn over it since).
Both `draw` and `drawChanged` call `Vt.changes()`, so nothing else may
consume libghostty-vt's dirty flags (for example its render state) on a Vt
that a VtView draws.

Two clients can draw the same Vt with independent scroll positions. Drawing
never changes Ghostty's shared viewport or dimensions. Epoch changes or
pruning past a fixed top row resume follow mode. The product owns selection,
scroll gestures, pane geometry, cursor mapping, and resize authority.

### Host color query defaults

`Vt.setQueryColors(.{ .fg = ?[3]u8, .bg = ?[3]u8, .cursor = ?[3]u8, .palette = ?[16][3]u8 })`
sets local host RGB defaults for OSC 10/11/12 and OSC 4 query replies. Null
components use the terminal's own defaults, except `palette`: without it,
OSC 4 and OSC 21 queries for ANSI 0 to 15 go unanswered unless the program set that
entry itself, and 16 to 255 answer the xterm defaults. Program-set OSC
colors take precedence; OSC 110/111/112 and 104 resets return queries to the
host defaults. `VtView.palette` paints cells in ANSI 0 to 15 from the same
16 colours instead of passing the index to the host. The values are
copied, so the caller retains no storage or callback lifetime obligation.
Serialize this call with other Vt access. It emits nothing.

Host defaults are installed only during `feed` and restored before it
returns. They do not recolor cells or alter snapshots or VT replay output.
Application OSC overrides remain terminal state and are serialized normally.
Query defaults are local policy and are not restored from a snapshot; set
them separately on a restored terminal if needed. Clients without a
`write_pty` callback still produce no replies.

## Pane-stream client

`pane_stream.PaneStream` is the client side of a venomx pane stream: the
handshake, snapshot decoding, `PTY` contiguity, resync, resume, backfill and
its recovery, and the size and input rules. It owns the pane's `Vt`, and a
program that shows a pane draws that `Vt`. It uses only the `vt` module, so a
headless program can have it too:

```zig
const term = b.dependency("venom_term", .{ .target = target, .optimize = optimize });
app.addImport("pane_stream", term.module("pane_stream")); // or term.pane_stream
```

Take `vt` and `pane_stream` from the same `b.dependency` result, or `Vt` is two
different types.

**No transport.** It never touches a socket. Give every S→C frame of the stream
to `handle(kind, payload)`, and send what collects in `outbox`:

```zig
var s = try PaneStream.init(gpa, "p3", stream_id, .{ .cols = 80, .rows = 24 }, history);
defer s.deinit();
try s.attach(null);
// for each frame received on stream_id:
s.handle(frame.kind, frame.payload) catch |err| switch (err) {
    error.OutOfMemory => return err,
    else => try s.requestResync(.decode), // or end the stream
};
// after each batch, once the connection can take more:
try s.flush(conn, sendFrame); // fn (@TypeOf(conn), u32, pane_stream.Out) anyerror!void
try s.recoverBackfill(now_ms);
if (s.generation != drawn) redraw(s.vt); // null until the first READY
```

`flush` removes each frame before freeing it, so if `send` fails the stream
still owns exactly the frames not yet sent. `Kind` holds the frame numbers
(`Kind.err` and `Kind.close` are the wire protocol's core frames), and `capability` is
the `HELLO` capability string, `venomx.pane_stream`. The caller checks that it
was negotiated and picks the odd stream IDs.

**Calls.**

- `attach(resume)`, `reattach(new_id)`: `reattach` is for a new connection. It
  drops the unsent frames and asks to resume when the stream was live, keeping
  the `Vt`. The server's answer decides: `resumed: true` continues, and
  `resumed: false` is a normal snapshot.
- `input(bytes)`: queues `INPUT`, already encoded (see
  [Pane input encoding](#pane-input-encoding)). It is dropped unless
  `writer` is true and the stream is past `ATTACHED`.
- `viewport(size)`: queues `RESIZE` for a writer whose viewport changed. A
  viewport that changes during the handshake is reported after `ATTACHED`.
- `setColors(colors)`: the colours this client paints the pane in (`fg`, `bg`,
  `cursor`, an optional 16-entry `palette`; null members are unknown). `ATTACH`
  carries them as `colors`, each colour `#rrggbb`. A writer sends a change in
  `RESIZE` (with its current size, and `colors: {}` once none are known); it
  needs no resync.
- `image_bytes`: the image limit of the Vts it builds from snapshots.
- `setImages(on)`: whether the host terminal shows images, sent as
  `ATTACH.images`. A writer sends a change in `RESIZE`, with no resync.
- `pane_cell`: the pane's cell size, from the server's `RESIZE`. The stream
  gives it to the Vt, which needs it to place images.
- `setCell(size)`: the host's cell size in pixels, sent as `ATTACH.cell`; null
  or a zero dimension is unknown. A writer sends a change with a `RESYNC`.
- `requestResync(cause)`: asks for a fresh snapshot. The screen stays until the
  next `READY`, and a second request while one is out does nothing.
- `recoverBackfill(now_ms)`: call it once per transport turn. After history was
  lost it sends one `RESYNC` with `claim: false`, once the epoch and both sizes
  have held still for `backfill_settle_ms`. With `image_bytes` set, a backfill
  that stopped early counts as lost images too, even without history. On the
  alternate screen it asks only for images, and only when that costs the client
  no history it already has.
  `recoveryDeadline()` says when it must run next.
- `pendingRows()`: the rows `[low, high)` still expected as `SCROLLBACK`, to
  draw as loading.
- `detach()`: queues `CLOSE` and closes locally, with `closed` = `"detached"`.

**State to read.** `phase`, `vt`, `writer`, `pane_size`, `backfill`, `exit`,
`closed` (the `CLOSE` reason or the `ERROR` code), `offset`, `resyncs`,
`last_resync`, `recovering` and `generation`. The fields `history`, `claim`,
`formats`, `mode` and `passthrough` are set before `attach`.

**Raw passthrough.** A single-pane client can make the host terminal the
emulator: set `mode = .raw`, `formats = &.{.vt}` and a `Passthrough`
before `attach`. The stream then calls `begin` before each snapshot replay and
`feed(bytes, clipboard)` for replay and `PTY` bytes, and it creates no `Vt`. The
required output filter is the caller's, behind `feed`, as are host modes and
restoring the terminal on exit. If the pane's size and the viewport differ, the
stream falls back to emulating on a `vt` snapshot; `mode` tells you when
it has. An emulating stream never calls a `Passthrough`, and a raw stream
without one fails with `error.NoPassthrough`.

## Widgets v0

`term.widgets` holds the building blocks for product TUIs (venom, later
venom-desk), so products never draw with libvaxis themselves. Every widget
draws into a `Surface` region and takes `Input.Key`s (and, where it makes
sense, `Input.Mouse` events); none touches a TTY, so
tests render into a Surface and read cells back (`widgets.testing.rowText`).
Widgets keep only view state (cursor, scroll); the caller owns the data.

| Piece | What it does |
|---|---|
| `Theme`, `Role` | Styles by role (`normal`, `secondary`, `muted`, `faint`, `accent`, `ok`, `warn`, `err`, `info`, `border`, `border_focus`, `title`, `title_focus`, `selection`). Build one with `theme.Chrome.widgets()` (see [Theme](#theme)); `Theme.default` is `trve` with its `accent` as the signal, ANSI 16, so the terminal or venomx theme picks the colours. Products may replace any field. |
| `layout` | `split(region, .horizontal \| .vertical, constraints, out)` with `fixed`, `percent` and weighted `fill` parts; `splitN`, `sideBySide`, `stacked`, `inset`; `hit(region, x, y)` maps a screen cell, such as a mouse position, into a region. |
| `box.draw` | `none`, `single`, `rounded`, `heavy` borders (the shared chrome border styles), a title, a right-aligned badge, focus and role override; returns the inner region. |
| `text` | `Span` (text + role + optional style), grapheme widths, `fitPrefix` (the longest prefix that fits a number of columns, cut between graphemes), `wrap` (word wrap across spans; hard newlines; long words split by grapheme), `drawSpans`/`drawText` with ellipsis, overlay and fill. |
| `GroupedList` | Groups with fold state and one- or two-line items (glyph + role, title, right meta, detail line; bold for unread), as the venom agent list shows them. Keys: ↑↓ j k, Home/End, PgUp/PgDn, Enter/Space, ← → h l. `handleKey` returns `moved`, `toggled` or `activated`. `handleMouse`: the wheel moves the cursor, a click selects a row, clicking the selected item again activates it, and clicking a header folds it. `entryAt(groups, row)` maps a row to an entry. |
| `list.scrollTop` | For a product's own scrolling list: `scrollTop(Scroll{top, selected, first, count, room}, context, lines)` returns the first row to draw, moved from `top` as little as it takes so the selected row shows whole (`first` scrolls up to a header above it). Row `i` takes `lines(context, i)` lines; `oneLine` for one-line rows. |
| `TextInput` | Single- or multi-line, grapheme-aware editing, readline keys, history with draft restore, prompt and placeholder, horizontal or vertical scroll, terminal cursor placement. `handleKey` returns `edited`, `moved` or `submit`; `submit()` returns the text and records history. `replace(from, to, bytes)` swaps a byte range and puts the cursor after it. |
| `CompletionDropdown` | A list of candidates under a single-line `TextInput` (above it when there is no room below), the typed part highlighted, at most `max_rows` rows, scrolled to the selection. Generic over a `completion.Source`, which turns the input's text and cursor into candidates and the byte span they replace. It doesn't own the input: route each key to `handleKey(&input, key)` first, then to the input; call `refresh(&input)` after the input reports `edited` (typing refilters and reopens the list) and `close()` after `moved`. While open: ↑↓ and Ctrl-P/N move, Tab completes the candidates' common prefix or accepts the selection (and refreshes, so the next level shows), Esc closes the list but not the form. While closed every key is the caller's, so Tab still moves focus. `handleKey` returns `moved`, `edited` or `closed`; `accept(&input)` takes the selection, for a form that wants Enter to. Draw it last, with the input's region. |
| `PathSource` | A completion source for paths: directories only by default, directories and files with `.kind = .all`. `~` and `~/` expand against `home`, the entries in the typed parent whose names start with the typed tail are listed (dot entries only when the tail starts with `.`), sorted by name and capped at `limit`. A directory ends in `/`, so accepting it lists the next level; a file has no suffix and is no longer offered once its whole name is typed. Relative paths resolve against `cwd` when set. A missing or unreadable parent gives no candidates, never an error. The filesystem sits behind `path_source.Fs`: `path_source.Disk{ .io = io }` reads the real one (a symlink counts as what it points at; a broken one is left out), and `testing.FakeTree` is a fake tree for tests (`children` are its directories, `files` its files). |
| `FocusRing`, `keys` | Tab/Shift-Tab focus between widgets, `handleMouse(mouse, regions)` for click-to-focus (it returns the index hit), and key matchers (`pressed`, `named`, `namedAny`, `char`, `ctrl`, `alt`; releases never match). Widgets return null for keys they don't use, so a product routes: focused widget first, then its own bindings, then the ring. |

Mouse handlers hit-test against the region of the widget's last draw (`area`),
so draw before routing events, and they ignore events outside it. A product can
offer every event to each widget, or route by `layout.hit(region, x, y)`.

`TextInput.init(gpa, opts)` pairs with `deinit()`, and so does
`CompletionDropdown.init(gpa, source, opts)`:

```zig
var disk: widgets.path_source.Disk = .{ .io = io };
var paths: widgets.PathSource = .{ .fs = disk.fs(), .opts = .{ .home = home } };
// A file field would list files too: `.opts = .{ .home = home, .kind = .all }`.
var cwd_line = widgets.TextInput.init(gpa, .{});
var dropdown = widgets.CompletionDropdown.init(gpa, paths.source(), .{});
// On a key:
if (try dropdown.handleKey(&cwd_line, key) == null) {
    if (try cwd_line.handleKey(key)) |action| switch (action) {
        .edited => try dropdown.refresh(&cwd_line),
        .moved => dropdown.close(),
        .submit => {},
    };
}
// On a frame, after the rest of the form:
try dropdown.draw(&surface, cwd_region, &theme);
```

## Chrome: shared presentation-client logic

`chrome` is what every venomx presentation client (`venomx attach`,
venom-desk) runs the same way: pane tags and `when` matching, key tables
and the leader state machine, the status-line layout, and the environment
of `exec` binding children. It is pure and
headless (no daemon calls, no TTY, no renderer), so it is a separate module
that also builds with `-Dheadless=true`, and `venom-term` re-exports it as
`term.chrome`:

```zig
const term = b.dependency("venom_term", .{
    .target = target, .optimize = optimize, .headless = true,
});
client.addImport("term_chrome", term.module("chrome"));
```

| Piece | What it does |
|---|---|
| `tags` | `Tag`, the owned sorted `Tags` map (`put`, `get`, `remove`, `clone`, `same`, `matches(when)`, `fromValue` for both wire shapes), `validKey`, `validValue`, `validText`, `max_tags`. |
| `keys` chords | `Chord`, `parseChord` (Kitty names: `ctrl+space`, `alt+shift+left`, `%`, `ctrl++`), `fromKey(cp, mods, shifted, text)` (a host key's chord, legacy and Kitty input compared equal; `Input.parse` has already made ESC ^A Ctrl+Alt+`a`), `formatChord`/`chordText`, `Sequence`/`parseSequence` (1–4 keys), `legacyDeliverable` (true for a Ctrl chord exactly when `fromKey` gets it back from its bytes, so not `ctrl+h`, `ctrl+i`, `ctrl+m`, `ctrl+[`, `ctrl+?`), `legacyByte`. Named keys use `Input.NamedKey` values. |
| `keys` variables | `Vars` (`mod`, a modifier set; `leader`, a whole key), `parseMods`, `parseChordIn` and `parseSequenceIn` (`mod+h`, `leader w`; text that uses an unset variable is not a key). `Settings` (`mod`, default `alt`; `leader`, default none; `menu_delay_ms`; `timeout_ms`, 0 waits forever) and `Settings.vars()`. |
| `keys` placeholders | `placeholders` (`{pane}`, `{workspace}`, `{session}`, `{ticket}`), `placeholder`, `isTicket`, `optional_placeholders` (`{pane?}`, `{workspace?}`, `{session?}`: with no value, an argv element that is one, or `--flag={x?}`, is dropped, as is a verb args member whose value is one) and `optional`, `spliced`/`splicedValue` (a placeholder inside a longer string is refused; `--flag={x?}` is not a splice), and `Placeholders` (whole-element substitution in argv and in a copy of verb args). |
| `keys` binds | `Bind` (`map`, `keys`, `seq`, `target`, `label`, `short`, `section`, `source`, `owner`, `when`; `text()`), `Target` (`do` with an action name, a verb when it has a dot, and JSON object `args`; `exec` argv; `map` with `How` `stay`, `once` or `pass`; `send`; `unbind`), `BindSpec` and `parseBind(a, spec, ParseOptions)` (failures name the field: `keys`, `do`, `args`, `exec.N`, `label`, `when`), `parseAction` (`send`, `map <name> [once\|pass]`, or an action name), `actionText`, `Source` (`builtin` < `registered` < `config`), `leader_binds` (add when a leader is set), `Level`/`LevelSpec`/`parseLevel` (a label for a level of keys), `bindJson`/`bindFromJson` (the `keys.list` form), `tagsFromJson`, `validName`, `validAction`, `validLabel`. |
| `keys.Keymap` | `resolve(a, binds, levels)`: per map, a higher source wins over any bind whose keys equal or begin its own (`override`), and in one source the first given wins (`overlap`); both land in `problems` with the bind dropped and the one kept. Binds whose `when` filters never match one pane together never clash. `lookup(map, keys, active)`, `next` (one `Next` per key that may follow), `levelLabel`, `path`. |
| `keys.Router` | Per-screen state, no allocation: `feed(settings, keymap, active, chord, now)` returns `pass`, `partial`, `run`, `map` or `cancelled`; `enter(map, how)`, `reset`, `tick`, `refocus`, `chordOf(keymap, active, cp, mods, shifted, text, base_layout)` (a shifted key matches a bind spelled `shift+` and the key first, so `alt+shift+2` matches on any layout of a Kitty host, then the character it types; falls back to an ASCII Kitty base-layout key unless the character itself is bound here; a digit key that types a symbol without Shift is its digit first), `activeMap`, `activeHow`, `pending`, `nextDeadline`, and `next`/`path` for the popup. See [Maps and the router](#maps-and-the-router). |
| `leader_popup` | What the popup's text says and when it is up: `keyText`, `title`, `Timer`. See [Leader popup](#leader-popup). |
| `status` | `Side` (`left`, `center`, `right`), `Style` (a theme colour name: a role, a hue or `#rrggbb`; `""` or an unknown name is the bar's own text), `Level`, `NotifyLevel`, `glyph`, `levelStyle`, `notifyStyle`, `AttentionConfig`. Status-bar config: `Config` (`position`, `left`/`center`/`right` lists defaulting to `default_left` (`venomx.session`, `.nested`, `.mode`, `.workspaces`, `.pane`) and `default_right` (`venomx.message`, `.notify`, `.tray`, `.sessions`, `.clock`), a client's defaults that differ from the venomx daemon's own, `unlisted`, `segments`; `segment(id)`, `format(id)`, `listed(id)`, and `check`, which reports `status_layout`, `segment` or `template` with the template's offset), `Segment` (slot fields, plus one source: `text`, `format` (with `panes`), `rule`, `exec`, `group_of`), `Click` (a click target written as a key bind: an action name, `false`, or `do`/`exec` with `args` and `label`), `Rule`, `Exec`, `validGroup`, `validIcon`. `Builder` (`config`, client `toggled` ids; `add`/`addSegment` take product segments with optional `group`, `icon`, `group_of`; `addConfigured(lookup)` adds the config's `user.*` static, template and group sources; `items()` applies slot overrides, `.show`, the lists, `.unlisted`, glyphs, and fills groups, dropping empty ones). `layout` (drops by priority across all three sides together, groups drop their lowest-priority members first, only the first item that doesn't fit is truncated with `…`; sides draw in list order, the centre at the middle and pushed sideways to keep `side_gap` (two) blank columns from either side; left and right keep the same gap), `hit(placed, col)` (segment or group member under a click), and `render` (plain text). |
| `status.template` | Status templates: `parse(a, source, kind)` → `ok: Template` or `failed: Failure{offset, reason}` (`invalid_params.template`), `check`, `isVariable(name, kind)` (the closed table; `event.*` only for `kind = .rule`), `render(a, template, lookup)` and `renderSource` (output cleaned of C0, DEL, C1 and bidi controls and capped at 256 bytes), `Lookup` (caller-supplied `get(name)` plus `clock_now`), `pairs`, `Clock` (`fromEpoch(seconds, utc_offset)`, `format` with `%H %M %S %d %m %Y %y %a %b %p %%`), `clean`. |
| `exec_env` | The environment of a key binding's `exec` child: `withheld(entry)` (no `=`, `VENOMX_TOKEN`, `VENOMX_PRINCIPAL`, or a value `credential` flags) and `childEnviron` (a `NAME=value` slice minus withheld entries). Also the token-shaped pattern (`Token`, `findToken`, `containsToken`) and credential table (`credential(name, value)` → `"credential"`, `"owner_credential"` or null), which the venomx daemon re-exports for its spawn environment. |

### Maps and the router

A bind is a key sequence in a map. `root` is always on; other maps are
entered by a bind whose `do` is `map <name>`:

| Way in | What it does |
|---|---|
| `stay` | Until `esc` (unless the map binds `escape`) or a bind to `map root`. An unbound key falls through to `root`, then to the pane |
| `once` | For one bind, then back to the map it was entered from. An unbound key ends it and is swallowed. The leader's way: `leader_binds` open `main` once |
| `pass` | Only the map's own binds are taken; every other key, `esc` too, goes to the pane (lock) |

```zig
const vars = settings.vars();
const b = (try keys.parseBind(a, .{ .keys = "mod+r", .do = "map resize" }, .{
    .vars = vars, .source = .config, .known = knownAction,
})).ok;
const km = try keys.Keymap.resolve(a, all_binds, levels); // km.problems: overlaps and overrides
switch (router.feed(settings, &km, active, chord, now)) {
    .pass => {}, // send the key to the pane
    .run => |bind| {}, // run bind.target (`do` or `exec`)
    .partial, .map, .cancelled => {}, // redraw the key line or popup
}
```

In a pending sequence, `esc` cancels (a bind of `escape` at that point runs
instead) and `backspace` takes back the last key. A pending sequence and a
`once` map end after `timeout_ms` without a key (`tick`, `nextDeadline`).

`Keymap.next` and `Router.next` return one `Next` per key, so a popup draws from
it with no further lookup: `key`, `bind` (the first reached), `more` (more keys
follow: draw `+`), `label` (the bind's label, else its action name, map name or
`argv[0]`; a `more` row has the level's label or `…`), and `sameRow(other)`
(same target and label, so they share a row). `Router.path` gives the header:
the map unless `root`, then one name per key typed.

### Leader popup

`chrome.leader_popup` is the headless part of a leader popup: its key text,
its header and when it is up. The client draws the popup itself, from
`Router.next` and `Router.path`.

```zig
const popup = term.chrome.leader_popup;
var timer: popup.Timer = .{};

// After anything that can change the router (`feed`, `tick`, `enter`, `reset`,
// `refocus`), and when `timer.nextWake()` passes. Once per loop turn before
// drawing is simplest:
_ = router.tick(now);
const out_of_date = timer.sync(.of(&router), settings.menu_delay_ms, now);

// In the event loop, wake for the earliest of these. Both are null when nothing
// is waiting, so an open popup costs no wakeups.
const wake = [_]?i64{ timer.nextWake(), router.nextDeadline() };

// In the frame, after the panes: draw the popup if `timer.visible()`.
```

**When it is up (`Timer`).** Times are the router's clock, in milliseconds.

| What happens | Popup |
|---|---|
| The first key of a sequence, or a `once` map entered, popup down | Up `menu_delay_ms` later; at once for 0. Another key first restarts the wait or ends it, so it is never drawn |
| Another key of the sequence or `backspace`, popup up | Stays up, showing the new level at once, so reading down a tree does not flicker |
| Nothing pending any more, by a key, `tick`, `reset` or `enter` | Down, at the next `sync` |

A `Timer` holds no router, so it learns of a change only through `sync`. Leader
state can end with no key (`tick` on `keys.timeout_ms`, `reset` on a keymap reload);
without a `sync` the frame would still draw the popup while keys go to the pane.
Extra calls change nothing, and it reads only the router's state. It returns
true when the frame is out of date: draw again what the popup covered
(a smaller or absent popup uncovers cells), then the popup if `visible()`.

**What it says.** `title(a, client, path)` gives the header,
`client › map › level`. `client` is who draws it, so a product's popup names
the product and can't pass for the client's. `keyText` shows arrows as glyphs
and `escape` as `esc`, and keeps modifiers (`ctrl+←`).

Tests cover the exec environment (`exec_env`: no venomx token or principal,
and no credential-looking value) and each behaviour above.

## Theme

`term.theme` holds the colour themes as typed data: the brand colour tokens
(`src/brand/tokens.json`) and palettes ported from other projects. Products
draw chrome by role and never hard-code a colour.

```zig
const theme = term.theme;
const signal = theme.trve.lookup("orange"); // a role, a hue or "#rrggbb"
const mode = theme.Mode.detect(null, env); // null: nothing learnt from the terminal
const chrome: theme.Chrome = .{ .theme = &theme.trve, .signal_swatch = signal, .mode = mode };
try surface.text(bar, " main ", chrome.sessionBlock());
const mark = chrome.statusMark(.warn); // "▲" in the warn colour
const roles = chrome.widgets(); // widgets.Theme for box, list, scroll, input
```

A theme's public names are the stable contract:

- `kind`: `dark` or `light`;
- roles: `bg`, `bg_pane`, `bg_raised`, `bg_bar`, `selection`, `border`, `border_strong`,
  `fg`, `fg_dim`, `muted`, `faint`, `accent`, `on_accent`, `ok`, `warn`,
  `danger`, `info`, `cursor`;
- `bg` is the ground outside every frame (gaps, margins, the moat around
  overlays) and `bg_pane` the ground inside one (tiles, drawers, floats,
  popups, toasts). Every built-in sets `bg_pane`; a `Theme` built without it
  (`roles.bg_pane` is null) resolves it to `bg_raised`, through `named`,
  `lookup`, `roles.pane()` and `chrome.paneBackground()`. A theme file sets
  it like any role, and starts from its base's `bg_pane`, whatever it does to
  `bg_raised`;
- hues: `red`, `orange`, `yellow`, `green`, `cyan`, `blue`, `purple`;
- `ansi`: 16 colours.

| Name | Meaning |
|---|---|
| `Theme` | One theme: `name`, `kind`, `roles` (`Roles`), `hues` (`Hues`) and `ansi: [16]Rgb`. Each colour is a `Swatch`: its exact RGB and its ANSI fallback. |
| `theme.named(name)` | The role or hue called `name`, or null. Brand names are not public names. |
| `theme.lookup(text)` | A colour as a tag writes it: a role, a hue or `#rrggbb`. |
| `parseColor(text)` | `#rrggbb` (either case) as a `Swatch`; its ANSI fallback is the nearest of the 16 colours in the conventional xterm palette. Null for any other text. |
| `Theme.fromJson(gpa, text, name)` | Reads a theme from JSON: `{"inherits": "trve", "kind": "dark", "roles": {...}, "hues": {...}, "ansi": [16 × "#rrggbb"]}`, every key optional. It starts from the built-in it inherits (else the one of its kind: `trve` dark, `bone` light); the colours given replace the RGB and keep the built-in's ANSI fallback. Unknown keys and names are errors (`UnknownName`, `UnknownTheme`, `BadColour`, `BadTheme`). |
| `jsonStringify`, `writeJsonFields` | `std.json.Stringify` writes a theme as `{"kind", "roles", "hues", "ansi"}`, all `#rrggbb`; `fromJson` reads it back. `writeJsonFields(jw)` writes the same fields into an object the caller opened. |
| `trve`, `bone` | The brand built-ins: `trve` (dark, default) and `bone` (light). Tests compare their roles and hues with `src/brand/tokens.json` (`accent` and `red` are blood, `orange` ember, `green` lichen, `cyan` verdigris, `blue` frost, `yellow` gold, `purple` is `ansi-5`). The `logo-*` tokens have no role, on purpose: they are brand guidance for the logo files. Neither do `nightshade` and `on-nightshade`: they are one program's own signal colour, which it passes itself as `Chrome.signal_swatch`. |
| `builtins`, `byName(name)` | Every built-in, the brand's first, then palettes ported from other projects: `catppuccin-mocha`, `catppuccin-macchiato`, `catppuccin-frappe`, `catppuccin-latte`, `tokyonight-night`, `tokyonight-storm`, `tokyonight-moon`, `tokyonight-day`, `gruvbox-dark`, `gruvbox-light`, `rose-pine`, `rose-pine-moon`, `rose-pine-dawn`. Each maps its project's palette to the roles and hues once, takes the project's own terminal palette as `ansi` and its signature colour as `accent`, and falls back to the same ANSI colours as `trve` (dark) or `bone` (light). `byName` finds any of them; `fromJson` can inherit any of them. |
| `ported`, `Hue` | `ported(name, kind, roles, hues, accent, palette)` builds such a theme at compile time from `#rrggbb` text: every role but `accent`, `ok`, `warn`, `danger` and `info`, which are the hue `accent` names, `green`, `yellow`, `red` and `blue`. |
| `Mode` | `none`, `ansi16`, `ansi256` or `truecolor`. `Mode.detect(backend, env)`: a non-empty `NO_COLOR` gives `none`; otherwise the first that knows wins: `backend` (what the caller learnt from the terminal, or null), `COLORTERM` (`truecolor` or `24bit`), `TERM` (`dumb` is `none`, a `-direct`, `truecolor` or `24bit` name is truecolor, a `256color` name is `ansi256`); anything else is `ansi16`. `mode.downsample(color)` turns a colour into one the mode can show: RGB to the nearest 256-palette cube or grey entry, or to the nearest of the 16 conventional ANSI colours; indices above 15 to the nearest of the 16; everything to `.default` in `none`. |
| `Status`, `Mark` | `ok` ●, `warn` ▲, `danger` ✕, `info` ◆, `idle` ○ (muted). `chrome.statusMark(status)` returns the glyph and its style. |
| `Chrome` | A theme resolved for a signal and a mode. The signal is `signal_swatch` when set, else the theme's `accent`; text on a fill of it is the theme's `on_accent`. `color(swatch)`, `ansi(i)`, `signal()`, `signalSwatch()`, `onSignalSwatch()`, `background()` and `foreground()` (`bg` and `fg`: the terminal's own without truecolor), `text(swatch)`, `fill(ground, on)`, `focusedBorder()`, `inactiveBorder()`, `statusBar()`, `statusSegment(name)` (a status `Style` name on the bar, `danger` bold), `sessionBlock()`, `mutedText()`, `faintText()`, `statusMark(status)`, `widgets()`. |

With 256 colours a role takes the nearest palette entry, except the ground and
the primary text, which keep the terminal's defaults as with 16. In `none` every
colour is the terminal's own and a fill is plain reverse video. With 16 colours,
a role falls back to the ANSI colour with the same meaning in the brand palette
(red is blood, bright black is dim output), not the RGB-nearest entry, which
would put `muted` on cyan. The ground and the primary text keep the terminal's
default colours, and a coloured fill such as the session block is drawn as
reverse video, so its text takes the terminal's background, as the `on-` tokens
intend. `bone`'s fallbacks assume a light terminal with a conventional palette.

## Pane input encoding

The headless `Vt` now accepts the same backend-independent key and mouse
values as the host `Input` parser. `Vt.Input.Key`, `Mouse`, `Modifiers`,
`NamedKey`, and `Keypad` are shared with the full module's `Input` aliases.

- `inputModes()` reads current `cursor_application`, `keypad_application`,
  `bracketed_paste`, `mouse_tracking`, `mouse_pixels`, and `kitty_flags`
  from the emulator. Kitty flags use the protocol's bits 0–4. The effective
  mouse pixel format is queried through a temporary backend encoder because
  the C mode getter exposes DEC bits, which can differ from the active format
  after competing format changes. This uses Vt's allocator and changes no
  emulator state.
- `encodeKey(allocator, key)` returns owned PTY input bytes for the current
  legacy/DECCKM, keypad, modifyOtherKeys, or kitty keyboard state. Press,
  release and repeat actions are supported; releases are suppressed unless
  the pane's kitty flags request them. Named keys use `Input.NamedKey`.
- `encodeMouse(allocator, mouse, geometry)` filters events using the current
  tracking mode and encodes its selected X10, UTF-8, SGR, URXVT or SGR pixel
  format. Coordinates are zero-based **pane-relative cells**, after the
  caller subtracts its pane rectangle. `.drag` means a button is held;
  `.motion` means no button is held. The caller handles focus, force-local
  selection, scrolling and motion deduplication. Vt retains no mouse state.

Free every returned slice with the supplied allocator, even when empty.
Temporary backend objects use Vt's allocator and are freed before return.
These APIs do not write PTY bytes, invoke `write_pty`, or change terminal
modes. A caller sends the result as INPUT only when it has the write role.
Modes follow live output, resize, reset and snapshot restoration; clients
must not maintain a second escape-sequence parser for pane modes.

The client enables bracketed paste on the host, collects paste as literal
bytes, and adds `CSI 200 ~` / `CSI 201 ~` only when `bracketed_paste` is true.
Paste content must bypass keybindings and key encoding.

`MouseGeometry` defaults suffice for cell formats. Pixel mode requires
nonzero `cell_width` and `cell_height`; otherwise encoding returns
`Unavailable`. Optional `.pixel = .{ .x, .y }` supplies a precise zero-based
pane pixel position. Cell-only host reports use the cell's top-left pixel.
The wrapper corrects the pinned backend's pixel ordinates to one-based wire
coordinates. Negative or out-of-pane cell/pixel coordinates and zero cell dimensions
return `InvalidValue`; subtract borders before calling.

`Key.text` is borrowed for the duration of encoding. Its printable UTF-8 is
preserved, including associated kitty text. C0 parser text is replaced by
the logical codepoint so the encoder derives Ctrl bytes. `shifted` supplies
shifted text when no printable text exists. An ASCII `base_layout` supplies
the corresponding physical key for kitty alternate codes. Optional `keypad`
records explicit keypad identity; the parser preserves supported kitty
keypad digits/operators and repeat events. Legacy host bytes do not reveal
physical keypad identity or distinguish repeat from press, so these are
never guessed. Host keyboard protocol negotiation remains the client's job.

The pinned backend cannot represent Hyper/Meta modifiers; these return
`Unavailable` rather than dropping the modifier. Arbitrary non-ASCII
physical layout identities, standalone shifted alternates without Shift,
modifier-side identity, and named keys beyond `NamedKey`/`Keypad` cannot be
recovered through this API. An unidentified mouse `.extra` button also
returns `Unavailable`. Frontends requiring those details need a richer
normalized event/backend mapping.
