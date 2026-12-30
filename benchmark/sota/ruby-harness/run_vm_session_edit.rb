#!/usr/bin/env ruby
# frozen_string_literal: true

# parsanol-ruby#809: the edit-aware bytecode-VM session through the Ruby
# API on the 408 KB geometric_model_schema.exp (the parsanol-rs#1155
# receipt corpus), driven by the stored grammar of expressir's edition-2
# PARG artifact (the parse lane expressir's production parser uses; its
# program matches the engine receipt's census: 1,356 Call, 621 Return,
# 679 DfaRun, 1 ScanUntil).
#
# Protocol (mirrors the engine receipt's parse-only method):
# - process CPU time (CLOCK_PROCESS_CPUTIME_ID), load recorded;
# - interleaved A/B per iteration: a full parse through the Ruby API
#   (Native._parse_handle) and one session edit through
#   Parsanol::IncrementalSession#parse_with_edit, alternating in the
#   same loop on the same host;
# - the parse phase of the session call is also recorded from the
#   engine (`vm_stats[:last_derive_us]`, wall-clock microseconds of the
#   derivation inside the call, GVL released; excludes the Ruby object
#   transform), so edit/cold parse phases compare like the engine's
#   `parse only` rows; the session's cold parse of the full document is
#   the VM full-parse baseline (on this grammar `_parse_handle` trips
#   the VM backtrack budget at 408 KB and falls back to the packrat
#   walker, so its Ruby CPU is the walker baseline, not the VM's);
# - a separate edit sequence checks byte-identical trees: after every
#   edit the session's tree is dumped canonically (shapes, values, and
#   slice offset/length/content) and compared with a fresh full parse
#   of the edited text.
#
# Usage (run inside an expressir bundle so the EXPRESS grammar loads;
# point -I at the parsanol-ruby tree under test):
#   bundle exec ruby -I<parsanol-ruby>/lib \
#     benchmark/sota/ruby-harness/run_vm_session_edit.rb <file.exp> [iterations]

# Another gem's bundle (expressir) also carries the released parsanol
# platform gem; its versioned extension require would otherwise pick the
# installed gem's binary over the -I tree's freshly compiled extension.
$LOAD_PATH.reject! { |path| path =~ %r{/gems/parsanol-[^/]+/lib\z} }

require "json"
require "parsanol"
require "parsanol/native"
require "expressir"

def cpu_secs
  Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID)
end

def loadavg_text
  if File.exist?("/proc/loadavg")
    File.read("/proc/loadavg").strip
  else
    `uptime`.strip
  end
rescue StandardError
  "unknown"
end

# Canonical text of a parslet tree: shapes, values, and slice spans in
# order — a byte-exact comparison stronger than `==` for slices.
def canonical(node, out = +"")
  case node
  when Hash
    out << "{"
    node.each do |k, v|
      out << k.inspect << "=>"
      canonical(v, out)
      out << ","
    end
    out << "}"
  when Array
    out << "["
    node.each do |v|
      canonical(v, out)
      out << ","
    end
    out << "]"
  when String, Numeric, Symbol, NilClass, TrueClass, FalseClass
    out << node.inspect
  else
    if node.respond_to?(:offset) && node.respond_to?(:content)
      out << node.offset.to_s << ":" << node.content.bytesize.to_s <<
        ":" << node.content.inspect
    else
      out << node.inspect
    end
  end
  out
end

# A fresh full parse through the Ruby API, shaped to the same
# Parslet-compatible tree the session returns (_parse_handle builds the
# raw Rust AST; AstTransformer flattens it, as Native.parse does).
def fresh_parse(handle, text)
  raw = Parsanol::Native._parse_handle(handle, text)
  Parsanol::Native::BatchDecoder.decode_and_flatten(raw, text, Parsanol::Slice)
end

def apply_edit(text, offset, old_length, replacement)
  text.byteslice(0, offset).to_s + replacement +
    text.byteslice(offset + old_length, text.bytesize).to_s
end

def median(values)
  s = values.sort
  n = s.length
  n.odd? ? s[n / 2] : (s[(n / 2) - 1] + s[n / 2]) / 2.0
end

def min_of(values)
  values.min
end

