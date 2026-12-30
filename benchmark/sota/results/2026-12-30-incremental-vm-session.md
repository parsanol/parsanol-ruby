# Incremental VM session through the Ruby API (parsanol-ruby#809, 2026-12-30)

`Parsanol::VmSession` (engine `VmSession`, parsanol-rs#1155) is now
exposed through the Ruby extension and the additive C ABI, and
`Parsanol::IncrementalSession` routes static-VM grammars through it.
An edit carries the VM's rule-call memo and arena across calls and
returns the exact tree a fresh parse produces.

On the 408 KB `geometric_model_schema.exp` the edit's **parse phase**
is **3.91 ms against a 256.0 ms cold VM full parse** (medians, final
run on parsanol 1.8.37.0, host load 72.9-78.6; **0.0153 = 65.4x
cheaper**); best-of is **3.78 ms against 218.5 ms** (**0.0173 = 57.8x
cheaper**). Two earlier runs on 1.8.36.0 at load 34-51 measured the same
ratio: **0.0202 (49.5x)** by medians and **0.0212 (47.2x)** by
best-of. The acceptance target — edit ≤ 1/10 of a full parse at parse
phase — is met with ~5x margin. Every edit in the four-step parity
sequence is byte-identical to a fresh full parse of the edited text.

## What landed

- **Engine (parsanol-rs#1180, merged as `567fd3a8e819d0d67ccf3606cd993912f2bea8a9`)**
  - `VmSession::is_reusable()` / `invokes_host()`: the reuse class and
    host-callback check (`InvokeDynamic` / `Custom`).
  - Magnus FFI `Parsanol::Native._vm_session_new` (grammar JSON),
    `_vm_session_parse(handle, input, edit_offset, old_length,
    new_length)`, `_vm_session_release`, `_vm_session_stats`. The
    derivation runs with the GVL released (`without_gvl`, ruby#773);
    any compiled program that does not invoke host callbacks opens a
    session (a program outside the reusable class cold-parses each
    edit).
  - C ABI `parsanol_c_vm_session_new` / `_parse` / `_release` /
    `_stats` (14 u64 cells). `_parse` holds an oversized batch on the
    session so a two-call retry copies it out without re-parsing or
    re-applying the edit.
  - `artifact_cache`: refuse/store-skip programs whose instructions
    index side tables the artifact format does not serialize
    (`DfaRun`, `LrRun`, `ScanClass`, `ScanUntil`, `StringSpan`), and
    unique temp names for concurrent stores — a cached program of that
    class used to decode and fail at execution ("Invalid DFA table
    index: 0").
- **Ruby (this PR)**
  - `Parsanol::VmSession` (new): `parse`, `parse_with_edit`, `stats`,
    `reusable?`, `release`, `released?`, `available?`; accepts a root
    atom or grammar JSON.
  - `Parsanol::IncrementalSession`: routes static-VM grammars to the
    VM session, keeps the walker session for grammars without a static
    VM program (dynamic/custom atoms, unsupported atoms); `vm?`,
    `vm_stats`, `stats`, idempotent `release`.
  - Per-Ractor session ownership (`Context.ractor_local.session_handles`,
    `Native::Parser.release_session_handles!`): a Ractor's session is
    never borrowed or released by another Ractor (ruby#764).
  - Session results are shaped with the same `BatchDecoder` /
    `AstTransformer` step `Native.parse` applies, so the tree equals a
    fresh `Parser#parse` of the edited text.
  - ffi cdylib tier: `Parsanol::Native::Ffi.vm_session_*` over the C
    ABI; `lib/parsanol/native.rb` falls back to them when the MRI
    extension cannot load.

## Host, corpus and method

- Host: Apple M-series, macOS 14 (Darwin 23.1.0), shared host (75
  users). Recorded `uptime` load averages: final run (1.8.37.0) 72.87
  → 78.63; earlier runs (1.8.36.0) 33.83 → 36.21 and 51.32 → 42.16.
  The host was busy (`rustc` builds and other sessions), so absolute
  times are load-sensitive; the interleaved A/B ratios are the
  meaningful numbers.
- Corpus: `iso-10303/schemas/resources/geometric_model_schema/
  geometric_model_schema.exp` (408,261 B), the parsanol-rs#1155 receipt
  corpus.
- Grammar: the stored grammar of expressir's edition-2 PARG artifact
  (`entries["syntax"]["grammar"]`), the parse lane expressir's
  production parser uses. Its program matches the engine receipt's
  census: 1,356 `Call` / 621 `Return` / 679 `DfaRun` / 1 `ScanUntil`;
  reusable, no `LrRun`/`Lookbehind`/`WordBoundary`/`Behind`.
- Protocol: warm up; then 5 interleaved iterations of (A) full parse
  through the Ruby API (`Native._parse_handle` + `BatchDecoder`), (B)
  cold `IncrementalSession#parse` of the document (the VM full-parse
  baseline and its parse phase), (C) one edit through
  `IncrementalSession#parse_with_edit` (insert a `-- comment` line at
  a middle declaration boundary), recording process CPU time
  (`CLOCK_PROCESS_CPUTIME_ID`) and the engine's
  `vm_stats[:last_derive_us]` (wall-clock microseconds of the
  derivation, GVL released, excludes the Ruby object transform).
- Note on the baseline: on this grammar and input size
  `Native._parse_handle`'s VM backtrack budget trips at 408 KB and the
  handle sticks to the packrat walker (`PARSANOL_VM_DEBUG=1`:
  "VM backtrack budget tripped (408261 bytes); sticking handle to
  packrat"), so its Ruby CPU is the **walker** full-parse baseline.
  The cold VM session parse of the same document supplies the VM
  full-parse baseline.

## Results

### Final run — parsanol 1.8.37.0 + engine commit `567fd3a8` (load 72.9 → 78.6)

`benchmark/sota/ruby-harness/run_vm_session_edit.rb <schema> 5`:

| metric | median | min |
|---|---:|---:|
| full parse Ruby API (`_parse_handle`, packrat fallback) | 922.33 ms | 896.61 ms |
| cold VM session full parse Ruby API | 436.02 ms | 427.23 ms |
| session edit Ruby API | 267.15 ms | 257.00 ms |
| cold VM full parse phase (engine, wall) | 256.020 ms | 218.516 ms |
| edit parse phase (engine, wall) | 3.912 ms | 3.778 ms |
| **edit / cold VM full parse phase (medians)** | **0.0153 (65.4x)** | |
| **edit / cold VM full parse phase (mins)** | | **0.0173 (57.8x)** |
| edit / cold VM full parse Ruby API (medians) | 0.6127 (1.6x) | |
| edit / walker full parse Ruby API (medians) | 0.2896 (3.5x) | |

### Earlier runs — parsanol 1.8.36.0 + engine branch `a04818e` (same code)

| metric (medians) | run 1 (load 33.8 → 36.2) | run 2 (load 51.3 → 42.2) |
|---|---:|---:|
| full parse Ruby API (`_parse_handle`, packrat fallback) | 926.23 ms | 1092.08 ms |
| cold VM session full parse Ruby API | 429.67 ms | 503.75 ms |
| session edit Ruby API | 271.16 ms | 304.71 ms |
| cold VM full parse phase (engine, wall) | 176.414 ms | 519.918 ms* |
| edit parse phase (engine, wall) | 3.562 ms | 3.961 ms |
| **edit / cold VM full parse phase (medians)** | **0.0202 (49.5x)** | 0.0076 (131x)* |
| edit / cold VM full parse phase (mins) | 0.0209 (47.8x) | 0.0212 (47.2x) |

*Run 2's median was a wall-clock outlier from the loaded host (the
engine's phase split is wall clock, while the Ruby API rows are process
CPU); its best-of (169.46 ms) and run 1's median agree.

**Acceptance: edit parse phase ≤ 1/10 of a full parse** — met in every
run: 0.0153 (65.4x) by medians and 0.0173 (57.8x) by best-of in the
final 1.8.37 run; 0.0202-0.0212 (47-50x) in the earlier 1.8.36 runs.
Direct A/B against the walker full parse is 3.5-3.6x cheaper at the
Ruby API.

The Ruby API end-to-end edit is dominated by O(n) Ruby object
construction and `AstTransformer` (~250 ms for the 408 KB tree), the
same layer the engine receipt identifies as dominating expressir's
end-to-end edit (§3.3 of `2026-12-30-incremental-vm-reuse.md`); the
parse step itself is 47-65x cheaper.

## Tree parity (byte-identical after every edit)

After each edit the session's tree is dumped canonically (shapes,
values, and slice offset/length/content) and compared with a fresh full
parse of the edited text:

| edit | bytes | identical | engine stats (cold / hits / misses / kept_prefix / shifted_suffix / dropped) |
|---|---:|:---:|---|
| insert comment at offset 0 | 408,277 | yes | false / 4 / 6 / 0 / 103,752 / 0 |
| insert comment at a middle declaration boundary | 408,308 | yes | false / 2,720 / 379 / 101,812 / 1,938 / 7 |
| delete a middle line | 408,027 | yes | false / 2,720 / 98 / 101,812 / 1,938 / 6 |
| append a trailing comment | 408,043 | yes | false / 2,721 / 10 / 103,752 / 0 / 4 |

The middle edit's derivation executes 350-371 rule bodies against
1.86M on a cold session parse (engine receipt §3.2), closing over
2,720 carried memo entries.

## Tests

- Ruby specs (extension tier): `spec/parsanol/vm_session_spec.rb` (10),
  `spec/parsanol/vm_session_parity_spec.rb` (4: named-capture KV,
  recursive expression, multibyte, large 8 KB+ document — the named
  grammars route to the VM session with `reusable: false` and cold
  edits, the large one reuses the memo),
  `spec/parsanol/incremental_session_spec.rb` (6, including the ffi-tier
  path and the walker fallback for a dynamic grammar),
  `spec/native/vm_session_ractor_spec.rb` (5: worker-owned session,
  worker `release_handles!` does not touch main's handles, main
  `release_handles!` releases its own session),
  `spec/native/vm_session_gvl_release_spec.rb` (2: a busy Ruby thread
  runs during cold and edit parses of a 16 MB document),
  `spec/native/vm_session_ffi_spec.rb` (4, against the built cdylib:
  C ABI parse/edit/stats/release/refusal, and `IncrementalSession`
  over the cdylib in a subprocess whose require path shadows the
  extension).
- `spec/native/` with `PARSANOL_FFI_LIB` set: 74 examples, 0 failures.
- Engine tests: `cargo test -p parsanol --lib ffi::c::tests::vm_session`
  (4), `artifact_cache::tests` (6), `--test vm_session_incremental`
  (5), `cargo check -p parsanol-ffi`.

## Reproduce

    # from an expressir bundle (carries Expressir::Express::Grammar::Parser)
    bundle exec ruby -I<parsanol-ruby>/lib \
      <parsanol-ruby>/benchmark/sota/ruby-harness/run_vm_session_edit.rb \
      <geometric_model_schema.exp> 5

    # from the parsanol-ruby checkout (extension built with rake compile)
    bundle exec rspec spec/parsanol/vm_session_spec.rb \
      spec/parsanol/vm_session_parity_spec.rb \
      spec/parsanol/incremental_session_spec.rb

    PARSANOL_FFI_LIB=target/debug/libparsanol.dylib \
      bundle exec rspec spec/native/
