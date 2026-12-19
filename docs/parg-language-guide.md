# PARG — the parsanol grammar language

*Programming guide and language reference. Version: 0.1 (this document
describes what ships in parsanol-ruby `Parsanol::PARG` today).*

PARG is a text language for writing parsanol grammars. One `.parg` file is the
**single source of truth** for a grammar: it compiles to a checksummed
**artifact** whose grammar section is the same portable JSON the native
engines (Ruby ext, FFI, wasm, Rust) register. Humans review the text;
machines consume the JSON; the checksum binds them together.

```
grammar.flavor.parg  ──compile──▶  artifact.json (portable grammar + bindings
     ▲                              + preprocess + tables + sha256)
     │                                      │
     └── the committed contract             ├── parsanol-ruby (atoms, parse)
                                            ├── parsanol-rs    (Grammar::from_json)
                                            └── @parsanol/wasm
```

The design has one rule: **a grammar or binding change is one edit in one
file**, and every language runtime inherits it — proven by the artifact
checksum and the conformance corpus.

## Feature status

Every feature section in this guide carries a one-line status so external
consumers (parsanol.github.io included) can make shipped/not-shipped
decisions without reading PR threads. The convention (`rake lint:docs`
enforces the shape):

- `status: shipped (1.3.131)` — the feature works in that release and later.
- `status: partial (validation half shipped in 1.3.109; emission tracked in #…)` —
  part shipped, the rest carries an open tracking number.
- `status: specified (not implemented)` — designed, nothing ships.
- `status: roadmap` — future work, no design yet.

The semantics doc's law sections (M/V/T/C/K/S/F/B/D/I/A/X/E) describe
shipped behavior by definition — aspirational items live only in its
coverage-gaps section.

## Quick start

```
# demo.parg
grammar Demo version "1.0.0" {

  ## Publisher code: case-insensitive tag; the capture keeps
  ## whichever spelling the input had.
  publisher = {
    %i"iso" / %i"ieee"
  }

  digit = %x30-39
  number = 1*digit

  ## An ISO-style identifier: publisher, one space, a number.
  iso_identifier = { publisher as publisher " " number as number }

  bindings iso_identifier {
    publisher -> publisher (string)
    number -> number (integer)
  }

  entry identifier: iso_identifier

  test identifier {
    accept "iso 12345"
    accept "IEEE 7"
    reject "iso  12345"
    capture "iso 12345" { publisher: "iso"
      number: "12345" }
  }
}
```

```ruby
require "parsanol"

document = Parsanol::PARG::Parser.new(File.read("demo.parg")).parse
result   = Parsanol::PARG::Compiler.compile(document, tables_dir: "tables")
File.write("demo.artifact.json", JSON.generate(result.envelope))

artifact = Parsanol::PARG::Artifact.load("demo.artifact.json")
artifact.parse("identifier", "iso 12345")        # parsanol-shape tree
artifact.parse_and_bind("identifier", "iso 12345")
# => { publisher: "iso", number: 12345 }
```

`parse` is **native-first**: the envelope's grammar section is the exact
portable JSON the Rust engine registers, so the default path is a straight
register-and-run through `parsanol-rs` — no Ruby recompilation. The Ruby
atom runtime remains available explicitly (`mode: :ruby`) and serves as
the fallback on platforms without the native extension. The two paths are
held to parity by spec.

`Parsanol::PARG::Import.import(:abnf, text)` (also `:ebnf`, `:pest`) returns
PARG source generated from a foreign grammar — commit the result and compile
it like hand-written PARG.

## Syntax reference

### Lexical

- `#` starts a **comment**, running to end of line.
- `##` starts a **doc comment** — it attaches to the rule that follows it
  and ships in the artifact (`docs`), not just the source file.
