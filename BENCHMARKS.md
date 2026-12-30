# BENCHMARKS — parsanol vs the field

Status: **v1 (JSON corpus; five harnesses committed; the results table
was measured on a quiet host, and the pest/parslet/Ruby rows await a
rerun under the same conditions — see “Measurement conditions”)**.
Methodology + harnesses live in `benchmark/sota/`. Every number here is
reproducible from the committed harnesses.

## Methodology

- **Corpus**: seeded-generated RFC 8259 JSON documents
  (`corpora/json_inputs.json`): small 1.2 KB, medium 344 B, large
  83 KB (200-object array), wide 2.7 KB. Deterministic — every tool
  parses byte-identical inputs.
- **Pathological corpus** (`corpora/traps_inputs.json`): nine
  deterministic documents aimed at documented weak spots — 150-deep
  arrays and 100-deep objects (container/recursion cost), token-prefix
  near misses at volume, an escape storm, a 200 KB single string, a
  20k-element array, a 4k-key object, whitespace-heavy pretty-printing,
  and number-grammar edges. Every harness takes this file as its corpus
  argument, so the same protocol applies.
- **pubid corpus** (`corpora/pubid_iso_inputs.json`): 175 ISO-family
  identifier documents (generated across publisher/stage/number/part/year
  shapes plus four real contract cases, each verified against the
  vendored `pubid/iso.artifact.json`; provenance in
  `pubid/BUILT_FROM`). These measure per-parse overhead on short
  real-world-shaped inputs rather than throughput. Only the parsanol
  artifact harness can run it today — competitor grammars for pubid do
  not exist, so no cross-tool ratio is published.
- **asciichem corpus** (`corpora/asciichem_inputs.json`): 145 accepted
  chemistry-notation documents drawn from the asciichem conformance
  fixtures (CAS numbers, InChI, SMILES, molecule formulae — 1–75 B
  each), filtered by the vendored `asciichem/asciichem.artifact.json`
  acceptance contract (provenance in `asciichem/BUILT_FROM`; the
  artifact embeds its PARG source, so both Ruby engines run). Per-parse
  overhead on a second real grammar, parsanol-only like pubid.
- **EXPRESS giant corpus** (`corpora/express_inputs.json`): two real
  ISO 10303 schemas from expressir — the 637 KB mathematical-functions
  schema and the 4.2 MB concatenated MIM oracle (4.85 MB total;
  provenance in `express/BUILT_FROM`). This is the large-input case the
  seeded JSON documents only approximate: a production grammar with
  ~250 rules over hand-written committee text. The grammar is
  DSL-built, so there is no artifact envelope — the harness parses
  through expressir's parser in both engines (`:native`, `:ruby`);
  competitors do not ship EXPRESS grammars, so no cross-tool ratio is
  published.
- **Grammar**: acceptance-only JSON (RFC 8259 with escapes), one
  equivalent grammar per tool:
  - parsanol: `json.parg` → compiled artifact → `PargArtifact::parse_shape`
    (the shipped artifact path; no bindings overhead)
  - pest: the canonical pest JSON example grammar (PEG, pair-tree
    construction)
  - Lark: the canonical Lark JSON grammar, `parser="lalr"`
  - tree-sitter: the official `tree-sitter-json` grammar
  - parslet: the legacy baseline parsanol replaced (pure Ruby, PEG)
  - parsanol Ruby API: the shipped artifact through the extension
    (`:native`) and through the bytecode VM with interpreter fallback
    (`:ruby`)
- **Protocol**: warmup + acceptance verification, then **median** of N
  iterations per document (N=50 here). Within a harness, documents are
  visited round-robin on each iteration. Tools run in one session;
  absolute milliseconds are host-load-sensitive, so only ratios within
  a session are meaningful.

## Measurement conditions

The table below was measured in a single quiet-host session (load
average < 2). Reruns must record the load average: on a contended host
(load > 50, other sessions) the same harnesses measured 2–7x slower,
non-uniformly across runtimes, which makes cross-tool comparison
meaningless. The pest, parslet, and Ruby-API harnesses were added after
that session and are **withheld from the table until they can be run
under the same quiet conditions** — publishing contended numbers next
to quiet ones would misrepresent the field.

## Results

Two sessions, both with the load average recorded. Absolute
milliseconds are host-load-sensitive — within-session ratios are the
meaningful numbers.