def main
  path = ARGV[0] or abort "usage: run_vm_session_edit.rb <file.exp> [iterations]"
  iterations = (ARGV[1] || 5).to_i
  source = File.binread(path).force_encoding(Encoding::UTF_8)
  puts "file: #{path} (#{source.bytesize} bytes)"
  puts "ruby: #{RUBY_VERSION} (#{RUBY_ENGINE}), parsanol: #{Parsanol::VERSION}"
  puts "load before: #{loadavg_text}"
  abort "native extension not loaded" unless Parsanol::Native::Parser.extension_loaded?

  artifact_path = Expressir::Express::Grammar::Parser::ARTIFACT_PATH
  envelope = JSON.parse(File.read(artifact_path))
  grammar_json = JSON.generate(envelope.fetch("entries").fetch("syntax").fetch("grammar"))
  handle = Parsanol::Native::Parser.json_handle(
    [:vm_session_bench, Object.new].freeze, grammar_json
  )
  session = Parsanol::IncrementalSession.new(grammar_json)
  abort "session did not route to the VM session" unless session.vm?
  abort "session program is not reusable" unless session.vm_stats[:reusable]

  # The edit: insert a comment line at a middle declaration boundary (a
  # top-level line start), the engine receipt's S2 scenario.
  mid = source.bytesize / 2
  mid_line = source.byterindex("\n", mid)
  mid_line = mid_line ? mid_line + 1 : mid
  insert = "-- incremental vm session edit\n"
  edited = apply_edit(source, mid_line, 0, insert)
  edit_args = { offset: mid_line, old_length: 0, new_length: insert.bytesize }

  # Warm everything once (handles, VM program, session memo, GC).
  fresh_parse(handle, source)
  session.parse(source)
  session.parse_with_edit(edited, **edit_args)
  GC.start

  full_cpu = []
  edit_cpu = []
  cold_session_cpu = []
  cold_derive_us = []
  edit_derive_us = []

  iterations.times do |i|
    # A: full parse through the Ruby API (fresh parse via the handle).
    t = cpu_secs
    full = fresh_parse(handle, source)
    full_cpu << (cpu_secs - t)
    raise "full parse returned nil" if full.nil?

    # Re-seed the session: cold parse (the session's first call contract).
    t = cpu_secs
    session.parse(source)
    cold_session_cpu << (cpu_secs - t)
    cold_derive_us << session.vm_stats[:last_derive_us]

    # B: the edit through the Ruby API.
    t = cpu_secs
    result = session.parse_with_edit(edited, **edit_args)
    edit_cpu << (cpu_secs - t)
    raise "edit parse returned nil" if result.nil?

    edit_derive_us << session.vm_stats[:last_derive_us]
    warn "iteration #{i + 1}/#{iterations} done" if ENV["VM_SESSION_VERBOSE"]
  end

  # ---- Edit sequence: byte-identical trees against fresh parses ----
  seq_session = Parsanol::IncrementalSession.new(grammar_json)
  seq_session.parse(source)
  current = source
  edits = [
    ["insert comment at offset 0", 0, 0, "-- head comment\n"],
    ["insert comment at a middle boundary", nil, 0, insert],
    ["delete a middle line", nil, :line, ""],
    ["append a trailing comment", :end, 0, "-- tail comment\n"],
  ]
  parity_ok = 0
  current_derives = []
  edits.each_with_index do |(label, offset, old_length, replacement), _idx|
    if offset == :end
      offset = current.bytesize
    elsif offset.nil?
      m = current.bytesize / 2
      line_start = current.byterindex("\n", m)
      offset = line_start ? line_start + 1 : m
      if old_length == :line
        line_end = current.byteindex("\n", offset)
        old_length = line_end ? line_end - offset + 1 : current.bytesize - offset
      end
    end
    old_len = old_length == :line ? 0 : old_length
    next_text = apply_edit(current, offset, old_len, replacement)
    t = cpu_secs
    edited_tree = seq_session.parse_with_edit(
      next_text, offset: offset, old_length: old_len,
                 new_length: replacement.bytesize
    )
    current_derives << (cpu_secs - t)
    fresh_tree = fresh_parse(handle, next_text)
    same = canonical(edited_tree) == canonical(fresh_tree)
    puts format("parity %-38s bytes=%d identical=%s stats=%s",
                label, next_text.bytesize, same,
                seq_session.vm_stats.slice(:cold, :hits, :misses,
                                           :kept_prefix, :shifted_suffix,
                                           :dropped).inspect)
    parity_ok += 1 if same
    current = next_text
  end
  seq_session.release

  puts "load after: #{loadavg_text}"
  puts
  puts "full parse Ruby API (CPU, ms):        " \
       "median=#{format('%.2f', median(full_cpu) * 1e3)} " \
       "min=#{format('%.2f', min_of(full_cpu) * 1e3)} n=#{iterations}"
  puts "session cold parse Ruby API (CPU, ms): " \
       "median=#{format('%.2f', median(cold_session_cpu) * 1e3)} " \
       "min=#{format('%.2f', min_of(cold_session_cpu) * 1e3)}"
  puts "session edit Ruby API (CPU, ms):      " \
       "median=#{format('%.2f', median(edit_cpu) * 1e3)} " \
       "min=#{format('%.2f', min_of(edit_cpu) * 1e3)}"
  puts "cold VM full parse phase (engine, ms): " \
       "median=#{format('%.3f', median(cold_derive_us) / 1e3)} " \
       "min=#{format('%.3f', min_of(cold_derive_us) / 1e3)}"
  puts "edit parse phase (engine, ms):        " \
       "median=#{format('%.3f', median(edit_derive_us) / 1e3)} " \
       "min=#{format('%.3f', min_of(edit_derive_us) / 1e3)}"
  puts format("edit / cold VM full parse phase ratio (medians): %.4f (%.1fx cheaper)",
              median(edit_derive_us).to_f / median(cold_derive_us),
              median(cold_derive_us).to_f / median(edit_derive_us))
  puts format("edit / cold VM full parse phase ratio (mins): %.4f (%.1fx cheaper)",
              min_of(edit_derive_us).to_f / min_of(cold_derive_us),
              min_of(cold_derive_us).to_f / min_of(edit_derive_us))
  puts format("edit / cold VM full parse Ruby API ratio (medians): %.4f (%.1fx cheaper)",
              median(edit_cpu) / median(cold_session_cpu),
              median(cold_session_cpu) / median(edit_cpu))
  puts format("edit / _parse_handle (walker-fallback) Ruby API ratio (medians): %.4f (%.1fx cheaper)",
              median(edit_cpu) / median(full_cpu),
              median(full_cpu) / median(edit_cpu))
  puts "parity sequence: #{parity_ok}/#{edits.length} edits byte-identical"
  puts format("edit sequence CPU (ms): median=%.3f",
              median(current_derives) * 1e3)
  session.release
  exit(parity_ok == edits.length ? 0 : 1)
end

main if $PROGRAM_NAME == __FILE__
