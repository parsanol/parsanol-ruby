# PARG — normative semantics

*Version 1.0. This document is normative. The language guide
([parg-language-guide.md](parg-language-guide.md)) is the friendly edition; where
the two disagree, this document and the conformance corpus win.*

PARG is a PEG language. This document defines, per construct, the **match
relation** (position and value), the **capture semantics**, the **failure
semantics**, and the **diagnostics obligation** every engine must satisfy. Rules
are numbered (`T1`, `C3`, `S2`, …) so corpus cases and reviews can cite them.

**Status convention** (parsanol-ruby#459, mirrored in the guide): every law
section here (M/V/T/C/K/S/F/B/D/I/A/X/E) describes behavior that **ships
today** — it is corpus-pinned per the coverage matrix in §13, and the
shipping release for each feature lives in the guide's feature sections
and `HISTORY.txt`. Aspirational material appears only in the coverage-gaps
section (§14); a rule may not move from specified to normative without its
corpus case in the same commit.

Every engine that consumes a `parsanol-tree/v2` artifact — the Ruby
interpreter, the Ruby bytecode VM, the Rust portable engine, its bytecode VM,
the wasm build, the TypeScript runtime — MUST implement these rules. Where
this document and an engine disagree, the engine is wrong.

Conformance is enforced by the corpus in `parsanol-rs/corpus/conformance`
(WPT rule: a behavior change lands with its corpus change in the same commit).
Every rule below cites the case that pins it, or is listed as a corpus gap in
[Coverage gaps](#coverage-gaps) (parsanol-rs#254).

A material change to the match relation — a new combinator, a changed
flattening law, a new terminal form — re-triggers the archived one-shot
validator (`parsanol-rs/tools/spec-validator`, TODO.sota/8 B2): an
independent implementation of this document, run once against the corpus
and a fuzz-fixture batch, with every divergence triaged as an engine bug or
a spec bug.

---

## 1. Notation and foundations

### M1 — Input, positions, determinism

Input is a byte string `w`, interpreted as UTF-8 text. Positions are **byte
offsets** `0 ≤ p ≤ |w|`. `ANY` and character classes match one Unicode scalar
value; `%x` classes denote code points; literals match their UTF-8 byte
sequence. Reported offsets (`error.offset`, `consumed_upto`) are byte offsets.

PEG matching is deterministic: for a fixed grammar and input, exactly one
outcome exists at every position. There is no ambiguity to report and no
backtracking strategy to choose.

*Pins: every case; offsets are asserted by the recovery specs.*

### M2 — Match relation

```
(r, w, p) ⇓ (p′, v)      r succeeds: consumes w[p, p′), yields value v
(r, w, p) ⇓ ⊥(q, E)      r fails: deepest real-content failure at q, expected E
```

`v` is an abstract value (§2). Captures are part of `v`; the judgment is pure.
An engine MAY keep captures in a mutable store, but observable results MUST be
indistinguishable from this pure relation.

### M3 — Transactional matching

A failed attempt has no effect: the position stays at `p` and no capture or
value produced inside it survives. This is a semantic law, not an
implementation detail — ordered choice (C2), optional (C4), repetition
termination (C3) and lookahead (C5) all depend on it. Engine-internal
recovery journals (E2) are the one sanctioned exception: they are explicitly a
best-effort superset and are not part of the match relation.

*Pins: `lookahead`, `rejects`, `skip_trivia` (failed later branches never
contribute captures to examples).*

### M0 — Entry and full consumption

`parse(entry, w)` runs the entry's root rule at position 0 and succeeds only
if the root succeeds **and** consumes all of `w`. Leftover input is a failure
(‖ an unconsumed-input diagnostic at the root's end position).

A grammar may declare several entries over one rule set. Each entry has its
own root, portable grammar, and bindings; `parse` and `parse_and_bind` are
per-entry. In-file tests name their entry when the grammar declares more than
one (A1–A3); the artifact bakes the resolved entry into every test.

If the grammar declares `skip` (S1), a non-atomic entry root is wrapped as
`skip? root skip?`, so leading and trailing trivia are consumed before the
full-consumption check (S5). An atomic entry root receives no wrapper (C8).

*Pins: `short_rep` (`"abcd"` rejected although `1*3` matches a prefix),
`repetition` (`"abc"`).*

---

## 2. Values

### V0 — Value domain

A value is one of:

| Form | Produced by |
|---|---|
| `ε` (nil) | lookaheads, injected trivia, an absent optional inside a capture |
| **text** `t` | terminals, concatenations of text |
| **map** `{k₁: v₁, …}` | named captures, merged capture maps |
| **seq/rep/maybe** `[v₁, …, vₙ]` | sequences, repetitions, optionals (tagged internally) |

Text may be represented as a string or as a slice (text + span). The abstract
value is the text; engines must not expose representation differences through
any conformance surface (A2, A3, E3).

### V1 — Flattening: sequences

`flatten` reduces the tagged value tree to the consumer tree. For a sequence,
children are flattened left to right and merged; `ε` is neutral and skipped.
With `⊕` the pointwise merge:

```
ε ⊕ x = x ⊕ ε = x
H₁ ⊕ H₂ = H₁ ⊎ H₂            maps merge; the right value wins on a duplicate key
T₁ ⊕ T₂ = T₁·T₂              text concatenates
T ⊕ X = X ⊕ T = X            text next to a non-text value is dropped
H ⊕ A = [H] ++ A             a map beside an array appends FLAT (no nesting)
A ⊕ H = A ++ [H]
A₁ ⊕ A₂ = A₁ ++ A₂           arrays concatenate
```

Duplicate map keys still merge right-biased in every engine (the merge law
above), but a grammar that would create a duplicate key from two `as`
captures in one sequence is rejected at compile time (X7).

An empty sequence flattens to the empty text `""`.

*Pins: `atoms_lexical`, `merge_laws`, `merge_array`.*

### V2 — Flattening: optional

`[ x ]` flattens to `flatten(x)` when it matched. When it did not match:
`ε` if the optional is inside a capture, empty text `""` otherwise. "Inside
a capture" means the capture's **direct** value (V4); a sequence never
carries the named context to its children.

*Pins: `repetition` (`dashed` on `"ab"` omits `dash`), `optional_capture`
(`dash: null` when absent).*

### V3 — Flattening: repetition

Flatten each iteration, then:

1. if any iteration is a **map**, keep exactly the map iterations and drop
   every non-map iteration;
2. otherwise, if any iteration is an **array**, concatenate all array
   iterations and drop every non-array iteration;
3. otherwise, if the repetition is *directly* inside a capture (V4) and is
   empty, yield `[]`;
4. otherwise concatenate the text iterations (`ε` skipped; all-`ε` → `""`).

This is parslet's `CanFlatten` behavior, including its data loss; it is a
compatibility contract, not a recommendation (parsanol-ruby#231). The stable
idiom is to capture every structural iteration so rule 1 applies uniformly.

*Pins: `repetition`, `short_rep`, `repeat_flatten` (mixed iterations).*

### V4 — Named captures

`x as name` (K1) yields the map `{name: flatten(x)}` — note the capture's
inner flattening uses the *named* variant of V2/V3. The named variant
applies to the capture's **direct value only**: a sequence below the
capture flattens its children in the unnamed context, so an optional or
repetition nested inside a sequence never sees the named arm (the parslet
`CanFlatten` contract). Rule references are transparent: capturing a rule
captures what the rule produced.

**Edition 2's compiler-introduced wrappers never enter a capture's
value** (ruby#400): the wrap pass skips every rule a capture transitively
spans, so the leaves of edition 2 attach only to non-captured structure
and a capture's value equals its edition-1 value. Edition 2 is therefore
purely additive: its tree is the edition-1 tree plus `Named` maps for
references that produce no capture and sit outside every capture span.

---

## 3. Terminals

### T1 — Literal `"s"`

`("s", w, p) ⇓ (p + |s|, s)` iff `w[p, p+|s|) = s`; otherwise `⊥(p)`. A
non-empty literal never matches empty input. The empty literal is rejected at
compile time (X4) except as the zero-width marker (T6).

*Pins: `atoms_lexical`, `lookahead`, `repetition`, `skip_trivia`.*

### T2 — Case-insensitive literal `%i"s"`

Matches iff the next code units compare case-insensitively to `s`; consumed
text is the **input spelling**, not the pattern spelling. The value is the
consumed text. Engines implement this with their regex engine's Unicode-aware
`(?i:)` semantics — Unicode **simple** case folding, where Onigmo and
the regex crate agree on the folded match set. Folding parity is
pinned by corpus: `casefold_nonascii`, and `unicode_fold` (Latin-1
accents, the Greek sigma family — all four sigmas fold together —
Cyrillic; plain-ASCII lookalikes stay rejects).

*Pins: `casefold`, `casefold_nonascii`, `unicode_fold`.*

### T3 — Character class `%xNN`, `%xNN-MM`

Consumes exactly one code point whose value is in the specified range set and
yields that text. At end of input: failure. A class is never satisfied by more
than one character; `ANY` is the full range `U+0000–U+10FFFF`.

*Pins: `atoms_lexical`, `lookbehind`, `nesting`, `rejects`, `skip_trivia`.*

### T4 — Byte sequence `%x0D.0A`

Consumes the sequence of specified code points, one per element, yielding the
consumed text. It is a fixed-length terminal, not a repetition.

*Pins: `byte_sequence`.*

### T5 — `ANY`

Consumes one code point (T3 with the full range).

*Pins: `lookbehind`, `rejects`.*

### T6 — Zero-width marker `"" as name`

The empty literal is only expressible directly under a capture. It consumes
nothing and succeeds unconditionally; the capture records presence as
`{name: ""}` — an **empty zero-width token** at the current position (text
`""`, zero length, offset = the match position), never skipped and never an
error. Inside a repetition each iteration emits its own marker; bindings see
the value as the empty string. An absent optional capture is different: it
yields `ε` inside a capture (V2), not an empty token. It exists for presence
flags; it is the only zero-width primitive besides lookahead.

*Pins: gap G2; `zero_width_marker`; `capture_ergonomics` (ruby#645).*

### T7 — Unicode character classes `\w` `\d` `\s` (and negations), `%c{…}`

Shorthand classes consume one code point from their documented Unicode set:

- `\d` = `\p{Nd}` (decimal numbers); `\D` = its complement;
- `\s` = `\p{White_Space}`; `\S` = its complement;
- `\w` = `\p{Alphabetic}` + `\p{M}` + `\p{Nd}` + `\p{Pc}` +
  `\p{Join_Control}` (UTS#18 word characters — combining marks stay inside a
  word run); `\W` = its complement.

Named classes `%c{name}` are the documented names `word digit space alpha
alnum letter upper lower title mark number punct symbol separator control
blank xdigit ascii any`, each compiling to the property pattern listed in the
language guide. `%p{code}` general categories keep their U3 semantics.

`%i` / `%s` prefix a literal or class-like primary to force case-insensitive /
case-sensitive matching; class folding is the engine's Unicode **simple** case
folding (T2): `ſ`↔`s` and `K`↔`k` fold, `İ`/`ı` do **not** fold to `i`/`I`
(unlike Python `re`'s IGNORECASE extras). Both engines compile the same
property patterns and fold via the same regex engine contract.

*Pins: `unicode_classes` (shorthands, named classes, `%i`/`%s`, astral,
combining, Arabic-Indic digits).*

### T8 — Word boundary `\b` / `\B`

Zero-width; consumes nothing and yields nil. At a position `p` between the
code point ending at `p` and the code point starting at `p` (either absent at
input edges = non-word):

```
\b succeeds  iff  word(left) != word(right)
\B succeeds  iff  word(left) == word(right)
```

`word(c)` is the T7 `\w` set. The predicate is injection-exempt (S6): injected
skip trivia never moves the position it observes.

*Pins: `unicode_word_boundary` (ASCII, CJK, combining marks, astral
non-word code points, input edges, `\B`).*

---

## 4. Combinators

### C1 — Sequence `x y`

Evaluate left to right from `p`; the value is the merge (V1) of the children's
flattened values. If a child fails, the whole sequence fails at that child's
failure position and the position resets to `p` (M3).

*Pins: `atoms_lexical`, `lookahead`, `nesting`, `repetition`, `skip_trivia`.*

### C2 — Ordered choice `x / y`

Evaluate arms in source order from `p`. The first success wins; no later arm is
attempted. If all arms fail, the choice fails; the reported deepest position is
the maximum over the arms (diagnostics, §7). Choice is committed: a success
that leaves the rest of the enclosing sequence unsatisfiable does **not**
retry a later arm (PEG, not regex alternation).

*Pins: `lookbehind`, `nesting` (`emph / other`), `skip_trivia`.*

### C3 — Repetition `*x`, `1*x`, `m*n x`

Greedy, bounded by `min` (default 0) and `max` (default unbounded):

```
n = 0; q = p
while max is unbounded or n < max:
    if (x, w, q) ⇓ (q′, v):
        n += 1; keep v
        if q′ = q: break            # zero-width iteration counts once, then stops
        q = q′
    else: break
if n < min: ⊥(p)                     # position resets; no iterations survive
else: (q, [v₁ … vₙ])
```

A terminating failure of the body is normal end-of-repetition, not a failure of
the repetition. It never contributes captures. An iteration that consumes
nothing is counted once and then terminates the loop — repetition never hangs.

*Pins: `repetition` (2*2), `short_rep` (1*3), `rejects` (0*),
`atoms_lexical` (1*).*

### C4 — Optional `[ x ]`

Equivalent to `Repetition(x, 0, 1, :maybe)` (C3): one attempt at `p`; on
success its value, on failure `ε` with position `p` and no captures (M3).

*Pins: `repetition`.*

### C5 — Lookahead `&x`, `!x`

Evaluate `x` at `p` and **discard its entire effect** (position, value,
captures — engines checkpoint/roll back the capture store). Then:

```
&x  succeeds with ε at p  iff x succeeds
!x  succeeds with ε at p  iff x fails
```

A predicate is zero-width. It observes the **raw** next bytes: injected trivia
never applies inside a lookahead (S6), and a lookahead's body failures are not
part of the enclosing failure's expected set beyond the predicate itself.

*Pins: `lookahead` (negative), `rejects`, `lookbehind` (negative inside a scan
body). Positive lookahead is gap G1.*

### C6 — Behind guards `&<x`, `!<x`

At position `p`, evaluate whether `x` matches the text **ending at `p`**,
consuming nothing:

- `&<x` succeeds iff there exists `q ≤ p` with `(x, w, q) ⇓ (p, v)`;
- `!<x` succeeds iff no such `q` exists.

Bodies are restricted at compile time (X5): a case-sensitive literal is a
fixed byte window `w[p-|x|, p) = x`; a character class, general category
(`%p{L}`), named/shorthand class, case-insensitive literal, or an
alternation/sequence of those (a multi-class union or a fixed class
sequence) is the end-anchored flanking match; `%i` folds a class behind the
position. Anything else is a compile error. The guard is capture-neutral
(M3/C5) and injection-exempt (S6).

*Pins: `lookbehind` (`!< %x61-7A` before `"*"`), `unicode_lookbehind`
(`&< %p{L}`, `!< %p{L}`, multi-class unions, class sequences, folded class).*

### C7 — Rule references and recursion

A reference to rule `R` matches as `R`'s body does at the same position, with
the same value. Reference results are transparent for captures (V4) and
flattening: a reference does not add a tree level. Recursion is permitted when
it consumes input before recurring; left recursion is rewritten at compile
time (L1–L3) or rejected (X1). Memoization, program compilation, and caching
are unobservable optimizations (E1).

*Pins: `nesting`, `skip_trivia`, `lookahead`, `leftrec_arith`.*

### C8 — Atomic rules
`atomic R` builds `R` without trivia injection: it matches contiguously, sees
raw input, and — if it is an entry — receives no leading/trailing skip wrapper.
Apart from trivia interaction, atomic rules follow C1–C7 exactly.

*Pins: `atomic_skip` (the same sequence under a skip declaration, atomic and
non-atomic: the non-atomic body interleaves trivia and takes the S5 wrappers,
the atomic one rejects all four).*

### C9 — Direct left recursion (compile-time rewrite)

A rule whose ordered-choice branches include alternatives that begin with a
bare self-reference is **directly left-recursive**. The compiler rewrites it
at compile time into a chain of ordinary left-folding tier rules — the ANTLR 4
model — so the artifact contains plain atoms and every engine inherits the
semantics unchanged:

- Branches in source order are precedence tiers: **earlier alternatives bind
  tighter**. The non-recursive alternatives are the primary and act as the
  loosest operand.
- Tier `i` (for the `i`-th left-recursive branch, `suffix_i` being the branch
  without its leading self-reference, with every remaining self-reference
  rewritten to the previous tier) is:
  `T_i = T_{i-1} ( suffix_i )*`, with `T_0` = primary and the rule itself
  equal to the last tier. The fold is left-associative by construction.
- **L2 — branch restrictions.** A left-recursive alternative must begin with
  a *bare* self-reference (captures or predicates around it are rejected);
  its suffix must consume input (nullable suffixes are rejected); a rule with
  no non-recursive alternative, or consisting only of the self-reference, is
  rejected.
- **L3 — fold value.** The rule's value is exactly the flattened value of the
  rewritten loop grammar under V1/V3: a captured left-recursive rule flattens
  to `[primary_step, step₁, step₂, …]` in fold order (arrays hoist per V1);
  per-fold-step capture maps are not synthesized.
- **Indirect** left recursion (a cycle through other rules, including through
  the primary) is a compile error (X1).

*Pins: `leftrec_arith` (tiered precedence, left associativity, fold shape).*

---

## 5. Captures

### K1 — `x as name`

On success `(x, w, p) ⇓ (p′, v)`, yield `(p′, {name: flatten_named(v)})`.
On failure, no capture exists. Captures may repeat (e.g. inside a repetition);
consumers see them in source order (B1). Duplicate names inside one map merge
by V1 (right-biased); grammar-authored `as` captures that would collide in
one sequence are rejected at compile time (X7), while edition-2's
compiler-introduced `Named` wrappers are exempt and merge by V1.

*Pins: all `example` expectations; `atoms_lexical`, `nesting`, `repetition`,
`short_rep`.*

### K2 — Capture value

The captured value is the flattened value of the captured expression, with the
*named* flattening variant (V2/V3): an absent optional inside a capture is
`ε`, not `""`; an empty captured repetition is `[]`, not `""`.

*Pins: `repetition` (`dash` omitted on `"ab"`); gaps G5/G6.*

### K3 — Captures across sequence and choice

Captures thread through sequences in source order. Ordered choice exposes only
the winning arm's captures (M3). Uncaptured text is transparent to bindings:
bindings read named captures only (B1).

*Pins: `nesting`, `skip_trivia`.*

### K5 — Captured trivia (`skip = trivia capture: comments`)

When the skip declaration names a capture kind, matched trivia rides with the
**next successful capture** as an additional `comments:` entry; trailing trivia
attaches to the enclosing entry capture. Whitespace-only units are never
recorded. Captured trivia bytes never join span captures. Without the
`capture:` option, injected trivia is capture-free (S3).

*Pins: `trivia_capture` (acceptance); the attached `comments:` data is pinned
by the Ruby differential spec.*

---

## 6. Trivia injection (`skip = rule`)

### S1 — Injection points

A grammar may declare `skip = R`. At compile time an optional match of `R` is
inserted at token boundaries; this is a source-to-source rewrite, baked into
the artifact's atom graph (consumers need no special support):

- at the start of every sequence element (including rule references), except
  before a lookahead or an already-injected skip;
- before a bare terminal that forms a whole rule body;
- recursively inside alternatives, optionals, and named captures;
- inside a repetition body only before rule-reference children of a sequence
  body — scan bodies such as `( !"x" ANY )*` stay verbatim, and a single
  reference body relies on the reference's own leading injection;
- not inside lookaheads (S6);
- not in the skip rule itself or the rules it transitively references;
- not in atomic rules (C8).

*Pins: `skip_trivia` (interleaved trivia), gap G8 for the exemptions.*

### S2 — Skip rule constraints

The declaration must be a rule reference or an alternation of rule references,
and the rule must be **non-nullable**: a skip that can match empty would loop
at injection points. Both are compile errors.

*Pins: `skip_trivia` validity is compile-checked; the error paths are pinned by
compiler specs.*

### S3 — Capture-free, value-free

Injected trivia consumes input but contributes `ε` to the enclosing value and
no captures; its bytes never join span-joined captures.

*Pins: `skip_trivia` (examples contain `key`/`value` only).*

### S4 — Diagnostics suppression

Failures inside injected trivia never surface: deepest-failure positions and
expected sets point at real content. A skip that partially matched and then
failed is simply "no trivia here".

*Pins: `skip_trivia` rejection at `"abc = "`; the offset is asserted in the
recovery specs.*

### S5 — Entry boundaries

Non-atomic entry roots take leading and trailing trivia before the
full-consumption check (M0), so leading whitespace and trailing comments parse.

*Pins: `skip_trivia` (`"  abc = 42"`); trailing trivia is gap G10.*

### S7 — Declared resync (recovery, R2)

A `resync <rule> = <pattern>` declaration is a **recovery policy**, not part
of the match relation: at a failure point inside (or under) `<rule>`, the
recovery pass consumes each match of `<pattern>` — from the failure cursor to
the pattern match's end — as one annotated error span (`{offset, skipped,
resumed_at}`), bounded at 8 rounds, and resumes iterations after the span.
Declared patterns own the spans deterministically; rules without a declaration
use the engine's inferred scan (next viable iteration start). The pattern
bakes into the artifact (`entry.resync`), so every engine recovers with
identical spans. Captures inside a declared pattern are a parse error.

*Pins: `recovery_resync_declared` (differential, both engines); offsets and
spans asserted by the recovery specs.*

### S6 — Lookahead exemption

A lookahead's body is never injection-rewritten: its contract is the raw text
ahead. Interiors stay exempt even through rule references. Behind-guards and
the word-boundary predicate (`\b` / `\B`) observe raw adjacent text too: no
injected skip is placed immediately before them.

*Pins: `skip_lookahead`, `unicode_word_boundary`, `unicode_lookbehind`.*

---

## 7. Failure and diagnostics

### F1 — Deepest real-content failure

A failure carries the maximum position reached by a failed terminal on
real content. Engines MUST report the same offset for the same grammar and
input (this is the value exposed as `error.offset` by recovery, E2). The
rendered message, expected-set wording, line/column formatting, and cause-tree
shape are informative, not normative.

*Pins: recovery specs (offset equality across engines); corpus accept/reject
cases pin only success/failure.*

---

## 8. Bindings layer

Bindings run on the **flattened** tree after a successful parse. They never
change whether input parses.

### B1 — Capture collection

Walk the flattened tree: every map key contributes a value to the ordered list
for that name (breadth-first, source order); arrays are traversed. Bindings read
only named captures (no positional access to unnamed text).

### B2 — Scalar bindings

`capture -> field (type)` assigns the **first** collected value for `capture`
to `field`. If the capture is absent, the field is absent (not `nil`).

### B3 — Casts

Applied after preprocessing (B5), in this order:

| Type | Rule |
|---|---|
| `integer` | `Integer(value)` — invalid input raises a binding error |
| `float` | `Float(value)` — invalid input raises |
| `string` | scalar values only (text, number, boolean, nil); stringified; non-scalars raise |
| `boolean` | `true`, or case-insensitive `"true"`; everything else false |
| other/unknown | passed through unchanged (e.g. enum keys) |

*Pins: `bindings_types` (integer); float/boolean are gap G7.*

### B4 — Array bindings

A path containing `[]` groups capture names into one array of objects:
`capture -> items[].field (type)`. The list length is the maximum capture count
in the group; element `i` takes the `i`-th value of each capture, omitting
fields whose capture has no `i`-th value. At most one `[]` level is supported;
any other dot/array nesting is rejected at apply time.

*Pins: gap G6.*

### B5 — Preprocessing

`preprocess: step` names a declared step list, applied before the cast.
`table_lookup T from -> to` maps the value through table `T`'s `from` column to
its `to` value; a value with no row passes through unchanged. Steps apply in
declaration order. Unknown ops/steps are errors.

*Pins: `preprocess_table` (accept/reject; binding-level example is gated on a
native table-on-bind limitation noted in the case).*

### B6 — Canonical equality (tests)

`capture` and `example` expectations compare through one canonical form:
maps stringify keys and recurse, arrays recurse, `nil`/booleans/integers are
themselves, floats render as their **JSON number text** (shortest round-trip
digits in the JSON gem's notation — the B6 canonical float form used for
checksums), and everything else is `String(value)`. This removes
engine/representation differences; a test can never pass on one engine and
fail on another over representation. Float expectations ride the artifact
checksum, so the canonical float form is load-bearing across engines
(`bindings_float`).

---

## 9. Data-driven alternatives and tables

### D1 — `alt from_table "T" column "C" [ignore_case]`

Expands at **compile time** into an ordered choice of exact literals, one per
value of column `C`, sorted **longest first** (then lexicographically),
independent of row order. Longest-first is normative: with overlapping values
(`"A"`, `"AB"`) it is what makes `"AB"` reachable under ordered choice (C2).

With `ignore_case`, each value expands as a case-insensitive literal with
`%i"..."` semantics (matches any casing; the capture records the raw input),
sorted by the original value length exactly as above. Duplicate values in
column `C` are compile errors; under `ignore_case` the comparison folds case
(`"CD"` and `"cd"` duplicate). Empty tables, empty rows, rows missing or with
an empty value in `C`, and exact duplicate rows are compile errors naming
the table and the 1-based row position. A table expands as one node, so the
pairwise alternatives order-warning lint does not walk its branches.

*Pins: `preprocess_table` (non-overlapping values), `from_table` specs;
table overlap covered by `table_overlap`.*

### D2 — Table manifest and inline tables

Tables are declared inline in a `tables { ... }` section (`NAME: { col: value }`
rows acquire the `name` column; `{ col: value }` rows are array-shaped),
which takes precedence over external files, or resolved from `NAME.yaml` /
`NAME.yml` / `NAME.json` under the compile-time `tables_dir`. Referenced
tables — including tables referenced only by a `table_lookup` preprocess
step — are embedded as `{ "file": "NAME.yaml", "rows": [...] }` in the
artifact and covered by its checksum; consumers resolve `table_lookup` from
the artifact, never from the filesystem. Hash-shaped tables acquire a `name`
column from their key; array tables are rows as-is with string keys.
Imported inline tables merge by name; identical rows share, differing rows
collide at compile time.

*Pins: `preprocess_table` + `stages.yaml`, `from_table` specs.*

### I1 — `use name` (compile-time composition)

`use name` at the top of a source file loads `name.parg` from the configured
import directories and merges it **at compile time**:

- every imported rule is renamed `name.rule`, and references inside imported
  rules are rewritten to match; capture names are preserved;
- imported entries, bindings, preprocess steps, tests, and docs merge with the
  same prefix (`name.entry`);
- imports are recursive; cycles and missing files are compile errors;
- package-aware imports (parsanol-ruby#649): an import map
  (`parg-imports.json`/`.yaml` beside the grammar or `--map FILE`) pins a
  `use` name to a path, optional version constraint over the imported
  grammar's declared version, and optional source checksum
  (`sha256` over LF-normalized UTF-8 text). Resolution is deterministic
  (map entry wins, then map `import_dirs`, then call-site directories);
  missing, mapped-path-absent, ambiguous, cyclic, and duplicate imports
  are actionable compile errors naming the import and candidates/cycle
  path. With a map active the envelope carries an additive `imports`
  provenance array (name, qualified, path, version, checksum,
  resolved_from, constraint) sorted by qualified name and covered by
  checksum/semantics_hash;
- the artifact bakes the expansion — consumers never resolve imports, and an
  imported grammar's behavior is exactly the merged grammar's behavior under
  C1–C7.

A `.parg` with no compiled sibling artifact is an **import helper**: its only
contract is what importing grammars observe.

*Pins: `helper`, `imports`.*

---

## 10. Test phases in the artifact

### A1 — `accept` / `reject`

`accept "w"`: `parse(entry, w)` succeeds under M0. `reject "w"`: it fails.
These pin the parse relation only.

*Pins: every corpus case.*

### A2 — `capture "w" { k: v }`

Compares the **grammar-layer** capture tree canonically (B6): raw named
captures, no bindings applied, no preprocess. A grammar can pin parse behavior
before any bindings exist. Values are the captured flattened values (text for
text captures).

*Pins: `atoms_lexical`, `casefold`, `entries`, `imports`, `lookbehind`,
`nesting`, `repetition`, `short_rep`, `skip_trivia`, `trivia_capture`.*

### A3 — `example "w" { k: v }`

Compares the **bindings-layer** result: bound, preprocessed attributes, exactly
what `parse_and_bind` hands the consumer. Requires a `bindings` section to exist
for the entry; without one, compilation fails with an authoring error.

*Pins: `bindings_types` (scalar casts), `bindings_array` (array paths),
`bindings_casts` (boolean).*

### A4 — `shape "w" <value>`

Compares the **whole flattened parse tree** canonically (B6) against an
arbitrary expectation value (text, number, boolean, null, array, or nested
object). This is the only phase that can observe V1 merge laws and V3
repetition flattening, because `capture` asserts per-name first values only.
No bindings section is required.

*Pins: `repeat_flatten` (V3), `merge_laws` and `merge_array` (V1).*

The compiler runs all in-file tests at build time: a failing test fails the
build. The artifact carries the tests so every engine replays the same
expectations.

---

## 11. Static obligations (compile time)

These are part of the language: a compiler MUST reject the grammar, not defer
to runtime.

### X1 — Left recursion (indirect)

Direct left recursion is rewritten at compile time (C9). **Indirect** left
recursion — a cycle that reaches the rule through other rules, including
through the rewritten rule's primary — is a compile error. Unguarded left
recursion loops in a PEG.

### X2 — Branch shadowing

Within an ordered choice:

- a branch that can match empty before the last branch is an error (it shadows
  all later branches);
- two identical literal branches are an error;
- a shorter literal branch placed before a longer literal branch it prefixes is
  an error ("reorder longest-first").

### X3 — Ordering warnings

Branches with shared first bytes, or whose first set is not statically known,
emit a warning that the choice is order-dependent. Warnings are recorded in the
artifact lint section; they do not fail compilation.

### X4 — Lexical/representation rejections

- An empty string literal is rejected except as the zero-width marker (T6).
- `[ … ]` is the optional form. A bracket containing a sequence of two or more
  character classes is rejected (it would parse as an optional sequence of
  single characters and can match empty; the multi-range class is the
  alternation spelling).
- Empty literals cannot be used to force zero-width matches outside captures.

### X5 — Behind-guard bodies

The body of `&<` / `!<` must be a case-sensitive literal, a case-insensitive
literal, a character class, a general category (`%p{L}`), a named or shorthand
class, a builtin class reference, or an alternation/sequence of those;
anything else is a compile error (an arbitrary rule has no bounded
behind-window).

### X6 — Skip validity

See S2: rule-reference shape and non-nullability are compile errors.

### X7 — Duplicate capture names

Two explicit `as` captures with the same name that would merge into one map
sequence (including through rule references and optional siblings) are a
compile error; the diagnostic names the rule and the line/column of both
occurrences. Duplicate names in different alternatives, at different nesting
levels, or in different repetition iterations are fine. Edition-2's implicit
rule-name wrappers are exempt (`sep ":" sep` stays legal; V1 merge wins).

---

## 12. Engines and artifacts

### E1 — Engine decline is unobservable

Engines may decline to execute any sublanguage: the Ruby VM marks a grammar
`:fallback` on unsupported shapes or step-budget exhaustion; the native engine
aborts to the interpreter on `CustomRef` (dynamic artifacts). Decline MUST NOT
change the result. Whatever engine runs, the flattened tree, the capture lists,
and accept/reject MUST be identical (structural comparison; text may be string
or slice).

*Pins: `trivia_capture` (Ruby bytecode VM declines to the interpreter on its
skip/trivia shapes and still produces the corpus result); not directly
corpus-expressible for the native interpreter abort, which the differential
gate covers.*

Memoization, program compilation and caching are **unobservable
optimizations** (C7): an engine may skip any of them and MUST still produce
the same result. The Rust walker makes this executable — `new_reference`
disables every memo table, fused scan and terminal fast path, running the
plain recursive relation this document states. The whole conformance corpus
replays identically in reference mode
(`parsanol/tests/reference_mode.rs`), and `Native._parse_handle_reference`
exposes it to the cross-engine fuzz as an independent fifth path.

### E2 — Recovery extension (R1)

`parse_recovering(entry, w)` never raises:

- success → `{ok: true, shape: <tree>}` (identical to `parse`);
- failure → `{ok: false, captures: {name: [values…]}, error: {offset, …},
  consumed_upto: n}`.

`error.offset` is the F1 deepest real-content position. `consumed_upto` is the
maximum input position reached. `captures` is a **journal superset**: it
includes captures observed on branches that later failed, and therefore MUST
NOT be used to infer M3 transactional behavior. The strict contract remains
`parse`. Implementations may satisfy recovery with a journaling re-parse; the
journal's exact rollback point is not normative, but the offset and
`consumed_upto` are.

*Pins: recovery specs in parsanol-ruby/parsanol-rs/parsanol-ts.*

### E3 — Artifact envelope and compile parity

An artifact is `parsanol-tree/v2`: `entries` (root, portable grammar, bindings),
`bindings`, `preprocess`, `tables`, `tests`, `skip`, optional `states`/
`dynamic`, `source`, `source_hash` = SHA-256 of the source text,
`compiler_version`, `validated` (the bake receipt), and `checksum` over the
envelope. `source_hash` binds the artifact to the exact `.parg` text
(comments included). A host-runtime artifact additionally carries `customs`
and `"host_only": true`; portable artifacts MUST NOT carry either, and
portable compilation rejects `custom` atoms before emission (parsanol-ruby#647).

Compile parity compares envelopes produced from the same source **excluding
`compiler_version`, `checksum`, `byte_checksum`, and `validated`** (those
legitimately vary by compiler build and bake). Everything else, including
`source_hash`, is normative. Engines MUST parse the embedded portable
grammar, never re-derive it from `source` (the source is carried for
dynamic/native-abort fallback, not as the runtime contract).

#### E3.1 — Integrity: `checksum`, `byte_checksum`, `validated`

Two digests travel inside the artifact; no sidecar file exists.

- **`checksum`** (canonical, content): SHA-256 over the canonical JSON form
  of the envelope — recursively key-sorted, JSON-gem float notation — with
  `checksum` AND `byte_checksum` excluded from the payload. It is the
  cross-engine content contract: every engine re-derives the same digest
  for the same envelope. Recomputed and compared on load (the deep tier),
  and always computed at bake.
- **`byte_checksum`** (byte-exact, file): written at bake by
  `Compiler.seal_json`. The bake serializes the final envelope, computes
  SHA-256 over those exact bytes **with the digest's own 64-hex region
  replaced by 64 zeros**, and stores `sha256:<hex>` in that region — the
  zeroed and real forms are the same width, so the substituted bytes and
  the written bytes differ only inside the digest itself. Loaders that
  receive the raw text re-verify with the same substitution: one O(bytes)
  hash pass, no JSON parse, no canonicalization. This is the fast tier;
  any flipped bit, wrong file, or hand edit anywhere outside the zeroed
  region is rejected before parse work. The digest is
  **producer-serialization-specific** (a rust bake and a ruby bake produce
  different bytes and different `byte_checksum`s for the same canonical
  envelope) and is therefore excluded from the canonical payload and from
  compile parity. Loaders that receive only a parsed envelope (no raw
  text) skip this tier and fall back to `checksum`.

- **`validated`** (the bake receipt): what the bake actually checked —
  `lint_errors` (0: the compiler refuses to emit with lint errors),
  `lint_warnings` (the advisory count also visible under `lint`),
  `tests_total`/`tests_failures` (the embedded test section replays green
  or the bake fails), and `self_test` (whether the native engine was
  available for the bake-time whole-envelope replay). "Is this grammar
  valid/validated" is thus an inspectable envelope field covered by both
  digests, not an out-of-band claim. Artifacts baked before the receipt
  existed simply lack the field; loaders treat its absence as
  unattested-but-loadable.

Verification order at load: parse → `byte_checksum` (fast tier, when both
the field and the raw text are available) → `checksum` (canonical, always).
Old artifacts without `byte_checksum` load through the canonical path
unchanged. `semantics_hash` excludes both digests and the producer stamps
(`compiler_version`, `unicode_tables`) — it remains the behavior
fingerprint stable across re-bakes.

#### E3.2 — Compile-time metadata split and sidecar

Four envelope members are compile-time-only (`lint`, `source`, `docs`,
`tests` — `Compiler::METADATA_FIELDS`, the same list as parsanol-rs
`METADATA_FIELDS`). A `metadata: :strip` compile (CLI
`parg compile --strip-metadata`) removes all four from the runtime
artifact and re-derives the canonical `checksum` over the stripped
payload; the byte tier (`byte_checksum`) is re-sealed over the emitted
text. `semantics_hash` and `source_hash` are preserved verbatim from the
full bake — stripping is a representation change, not a grammar change —
so a stripped artifact's `semantics_hash` equals the unstripped bake's
and is not re-derivable from the reduced payload. The compile-time fields
travel to `<out>.meta.json` (`kind: "parg.lint-meta"`, `schema_version`,
`artifact_checksum` binding the stripped artifact's `checksum`, plus the
omitted fields). `--lint-sidecar` / `lint: :omit` remains the lint-only
form (`artifact_checksum`, `kind`, `lint`, `schema_version`),
byte-compatible with parsanol-rs `strip_metadata_with_lint_sidecar`;
loaders read optional sidecar members leniently. Default compilation
keeps all four inline. A stripped artifact parses on the runtime
stored-grammar/native lane; paths that rebuild from embedded `source` or
replay embedded `tests` report the missing metadata loudly rather than
silently skipping.

---

## 13. Corpus coverage matrix

Every current corpus case, the rules it pins, and the sharp edges it covers.
Gaps in the other direction (rules without cases) are in §14.

| Corpus case | Rules pinned | Sharp edge covered |
|---|---|---|
| `atoms_lexical` | T1, T3, C1, C7, K1, V1, V2, A1, A2, M0 | byte-range classes; text captures; capture-phase assertions |
| `bindings_types` | C3 (exact 2*2), K1, K2, B1, B2, B3 (integer), A1, A3, M0 | integer cast; the bindings-layer test phase |
| `casefold` | T2, T1, C1, C3, K1, A1, A2, M0 | case-insensitive literal: accept/reject/reject-prefix |
| `entries` | C7, T3, C3, K1, A1, A2, M0 | several entries over one rule set; entry-scoped tests |
| `helper` | I1 | import helper: a source-only grammar |
| `imports` | I1, T1, C1, C7, K1, B1, A1, A2, M0 | `use` merge, qualified reference `helper.code` |
| `lookahead` | T1, C1, C5 (negative), C7, M0, A1 | zero-width predicate after a repetition |
| `lookbehind` | T3, C5 (negative), C6 (both signs), K1, V3, M0, A1, A2 | behind-guard on a class; scan body `( !"*" ANY )` verbatim under C2 |
| `unicode_classes` | T7, T2, T3, C1, C3, K1, M0, A1 | shorthands `\w`/`\d`/`\s`/`\W`/`\D`, named `%c{letter}`, `%i`/`%s` class fold, astral/CJK/Arabic-Indic/combining |
| `unicode_lookbehind` | C6, X5, T3, T7, C1, M0, A1 | behind-guard over `%p{L}`/`%p{N}`, multi-class union, class sequence, folded class, negation |
| `unicode_word_boundary` | T8, C1, T2, M0, A1 | `\b`/`\B` over CJK, combining marks, astral non-word code points, input edges |
| `nesting` | T3, C1, C2, C3, C7, K1, V4, M0, A1, A2 | nested references; rejected `"a..b"` |
| `preprocess_table` | D1, D2, B5, B3 (string), M0, A1 | compile-time table expansion; binding preprocess |
| `rejects` | T3, T5, C1, C3 (0*), C5 (negative), M0, A1 | unclosed quote; empty string accepted |
| `repetition` | T1, C3 (exact), C4, K1, V2, V3, B1, B3 (string), A1, A2, M0 | optional absent capture omitted; `"abc"` rejected by M0 |
| `short_rep` | T3, C3 (bounded), K1, V3, B3 (string), A1, A2, M0 | upper bound then M0 rejection |
| `skip_trivia` | S1, S2, S3, S4, S5, T1, T3, C1, C7, K1, B1, A1, A2, M0 | interleaved trivia; entry-leading skip; failure after skip |
| `trivia_capture` | K5, S1, S2, S3, S4, S5, T1, T3, C3, C5, C7, K1, A1, A2, M0, E1 | comment trivia, nested block comments, VM decline path |
| `lookahead_positive` | C5 (positive), T1, C3, M0, A1 | positive lookahead, zero width |
| `zero_width_marker` | T6, T3, C3, K1, A1, A2, M0 | `"" as name` presence marker |
| `byte_sequence` | T4, T3, C3, M0, A1 | CRLF byte sequence; lone CR/LF rejected |
| `skip_lookahead` | C5, S1, S4, S5, S6, T1, M0, A1 | lookahead sees raw text; entry trailing trivia |
| `trailing_trivia` | S1, S5, T1, C3, M0, A1 | trailing whitespace before full consumption |
| `table_overlap` | D1, D2, C2, T1, M0, A1 | longest-first table expansion |
| `casefold_nonascii` | T2, T1, C1, M0, A1 | Unicode case folding |
| `optional_capture` | C4, K1, K2, V2, M0, A1, A2 | absent optional captured as nil |
| `bindings_array` | B1, B2, B3, B4, C3, K1, A1, A3, M0 | array-of-objects bindings |
| `bindings_casts` | B2, B3, K1, C1, A1, A3, M0 | boolean cast |
| `repeat_flatten` | V3, C3, K1, A1, A2, A4, M0 | hash-only retention; text concatenation |
| `merge_laws` | V1, C1, K1, A1, A4, M0 | right-biased duplicate keys; text dropped beside maps |
| `merge_array` | V1, V3, C1, C3, K1, A1, A4, M0 | array hoisting in sequence merge |
| `leftrec_arith` | C9, C2, C3, C7, K1, A1, A4, M0 | tiered precedence, left associativity, fold shape |
| `atomic_skip` | C8, S1, S5 | atomic body is contiguous and wrapper-free; the non-atomic twin interleaves trivia |
| `stages.yaml`/`overlap.yaml` | D2 | table rows embedded in the artifact |
| all in-file tests | A1, A2, A3, A4, B6 | canonical equality across engines |

## 14. Coverage gaps

Rules without a corpus case are tracked in **parsanol-rs#254**. Summary:

| # | Rule | Missing case |
|---|---|---|
| — | — | none: G7f (float canonical form, rs#267) and G8b (atomic-vs-skip, `atomic_skip`) are closed; the remaining pins are the not-corpus-expressible X/E classes |

Not corpus-expressible (pinned by compiler/runtime specs): X1–X7 and E2.
E1 is pinned indirectly — `trivia_capture` forces the Ruby VM's decline path.

---

## 15. Changing this document

1. A normative change is a language change: it requires a corpus case (or a
   spec for X/E rules) in the **same PR series**, updated rule text, and a
   matrix update. WPT rule 3 applies — the red case is the issue tracker.
2. A corpus PR that adds or changes a case must cite the rule ID(s) it pins in
   the case's `## Semantics:` line (see the corpus README).
3. When this document and the guide diverge, this document wins; fix the guide
   in the same PR.

---

## 16. Recovery

The recovery contract (R1/R1.5/R2 shipped; normative for every engine
that exposes a recovering parse):

1. **Envelopes.** Two APIs, one contract:
   - the capture-facing `parse_recovering` never raises —
     `{"ok": true, "shape": …}` on success; on failure
     `{"ok": false, "error": {"offset": …}, "captures": {…}}`, where
     `error.offset` is the deepest failure position and `captures`
     carries every capture observed before the failure (a best-effort
     superset; the Ruby journaling re-parse is tree-parity-enforced
     against the native recovery journal);
   - the shape-facing `parse_shape_recovering` returns
     `{"ok": true, "shape": …}` on success and
     `{"ok": false, "partial": …}` on failure — the recovered tree,
     typed on the wasm/ts wire (parsanol-ts#106).
2. **Declared resync (R2).** A grammar may declare `resync <name> =
   <pattern>` per rule: on failure the recovery layer skips the
   pattern's junk run and resumes at the next boundary. The author
   owns the spans; the engine never trial-scans. The recovered suffix
   folds into the envelope (the json.parg declarations are the
   reference: suffix coverage 14.7% → 92.6% vs tree-sitter's 70.6%,
   parsanol-rs#548 layer 2).
3. **Cross-engine canonical equality.** The recovery envelopes are
   canonically equal across ruby (both lanes), rs native, and wasm on
   the corrupted corpus (benchmarks/published/corpora/json-corrupted, 61
   cases; the differential is pinned by the ts suite and re-scored by
   `benchmarks/published/score_recovery.py`).
4. **Success paths are untouched.** Recovery activates only on
   failure; a successful parse pays nothing (asserted by the
   throughput receipts).

---
