# frozen_string_literal: true

require "parsanol"
require "json"
require "tmpdir"

# The packed artifact (format v2, engine >= 1.7.1): the same artifact as
# bytes. The extension loads it in-engine -- one digest over the file,
# the small envelope decoded at load, an entry's grammar on its first
# use -- and every read is the JSON load's.
RSpec.describe Parsanol::PARG::Packed, :native do
  let(:source) do
    <<~PARG
      grammar Packed version "1.0.0" {
        value = (1*%x30-39) as number
        entry main: value
      }
    PARG
  end

  let(:text) { envelope_json(source) }

  def envelope_json(source)
    document = Parsanol::PARG::Parser.new(source).parse
    JSON.generate(Parsanol::PARG::Compiler.compile(document).envelope)
  end

  describe "availability" do
    it "reports a boolean" do
      expect(described_class.available?).to be(true).or be(false)
    end
  end

  describe "a packed artifact", if: described_class.available? do
    let(:bytes) { described_class.pack(text) }

    it "opens with the magic and packs deterministically" do
      expect(described_class.packed?(bytes)).to be(true)
      expect(described_class.pack(text)).to eq(bytes)
      expect(described_class.packed?(text)).to be(false)
    end

    it "reads like its JSON load" do
      reference = Parsanol::PARG::Artifact.from_json(text)
      packed = Parsanol::PARG::Artifact.from_bytes(bytes)
      expect(packed.packed?).to be(true)
      expect(reference.packed?).to be(false)
      expect(packed.envelope).to eq(reference.envelope)
      expect(packed.run_tests).to eq(reference.run_tests)
      expect(packed.run_tests).to be_empty
      expect(packed.parse("main", "12345")).to eq(reference.parse("main", "12345"))
    end

    it "answers its own bytes, and a JSON load packs the text it came from" do
      expect(Parsanol::PARG::Artifact.from_bytes(bytes).to_pack).to eq(bytes)
      expect(Parsanol::PARG::Artifact.from_json(text).to_pack).to eq(bytes)
    end

    it "takes an entry's grammar off the engine on first read" do
      reference = Parsanol::PARG::Artifact.from_json(text)
      packed = Parsanol::PARG::Artifact.from_bytes(bytes)
      expect(packed.entries).to eq(reference.entries)
      expect(packed.entry("main")["grammar"]).to eq(reference.entry("main")["grammar"])
      # The whole envelope assembles once, and it is the JSON load's.
      assembled = packed.envelope
      expect(assembled).to eq(reference.envelope)
      expect(packed.envelope).to be(assembled)
    end

    it "close releases the engine handle and names the closed state" do
      packed = Parsanol::PARG::Artifact.from_bytes(bytes)
      packed.close
      packed.close
      expect(packed.packed?).to be(true)
      expect(packed.entries).to eq(["main"])
      expect { packed.parse("main", "12345") }
        .to raise_error(Parsanol::PARG::ArtifactError, /closed/)
    end

    it "loads whichever format a file is" do
      Dir.mktmpdir do |dir|
        json = File.join(dir, "demo.json")
        pack = File.join(dir, "demo.pargc")
        File.write(json, text)
        File.binwrite(pack, bytes)
        as_json = Parsanol::PARG::Artifact.load(json) # the sibling is not older: packed
        as_packed = Parsanol::PARG::Artifact.load(pack)
        expect(as_json.packed?).to be(true)
        expect(as_packed.packed?).to be(true)
        expect(as_packed.path).to eq(pack)
        expect(as_packed.envelope).to eq(as_json.envelope)
        # without the sibling the same path loads the JSON
        File.delete(pack)
        expect(Parsanol::PARG::Artifact.load(json).packed?).to be(false)
      end
    end

    it "prefers the packed sibling of a .json when it is not older" do
      Dir.mktmpdir do |dir|
        json = File.join(dir, "demo.artifact.json")
        pack = File.join(dir, "demo.artifact.pargc")
        File.write(json, text)
        File.binwrite(pack, bytes)
        File.utime(Time.now, Time.now, json)
        File.utime(Time.now, Time.now, pack)
        expect(Parsanol::PARG::Artifact.load(json).packed?).to be(true)
        expect(Parsanol::PARG::Artifact.load(json).path).to eq(json)
        # a JSON re-baked after the pack outranks the stale sibling
        File.utime(Time.now + 60, Time.now + 60, json)
        expect(Parsanol::PARG::Artifact.load(json).packed?).to be(false)
        # a sibling without the packed magic is ignored
        File.binwrite(pack, text)
        File.utime(Time.now, Time.now, pack)
        expect(Parsanol::PARG::Artifact.load(json).packed?).to be(false)
      end
    end

    it "refuses a tampered byte with the engine's digest" do
      damaged = bytes.dup
      damaged.setbyte(damaged.bytesize - 1, damaged.getbyte(damaged.bytesize - 1) ^ 1)
      expect { described_class.envelope_json(damaged) }
        .to raise_error(described_class::Error, /checksum/)
      expect { Parsanol::PARG::Artifact.from_bytes(damaged) }
        .to raise_error(described_class::Error)
    end

    it "refuses JSON text as packed data, by name" do
      expect { Parsanol::PARG::Artifact.from_bytes(text) }
        .to raise_error(Parsanol::PARG::ArtifactError, /not a packed artifact/)
    end

    it "never packs an artifact the engine's own load does not verify" do
      tampered = text.sub("sha256:", "sha256:0")
      expect(tampered).not_to eq(text)
      expect { described_class.pack(tampered) }
        .to raise_error(described_class::Error, /checksum/)
    end

    describe "a JSON load's canonical verification" do
      around do |example|
        previous = Parsanol::PARG::Artifact.verify_json_with_engine
        example.run
      ensure
        Parsanol::PARG::Artifact.verify_json_with_engine = previous
      end

      it "defaults to the engine and reads exactly like the Ruby walk" do
        expect(Parsanol::PARG::Artifact.verify_json_with_engine).to be(true)
        engine = Parsanol::PARG::Artifact.from_json(text)
        Parsanol::PARG::Artifact.verify_json_with_engine = false
        mirror = Parsanol::PARG::Artifact.from_json(text)
        expect(engine.envelope).to eq(mirror.envelope)
        expect(engine.parse("main", "12345")).to eq(mirror.parse("main", "12345"))
      end

      it "refuses a tampered artifact in both modes" do
        tampered = text.sub("sha256:", "sha256:0")
        expect { Parsanol::PARG::Artifact.from_json(tampered) }
          .to raise_error(Parsanol::PARG::ArtifactError, /checksum mismatch/)
        Parsanol::PARG::Artifact.verify_json_with_engine = false
        expect { Parsanol::PARG::Artifact.from_json(tampered) }
          .to raise_error(Parsanol::PARG::ArtifactError, /checksum mismatch/)
      end
    end
  end
end
