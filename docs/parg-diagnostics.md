# PARG structured diagnostics and recovery hooks

`parsanol-ruby#646` / `parsanol-rs#1010`: parse failures carry a
machine-readable diagnostic instead of only a string. The Rust engine
produces it; every binding (Ruby native and pure-Ruby, the C ABI,
wasm) exposes the same fields and the same deterministic ordering.

## The diagnostic object

```json
{
  "code": "unexpected_token",
  "offset": 7,
  "line": 1,
  "column": 8,
  "expected": ["';'"],
  "rule_path": ["main", "pair"],
  "message": "Parse failed at offset 7 (line 1, column 8): expected ';'",
  "severity": "error"
}
```

| field | meaning |
|---|---|
| `code` | stable machine-readable code (catalog below) |
| `offset` | UTF-8 **byte** offset into the input |
| `line` | 1-based line (`\n` separated) |
| `column` | 1-based **character** column since the last newline |
| `expected` | expected terminal labels at the failure, deduplicated and sorted in byte order |
| `rule_path` | grammar rule names outermost-first (empty when the grammar carries no rule names) |
| `message` | canonical human-readable message, identical for identical fields |
| `severity` | always `"error"` for parse diagnostics |

Determinism rules:

- `expected` is sorted and deduplicated, so alternative visitation order
  never changes the wire.
- `rule_path` is the rule stack active at the deepest failure: the
  entry root rule first, then each nested rule reference.
- Identical inputs on the Rust walker, the bytecode VM, the PARG
  artifact wire, and the Ruby engine return byte-identical objects.
  The shared fixture lives at
  `spec/fixtures/parg_diagnostics_parity.json` here and at
  `parsanol/tests/fixtures/parg_diagnostics_parity.json` in
  parsanol-rs; both sides assert it.

## Severity / code catalog

Every parse diagnostic has severity `error` (editors map it to LSP
severity 1). Lint diagnostics are a separate, warning-tier surface.

| code | severity | meaning |
|---|---|---|
| `unexpected_token` | error | a terminal failed at a position before the end of input |
| `unexpected_eof` | error | a terminal failed at the end of input |
| `trailing_input` | error | the root matched but input remained unconsumed |
| `invalid_grammar` | error | the grammar itself was rejected |
| `internal_error` | error | an internal engine invariant failed |
| `input_too_large` | error | input exceeded the configured size limit |
| `recursion_limit` | error | rule recursion exceeded its budget |
| `call_depth_limit` | error | engine call depth exceeded its budget |
| `timeout` | error | the parse exceeded its time budget |
| `memory_limit` | error | the parse exceeded its memory budget |
| `builder_error` | error | a streaming builder rejected a node |

The grammar-source LSP surface uses additional tooling codes
(severity 1): `grammar_parse_error`, `lint_error`, `test_failure`,
`import_error`, `compile_error`. These describe `.parg` source
authoring, not runtime parses, and are LSP-only.

## Ruby API

`Parsanol::ParseFailed#diagnostic` returns a
`Parsanol::ParseDiagnostic`:

```ruby
begin
  artifact.parse("main", input)
rescue Parsanol::ParseFailed => e
  e.diagnostic.to_h
  # => {"code"=>"unexpected_token", "offset"=>7, "line"=>1, "column"=>8,
  #     "expected"=>["';'"], "rule_path"=>["main","pair"],
  #     "message"=>"...", "severity"=>"error"}
end
```

- `ParseDiagnostic#to_h` / `#to_json` emit the contract fields in
  the table order; `Parsanol::ParseDiagnostic.from_engine(json_hash)`
  builds one from the Rust wire.
- `Artifact#parse_diagnostic(entry, input, mode: :native)` returns the
  diagnostic on failure and `nil` on acceptance.
- `Artifact#parse_with_diagnostic(entry, input, mode: :native)` returns
  `{"ok" => true, "diagnostic" => nil, "shape" => shape}` or
  `{"ok" => false, "diagnostic" => {...}, "shape" => nil}`.
- `Artifact#parse_with_diagnostics` keeps its legacy flat
  `{ok, offset, expected, message, shape}` shape.
- `Artifact#parse_recovering` keeps its envelope and adds `code`,
  `rule_path`, and `severity` to `error`.
- The pure-Ruby `mode: :ruby` engine derives the same fields from its
  cause tree (`Cause#expected`, `Cause#rule_path`).

## CLI JSON

`parsanol parg parse FILE --json INPUT`:

- accepted:
  `{"ok": true, "entry": "main", "shape": ..., "bound": ...}`
- rejected:
  `{"ok": false, "entry": "main", "error": {"class": ..., "message": ...},
    "diagnostic": {code, offset, line, column, expected, rule_path, message, severity}}`
  and exit code 1.

The other `--json` commands (`compile`, `test`, `lint`, ...) attach a
top-level `"diagnostic"` object to the error payload when the failure
is a `ParseFailed`.

## LSP

`parsanol parg lsp` publishes diagnostics with standard LSP fields plus
the structured members:

- `code`: `grammar_parse_error` / `import_error` / `lint_error` /
  `test_failure` / `compile_error`
- `data`: `{code, offset, line, column, expected, rule_path, severity}`
  (the expected-token hints are `data.expected`)
- `range`: the failing line/column, with a non-empty end column for
  parse errors so editors can draw a squiggle.

## Grammar-level labels, recovery productions and hooks

Labels come from the grammar without extra syntax:

- **Expected labels** are the failing terminals: literals render as
  `'pattern'`, regexes/classes as their pattern string.
- **Rule path** is the named-rule stack (`main`, `pair`, `value`).

Recovery is grammar-declared and hook-driven:

- `resync <rule> = <pattern>` — declared recovery production: on
  failure the recovery layer skips a deterministic junk span and
  resumes at the next boundary. See the PARG language guide section
  "Declared resync (R2)".
- `Artifact#parse_recovering(entry, input)` — never raises; returns
  the partial tree, observed captures, and the error wire (with
  `code`/`rule_path`).
- `Artifact#parse_shape_recovering(entry, input)` — the editor-facing
  shaped partial tree.
- Rust: `PargArtifact::parse_shape_recovering`,
  `parse_shape_recovering_with_spans` (additive `shape_spans` side
  table), and `parse_diagnostic`.
