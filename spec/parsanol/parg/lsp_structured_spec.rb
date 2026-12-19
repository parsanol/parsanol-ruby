# frozen_string_literal: true

require "spec_helper"
require "json"
require "stringio"
require "tmpdir"
require "fileutils"
require "uri"

# parsanol-ruby#648: structured LSP diagnostics (codes + spans) for broken
# grammars, failing in-file tests, hover/completion while the document does
# not parse, and diagnostics cleared on didClose.
RSpec.describe "PARG LSP structured diagnostics" do
  def frame(payload)
    body = JSON.generate(payload)
    "Content-Length: #{body.bytesize}\r\n\r\n#{body}"
  end

  def request(id, method, params = {})
    frame("jsonrpc" => "2.0", "id" => id, "method" => method, "params" => params)
  end

  def notify(method, params)
    frame("jsonrpc" => "2.0", "method" => method, "params" => params)
  end

  def open_document(uri, text)
    notify("textDocument/didOpen",
           "textDocument" => { "uri" => uri, "languageId" => "parg",
                               "version" => 1, "text" => text })
  end

  def run_lsp(frames)
    input = StringIO.new(frames.join)
    output = StringIO.new
    Parsanol::PARG::Lsp.new(input, output).run
    decode_messages(output.string)
  end

  def decode_messages(raw)
    messages = []
    until raw.empty?
      header, rest = raw.split("\r\n\r\n", 2)
      raise "malformed LSP output: #{raw[0, 80].inspect}" unless rest

      length = header[/Content-Length: (\d+)/i, 1].to_i
      body = rest.byteslice(0, length)
      messages << JSON.parse(body)
      raw = rest.byteslice(length..) || ""
    end
    messages
  end

  def response(messages, id)
    messages.find { |message| message["id"] == id }
  end

  def diagnostics_for(messages, uri)
    messages.select do |message|
      message["method"] == "textDocument/publishDiagnostics" &&
        message.dig("params", "uri") == uri
    end.flat_map { |message| message.dig("params", "diagnostics") }
  end

  it "returns a coded, spanned parse error for a broken grammar" do
    uri = "file:///tmp/lsp-broken-structured.parg"
    source = <<~PARG
      grammar Broken version "1.0.0" {
        ok = %x41-5A
        main = ( }
      }
    PARG
    messages = run_lsp([open_document(uri, source)])
    diagnostic = diagnostics_for(messages, uri).first

    expect(diagnostic["code"]).to eq("grammar_parse_error")
    expect(diagnostic["range"]["start"]["line"]).to eq(2)
    expect(diagnostic["range"]["end"]["character"])
      .to be > diagnostic["range"]["start"]["character"]
    expect(diagnostic["source"]).to eq("parsanol-parg")
  end

  it "returns a coded lint error on the rule line" do
    uri = "file:///tmp/lsp-lint-structured.parg"
    source = <<~PARG
      grammar Bad version "1.0.0" {
        tag = "iso" / "iso/iec"
        entry document: tag
      }
    PARG
    messages = run_lsp([open_document(uri, source)])
    diagnostic = diagnostics_for(messages, uri).first

    expect(diagnostic["code"]).to eq("lint.alternatives.shadow")
    expect(diagnostic["range"]["start"]).to eq("line" => 1, "character" => 2)
    expect(diagnostic["message"]).to include("tag")
  end

  it "returns a coded test failure diagnostic on the test assertion line" do
    uri = "file:///tmp/lsp-test-structured.parg"
    source = <<~PARG
      grammar Tested version "1.0.0" {
        word = 1*%x61-7A
        entry main: word

        test main {
          accept "abc"
          reject "abc-" { offset: 5 }
        }
      }
    PARG
    messages = run_lsp([open_document(uri, source)])
    diagnostic = diagnostics_for(messages, uri).first

    expect(diagnostic["code"]).to eq("test.reject_offset_mismatch")
    expect(diagnostic["range"]["start"]["line"]).to eq(6)
    expect(diagnostic["message"]).to include("expected failure offset 5")
  end

  it "clears diagnostics when the document closes" do
    uri = "file:///tmp/lsp-close-structured.parg"
    messages = run_lsp([
                         open_document(uri, "grammar Broken { main = ( }\n"),
                         notify("textDocument/didClose",
                                "textDocument" => { "uri" => uri }),
                       ])
    publishes = messages.select do |message|
      message["method"] == "textDocument/publishDiagnostics" &&
        message.dig("params", "uri") == uri
    end
    expect(publishes.length).to eq(2)
    expect(publishes.last.dig("params", "diagnostics")).to eq([])
  end

  it "hovers a rule and a keyword while the document does not parse" do
    uri = "file:///tmp/lsp-hover-broken.parg"
    source = "grammar Broken version \"1.0.0\" {\n  ## Still documented.\n  main = (\n}\n"
    messages = run_lsp([
                         open_document(uri, source),
                         request(2, "textDocument/hover",
                                 "textDocument" => { "uri" => uri },
                                 "position" => { "line" => 2, "character" => 3 }),
                         request(3, "textDocument/hover",
                                 "textDocument" => { "uri" => uri },
                                 "position" => { "line" => 0, "character" => 1 }),
                       ])
    rule_hover = response(messages, 2).dig("result", "contents", "value")
    keyword_hover = response(messages, 3).dig("result", "contents", "value")

    expect(rule_hover).to include("`main`")
    expect(rule_hover).to include("Still documented.")
    expect(keyword_hover).to include("grammar")
  end

  it "completes local rules and imported rules for a broken document" do
    Dir.mktmpdir do |dir|
      helper_path = File.join(dir, "helper.parg")
      File.write(helper_path, <<~PARG)
        grammar Helper version "1.0.0" {
          code = 2*%x61-7A
          entry code: code
        }
      PARG
      main_path = File.join(dir, "main.parg")
      source = <<~PARG
        use helper

        grammar Main version "1.0.0" {
          main = (
        }
      PARG
      File.write(main_path, source)
      uri = "file://#{URI::DEFAULT_PARSER.escape(main_path)}"
      messages = run_lsp([
                           open_document(uri, source),
                           request(2, "textDocument/completion",
                                   "textDocument" => { "uri" => uri },
                                   "position" => { "line" => 3, "character" => 4 }),
                         ])
      labels = response(messages, 2).dig("result", "items").map { |item| item["label"] }

      expect(labels).to include("main")
      expect(labels).to include("helper.code")
    end
  end
end