- Identifiers: `[A-Za-z_][A-Za-z0-9_]*`. Rule names are case-sensitive.
- **Rule bodies are self-delimiting or line-terminated**: `name = { ... }`
  treats newlines and comments as whitespace inside the braces; a body
  without braces ends at the newline. Mix freely; see
  [Rule bodies](#rule-bodies-the-brace-form-self-delimiting-rules).
- Sections (`grammar`, `entry`, `bindings`, `preprocess`, `tables`) are
  line-oriented throughout; table rows may use explicit braces.
- Keywords: `grammar version as alt from_table column ignore_case bindings
  preprocess entry table_lookup`. They cannot name or reference rules.
- **Case-insensitive matching captures the raw input**: `%i"iso"` matches
  `ISO`, `Iso` and `iso`, and the capture records whichever spelling the
  input had — pin expectations accordingly. `alt from_table ... ignore_case`
  has the same matching semantics for every value in the column.

### Terminals

| Form | Meaning |
|---|---|
| `"abc"` | exact literal (case-sensitive) |
| `%i"abc"` | case-insensitive literal |
| `%s"abc"` | exact literal (spelling for imports; same as `"..."`) |
| `%x41` | one byte 0x41 |
| `%x41-5A` | one byte in the range 0x41–0x5A |
| `%x0D.0A` | a sequence of bytes: 0x0D then 0x0A |
| `%p{L}` | a Unicode general-category class (`GENERAL_CATEGORIES` codes) |
| `\w` `\W` | Unicode word class / its complement (see [Character classes](#character-classes)) |
| `\d` `\D` | Unicode decimal digits `\p{Nd}` / its complement |
| `\s` `\S` | Unicode `White_Space` / its complement |
| `%c{name}` | named character class (see [Character classes](#character-classes)) |
| `\b` `\B` | word-boundary predicate over the documented `\w` set (zero-width) |
| `%i X` / `%s X` | prefix a literal or class-like primary: force case-insensitive / case-sensitive |

String escapes: `\"`, `\\`, `\n`, `\t`, `\r`.

### Operators

| Form | Meaning | Compiles to |
|---|---|---|
| juxtaposition | sequence | `Sequence` |
| `a / b` | **ordered** choice (first match wins) | `Alternative` |
| `[ x ]` | optional (maybe) | `Repetition(0,1,:maybe)` |
| `( x )` | grouping | — |
| `*x` | zero or more | `Repetition(0, ∞)` |
| `1*x` | one or more | `Repetition(1, ∞)` |
| `2*4x` | two to four | `Repetition(2, 4)` |
| `4x` | exactly four | `Repetition(4, 4)` |
| `*?x` | lazy zero or more (minimal first) | `LazyRepetition(0, ∞)` |
| `1*?x` | lazy one or more | `LazyRepetition(1, ∞)` |
| `2*4?x` | lazy two to four | `LazyRepetition(2, 4)` |
| `4?x` | lazy exactly four | `LazyRepetition(4, 4)` |
| `[? x ]` | lazy optional (absent until needed) | `LazyRepetition(0, 1, :maybe)` |
| `!x` | negative lookahead | `Lookahead(false)` |
| `&x` | positive lookahead | `Lookahead(true)` |
| `!<x` | negative behind-guard | `Lookbehind(negative)` |
| `&<x` | positive behind-guard | `Lookbehind(positive)` |
| `x as name` | capture — names the parse result | `Named(name)` |

Repetition prefixes bind one primary: `3*(a b)` — parenthesize composites.
A capture binds the primary it follows: `dash number as part` captures
`number` only — and after a repetition's closing paren, `*( x ) as name`
captures the whole repeated run (an `as` inside the body's own parens,
`*( ( x ) as each )`, names each iteration's `x`).

**Duplicate capture names.** Two explicit `as` captures with the same name
that would merge into one map in a sequence are a **compile error**: the
diagnostic names the rule and the line/column of both occurrences —
`rule root: duplicate capture name "x" in one sequence at line 2, column 26
(first occurrence at line 2, column 17)`. The same name in different
alternatives, at different nesting levels, or in different repetition
iterations is fine. Edition 2's implicit rule-name wrappers are exempt: a
rule referenced twice (`sep ":" sep`) is ordinary structure whose duplicate
keys merge right-biased by V1.

**Zero-width marker.** `"" as name` is the only zero-width primitive besides
lookahead. It consumes nothing and succeeds unconditionally, emitting an
**empty token** — `{name: ""}` with zero length at the current offset — in
every engine, never skipped and never an error. Inside a repetition it emits
one marker per iteration; bindings see the value as the empty string. This
is deliberately different from an absent optional capture, which yields
`nil` inside a capture (V2).

### Rule bodies: the brace form (self-delimiting rules)

A rule body is normally **newline-terminated** — one line, one rule. The
**brace form** makes the body self-delimiting:

```
## Publisher code: case-insensitive tag; raw input is captured.
publisher = {
  %i"iso" / %i"ieee"
}

## ISO-style identifier: publisher, one space, a number.
iso_identifier = { publisher as publisher space number as number }
```

Inside braces, newlines and comments are whitespace and the body extends
to the matching `}`. Normative rules:

1. A brace body may open only at the **rule head** (immediately after
   `=`). Brace groups are not expressions inside a body — composites
   group with `( ... )` — so `{` stays unambiguous everywhere.
2. The body ends at the first unmatched `}`. After it, the next
   declaration begins; no continuation syntax exists.
3. `##` doc comments attach to the following rule in either form; with
   braces the attachment is structural (one block, one comment) rather
   than line-positional.
4. Both forms compile to the same atom stream — engines never see the
   difference.

**Compatibility:** `{` after `=` is new syntax. Verified 2026-10-24 over
all 67 PARG sources in the ecosystem (conformance corpus, benchmarks,
pubid-grammar): zero rule bodies contain `{` — the only brace at that
level is the `preprocess` section header. The form is additive, needs no
version bump, and changes no existing artifact byte.

Style: prefer the brace form for anything that wraps, the line form for
short bodies; `parg lint --style` flags a grammar that mixes them
heavily.

status: shipped (1.3.109) — brace bodies, the RFC 5234 core rules, and the
frontend that carries them (string-literal-aware brace depth) landed
together; the self-host gate and the pubid-grammar `parg.json` update
are part of the same train.

### Core rules (RFC 5234 prelude)

The RFC 5234 core rules are predeclared in every grammar — no
`digit = %x30-39` boilerplate:

| Rule | Definition |
|---|---|
| `ALPHA` | `%x41-5A / %x61-7A` |
| `BIT` | `"0" / "1"` |
| `CHAR` | `%x01-7F` |
| `CR` | `%x0D` |
| `CRLF` | `%x0D.0A` |
| `CTL` | `%x00-1F / %x7F` |
| `DIGIT` | `%x30-39` |
| `DQUOTE` | `%x22` |
| `HEXDIG` | `DIGIT / "A" / "B" / "C" / "D" / "E" / "F"` |
| `HTAB` | `%x09` |
| `LF` | `%x0A` |
| `LWSP` | `*( WSP / CRLF WSP )` |
| `OCTET` | `%x00-FF` |
| `SP` | `%x20` |
| `VCHAR` | `%x21-7E` |
| `WSP` | `SP / HTAB` |

A grammar's own rule of the same name **shadows** the prelude — existing
grammars that define `digit` (any case) keep working unchanged.
`parg lint` reports core-rule shadows (`core-rule-shadow`) and suggests
dropping the local definition; the ABNF importer stops emitting core
rules once the prelude ships.

status: shipped (1.3.109) — shadowing keeps every published grammar
byte-identical (ruby#303).

### Implicit capture: edition 2 (specified)

Classic PARG builds its tree only from `as` captures — explicit, but
boilerplate-heavy. **Edition 2** (opt-in per grammar) wraps every
rule reference that produces no capture in `Named(rule_name)` at compile
time, so a grammar's rule structure *is* its tree:

```
grammar Demo version "1.0.0" edition 2 {
  publisher = %i"iso" / %i"ieee"
  number = 1*DIGIT
  iso_identifier = publisher " " number
  entry identifier: iso_identifier
}
```

parses `"iso 12345"` to
`{iso_identifier: {publisher: "iso", number: "12345"}}` — no `as`
written.

Normative rules (the spec table implementation must pin):

| Construct | Edition-2 capture |
|---|---|
| rule reference (uncaptured) | `Named(rule_name)` around the reference's value |
| explicitly captured (`as`) | unchanged — explicit wins, never double-wrapped |
| repetition of a rule reference | the *repetition* is NOT wrapped; each iteration's reference is (iteration arrays stay arrays) |
| a reference inside a repetition body | wrapped per iteration |
| terminals (literals, classes) | never wrapped — terminals stay anonymous text |
| the entry's root rule | wrapped like any rule reference |
| `skip` trivia / trivia capture | never wrapped |
| resync spans | never wrapped |

Tower rules:

1. **Compile-time only.** The wrap lowers to ordinary `Named` atoms —
   engines, artifacts' atom stream, and the wire are unchanged. Nothing
   new crosses the wire but ordinary named captures.
2. **The envelope records the edition** (`edition` field, the number
   1 or 2), so consumers know the tree contract before parsing.
   Artifacts without the field are edition 1.
3. **Tree shape changes are major.** A grammar switching editions changes
   every uncaptured node's shape; with bindings present that is a major
   artifact version (the binding paths re-validate against the new
   tree). `parg lint --captures` reports, for an edition-1 grammar,
   exactly which nodes edition 2 would wrap — the migration radar.
4. **Engines never learn the edition.** Differential identity holds by the
   existing corpus: edition-2 variants of the conformance grammars
   must produce the wrapped trees byte-identically in every engine.

The default edition is **1** (the legacy shapes): a grammar without an
`edition` header keeps them, so runtime compiles stay compatible with
consumers that froze tree shapes. `edition 2` opts a grammar into the
named trees above — purely additively: a text capture over
reference-built rules still yields the matched text (ruby#400), so a
v2 tree is always the v1 tree plus `Named` leaves for non-captured
references. `edition 1` spells the default explicitly. The
quoted forms (`edition "v2"`) remain accepted aliases. The
pre-1.3.113 `mode` keyword was removed: a grammar using it fails the
parse with the fix named. The envelope records the declared edition as
the number 1 or 2.

status: shipped (1.3.115) — edition 2 implicit capture, the `edition`
keyword (the pre-1.3.113 `mode` spelling removed with a named fix), and
the envelope's declared edition.

### Capture paths (introspection)

`Artifact#capture_paths` exposes the capture schema a grammar produces, so
consumer tooling can classify captures without parsing input first. It is
computed from the artifact's embedded grammar (no envelope field — nothing
changes on the cross-engine wire) and is deterministic across calls,
recompilations, and engines:

```ruby
artifact.capture_paths("main")
# => {
#   "entry" => "main", "root" => "root",
#   "captures" => [
#     { "path" => "comp", "name" => "comp", "kind" => "composite", "repeated" => false },
#     { "path" => "comp.name", "name" => "name", "kind" => "leaf", "repeated" => false }
#   ],
#   "labels" => ["comp", "name"]
# }
artifact.capture_paths          # { "main" => schema, ... } for every entry
```

- `path` is the dot-joined chain of enclosing capture names (`pair.number`,
  `section.name`), sorted by path for a stable schema.
- `kind` is `"leaf"` when the capture's value carries no nested capture and
  `"composite"` when it does.
- `repeated` mirrors binding-path validation (it is true when the capture
  sits under a repetition or directly wraps one), so consumers can derive
  the `capture[].leaf` idiom from the same predicate the binder checks.
- `labels` is the unique capture-name list, sorted.
- Edition-2 implicit `Named` wrappers are compiler structure, not
  grammar-authored captures, and are not listed; `capture_paths` describes
  the binding layer's vocabulary.

status: shipped (1.8.17.1) — duplicate-capture diagnostics, the zero-width
marker's emission contract, and capture-path introspection.

### Unicode position

Parsanol is **Unicode-native by destination, byte-exact by contract**:

- The wire (PARSANOL-SHAPE-v2) fixes **byte offsets and byte lengths**;
  rendered columns are character counts. Every engine agrees byte-for-byte.
- String literals match UTF-8 byte sequences exactly — multibyte
  literals, CJK, emoji work today.
- The three U1–U3 tiers shipped (rs#297) and replay byte-identically
  across Ruby, Rust (walker + VM), wasm and TypeScript:
  - **U1 — correctness floor**: `.` and negated classes advance by
    codepoint (never split one); columns are character-based.
  - **U2 — folding**: `%i` uses Unicode simple case folding, the same
    table in every engine.
  - **U3 — classes**: general categories (`%p{L}`, `%p{Nd}`, …) from
    shared tables.
- **Unicode classes and boundaries** (parsanol-ruby#642): the
  `\w`/`\d`/`\s` shorthands, `%c{…}` named classes, the `\b`/`\B`
  word-boundary predicate, behind-guards over categories and multi-class
  sets, and explicit `%i`/`%s` fold controls on classes — see
  [Character classes](#character-classes) and [Behind-guards](#behind-guards).
  The pattern strings in the guide ARE the cross-engine contract; each
  engine evaluates the same Unicode properties from its own Unicode
  tables (Ruby onigmo vs Rust `regex-syntax`), so table-version drift is
  confined to the newest assigned code points (the artifact's
  `unicode_tables` stamp records the compiling engine's table source).

### Behind-guards

`!<x` / `&<x` inspect the text **behind** the current position and
consume nothing — the flank guards for intraword constraints
(constrained emphasis must not fire mid-word):

```
emph = ( !< ALPHA "*" 1*( !star ANY ) "*" ) as emph
```

The body must be a bounded class-like expression:

- a **character-class body**, a **general category** (`%p{L}` /
  `%p{N}`), a **named class** (`%c{letter}`), a **shorthand class**
  (`\w` / `\d` / `\s` / negations), or a builtin class reference
  compiles to the end-anchored flanking regex — the class must (not)
  match the text ending at the position
- a **multi-class set** is accepted: an alternation of single-codepoint
  classes (`!< (%p{L} / %x30-39)`) or a fixed sequence of classes
  (`&< %x0D.0A`) compiles to the same end-anchored regex
- a **case-sensitive literal** compiles to the fixed byte window;
  case-insensitive literals compile to an `(?i:…)` regex; a `%i`-folded
  class (`!< %i%x41-5A`) compiles to `(?i:[...])`
- **raw adjacent text**: behind-guards (and the `\b`/`\B` predicate)
  are never moved by injected skip trivia — no skip is injected before
  them
- anything else (a rule reference that is not a builtin class, a
  repetition, a nested predicate) is a compile error — a behind-window
  over an arbitrary rule has no bounded expression

### Character classes

A hex class is `%x5f` (one code point), `%x21-2f` (a range), or an
**alternation of ranges**: `(%x21-2f / %x3a-40 / %x5b-60 / %x7b-7e)` is
the punctuation set. `%p{L}` is a general category (`GENERAL_CATEGORIES`).
`[ … ]` is NOT a class: it is the **optional** form. Brackets whose
elements are all classes fail compilation with the alternation
spelling in the message (an optional sequence of single-character
classes can match empty, and captures over it yield nil).

#### Unicode shorthand classes

Shorthand classes match one code point from a **documented Unicode set**
(parsanol-ruby#642). The pattern string below IS the cross-engine
definition — both compilers emit it verbatim and both engines evaluate
the same Unicode properties:

| Shorthand | Set |
|---|---|
| `\w` | `[\p{Alphabetic}\p{M}\p{Nd}\p{Pc}\p{Join_Control}]` — the UTS#18 word set (letters, combining marks, numbers, connector punctuation like `_`, join controls) |
| `\W` | `[^\p{Alphabetic}\p{M}\p{Nd}\p{Pc}\p{Join_Control}]` |
| `\d` | `[\p{Nd}]` — decimal numbers (ASCII `0-9` plus Arabic-Indic, Devanagari, …) |
| `\D` | `[^\p{Nd}]` |
| `\s` | `[\p{White_Space}]` — the Unicode White_Space property |
| `\S` | `[^\p{White_Space}]` |

`\w` includes combining marks: `e` followed by U+0301 is one continuous
word run. `%x30-39` remains the ASCII-only digit class — choose `\d`
only when every Unicode decimal digit is intended.

#### Named character classes: `%c{name}`

Named classes are a documented vocabulary of Unicode sets, emitted as
the same property patterns:

| Name | Pattern | Meaning |
|---|---|---|
| `word` | `\w` set | `[\p{Alphabetic}\p{M}\p{Nd}\p{Pc}\p{Join_Control}]` |
| `digit` | `\d` set | `[\p{Nd}]` |
| `space` | `\s` set | `[\p{White_Space}]` |
| `alpha` | `[\p{Alphabetic}]` | Alphabetic property |
| `alnum` | `[\p{Alphabetic}\p{Nd}]` | Alphabetic ∪ decimal numbers |
| `letter` | `[\p{L}]` | general category L |
| `upper` | `[\p{Lu}]` | uppercase letters |
| `lower` | `[\p{Ll}]` | lowercase letters |
| `title` | `[\p{Lt}]` | titlecase letters |
| `mark` | `[\p{M}]` | combining marks |
| `number` | `[\p{N}]` | all numbers |
| `punct` | `[\p{P}]` | punctuation |
| `symbol` | `[\p{S}]` | symbols |
| `separator` | `[\p{Z}]` | separators |
| `control` | `[\p{Cc}]` | control characters |
| `blank` | `[\p{Zs}\t]` | space separators + tab |
| `xdigit` | `[0-9A-Fa-f]` | ASCII hexadecimal digits |
| `ascii` | `[\x00-\x7f]` | ASCII |
| `any` | `[\x00-\u{10ffff}]` | every code point |

An unknown name is a compile error naming it
(`unknown named character class %c{nope}`).

#### Word boundary: `\b` / `\B`

`\b` and `\B` are zero-width predicates consuming nothing (yielding
nil). At a position `p`, let `left` be the code point ending at `p` and
`right` the code point starting at `p` (out-of-input counts as non-word):

```
boundary holds  iff  word(left) != word(right)      # \b asserts it
\B asserts the negation:  word(left) == word(right)
```

`word(c)` is the documented `\w` set above — identical in the Ruby
atom, the Rust walker, and the Rust bytecode VM:

- `\b %i"if" \b` accepts `if` / `IF`, rejects `iffy`, ` if`, `if `
- combining marks stay in the word run: `\b %x65 \B %x301 \b` accepts
  `e` + U+0301 (no boundary between `e` and the mark)
- CJK is word: `\b %i"日本" \b` accepts `日本`, rejects `日本語`
- astral non-word code points bound words: `%x61 \b %x1F600` accepts
  `a😀`; `\b %x1F600 \b` rejects `😀` (non-word on both sides)
- at input start before a word `\b` succeeds and `\B` fails; after a
  final non-word neither sees a boundary
- `\b` / `\B` observe raw adjacent text: injected skip trivia is never
  placed before them

#### Case-fold controls: `%i` / `%s`

`%i` prefixes a literal or class-like primary (`%x…`, `%p{…}`, `%c{…}`,
shorthand, builtin class reference) to force **case-insensitive**
matching; `%s` forces **case-sensitive** (the default). The prefix
composes: the innermost prefix wins (`%s` before `%i%x…` is
case-sensitive).

```
folded = 1*%i%x61-63      # matches a, B, C
exact  = 1*%s%x61-63      # matches a, b, c only
folded_cat = %i%p{Lu}     # folds the category class
```

Folded classes compile to `(?i:[...])` and use the engine's **Unicode
simple case folding** (T2):

- `ſ` (U+017F) folds to `s`; `K` (U+212A) folds to `k`
- `İ` (U+0130) and `ı` (U+0131) do **not** fold to `i`/`I` — matching
  Rust and differing from Python `re`'s `IGNORECASE` extras
- Ruby's engine additionally accepts multi-character full-folding pairs
  inside `(?i:…)` (e.g. `ß` ↔ `SS`); Rust's regex crate implements
  simple folding only — do not rely on multi-character folds in
  cross-engine grammars

#### Compatibility matrix

| Construct | Ruby (pure + native) | Rust walker | Rust VM | Portable JSON |
|---|---|---|---|---|
| `\w` `\W` `\d` `\D` `\s` `\S` | yes | yes | yes | `Re` pattern (additive, old loaders read it) |
| `%c{name}` | yes | yes | yes | `Re` pattern |
| `\b` / `\B` | yes | yes | yes | `WordBoundary` atom (engines predating it reject loudly: unknown variant) |
| `%i` / `%s` on classes | yes | yes | yes | `Re` pattern `(?i:…)` / plain |
| `%p{…}` in behind-guard | yes | yes | yes | `Lookbehind` `Regex` (already in the format) |
| multi-class union / class sequence in behind-guard | yes | yes | yes | `Lookbehind` `Regex` |

Other runtimes consume the same portable JSON: they must implement the
`WordBoundary` atom (and the Unicode property patterns in their regex
engine or tables) to run grammars that use `\b`/`\B`; engines that
predate the variant fail the artifact loudly (the declared gate) rather
than mis-parsing. Ruby's full-vs-simple fold deviation above is the one
deliberate semantic asymmetry; grammars needing byte-identical multi-
character folds should avoid them.

#### Replacing hand-encoded boundary approximations

Ports previously hand-encoded the word class and built state machines
for `\b` (EXPRESS, REDCODE-style grammars). Native replacements:

| Old approximation | Replacement |
|---|---|
| `ident_char = %x41-5A / %x61-7A / %x30-39 / %x5F` (ASCII word) | `\w` (Unicode word set); keep the hex class when strict ASCII is required |
| `digit = %x30-39` when non-ASCII digits are in scope | `\d` (Unicode `Nd`) |
| explicit whitespace alternations (`%x20 / %x09 / %x0A / %x0D`) | `\s` (`White_Space`, includes NBSP, U+2028, …) |
| `tABS = %i"abs" !(ident_char)` (trailing keyword guard) | `tABS = %i"abs" \b` (word boundary after the keyword) |
| leading guard via negative lookahead / state-slot previous-char tracking (a hand-built `\b` state machine) | `\b` / `\B` predicate |
| `!< (%x61-7A / %x41-5A)` / `!< ALPHA` (ASCII letter behind) | `!< %p{L}` (any Unicode letter) |
| `!< (%x30-39)` / `!< DIGIT` | `!< %p{N}` or `!< \d` |
| enumerating upper/lower case classes for a case-insensitive set | `%i` on the class |

Caveat for strict-ASCII languages (e.g. EXPRESS identifiers): `\b`
uses the Unicode word set, so `é` counts as a word character next to an
ASCII keyword; if the language's boundary is ASCII-only, keep the
explicit ASCII class (`!(%x41-5A / %x61-7A / %x30-39 / %x5F)` — or
`%c{ascii}`-based sets) or an ASCII behind-guard.

status: shipped (1.8.16.0) — shorthand and named Unicode
classes, `\b`/`\B`, behind-guard categories/multi-class sets, and
`%i`/`%s` class fold controls in the Ruby and Rust engines (walkers and
the Rust VM).

### Data-driven alternatives

```
stage_abbr = alt from_table "stages" column "abbr"
keyword   = alt from_table "keywords" column "keyword" ignore_case
```

Expands at compile time into literal alternatives built from the named
table (see [Tables](#tables)), **sorted longest-first** — length descending,
then lexicographic, independent of row order. Longest-first is what makes an
overlapping shorter value reachable under ordered choice. This is the
declarative replacement for computed rules: the same Tier-2 data serves the
grammar, the model's enum payloads, and preprocessing.

`ignore_case` gives each expanded literal `%i"..."` semantics (matches any
casing, captures the raw input); the same behavior is spelled
`case_insensitive` or by writing the column as `%i"..."`. Case-insensitive
duplicates in the column (`"CD"` and `"cd"`) are compile errors. Because a
table expands as one
atom node, the order-warning lint does not enumerate its branches pairwise:
a keyword table keeps order warnings at zero instead of the quadratic
explosion of a flat `%i"..." / %i"..." / ...` alternation.

### Sections

`grammar NAME version "X.Y.Z" { rules }` — the rules. One grammar block.

`entry NAME: rule` — declares an artifact entry point. Multiple entries
share the rule set.

```
bindings iso_identifier {
  publisher -> publisher (string)
  year -> year (integer, 0..1)
  stage -> stage (string) preprocess: stage_code
  supplement_no -> supplements[].number (integer, 0..*)
}
```

A binding is `capture -> field (type [, cardinality]) [preprocess: step]`.
Types: `string`, `integer`, `float`, `boolean` (unknown types pass through —
e.g. enum keys), `any` — the cross-engine passthrough: the capture
reduces to the ONE plain shape on every engine (scalars and capture
leaves render as their text, named groups as string-keyed plain hashes,
repeats as arrays; parsanol-ruby#383) — and `text`: the capture's whole
matched span as one String, even when its body carries inner captures
(which still fire as their own bindings) — the no-shim answer for
consumers that need both the span and the inner keys (parsanol-ruby#382).
Cardinalities: `1`, `0..1`, `1..*`, `0..*`. `[]` paths (grouping captures into arrays of objects)
support **one** level; deeper nesting is binder code.

A capture whose body ends in a possibly-empty repetition binds an empty
array when the repetition matches zero — `(... *( dash codes )) as
suffix` binds `[]` for a single-code input. That is the repeated
group's shape, not a lost match. To bind the whole multi-match run as
ONE value, capture the repetition itself:

```
suffix = 1*( ( codes ) ( *( dash ( codes ) ) ) ) as suffix
```

(parsanol-ruby#382: the rep-capture idiom — the capture wraps the
repetition, so the bound value is the full span.)

```
preprocess stage_code {
  table_lookup stages abbr -> code
  const_map "draft" -> "Draft", "WD" -> "working-draft"
}

preprocess align {
  default_when_absent "-"
  rename sub -> supplement
}
```

Steps are declarative data operations applied in order between capture
collection and type cast. v1 ships `table_lookup` (map the value through
a table column pair). v1.1 adds `const_map` (a closed mapping carried in
the step itself), `default_when_absent` (fill a top-level nil or nil
members of a hash-shaped value), and `rename` (capture-name alignment on
a hash-shaped value, key order preserved). Anything not expressible here
is application logic and belongs above the binding layer.

An artifact whose preprocess uses any post-v1 op declares
`binding_version: 2`; the compiler keeps `1` for v1-only documents, so
existing artifacts stay byte-identical. Engines accept 1 and 2 and
refuse higher levels at load (grow-with-minor, rs#147): a step an old
engine does not know can never be silently mis-executed.

### In-file tests

A `test` section pins a grammar's observable behavior. The compiler runs
it at build time (a failing test fails the build) and the artifact
carries it, so every engine re-plays the same expectations.

```
test main {
  accept "AB2020"
  reject "AB20"
  reject "AB20" { offset: 5, rule: "year" }
  capture "AB2020" { pub: "AB" }
  example "AB2020" { pub: "AB" }
  bind "AB2020" { pub: "AB" }
}
```

Three assertion phases:

- `capture` — the **grammar layer**: expectations match the raw capture
  tree (`capture -> value` pairs). No `bindings` section needed — a
  grammar can pin its parse behavior before any attribute mapping
  exists.
- `example` — the **bindings layer**: expectations match the bound,
  preprocessed attribute hash, i.e. exactly what `parse` hands the
  consumer. Requires a `bindings` section; without one the compiler
  rejects the test with an authoring error instead of failing obscurely.
- `bind` — exact bound-map assertion (the whole map must equal the
  expectation, including absent keys and phantom rows).
- `shape` — the **whole-tree layer**: the expectation is the canonical
  flattened parse tree itself (text, array, or object). This is the only
  phase that can observe repetition flattening and sequence merge laws,
  so structural contracts use it:

  ```
  test main {
    shape "aab" [ { x: "a" }, { x: "a" }, { y: "b" } ]
  }
  ```

Expectations compare through one canonical form (terminals reduce to
their text, structure recurses), so a test never passes on one engine
and fails on another over representation differences. `accept` /
`reject` need no explanation — the input must parse / must not parse.

A `reject` test may carry an expectation block pinning the failure:
`{ offset: N }` is the deepest failure offset in **bytes**, and
`{ rule: "name" }` is the innermost rule whose body owns the atom that
failed. Both may be combined; a rejected input that parsed at all fails
the test as usual.

Capture expectations may use a **capture path** in place of a plain
capture name: dots walk named hash keys and `name[]` unwraps an array
field, with plain segments descending arrays transparently. In
`capture` tests the path resolves against the raw capture tree
(`capture "123" { pair.number: "123" }`); in `example` tests it
resolves against the bound map (`example "AB" { items[].publisher: "AB" }`).
`bind` compares the whole bound map exactly, so its keys are plain.

Expectation values may be strings, numbers, `true`/`false`, `null`,
arrays, and nested objects.

Tests in a multi-entry grammar name their entry (`test main { ... }`);
a single-entry grammar may omit it.

Tooling around the test section:

```
parsanol parg test grammars/iso.parg --json       # stable report: ok/total/passed/failed, failures with code/offset/rule
parsanol parg lint grammars/iso.parg --json       # diagnostics: code/severity/rule/line/column/message
parsanol parg coverage grammars/iso.parg --json   # rule/capture coverage over the test section
parsanol parg fmt grammars/iso.parg --check       # canonical, idempotent formatter (--stdin --check too)
```

The seeded differential fuzz harness and the property harness are
runnable RSpec gates: `spec/parsanol/parg/differential_fuzz_spec.rb`
(`FUZZ_SEED`, `FUZZ_CASES`, `FUZZ_EXPORT_DIR`; CI runs it daily via
`.github/workflows/fuzz.yml`) and `spec/parsanol/parg/property_spec.rb`
(formatter idempotence/semantics preservation and native/Ruby parity
over generated grammars).

Exit codes are stable: `0` success, `1` command failure (failing
tests, lint errors, parse errors), `2` usage error, `3` `diff --check`
below the requested level.

## Style guide

Grammar authors read these back; write for them.

1. **Factor compound sequences into short named rules.** A rule should
   say one thing; the name is the only documentation that reaches
   diagnostics, bindings, and the next editor. `iso_identifier =
   publisher " " number` reads; a twelve-terminal line does not.
2. **Wrap with braces.** Bodies that exceed a line go in `{ ... }` —
   newlines become whitespace and the `##` doc comment attaches to the
   block, not to a line position. Dense one-liners are the classic
   failure mode in a line-oriented grammar language.
3. **Pin behavior with tests, in the file.** Every grammar ships a
   `test` section: `accept`/`reject` for the shape of the language,
   `capture` for what the grammar layer binds, `shape` when the tree
   structure itself is the contract. An unpinned grammar is unpinned
   behavior — the artifact carries the tests to every engine, so the
   cost is paid once.
4. **Ship bindings beside captures.** Every `as` capture that a
   consumer uses has a `bindings` entry, in the same file — the
   artifact then validates the mapping at bake time instead of at
   runtime, three engines away.
5. **`##` every entry-reachable rule.** Doc comments ship in the
   artifact and surface in LSP hovers; an undocumented public rule is a
   missing contract, not a style nit.
6. **One space is a contract; say so.** A literal `" "` between tokens
   means exactly one space — flexible whitespace is `skip = trivia`.
   Choose deliberately and say which in the `##` comment.
7. **Prefer the core rules.** `ALPHA`, `DIGIT`, `SP`, `HTAB`, `CRLF`,
   `HEXDIG`, `WSP` (and friends) are predeclared; a local `digit =
   %x30-39` is noise — and `parg lint` says so.

### Bindings v2

The v1 surface above stays. v2 removes its two ceilings — single-level
`[]` grouping and runtime-path errors — and adds per-language typed
emission, all validated at **compile time** (the ANTLR
listener/visitor replacement: checked at build time, not runtime).

**Path grammar v2** — multi-level, one syntax:

```
bindings iso_identifier {
  publisher            -> publisher                  (string)
  number               -> number                     (integer)
  supplements          -> supplements[]              (object, 0..*)
  supplements.number   -> supplements[].number       (integer)
  supplements.stage    -> supplements[].stage        (string, 0..1)
  pair.left.word       -> head.words[]               (string, 1..*)
}
```

- `a.b` descends through captures; `x[]` declares an **array-of-objects
  grouping** at that segment. A `[]` segment must be the parent of every
  path that descends into it.
- Types: `string`, `integer`, `float`, `boolean`, `object` (the grouping
  element type — new in v2). Cardinalities unchanged.
- A repetition capture bound with `(...)` cardinality becomes an array;
  a maybe capture becomes nullable — the binding's declared
  cardinality must agree with the grammar's own shape, or the compile
  fails.

**Compile-time validation** (the headline): every binding path must
resolve against the capture tree the grammar actually produces. A path
that resolves to nothing fails the build, naming the exact segment and
the capture it expected. `parg lint --captures` reports the
converse — captures nothing binds (dead captures).

**Typed emission** — the artifact's `derive`/`schema` sections carry the
validated tree, and each runtime renders it:

- TypeScript: interfaces/classes from `schemaTypescript` (existing),
  extended to v2 paths (nested object arrays, nullables);
- Ruby: lutaml-model models (the established pattern);
- Rust: plain structs with serde, generated by the same schema.

**Parity gate**: one corpus grammar with v2 bindings, bound identically
in ruby/ts/rs — the differential on bound outputs pins all three.

status: shipped (1.3.110) — all four ruby#308 scope lines landed: path
grammar v2 (1.3.109), compile-time validation (1.3.109), typed emission
in three languages (1.3.110, ruby#346), and the differential corpus +
docs. ruby#308 is closed complete.

### Tables

`alt from_table` and `table_lookup` resolve either an **inline table**
declared in the source or `NAME.yaml` / `NAME.yml` / `NAME.json` under the
compile-time `tables_dir` (artifact consumers resolve against the artifact's
directory). Inline tables take precedence over a file of the same name and
need no external files:

```
tables {
  stages {
    CD:  { abbr: "CD",  code: "draft20" }
    DIS: { abbr: "DIS", code: "draft40" }
  }
  keywords {
    { keyword: "ENTITY" }
    { keyword: "FUNCTION" }
  }
}
```

`tables { ... }` may sit at the top level or inside the grammar block. Each
table name opens a brace body of rows: `KEY: { column: value, ... }` is the
hash-table shape (the key becomes the row's `name` column, matching an
external YAML map), and `{ column: value, ... }` is the array-table shape
(matching an external YAML list). Values are scalar literals (strings,
identifiers, numbers); commas between rows/columns are optional.

The compiler validates tables at build time and fails with row-level
diagnostics naming the table and the 1-based row position:

- an empty table, an empty row, or a row that is not a mapping;
- a malformed table file or inline syntax (parse errors name table + row);
- a missing or empty requested column (per row when only some rows lack it);
- duplicate values in the requested column — compared case-insensitively
  under `ignore_case`, so `"CD"` / `"cd"` cannot silently collapse;
- exact duplicate rows.

Tables referenced by the grammar (or by a `table_lookup` preprocess step)
are embedded as `{ "file" => "NAME.yaml", "rows" => [...] }` in the
artifact's `tables` manifest and shipped with it; consumers read `rows`
and never touch the filesystem.

## Semantics

PARG has **PEG semantics**: ordered choice, greedy repetition, no ambiguity.
There is no global ambiguity to report because first match wins — which is
exactly why the compile-time lint below exists.

The normative small-step rules — the match relation, capture and flattening
laws, trivia rewrite, bindings obligations, diagnostics, and the corpus
coverage matrix — live in [parg-semantics.md](parg-semantics.md). This guide is
the friendly edition; the semantics document wins where they disagree.

**Direct left recursion is rewritten at compile time** (the ANTLR 4 model):
`expr = expr "*" expr / expr "+" expr / INT` becomes a chain of left-folding
tier rules, with alternatives in source order binding tightest-first and the
non-recursive alternatives as the primary. The artifact carries ordinary
atoms, so every engine runs the fold identically; the fold value is the
flattening of the equivalent loop grammar. Branch restrictions (bare leading
reference, consuming suffix) and **indirect left recursion** (still rejected)
are compile errors — see the normative rules (C9, X1) in
[parg-semantics.md](parg-semantics.md).

### Recovery (best-effort partial parses)

`Artifact#parse_recovering(entry, input)` never raises: on success it
returns `{"ok": true, "shape": <tree>}`, and on failure it returns

```ruby
{ "ok" => false,
  "error"    => { "offset" => 12, "message" => "..." },
  "captures" => { "atom" => [{atom: "A"@0}], ... } }
```

- `error.offset` is the deepest failure position (same value the cause
  tree reports).
- `captures` carries every capture **observed before the failure** —
  including captures from branches that later failed (a documented
  best-effort superset, identical to the rs recovery journal). Values
  are the wrapped capture hashes; Slices stringify to their content.
- The observed captures come from a journaling re-parse on the Ruby
  engine (tree parity with the native engine is enforced by the
  differential specs). Success paths never journal.

Use recovery for editors, linters, and any consumer that needs the
"what did match" answer alongside "where did it stop matching". The
raise-on-failure `parse` remains the strict contract.

#### Declared resync (R2)

A grammar may declare a **resync pattern** for a rule: on failure,
the recovery layer skips a deterministic junk run and resumes at the
next boundary, so the enclosing structure continues instead of
collapsing:

```text
## json.parg: a corrupted value or member skips every byte except the
## structural boundaries (quote, comma, close-bracket, close-brace).
resync value  = 1*( %x00-21 / %x23-2B / %x2D-5C / %x5E-7C / %x7E-10FFFF )
resync member = 1*( %x00-21 / %x23-2B / %x2D-5C / %x5E-7C / %x7E-10FFFF )
```

The author owns the resync spans (the pattern names the run to skip);
the engine performs no trial scan. Recovery with declared resync
returns the same envelope with the recovered suffix folded into
`captures`/`partial` — on the json corpus the layer moved suffix
coverage 14.7% → 92.6% (tree-sitter's cost-model recovery: 70.6%).

The shape-facing twin — `parse_shape_recovering(entry, input)` —
returns `{"ok": true, "shape": <tree>}` on success and
`{"ok": false, "partial": <recovered tree>}` on failure: the
editor-facing tree (what rendered structure exists despite the
damage). The `partial` key rides the wasm/ts wire typed
(parsanol-ts#106), and the cross-engine canonical-equality
differential holds rs = ruby = wasm on the corrupted corpus.
`docs/parg-semantics.md` §16 is the normative contract.

### Repetition flattening (parslet parity)

Capture flattening follows parslet exactly, including its repetition
rules — verified byte-for-byte against parslet 2.0.0:

- a repetition **all of whose iterations are text** concatenates into
  one string
- a repetition **any of whose iterations is a capture hash** keeps
  **only the hash iterations** and silently drops the rest —
  parslet's `CanFlatten#flatten_repetition` behavior, reproduced in
  parsanol-ruby#231
- an uncaptured sequence rule inside such a repetition contributes its
  child captures as one array-of-hashes iteration — which the rule
  above then drops if any other iteration is a hash

The stable idiom is to **capture every structural rule** (`g = ( go
1*( gu ) gc ) as grp`) so each iteration yields one hash, and unwrap
in the consumer — or keep repetition bodies homogeneous.

## Lazy (minimal) repetition

status: partial (parsanol-ruby#641: PARG syntax, portable artifacts, Rust and Ruby engines implemented; release train pending)

PARG's plain repetition is greedy and permitted: it consumes as many
iterations as it can and never gives one back. Porting a regex lexer
therefore needs workarounds for `\s*\n`, lazy `.*?\n`, trailing-space
splits, and prefix retries. The lazy forms add the missing minimal-first
behaviour:

```
line   = spaces "\n"      # spaces written as a lazy rule:
spaces = *? (%x20 / %x09)  # matches the spaces, then the newline
```

Syntax: append `?` immediately after the repetition prefix (`*?x`,
`1*?x`, `n*m?x`, `n?x`), or write `[? x ]` for a lazy optional. The
`?` is part of the prefix — `*?x` is a lazy `*x`, while `* ?` would not
parse.

### Semantics

- **Standalone** (not a sequence element): a lazy repetition matches
  exactly `min` iterations and stops. `*?x` alone matches empty;
  `1*?x` matches exactly one `x`.
- **Sequence element** (directly, or through a `Named` capture wrapper or
  an `Entity` rule reference): try `k = min, min+1, …` in order; for
  each `k`, match exactly `k` body iterations and attempt the rest of
  the enclosing sequence. The first `k` whose continuation succeeds
  wins; if every `k` fails, the sequence fails. This is regex lazy
  quantifier backtracking, scoped to the enclosing sequence.
- **Bounds**: `max` still caps the expansion; zero-width body matches
  are counted once and stop further expansion (no hang).
- **Order with several lazy repetitions** in one sequence: nested
  backtracking — the first lazy repetition changes slowest, the last
  fastest.
- **Limits**: a lazy repetition only expands against the continuation
  inside the same `Sequence` atom; once that sequence succeeds its
  result is fixed (PEG commitment), and a lazy repetition under a
  wrapper other than `Named`/`Entity` matches minimally. Unbounded lazy
  expansions are a backtracking search: worst-case inputs can be
  quadratic in the number of iterations tried.

### Regex idioms

| Regex | PARG |
|---|---|
| `\s*\n` (lazy whitespace before newline) | `spaces "\n"` with `spaces = *? (%x20 / %x09 / %x0A)` |
| `.*?\n` | `anything "\n"` with `anything = *? ANY` |
| `a+?b` / prefix retry | `1*? "a" "b"` |
| trailing-space split | `*? " " "end"` |
| optional that prefers absence (`a??`) | `[? "x"] "y"` |

Greedy `*` cannot serve the first two: it consumes the newline and the
following literal fails. Lazy `*?` stops at the first expansion that
lets the continuation match.

## Skip rule (trivia injection)

One declaration per grammar turns implicit trivia — whitespace, comments —
into engine-consumed trivia instead of hand-placed `[ ws ]` terms in every
rule:

```
grammar Lml version "2.0.0" {
  skip = trivia
  trivia = 1*( ( 1*" " ) / comment )
  comment = "(*" *( comment / ( !"*)" ANY ) ) "*)"
  ...
}
```

Semantics:

- An **optional match of the skip rule is injected before every terminal**
  of every rule (memoized, injected by reference). Entry points also take
  leading and trailing skips, so tail comments parse.
- The skip rule must be **non-nullable** (a nullable skip loops at
  injection points) and may only reference rules (a rule reference or an
  alternation of references). The referenced rules — and everything they
  reference — build without injection, so recursive trivia rules
  (nested block comments) work.
- Trivia is **capture-free**: injected skips are ignored atoms, so their
  bytes never appear in captures or join capture spans.
- **Diagnostics stay out of trivia**: failures inside injected trivia
  never surface — deepest-failure positions point at real content, and
  rendered cause trees and failure messages omit the skip machinery.
- Artifacts without `skip` are byte-identical to grammars compiled
  without the declaration; the envelope records `skip` as the trivia
  rule's source.

### Captured trivia (phase 2)

`skip = trivia capture: comments` attaches comment-shaped trivia to the
capture it precedes, under `comments:` — comments become programmatic
data without dedicated capture rules:

```
skip = trivia capture: comments
trivia = 1*( ( 1*" " ) / line_comment / block_comment )
```

- capturers are the rules the declaration (transitively) references
  whose leading literal is non-whitespace — the comment shapes
- matched trivia rides with the NEXT successful capture; trailing
  trivia attaches to the enclosing entry capture
- whitespace is never recorded (the DSL's `skip :rule, whitespace:
  :kind` records marker-less units verbatim under the declared kind —
  the source-preserving mode; units carry their input offsets)
- `comments:` appears only when trivia actually preceded a capture,
  so plain `skip` grammars stay byte-identical
- captured bytes never join span captures (the injection span
  discipline is unchanged)
- on the Ruby engine: capture grammars run on the interpreter (the
  bytecode VM declines them); native-engine parity ships with the
  trivia wire round

### Atomic rules

Injection is *before every terminal*, including inside a rule's own
repetition runs — so `word = 1*( ALPHA )` under a whitespace skip matches
`"a b"` as one word. Token-shaped rules opt out:

```
atomic word = ( 1*( ALPHA ) )
```

An atomic rule's body builds **without injection entirely** (no
inter-iteration trivia, no entry-boundary skips if the rule is an
entry): it matches its input contiguously. References *inside* an atomic
rule keep their own declarations' behavior. `atomic` is a reserved
keyword.

## Runtime state

PARG carries per-parse mutable state slots alongside the grammar. Every state
atom is data-only in the artifact and evaluates in both the Ruby interpreter
and the Rust native engine. Slots are declared in the grammar header with a
kind and an optional initial value (#644):

```
state fence: string = "```"         # scalar text slot (set / state / switch / eq)
state mode: symbol                  # alias of string (text switching)
state q: stack = ["a", "b"]         # stack/queue slot (push / pop / peek / shift)
state brace: counter = 0            # integer counter slot (inc / dec / count)
state env: map = {"k": "v"}         # map slot (slot.key access)
```

The declared kinds are `string` (aliases `text` and `symbol`), `stack`,
`counter`, and `map`. A default is seeded into the fresh capture state at the
start of each parse (an entry-root `StateSeed` atom); defaults never leak
across parses. Absent slots otherwise read as the counter value `0`, the empty
stack, the empty map, or an unset scalar.

### Compile-time validation

The compiler validates every state program against the declarations and
reports all findings together (with the enclosing rule and source
line/column in the Ruby compiler; the error carries structured
`diagnostics` `{rule, line, column, message}` entries):

- **undeclared slot** — any state operation naming a slot without a
  `state slot: type` declaration;
- **wrong kind** — `set`/`state`/`switch`/`eq` on a non-text slot, `push`/
  `pop`/`peek`/`shift` on a non-stack slot, `inc`/`dec`/`count` on a
  non-counter slot, map operations on a non-map slot, and `copy` between
  slots of different kinds;
- **unreachable switch arms** — a duplicate literal arm, an arm after the
  `_` default, a duplicate default, or an identical condition arm;
- **condition mismatches** — an integer comparison on a text slot, a text
  condition on a counter slot, comparing slots of different kinds, or a
  condition naming an undeclared slot or unknown rule;
- **malformed declarations** — duplicate `state` declarations, unknown slot
  types, and default literals whose shape does not match the slot kind are
  parse errors with their source position.

Every diagnostic is compile-time: the malformed program never reaches an
engine.

### Defaults and scalar slots: `set`, `state`, `switch`

- `set slot = "literal"` writes a literal value (always succeeds, consumes
  nothing). `set slot = ( expr )` matches `expr` at the position and stores
  its consumed text — the block-delimiter idiom (`set fence = (3*%x60)`
  remembers the opening fence).
- `state slot` matches the slot's current value verbatim at the position and
  consumes it (the block close).
- `switch slot { "value" -> rule _ -> rule }` dispatches to a rule by the
  slot's current value; `_` is the default arm (a `switch` without a matching
  arm or default fails). Arm targets resolve in every runtime, including
  capture-bearing rules (which are never Named-wrapped).

### Conditional switches

A `switch` may use comparison arms instead of literal values. Arms are
evaluated in declaration order; the first match wins, then the `_` default:

```
switch count {
  < 0  -> negative
  >= 5 -> large
  == 2 -> exact
  _    -> other
}
```

- Counter slots support `==`, `!=`, `<`, `<=`, `>`, `>=` against integer
  literals: `< 0`, `>= 5`, `== 2`. An absent counter reads as `0`.
- Text slots (and map entries) support `==` and `!=` against string
  literals: `!= "stop"`, `== "go"`.
- Any arm may compare against another slot of the same kind: `== other`,
  `< limit` — the comparison is skipped when the other slot is unset or of a
  different kind.
- A literal arm (`"value" -> rule`) remains the exact-match form and is
  rejected on counter slots (write an integer condition instead).
- A pure literal scalar switch keeps the historical `StateSwitch` wire;
  any condition arm or map-keyed switch compiles to the ordered
  `StateSwitchCond` atom (literals become `eq` conditions).

### Slot copy and text equality: `copy`, `eq`

- `copy src -> dst` copies the source slot's value verbatim into the
  destination slot, consuming nothing (any slot kind — text, stack, counter
  or map — copies as-is). A missing source fails the atom without mutating
  the destination. The save/restore idiom for nested delimiters:
  `copy delim -> saved ( set delim = "(" ) … ( copy saved -> delim )`.
- `eq slot = "literal"` is a zero-width assertion that the scalar text slot
  equals the literal; it fails otherwise. An unset slot or a slot of another
  kind fails without mutating state. Compare with `count slot = N` for
  counters. `eq map.key = "literal"` is the map-entry form.

### Stack/queue slots: `push`, `pop`, `peek`, `shift`

A list slot holds pushed text values in push order (index 0 is oldest).

- `push slot = "literal"` appends a literal (zero-width). `push slot = ( expr )`
  matches `expr` and appends its consumed text.
- `pop slot` matches the **top** (most recently pushed) value verbatim at the
  position, consumes it, and removes it — LIFO.
- `peek slot` matches the top value without removing it.
- `shift slot` matches the **oldest** value verbatim, consumes it, and removes
  it — FIFO queue order.

The motivating case is Crystal heredoc resolution: each opener pushes its
name on one line (multiple heredocs allowed), and the bodies after the newline
resolve oldest-first:

```
state q: stack
name = %x41-5A
opener = ("<<-" push q = (name))
body = ( text newline (shift q) newline )
```

All three consumers fail (without mutating) on an empty or non-stack slot, or
when the input at the position is not the selected value verbatim.

### Counter slots: `inc`, `dec`, `count`

A counter slot is a shared integer; an absent slot reads as `0`.

- `inc slot` / `dec slot` add/subtract one (zero-width; a non-counter slot
  fails the atom).
- `count slot = <int>` is a zero-width assertion that the counter equals the
  signed integer; it fails otherwise. It composes with alternatives and
  predicates like any atom (`!count brace = 0 ...`).

The motivating case is the Tcl brace counter: `{` increments and `}` decrements
a counter shared across string literals, tested after the last string:

```
state brace: counter
open = ( "{" (inc brace) )
close = ( "}" (dec brace) )
script = ( 1*(line) (count brace = 0) )
```

### Map slots: `slot.key`

A map slot stores string keys to string values. A slot access may name a key
with `.`:

- `set env.k = "literal"` / `set env.k = ( expr )` writes the entry.
- `state env.k` matches the stored entry value verbatim at the position.
- `eq env.k = "literal"` asserts the entry's value zero-width.
- `switch env.k { "a" -> rule _ -> rule }` and conditional switches dispatch
  on the entry.

A missing key fails the consuming/matching forms; an absent map slot reads as
the empty map (and writes create it).

### Scoped state blocks (frames)

`state { expr }` opens a state frame: the inner expression evaluates with the
current slot values, and every state write made inside the block is
discarded when the block exits — on success **and** on failure — restoring the
enclosing values (including maps and stacks). Nested blocks compose; reads
inside a block see the enclosing slots.

```
inner = ((set mode = "inner") "x")
t = ((set mode = "outer") (state { inner }) (eq mode = "outer"))
```

This compiles to the existing `Scope` atom, shared by both engines. It is the
explicit frame primitive for complex machines: the scope-entry snapshot is
restored at scope exit.

### Rollback, cache safety, and incremental invalidation

State writes live in the capture store, so the deterministic rollback
discipline is the capture-scope one in both engines:

- a failed alternative branch rolls its state writes back before the next
  branch; a successful branch's writes persist;
- a failed sequence rolls back the writes of its earlier elements (a
  successful sequence commits them);
- a failed repetition iteration discards only its own writes; a repetition
  that falls below `min` discards the whole run;
- lookahead (`&` / `!`) never persists state writes;
- `state { … }` (Scope) discards all inner writes at exit.

Cache safety:

- every state atom is cache-unsafe: the atom and its ancestors are never
  memoized in the dense packrat cache (a stateless subtree alongside them may
  be); state reads/writes that do use a dynamic cache key on the visible
  capture content, so a replay across a changed state is impossible;
- the Ruby VM declines state atoms and falls back to the Ruby interpreter;
  the Rust bytecode VM declines stateful atoms with `UnsupportedFeature` and
  the automatic backend selection routes state grammars to the packrat
  walker; the reference mode agrees with the default walker;
- Rust incremental parsing treats any state atom as dynamic: the
  splice/snapshot tree-graft path is disabled and the derivation re-runs, so
  an incremental edit produces the same result as a full parse (including
  state-count failures after a deletion).

### Wire encoding

The declaration metadata rides the envelope (`"states"` keeps the existing
slot→type map; `"state_defaults"` is added when defaults are declared), and
the defaults seed the entry root with a `StateSeed` atom in the portable
grammar JSON. New atoms are additive: `StateSwitchCond`, `StateMapSet`,
`StateMapMatch`, `StateMapEq`, `StateSeed`; older artifacts (no new fields,
no new atoms) load unchanged. The `dynamic` flag is set for grammars with
state atoms or declared defaults.

## Extension boundary: portable vs host-only

A PARG artifact is the cross-engine contract: the compiled grammar runs in
the Ruby atoms interpreter, the Rust native engine, the wasm surface, and the
Python/TS bindings. That contract is closed — every construct it carries must
mean the same thing in every engine. `custom` atoms are the one exception:
they bind a Ruby class that exists only in a Ruby host.

### What is portable

Everything the PARG language produces other than `custom` bindings: literals
and character classes (`%x..`, `%i"..."`, `[…]`, Unicode categories),
sequences, ordered choices, repetitions, captures (`as`), lookahead
(`!`/`&`), behind-guards (`!<`/`&<`), `atomic` rules, skip rules and captured
trivia, `resync` patterns, all runtime state atoms (`set`/`state`/`switch`,
`push`/`pop`/`peek`/`shift`, `inc`/`dec`/`count`, `copy`/`eq`), `alt
from_table` tables, preprocess steps, bindings, in-file tests, and
`render`/`derive`. State atoms are data-only in the artifact and run in both
the Ruby interpreter and the Rust engine; artifacts using them carry
`"dynamic": true` and remain portable.

### What is host-only

- `custom <name> = "<RubyClass>"` — a Ruby atom class resolved with
  `Object.const_get` at compile time and frozen into the artifact as a
  `CustomRef` atom plus the `customs` section (`name => "RubyClass"`). Other
  engines cannot resolve the class: the Rust engine aborts its native pass on
  a `CustomRef` (the Ruby runtime re-runs the parse with the bound class), and
  the other runtimes reject the unknown atom tag.
- A host-runtime artifact is marked `"host_only": true` in its envelope
  (alongside `"customs"`), so consumers never have to guess whether an
  artifact is portable. Portable artifacts carry neither field.
  `Artifact#portable?` / `Artifact#host_only?` read the classification.

### The boundary at compile time

`parsanol parg compile` is portable by default: a grammar with a `custom`
declaration fails the compile with a `CompileError` naming each custom atom,
its bound host class, and the portable replacements. `--host` is the
documented escape hatch for a host-runtime grammar and marks the emitted
artifact `"host_only": true`; `--portable` asserts the default explicitly
(the two flags are mutually exclusive).

```ruby
# portable mode: rejects custom atoms with the boundary diagnostic
Parsanol::PARG::Compiler.compile(document, tables_dir: dir, portable: true)

# host-runtime compile: customs resolve and run; envelope is marked host_only
Parsanol::PARG::Compiler.compile(document, tables_dir: dir, portable: false)
```

`Compiler.compile` defaults to `portable: false` (host-compatible) so existing
Ruby-host grammars keep compiling; any artifact that carries a custom binding
is marked `"host_only": true`, never silently portable. Portable grammars
compile to byte-identical envelopes with or without the flag — no new
envelope field rides a clean artifact.

`parsanol parg export` (decoder-facing lowering) also rejects a host custom
atom, naming the construct.

### Migrating a custom atom to portable PARG

| Host custom atom did | Portable replacement |
|---|---|
| remember a delimiter/opening token and match the same text later | `state slot: string` with `set slot = ( expr )` / `state slot`, plus `switch slot { … }` and `copy`/`eq` |
| nested or queued delimiters (heredocs) | `state q: stack` with `push q = ( expr )`, `shift q`, `pop q`, `peek q` |
| count balanced tokens/braces | `state c: counter` with `inc c`, `dec c`, `count c = 0` |
| match a set of strings/years/stages from data | `alt from_table "table" column "col"` with `tables` |
| custom lexical matcher (digit run, identifier, keyword set) | character classes (`%x30-39`, `%p{L}`), `%i"..."` fold literals, core rules (`DIGIT`, `ALPHA`, `HEXDIG`, …), predicates (`!`, `&`), `until` |
| look behind for a fixed window | behind-guards (`!<"x"`, `&<[… ]`) |
| arbitrary Ruby callbacks (regex engine, library lookup, computed values) | not expressible portably — keep the grammar host-only (`--host` / `portable: false`, artifact marked `host_only`) with the class in the Ruby host |

## The lint (order-dependence and shadowing)

ABNF and EBNF readers assume alternatives are interchangeable. Under PEG
semantics order is decisive, so the compiler runs a first-set analysis on
every alternative and reports:

- **ERROR — shadowed**: an earlier literal branch is a prefix of a later
  one (`"iso" / "iso/iec"`). Reorder longest-first. This is the classic
  silent-failure class of PEGs, made a build failure.
- **ERROR — empty shadowing**: a non-final branch can match empty input.
- **ERROR — duplicate** branches.
- **ERROR — left recursion** (above).
- **WARNING — order-dependent**: branches share first bytes. Recorded in
  the artifact (`lint.order_warnings`) so consumer CI can review them.

## The artifact

> **Runtime-state boundary.** Artifacts whose envelope carries
> `"dynamic": true` — grammars using the state atoms (`set`/`state`/`switch`,
> `push`/`pop`/`peek`/`shift`, `inc`/`dec`/`count`, `copy`/`eq`,
> `slot.key` map operations, conditional switches, scoped state blocks, and
> declared state defaults) — evaluate state atomically in both the Ruby
> interpreter and the Rust native engine (the portable atoms carry the state
> machines); they remain portable. `custom` bindings are host-only: portable
> compilation rejects them (see *Extension boundary: portable vs host-only*),
> and a host-runtime artifact carries `"customs"` plus `"host_only": true`.
> The Rust engine aborts loudly when it reaches a `CustomRef`, and the Ruby
> runtime re-runs the parse with the bound class. Runtimes that do not
> implement a state atom reject the unknown tag loudly rather than matching
> it under the wrong rule.

```json
{
  "version": "1.2.0",
  "grammar": "Demo",
  "shape": "parsanol-tree/v2",
  "binding_version": 1,
  "entries": {
    "identifier": {
      "root": "iso_identifier",
      "grammar": { "atoms": ["…portable Grammar JSON…"], "root": 0 },
      "bindings": [ { "capture": "year", "path": "year",
                      "type": "integer", "card": "0..1",
                      "preprocess": null } ]
    }
  },
  "preprocess": { "stage_code": [ { "op": "table_lookup", "table": "stages",
                                    "from": "abbr", "to": "code" } ] },
  "tables": { "stages": { "file": "stages.yaml", "rows": [
    { "name": "CD", "abbr": "CD", "code": "draft20" }
  ] } },
  "lint": { "order_warnings": ["…"] },
  "source": "…the original .parg text…",
  "checksum": "sha256:…"
}
```

- `entries[].grammar` is the **portable Grammar JSON** — the exact format
  `parsanol-rs` (`Grammar::from_json`), the wasm surface, and the Ruby
  native extension register. One serialization, four engines.
- `host_only` — present (`true`) only on host-runtime artifacts carrying a
  host extension such as `customs`; portable artifacts never carry it (nor
  `customs`). See *Extension boundary: portable vs host-only*.
- `source` embeds the PARG text: an artifact is self-contained, and a Ruby
  runtime can recompile atoms without the original file.
- **Compile-time metadata.** Four top-level members — `lint`, `source`,
  `docs`, `tests` — are build-time material, never read while parsing.
  `parg compile FILE -o OUT --strip-metadata` omits all four from the
  runtime artifact and writes them to the sidecar `OUT.meta.json`
  (`OUT.sub(/\.json\z/, ".meta.json")`): `kind`, `schema_version`,
  `artifact_checksum` (the stripped artifact's canonical `checksum`), plus
  `lint`, `source`, `docs`, `tests`. The checksum is re-derived over the
  stripped payload and the file is re-sealed with `Compiler.seal_json`;
  `semantics_hash` and `source_hash` stay verbatim (stripping is a
  representation change, not a grammar change, matching parsanol-rs's
  `strip_metadata_json` / `strip_metadata_with_lint_sidecar`). The sidecar
  keeps `kind: "parg.lint-meta"` for backward compatibility with
  `--lint-sidecar`, which omits only `lint` and writes the lint-only
  sidecar (`artifact_checksum`, `kind`, `lint`, `schema_version`); the
  Rust strip emits that lint-only form, a valid subset of the richer
  Ruby sidecar. Loading a stripped artifact works on the native /
  stored-grammar lane; `run_tests` and the pure-Ruby source-rebuild lane
  raise a clear error naming the missing metadata. Default compilation is
  unchanged (all four fields inline, no sidecar).
- `checksum` = sha256 over the canonicalized envelope (sorted keys,
  checksum excluded). `Artifact.load` verifies it and **fails loudly on
  mismatch** — never silently falls back.
- `byte_checksum` = SHA-256 over the **exact file bytes** with the digest's
  own 64-hex region zeroed, written by `Compiler.seal_json` (the compile
  CLI seals automatically — the text it writes is the text it hashed). The
  load-time fast tier: one hash pass over the raw bytes, no parse, no
  canonicalization. Byte-exact: a CRLF-mangled checkout or a hand edit is
  rejected. Producer-serialization-specific, hence excluded from the
  canonical payload and from compile parity (see parg-semantics.md §E3.1).
- `validated` = the bake receipt: `lint_errors` (0 — the compiler refuses
  to emit otherwise), `lint_warnings`, `tests_total` / `tests_failures`
  (the embedded tests replay green at bake or the bake fails), and
  `self_test` (the native whole-envelope replay ran). "Is this grammar
  valid" is an inspectable field, covered by both checksums.
- Semver: capture renames/removals → major; new alternatives → minor;
  literal fixes → patch. `version` and `binding_version` move separately:
  model-side-only changes bump `binding_version`.

### The packed artifact (format v2, engine >= 1.7.1)

The JSON artifact is the source of truth. The engine also carries the same
artifact as bytes: one sha256 over the file verifies it, and a load decodes
only the small envelope — an entry's grammar decodes the first time that
entry is parsed. On the largest real artifact (364 KB) the load drops
from 12.9 ms to 0.73 ms (process CPU, one development host) -- a packed
load does not repeat the canonical checksum walk. A JSON load itself
verifies through the engine when the extension carries the doors (the
engine's own JSON load runs in a fraction of Ruby's walk), so the JSON
path is faster there too.

```ruby
# Produce: the engine verifies the JSON artifact with its own load, then
# packs it. Deterministic — the same artifact, the same bytes.
File.binwrite("demo.artifact.pargc", Parsanol::PARG::Artifact.pack(File.read("demo.artifact.json")))

# Load from bytes, or let the file decide (`.load` reads either format).
artifact = Parsanol::PARG::Artifact.load("demo.artifact.pargc")
artifact = Parsanol::PARG::Artifact.from_bytes(File.binread("demo.artifact.pargc"))
# And a `.json` prefers its packed sibling: when `demo.artifact.pargc`
# sits beside `demo.artifact.json` and is not older, it is what loads.
artifact.packed?        # => true
artifact.to_pack        # the bytes it came from
artifact.close          # release the engine handle early (optional)
```

- Only an artifact that passed the engine's JSON verification is ever
  packed, so a packed file's provenance is its JSON's.
- The extension loads it in-engine. The digest over the bytes is the
  verification — the canonical checksum rides inside as provenance and
  Ruby does not walk it again (the byte tier compares the bake's exact
  JSON text, which a packed file does not carry). An entry's grammar
  comes off the engine the first time that entry is parsed, so only the
  entries a program uses are decoded; `artifact.envelope` assembles the
  whole tree once, on its first read.
- `artifact.close` releases the engine handle early (a finalizer releases
  it when the artifact is collected). The small envelope stays readable;
  a grammar the artifact had not taken yet names the closed state.
- `Artifact.load("<stem>.json")` prefers the `<stem>.pargc` beside it
  when it exists and is not older than the JSON (equal mtimes count --
  the bake writes both at once). A stale sibling is skipped: a JSON
  re-baked without `--pack` keeps loading as JSON, and so does a
  sibling that is not a packed artifact. `from_json`, `from_bytes` and
  an explicit `.pargc` path are untouched.
- A JSON load verifies its canonical checksum through the engine when
  the extension carries the doors: `Artifact.pack` is the engine's own
  JSON load, and it runs in a fraction of Ruby's canonical walk. The
  byte tier still verifies first when the bake sealed the file;
  `Artifact.verify_json_with_engine = false` keeps the pure-Ruby walk,
  and so does an extension without the doors or an artifact the engine
  refuses (the walk then decides, and raises on a genuine mismatch) —
  a load accepts exactly what it accepted before either way.
- `Parsanol::PARG::Packed.available?` says whether the extension carries
  the doors. The extension is the runtime's engine tier, so a gem built
  from source has them exactly as a platform gem does. Without them,
  `.pargc`, `.from_bytes` and a packed `.load` raise `Packed::Error`, and
  every JSON path reads as before.
- The format, the C ABI and the measurement:
  `parsanol-rs/docs/PACKED-ARTIFACTS.md`.

## Composing grammars: `use` and package-aware imports

`use <name>` at the top of a `.parg` file loads `<name>.parg` from the
import directories (the grammar's directory plus `PG_IMPORT_DIR` in the LSP)
and merges it at compile time: every imported rule is renamed
`<name>.<rule>` (references rewritten, capture names preserved), and
entries, bindings, preprocess steps, tests, and docs take the same prefix.
Imports are recursive; the artifact bakes the expansion, so consumers never
resolve imports at parse time.

### Import maps (pin path, version, checksum)

Package-aware resolution is driven by a manifest discovered beside the
grammar (`parg-imports.json`, `parg-imports.yaml`, `parg-imports.yml`) or
passed explicitly with `parsanol parg compile --map FILE`:

```json
{
  "version": 1,
  "import_dirs": ["vendor"],
  "imports": {
    "base": {
      "path": "../base/base.parg",
      "version": ">=1.0.0 <2.0.0",
      "checksum": "sha256:4b1c…<64 hex>"
    }
  }
}
```

- `path` resolves relative to the manifest's directory.
- `version` is an optional constraint checked against the imported grammar's
  declared `grammar NAME version "…"`. A bare version is exact; comparators
  `=`, `>`, `>=`, `<`, `<=`, `~>` (Ruby pessimistic) and `^` (caret) may be
  combined with commas or whitespace. Missing trailing parts are zero
  (`1.2` == `1.2.0`); a pre-release sorts below its release.
- `checksum` is optional but recommended: the SHA-256 of the imported source
  text with CRLF normalized to LF (`"sha256:<64 hex>"`; bare hex accepted).
  A mismatch is a compile error naming the import, file, expected and
  computed digest.
- An entry may also be a bare path string when only pinning location.

### Deterministic resolution and diagnostics

Resolution order is fixed:

1. an explicit map entry for the `use` name (it always wins, even over a
   same-named file in the grammar directory);
2. unless mapped, the manifest's `import_dirs` (declared order), then the
   call-site import directories (declared order).

Diagnostics are compile errors naming the import and the evidence:

| Condition | Error |
|---|---|
| missing | ``import `use NAME` not found in [dirs]`` (plus the map file when one is active) |
| mapped path absent | ``import `use NAME`: import map entry path "…" does not exist`` |
| ambiguous | ``ambiguous import `use NAME`: candidates: a/NAME.parg, b/NAME.parg (pin one in an import map entry with "path")`` |
| cycle | ``import cycle: a -> b -> a`` |
| duplicate | ``duplicate import `use base` in grammar Main`` |
| version | ``import `use NAME` version "1.2.0" does not satisfy constraint ">=2.0.0"`` |
| checksum | ``import `use NAME` checksum mismatch for PATH: expected …, computed …`` |

### Provenance in the artifact

When an import map is active, the compiled envelope carries an additive
`imports` section — one record per resolved `use` edge, sorted by qualified
name (deterministic regardless of manifest key or traversal order):

```json
"imports": [
  {
    "name": "base",
    "qualified": "base",
    "path": "../base/base.parg",
    "version": "1.2.0",
    "checksum": "sha256:…",
    "resolved_from": "map",
    "constraint": ">=1.0.0 <2.0.0"
  }
]
```

`path` is relative to the manifest directory with forward slashes (never a
machine-specific absolute path unless the manifest declared one);
`checksum` is the resolved source's canonical hash; `resolved_from` is
`map` or `dirs`. Transitive imports resolve through the same map and are
recorded under their qualified name (`base.common`), with the same
version/checksum verification. The section is covered by `checksum` and
`semantics_hash`, so an imported-source change moves the artifact identity
even when the root `.parg` text is unchanged. Plain `use` without a
manifest keeps the legacy envelope byte-identical (no `imports` field).

On the pure-Ruby artifact path, recompilation re-resolves pinned imports
through the manifest passed to the artifact or discovered beside it; the
same checks/version rules apply.

## Importing foreign grammars

`Parsanol::PARG::Import.import(kind, text)` parses a foreign grammar and
returns equivalent **PARG source** (self-checked by re-parsing). Commit the
result; the `.parg` file stays the single source of truth. Each importer
documents its semantic conversions in the emitted header.

### ABNF — RFC 5234 + RFC 7405 (`:abnf`)

| ABNF | PARG |
|---|---|
| bare `"abc"` — **case-insensitive** | `%i"abc"` |
| `%s"abc"` (case-sensitive) | `"abc"` |
| `%x41-5A`, `%x0D.0A`, `%d13`, `%b1010` | `%x41-5A`, `%x0D %x0A`, `%x0d`, `%x0a` |
| `n*m`, `*x`, `3x`, `[x]`, `(...)`, `/` | same shapes |
| `rule =/ alt` (incremental) | merged into one alternative |
| rule names (case-insensitive, `-`) | lowercased, `-` → `_` |
| RFC 5234 core rules (ALPHA…) | emitted unless locally defined |
| `<prose-vals>` | **rejected** — not machine-parseable |

**The one deep semantic difference:** ABNF alternation is unordered; PARG's
is ordered. The compile-time lint flags every order-dependent branch the
import produces, so mechanical transliterations become reviewable instead
of silently different.

### EBNF — ISO 14977 (`:ebnf`)

| ISO EBNF | PARG |
|---|---|
| `"…"`, `'…'` terminals | exact strings |
| `,` sequence / `|` alternation | juxtaposition / `/` |
| `[x]` optional / `{x}` zero-or-more | `[ x ]` / `*( x )` |
| meta-identifiers (case-insensitive) | downcased |
| `term - exception` (syntactic exception) | `!( exception ) term` — exact when the exception matches a prefix of the term's match; each occurrence noted in the header |
| `? special sequences ?` | **rejected** |

### pest — Rust PEG (`:pest`)

| pest | PARG |
|---|---|
| `\|`, `!`, `&`, `*`, `+`, `?` | direct (postfix → PARG prefix/`[ ]`) |
| `"lit"` / `^"lit"` | `"lit"` / `%i"lit"` |
| `'a'..'z'` | `%x61-7a` |
| builtins (`ASCII_DIGIT`, `ASCII_ALPHA`, `ANY`, …) | `%x` ranges |
| `~` | sequence **plus a header note**: pest inserts implicit WHITESPACE there, PARG does not — whitespace must be explicit |
| `_{ }` / `@{ }` / `${ }` modifiers, `name_` silent rules | accepted, noted; captures stay enabled |
| `PUSH/POP/PEEK/EOI/SOI`, `WHITESPACE`/`Comment` rules | **rejected** with an explanatory error |

## lutaml-model integration

PARG artifacts are the **"serialization from string" path** of lutaml-model:
the grammar fills information models declared with lutaml-model's
attribute/mapping DSL. Registration goes through lutaml-model's own
`FormatRegistry` extension point:

```ruby
Parsanol::PARG::Lutaml.register(
  IsoIdentifier,
  format_name: :pubid_iso,
  artifact: "artifacts/iso.json",
  entry: "identifier",
)

IsoIdentifier.from_pubid_iso("ISO/CD 12345")
# => #<IsoIdentifier publisher: "ISO", stage: "draft20", number: 12345>
```

`register` wires the artifact's parse + bindings + preprocessing into the
model class and registers the format (with `error_types` ← parsanol parse
errors) in `Lutaml::Model::FormatRegistry`. Render (`to_<format>`) arrives
with artifact render specs.

## Typed bindings (v2): generated materialization models

The binding paths ARE a type declaration. `parg schema` derives the
bound model's shape from them — dot segments nest objects, a `[]`
segment is an array of objects (or of leaf values), the leaf carries
the binding's type and cardinality (`0..1` = nullable) — and emits
materialization types in three languages:

```bash
parsanol parg schema artifact.json --ts      # TypeScript interfaces
parsanol parg schema artifact.json --ruby    # lutaml-model classes
parsanol parg schema artifact.json --rust    # serde structs
```

For the array-of-objects binding above,

```parg
bindings main {
  n -> items[].n (integer)
}
```

the TypeScript emitter produces

```typescript
export interface Main {
  items: MainItems[];
}

export interface MainItems {
  n: number;
}
```

and the Ruby emitter produces the equivalent lutaml-model classes
(children before parents — Ruby resolves the constant at class-body
time):

```ruby
require "lutaml/model"

class MainItems < Lutaml::Model::Serializable
  attribute :n, :integer
end

class Main < Lutaml::Model::Serializable
  attribute :items, MainItems, collection: true
end
```

The generated models materialize exactly what the engines bind: the
bound output `{items: [{n: 1}, {n: 2}]}` loads as
`Main.new(...)`, `items.map(&:n)  # => [1, 2]`. Compile-time
validation is the other half of the contract — a binding path that
the grammar's capture tree cannot produce fails the build naming the
path and the segment (the binding-coverage lint and the path
resolver), so the types can never point at nothing.

The same artifact binds identically in every engine — the
`bindings_array` conformance fixture is the standing differential
(ruby/ts/rs bound outputs pinned by the corpus replay), and the
typed-emission specs round-trip a bound hash through the generated
lutaml-model class.

## Modern mode: implicit capture by rule name (opt-in)

A grammar header declares `edition 2` (ruby#304, ruby#357). The
default edition is **1** — unpinned sources keep the legacy shapes,
so runtime compiles stay compatible with tree-freezing consumers (the
owner's 2026-10-28 reversal after the v2 default broke the pubid
fleet). With `edition 2` the compiler wraps every rule reference that
produces no capture in `Named(rule_name)` at compile time: the tree
every engine builds is fully named, the dominant SOTA shape
(tree-sitter named nodes, Lezer, instaparse).

The spec table (pinned by `modern_mode_spec`):

| construct | edition 2's treatment |
|---|---|
| rule reference whose subtree surfaces no capture | wrapped `Named(rule_name)` |
| rule reference whose subtree has captures | untouched — the captures surface directly |
| authored captures (`as`) | never re-wrapped |
| rules whose body can only match whitespace (literals or classes) | exempt — glue never becomes a capture |
| references to rules declared `glue` | exempt — the author's verdict, for glue that eats more than whitespace |
| a `glue` rule's own body | never wrapped — its internal references stay anonymous |
| trivia subtrees (the skip rule's tree) | never wrapped, never counted as captures |
| lookaheads and behind-guards | untouched (their content never surfaces) |
| sequences, alternatives, repetitions | recursion; the wrap lands on their references |

The **`glue` declaration** (parsanol-ruby#364) is the author's
version of the whitespace verdict: some glue eats more than
whitespace — LML's `whitespace` also eats `;` and comments — and no
inference can see it. The declaration names one or more rules on one
line, and may appear any number of times:

```
grammar Lml version "1.0.0" edition 2 {
  glue whitespace line_comment block_comment
  ...
}
```

A declared rule's references stay bare and its own body compiles
unwrapped, so declare the whole glue chain (in the example above,
`line_comment`'s internal scan stays anonymous only because
`line_comment` itself is declared). Nothing crosses the wire: the
artifact's atom stream is ordinary, and the declaration rides in the
source. `parg lint --captures` honors it — declared glue never
appears in the migration radar.

The lowering happens after trivia injection — trivia atoms are in
place first, so the pass sees the final tree. The wire learns
nothing new: the atoms are ordinary `Named`, and identity rides the
differential corpus. The envelope records `edition` (1 or 2);
field-less artifacts are edition 1. Switching a grammar between
editions changes tree shape — `parg diff` reports it as a major
(`edition_changed`), and `parg lint --captures` is the migration radar:
on an edition-1 grammar it lists every reference edition 2 would name.

## SOTA positioning (2023–2026 literature)

The recent research converges on exactly the primitives PARG ships:

- **Grammar-constrained generation** (XGrammar, arXiv:2411.15100, 2024;
  XGrammar-2, 2026; llguidance/"Practical Grammar-Based Constrained
  Decoding", 2024) — treats *compiled, serialized grammar artifacts* as the
  interchange unit and precomputes context-independent structure. PARG's
  checksummed artifact + portable grammar JSON is the same contract for
  parsers, and is the natural export target for constrained-decoding
  backends later.
- **PEG ordered choice as a hazard** ("PEGs Made Practical"; pegen's docs;
  community debates 2024) — silent shadowing is the recurring complaint.
  PARG's first-set lint turns the two detectable classes (prefix shadowing,
  empty-matchable non-final branches) into build failures and records the
  rest.
- **PEG error recovery/reporting** (Medeiros 2018/2019; "Towards Automatic
  Error Recovery in PEGs", 2025) — structured, position-carrying errors are
  the state of the art; parsanol's deepest-failure diagnostics + expected
  sets are the wire form the artifact format assumes (error wire-format
  decision: parsanol-rs#145).
- **Incremental parsing** (tree-sitter line; parsanol's retained-tree
  sessions) — grammars stay stable while edits reparse; PARG changes nothing
  here because artifacts are immutable data.
- **Bidirectionality** (render = parse in reverse) is the roadmap item PARG
  reserves envelope space for (`render:`/`derive:` sections — see
  pubid-grammar TODO/6 and parsanol-rs#144).

Prior art absorbed: ABNF/RFC 7405 (surface), ISO 14977 (import), RNC
(braced blocks, `#` comments), pest/PEG.js (import + predicate spelling),
tree-sitter/ANTLR (artifact compilation model), GrammarBuilder
(composition).

## Debugging with `--trace`

`parsanol parg parse <artifact> [--entry E] --trace INPUT` runs the
pure-Ruby tier (the VM, interpreter fallback) and streams one
`pc/pos/op` line per dispatch step to stderr — the bytecode-level view
of why a grammar accepts, rejects, or backtracks where it does. The
native tier has no Ruby VM to trace, so the flag forces `mode: :ruby`
(that tier is the reference; trees are identical everywhere). Without
the flag the hot path is untouched.

## Roadmap

Shipped items leave this list (each feature section's `status:` line is
the record). Currently on the roadmap:

- `render:` / `derive:` sections in the envelope (string output side).
- Rule parameters (module imports are I1, shipped 1.3.130; parameters
  themselves — importing a grammar with arguments — remain future work).
- Export to constrained-decoding backends (XGrammar/llguidance formats;
  parsanol-ruby#460).

Recently promoted from this list, for readers of older snapshots:
module imports (`use <name>`, shipped 1.3.130 — I1; the pubid-grammar
iso/idf/bipm grammars import today); self-hosting (live — the
pubid-grammar PgMeta artifact gates every grammar's front end);
multi-`[]`-level binding paths (bindings v2, shipped 1.3.110); declared
per-target binding artifacts (`compile --bindings TARGET|all`,
ruby#432 via #437/#442); inline artifact integrity (`byte_checksum` +
the `validated` bake receipt).