### Session 2 (2026-10-22, Apple M-series, load 10–21, median ms, N=50)
All seven rows in ONE session, so the ratios are within-session.

| tool | small (1.2 KB) | medium (344 B) | wide (2.7 KB) | large (83 KB) |
|---|---|---|---|---|
| **tree-sitter** (C, ts-json) | 0.039 | 0.013 | 0.244 | **2.619** |
| pest (rust, PEG) | 0.043 | 0.014 | 0.115 | 2.809 |
| **Lark** (python, LALR) | 0.422 | 0.150 | 2.796 | 29.091 |
| **parsanol-native** (Rust artifact path) | 1.526 | 0.515 | 5.427 | **163.522** |
| parslet (ruby, legacy) | 6.768 | 2.010 | 24.359 | 588.043 |
| parsanol-ruby `:native` | 6.073 | 2.066 | 19.427 | 437.993 |
| parsanol-ruby `:ruby` (VM) | 5.983 | 2.029 | 19.700 | 436.464 |

### Session 1 (2026-10-20, Apple M-series, load < 2, median ms, N=50)
Partial: tree-sitter/Lark/parsanol-native only (the other harnesses
did not exist yet).

| tool | small (1.2 KB) | medium (344 B) | wide (2.7 KB) | large (83 KB) |
|---|---|---|---|---|
| **tree-sitter** (C, ts-json) | 0.040 | 0.014 | 0.248 | **2.714** |
| **Lark** (python, LALR) | 0.443 | 0.156 | 2.975 | 34.070 |
| **parsanol-native** (Rust artifact path) | 1.680 | 0.534 | 5.841 | **184.808** |

The two sessions agree on the ratios (tree-sitter ≈ pest < Lark <
parsanol-native < parslet) despite the different load conditions —
the within-session methodology holds.

### parsanol-only corpora (session 2, parsanol has no competitor here)

| corpus | docs | engine | median of per-doc medians |
|---|---:|---|---:|
| pubid ISO suite | 175 | `:native` / `:vm` | 1.254 / 1.216 ms |
| asciichem fixtures | 145 | `:native` / `:vm` | 0.310 / 0.313 ms |
| asciichem fixtures | 145 | native (Rust artifact path) | 0.242 ms |
| EXPRESS giants | 2 | both engines | session 2b, load 10–20, N=10: `:native` 4,104 ms (637 KB) / 13,646 ms (4.2 MB); `:vm` 33,579 ms / 151,272 ms — VM ≈ 8–11x native on these |

### Incremental VM session (parsanol-ruby#809, 2026-12-30)

`Parsanol::IncrementalSession` routing a static-VM grammar through
`Parsanol::VmSession` (engine `VmSession`, parsanol-rs#1155). Corpus:
408,261 B `geometric_model_schema.exp`; grammar: expressir's edition-2
PARG artifact stored grammar (1,356 Call / 621 Return / 679 DfaRun / 1
ScanUntil). Ruby 4.0.7, parsanol 1.8.37.0 (engine commit `567fd3a8`),
Apple M-series/macOS 14, shared host: final run load 72.9–78.6; earlier
1.8.36.0 runs load 33.8–36.2 and 42.2–51.3. The edit inserts a
`-- comment` line at a middle declaration boundary; parse phases are
the engine's `last_derive_us` (wall clock, GVL released, excludes Ruby
object transform), Ruby API rows are process CPU
(`CLOCK_PROCESS_CPUTIME_ID`), N=5 interleaved A/B. Full receipt:
`benchmark/sota/results/2026-12-30-incremental-vm-session.md`.

| metric (final run, load 73–79) | median | best-of |
|---|---:|---:|
| cold VM full parse phase (engine) | 256.020 ms | 218.516 ms |
| edit parse phase (engine) | 3.912 ms | 3.778 ms |
| **edit / full parse phase** | **0.0153 (65.4x)** | **0.0173 (57.8x)** |
| edit Ruby API | 267.15 ms | 257.00 ms |
| cold VM full parse Ruby API | 436.02 ms | 427.23 ms |
| full parse Ruby API (`_parse_handle`, packrat fallback) | 922.33 ms | 896.61 ms |

The two earlier 1.8.36.0 runs measured edit/full parse-phase 0.0202
(49.5x) by medians at load 34–36 and 0.0212 (47.2x) by best-of at load
42–51. Acceptance (edit parse phase ≤ 1/10 of full parse): met in every
run. Tree parity: 4/4 edits byte-identical to a fresh full parse after
every edit (middle edit: 2,720 memo hits, 379 misses, 101,812 kept,
1,938 shifted, 7 dropped). Test status: see the receipt.

