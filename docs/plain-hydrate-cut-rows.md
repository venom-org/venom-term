# Hydrating rows laid out with mode 2027 switched midway

`fromPlainReport` writes each saved row back under the modes `hydrateRow` tries
(mode 2027 on and off, autowrap off and on) and keeps the first layout that reads
back as the saved text. A pane can switch mode 2027 in the middle of a row, and no
single mode rebuilds such a row. `hydrateRow` keeps it, cut at the last column, when
mode 2027 changes how the row lays out and its 2027-on layout is at most `cols`
cells wide. The rule itself is documented on `hydrateRow` in `src/vt/plain.zig`.
This page holds the evidence for the bound.

## Evidence

The random test `plain: random hostile output always exports` in
`src/vt/plain_tests.zig` switches mode 2027 on and off midway through rows. It runs
400 panes from seed 45; the runs below raised the seed and the pane count.

- With the older, looser rule (any layout up to `cols + 1`), seed 777 (40000 panes)
  sent 56 real rows down this path. The 2027-on layout of every one was at most
  `cols` wide (0 to 2 cells under); none was `cols + 1` or more.
- With the current rule, the fuzz hydrates everything at seeds 50 (6000 panes) and
  777 (40000).
- Since mode 2027 is on by default (and after RIS), seed 4242 (40000 panes) finds
  one row the rule rejects: insert characters (ICH) pushed a VS15-narrowed wide base
  into the last column, which no left-to-right write rebuilds in either mode.
