# frozen_string_literal: true

require "parsanol"
require "json"

# parsanol-ruby#642: Unicode-native character-class primitives.
#
# - shorthand classes `\w` `\W` `\d` `\D` `\s` `\S` over documented
#   Unicode sets (`\w` = Alphabetic + M + Nd + Pc + Join_Control)
# - named character classes `%c{name}`
# - the word-boundary predicate `\b` / `\B` over the same documented
#   `\w` set (combining marks stay inside a word run; astral non-word
#   code points are proper boundaries)
# - behind-guards over categories and multi-class sets (`!< %p{L}`,
#   `!< (%p{L} / %x30-39)`, `%x0D.0A` class sequences)
# - explicit case-fold controls `%i` / `%s` prefixing a class-like
#   primary (folded classes fold by the engine's Unicode simple case
#   folding — `İ`/`ı` do NOT fold to `i`/`I`, matching Rust and
#   differing from Python's `re`)
RSpec.describe "PARG Unicode character classes and word boundaries" do
  def compile(source)
    document = Parsanol::PARG::Parser.new(source).parse
    Parsanol::PARG::Compiler.compile(document)
  end

  def artifact_for(source)
    Parsanol::PARG::Artifact.from_json(JSON.generate(compile(source).envelope))
  end

  def parse(source, input, entry: "main", mode: :ruby)
    artifact_for(source).parse(entry, input, mode: mode)
  end

  def accepts?(source, input, entry: "main")
    parse(source, input, entry: entry)
    true
  rescue Parsanol::ParseFailed
    false
  end

  # An older native engine rejects the WordBoundary atom variant loudly
  # (unknown variant); probe rather than assume so parity examples skip
  # on such an engine instead of failing.
  def native_word_boundary_available?
    return false unless Parsanol::Native.available?

    json = '{"atoms":[{"WordBoundary":{"positive":true}},' \
           '{"Str":{"pattern":"x"}},{"Sequence":{"atoms":[0,1]}}],"root":2}'
    Parsanol::Native.parse_json_grammar(json, "x")
    true
  rescue StandardError
    false
  end

  describe "shorthand Unicode classes" do
    let(:source) do
      <<~PARG
        grammar Shorthand version "1.0.0" edition "v2" {
          word = 1*\\w as word
          nonword = 1*\\W as nonword
          digit = 1*\\d as digit
          nondigit = 1*\\D as nondigit
          space = 1*\\s as space
          nonspace = 1*\\S as nonspace
          entry word: word
          entry nonword: nonword
          entry digit: digit
          entry nondigit: nondigit
          entry space: space
          entry nonspace: nonspace
        }
      PARG
    end

    it "matches letters, marks, digits and connectors across scripts" do
      expect(parse(source, "café", entry: "word")).to eq(word: "café")
      expect(parse(source, "é", entry: "word")).to eq(word: "é")
      expect(parse(source, "日本語", entry: "word")).to eq(word: "日本語")
      expect(parse(source, "ДОН", entry: "word")).to eq(word: "ДОН")
      expect(parse(source, "abc_123", entry: "word")).to eq(word: "abc_123")
      expect(parse(source, "a٠b", entry: "word")).to eq(word: "a٠b")
      expect(accepts?(source, "😀", entry: "word")).to be(false)
      expect(accepts?(source, "—", entry: "word")).to be(false)
    end

    it "matches every Unicode decimal digit and no other numbers" do
      expect(parse(source, "٠١٢", entry: "digit")).to eq(digit: "٠١٢")
      expect(parse(source, "012", entry: "digit")).to eq(digit: "012")
      expect(accepts?(source, "a1", entry: "digit")).to be(false)
      expect(accepts?(source, "²", entry: "digit")).to be(false)
    end

    it "matches Unicode White_Space" do
      expect(parse(source, " \t  ", entry: "space"))
        .to eq(space: " \t  ")
      expect(accepts?(source, "x", entry: "space")).to be(false)
      expect(accepts?(source, "​", entry: "space")).to be(false)
    end

    it "supports the negated shorthands" do
      expect(parse(source, "😀—", entry: "nonword")).to eq(nonword: "😀—")
      expect(accepts?(source, "a", entry: "nonword")).to be(false)
      expect(parse(source, "abc", entry: "nondigit")).to eq(nondigit: "abc")
      expect(accepts?(source, "1", entry: "nondigit")).to be(false)
      expect(parse(source, "abc", entry: "nonspace")).to eq(nonspace: "abc")
      expect(accepts?(source, " ", entry: "nonspace")).to be(false)
    end

    it "matches the native engine on every sample when it is available" do
      skip "native engine unavailable" unless Parsanol::Native.available?

      entries = %w[word digit space nonword]
      ["café", "é", "日本語", "😀", "٠١٢", "  "].each do |input|
        entries.each do |entry|
          ruby = begin
            parse(source, input, entry: entry, mode: :ruby)
          rescue Parsanol::ParseFailed
            :reject
          end
          native = begin
            parse(source, input, entry: entry, mode: :native)
          rescue Parsanol::ParseFailed
            :reject
          end
          expect(native).to eq(ruby), "#{entry} on #{input.inspect}"
        end
      end
    end
  end

  describe "named character classes %c{...}" do
    let(:source) do
      <<~PARG
        grammar Named version "1.0.0" edition "v2" {
          letter = 1*%c{letter} as letter
          upper = 1*%c{upper} as upper
          xdigit = 1*%c{xdigit} as xdigit
          word = 1*%c{word} as word
          entry letter: letter
          entry upper: upper
          entry xdigit: xdigit
          entry word: word
        }
      PARG
    end

    it "matches the documented Unicode sets" do
      expect(parse(source, "é日", entry: "letter")).to eq(letter: "é日")
      expect(accepts?(source, "1", entry: "letter")).to be(false)
      expect(parse(source, "ÉД", entry: "upper")).to eq(upper: "ÉД")
      expect(accepts?(source, "é", entry: "upper")).to be(false)
      expect(parse(source, "deadBEEF09", entry: "xdigit"))
        .to eq(xdigit: "deadBEEF09")
      expect(accepts?(source, "g", entry: "xdigit")).to be(false)
      expect(parse(source, "é_9", entry: "word")).to eq(word: "é_9")
    end

    it "rejects an unknown named class at compile time, naming it" do
      bad = <<~PARG
        grammar Bad version "1.0.0" edition "v2" {
          main = 1*%c{nope}
          entry main: main
        }
      PARG
      expect { compile(bad) }
        .to raise_error(Parsanol::PARG::CompileError,
                        /unknown named character class %c\{nope\}/)
    end
  end

  describe "word boundary \\b / \\B" do
    let(:source) do
      <<~PARG
        grammar Boundary version "1.0.0" edition "v2" {
          kw = \\b %i"if" \\b
          cjk = \\b %i"日本" \\b
          combining = \\b %x65 %x301 \\b
          combining_inner = \\b %x65 \\B %x301 \\b
          astral_word = \\b %x1F600 \\b
          astral_join = %x61 \\b %x1F600
          start_word = \\b %x61
          start_nonboundary = \\B %x61
          entry kw: kw
          entry cjk: cjk
          entry combining: combining
          entry combining_inner: combining_inner
          entry astral_word: astral_word
          entry astral_join: astral_join
          entry start_word: start_word
          entry start_nonboundary: start_nonboundary
        }
      PARG
    end

    it "is a word boundary on both sides of a word" do
      expect(parse(source, "if", entry: "kw")).to eq("if")
      expect(parse(source, "IF", entry: "kw")).to eq("IF")
      expect(accepts?(source, "iffy", entry: "kw")).to be(false)
      expect(accepts?(source, " if", entry: "kw")).to be(false)
      expect(accepts?(source, "if ", entry: "kw")).to be(false)
      expect(accepts?(source, "", entry: "kw")).to be(false)
      expect(parse(source, "日本", entry: "cjk")).to eq("日本")
      expect(accepts?(source, "日本語", entry: "cjk")).to be(false)
    end

    it "keeps combining marks inside the word run" do
      expect(parse(source, "é", entry: "combining")).to eq("é")
      expect(parse(source, "é", entry: "combining_inner")).to eq("é")
    end

    it "treats astral non-word code points as proper boundaries" do
      # A word boundary needs a word character on exactly one side:
      # an isolated emoji has none.
      expect(accepts?(source, "😀", entry: "astral_word")).to be(false)
      expect(parse(source, "a😀", entry: "astral_join")).to eq("a😀")
    end

    it "distinguishes the start of input (\\b holds, \\B fails before a word)" do
      expect(parse(source, "a", entry: "start_word")).to eq("a")
      expect(accepts?(source, "a", entry: "start_nonboundary")).to be(false)
    end

    it "does not let injected skip trivia move the boundary" do
      skip_source = <<~PARG
        grammar BoundarySkip version "1.0.0" edition "v2" {
          ws = %x20
          skip = ws
          kw = \\b %i"if" \\b
          entry main: kw
        }
      PARG
      expect(parse(skip_source, " if ")).to eq("if")
      expect(accepts?(skip_source, "iffy")).to be(false)
    end

    it "matches the native engine when the engine carries WordBoundary" do
      skip "native engine lacks WordBoundary" unless native_word_boundary_available?

      ["if", "IF", "iffy", "日本", "日本語", "é", "a😀"].each do |input|
        entry = input.match?(/\A[Ii][Ff]/) ? "kw" : "astral_join"
        entry = "cjk" if input.start_with?("日")
        entry = "combining" if input.start_with?("e")
        ruby = begin
          parse(source, input, entry: entry, mode: :ruby)
        rescue Parsanol::ParseFailed
          :reject
        end
        native = begin
          parse(source, input, entry: entry, mode: :native)
        rescue Parsanol::ParseFailed
          :reject
        end
        expect(native).to eq(ruby), "#{entry} on #{input.inspect}"
      end
    end
  end

  describe "behind-guards over categories and class sets" do
    let(:source) do
      <<~PARG
        grammar LookbehindU version "1.0.0" edition "v2" {
          letter = (%x61 / %x31) &< %p{L} %x21
          many = (%x61 / %x31) &< %p{N} %x21
          union = (%x61 / %x31 / %x20) &< (%p{L} / %x30-39) %x21
          neg = (%x61 / %x20) !< %p{L} %x21
          folded = %x61 &< %i%x41-5A %x21
          unfolded = %x61 &< %x41-5A %x21
          seq = %x61 %x62 &< %x61.62 %x21
          entry letter: letter
          entry many: many
          entry union: union
          entry neg: neg
          entry folded: folded
          entry unfolded: unfolded
          entry seq: seq
        }
      PARG
    end

    it "accepts a general category behind the position" do
      expect(parse(source, "a!", entry: "letter")).to eq("a!")
      expect(accepts?(source, "1!", entry: "letter")).to be(false)
      expect(parse(source, "1!", entry: "many")).to eq("1!")
      expect(accepts?(source, "a!", entry: "many")).to be(false)
    end

    it "accepts a multi-class union behind the position" do
      expect(parse(source, "a!", entry: "union")).to eq("a!")
      expect(parse(source, "1!", entry: "union")).to eq("1!")
      expect(accepts?(source, " !", entry: "union")).to be(false)
    end

    it "negates across the union and composes class sequences" do
      expect(parse(source, " !", entry: "neg")).to eq(" !")
      expect(accepts?(source, "a!", entry: "neg")).to be(false)
      expect(parse(source, "ab!", entry: "seq")).to eq("ab!")
    end

    it "honours explicit fold on a class behind the position" do
      expect(parse(source, "a!", entry: "folded")).to eq("a!")
      expect(accepts?(source, "a!", entry: "unfolded")).to be(false)
    end

    it "encodes the category as an end-anchored class regex" do
      atoms = compile(source).envelope["entries"]["letter"]["grammar"]["atoms"]
      behind = atoms.find { |atom| atom["Lookbehind"] }
      expect(behind["Lookbehind"]["look"]["Regex"]["source"]).to eq("[\\p{L}]")
      expect(behind["Lookbehind"]["positive"]).to be(true)
    end

    it "matches the native engine when it is available" do
      skip "native engine unavailable" unless Parsanol::Native.available?

      [["a!", "letter"], ["1!", "letter"], ["1!", "many"], ["a!", "union"],
       [" !", "union"], [" !", "neg"], ["a!", "neg"], ["a!", "folded"],
       ["a!", "unfolded"], ["ab!", "seq"]].each do |input, entry|
        ruby = begin
          parse(source, input, entry: entry, mode: :ruby)
        rescue Parsanol::ParseFailed
          :reject
        end
        native = begin
          parse(source, input, entry: entry, mode: :native)
        rescue Parsanol::ParseFailed
          :reject
        end
        expect(native).to eq(ruby), "#{entry} on #{input.inspect}"
      end
    end
  end

  describe "explicit case-fold controls on classes" do
    let(:source) do
      <<~PARG
        grammar FoldControl version "1.0.0" edition "v2" {
          folded = 1*%i%x61-63 as folded
          exact = 1*%s%x61-63 as exact
          folded_category = %i%p{Lu} as category
          folded_shorthand = %i\\w as shorthand
          entry folded: folded
          entry exact: exact
          entry folded_category: folded_category
          entry folded_shorthand: folded_shorthand
        }
      PARG
    end

    it "folds a class with %i and pins it case-sensitive with %s" do
      expect(parse(source, "aBc", entry: "folded")).to eq(folded: "aBc")
      expect(accepts?(source, "d", entry: "folded")).to be(false)
      expect(parse(source, "abc", entry: "exact")).to eq(exact: "abc")
      expect(accepts?(source, "A", entry: "exact")).to be(false)
    end

    it "folds categories and shorthand classes" do
      expect(parse(source, "a", entry: "folded_category")).to eq(category: "a")
      expect(parse(source, "A", entry: "folded_category")).to eq(category: "A")
      expect(parse(source, "é", entry: "folded_shorthand")).to eq(shorthand: "é")
    end

    it "uses Unicode simple case folding: long s and Kelvin fold, İ/ı do not" do
      folded = <<~PARG
        grammar FoldEdge version "1.0.0" edition "v2" {
          s = %i%x73
          k = %i%x6B
          i = %i%x69
          big_i = %i%x49
          entry s: s
          entry k: k
          entry i: i
          entry big_i: big_i
        }
      PARG
      expect(parse(folded, "ſ", entry: "s")).to eq("ſ")
      expect(parse(folded, "K", entry: "k")).to eq("K")
      expect(parse(folded, "s", entry: "s")).to eq("s")
      # Python re's IGNORECASE extras: İ/ı never fold to i/I here.
      expect(accepts?(folded, "İ", entry: "i")).to be(false)
      expect(accepts?(folded, "ı", entry: "big_i")).to be(false)
    end

    it "matches the native engine when it is available" do
      skip "native engine unavailable" unless Parsanol::Native.available?

      [["aBc", "folded"], ["d", "folded"], ["A", "exact"], ["a", "folded_category"],
       ["é", "folded_shorthand"]].each do |input, entry|
        ruby = begin
          parse(source, input, entry: entry, mode: :ruby)
        rescue Parsanol::ParseFailed
          :reject
        end
        native = begin
          parse(source, input, entry: entry, mode: :native)
        rescue Parsanol::ParseFailed
          :reject
        end
        expect(native).to eq(ruby), "#{entry} on #{input.inspect}"
      end
    end
  end

  describe "portable grammar JSON encoding" do
    it "encodes shorthands, named classes and folds as Re patterns" do
      source = <<~PARG
        grammar Wire version "1.0.0" edition "v2" {
          main = \\w %c{letter} %i%x61-63
          entry main: main
        }
      PARG
      atoms = compile(source).envelope["entries"]["main"]["grammar"]["atoms"]
      patterns = atoms.filter_map { |atom| atom.dig("Re", "pattern") }
      expect(patterns).to include(
        "[\\p{Alphabetic}\\p{M}\\p{Nd}\\p{Pc}\\p{Join_Control}]",
        "[\\p{L}]",
        "(?i:[\\x61-\\x63])",
      )
    end

    it "encodes the word boundary as the additive WordBoundary atom" do
      source = <<~PARG
        grammar WireB version "1.0.0" edition "v2" {
          main = \\b %i"if" \\B
          entry main: main
        }
      PARG
      atoms = compile(source).envelope["entries"]["main"]["grammar"]["atoms"]
      expect(atoms).to include({ "WordBoundary" => { "positive" => true } },
                               { "WordBoundary" => { "positive" => false } })
    end
  end
end