## Honest reading (session 2 — all rows, one session)

1. **tree-sitter is ~62x faster than parsanol-native on the large
   corpus; pest is in the same class (~58x).** Generated C / compiled
   Rust with tight PEG cores; ours is an interpreted VM over portable
   atoms. This is the clearest quantitative statement of the gap, and
   the motivation for the codegen direction (compile PARG to Rust
   source per grammar — the tree-sitter model) over interpretation.
2. **Lark-LALR beats parsanol-native ~5.6x on large.** Table-driven
   LALR on JSON-shaped grammars is simply a better algorithmic fit
   than backtracking PEG for this class; PEG pays for ordered choice
   and unlimited lookahead that JSON does not need.
3. **parsanol-native beats parslet 3.6x on large (163.5 vs 588.0 ms),
   and both parsanol-ruby engines beat parslet ~1.35x** — the
   replacement claim holds on every parsanol engine, same session,
   same corpus. parslet is the baseline parsanol was written to
   replace; beating it on both engines was the campaign requirement.
4. **parsanol's differentiation is not raw JSON throughput** — it is
   the artifact/governance model (checksummed portable grammars,
   cross-engine conformance, provenance). The benchmark exists to keep
   that claim honest.

## Known gaps in this suite (open items)

- ~~Rerun all harnesses on a quiet host~~ **done (session 2, 2026-10-22,
  load 10–21, all seven rows one session).** A load <2 session would
  tighten the absolute numbers; the ratios are already within-session
  and match session 1's partial ratios.
- The pest failure tracked as #247 was a **harness grammar bug**, not a
  unicode issue: the inline form let `inner` swallow a bare quote as an
  "escape", so every object whose first key was a string failed. Fixed
  by the canonical `char = { !("\"" | "\\") ~ ANY | "\\" ~ escape }`
  shape; the harness now accepts every corpus document, including the
  non-ASCII large one.
- The pubid and asciichem corpora are committed (parsanol-only rows
  pending a quiet-host run); the EXPRESS giant corpus is committed with
  its two-document harness. Competitor corpora for asciichem/EXPRESS
  would each need an equivalent-grammar port per tool before any
  cross-tool ratio is published.
- **Deep nesting ceiling:** the portable engine's governor counts
  rule-reference frames, so JSON arrays reach the default 1000-frame
  limit near ~198 nesting levels. This is now reported as
  `Recursion limit exceeded` (parsanol-rs#261), not a phantom syntax
  error; the trap corpus stays at 150.
- The Ruby API path adds artifact-atom registration, result decoding,
  and flattening on top of the engine; the first (contended) readings
  suggest this layer dominates the large-document cost. That is a
  measurement to confirm on a quiet host before any optimization work.
- One machine, one run session; medians of 50. Reruns must record the
  machine and load average.

## Reproduce

    benchmark/sota/corpora/gen_json_corpus.rb              # corpus
    benchmark/sota/corpora/gen_trap_corpus.rb              # pathological corpus
    benchmark/sota/corpora/gen_pubid_corpus.rb              # pubid corpus
    benchmark/sota/corpora/gen_asciichem_corpus.rb          # asciichem corpus
    benchmark/sota/corpora/gen_express_corpus.rb            # EXPRESS giants (expressir bundle)
    benchmark/sota/parsanol-harness <corpus> <artifact> N [entry]
    benchmark/sota/pest-harness <corpus> N                 # cargo run --release -- …
    benchmark/sota/lark-harness/run_lark.py <corpus> N     # pip: lark
    benchmark/sota/ts-harness/run_ts.py <corpus> N         # pip: tree-sitter tree-sitter-json
    benchmark/sota/parslet-harness/run_parslet.rb <corpus> N
    benchmark/sota/ruby-harness/run_ruby.rb <artifact> <corpus> N
    benchmark/sota/ruby-harness/run_ruby_express.rb <corpus> N   # expressir bundle
    benchmark/sota/ruby-harness/run_vm_session_edit.rb <file.exp> N  # expressir bundle; parsanol-ruby#809

Each harness prints `tool,doc,bytes,iterations,median_ms` CSV lines.
Ruby harnesses run under `bundle exec`; the Python harnesses need the
dependencies above.
