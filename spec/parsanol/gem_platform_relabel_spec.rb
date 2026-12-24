# frozen_string_literal: true

require "fileutils"
require "open3"
require "rbconfig"
require "tmpdir"
require "rubygems/package"

RSpec.describe "platform gem relabeling" do
  let(:script) { File.expand_path("../../.github/scripts/relabel_platform_gem.rb", __dir__) }

  def build_fixture(dir, platform)
    FileUtils.mkdir_p(File.join(dir, "lib"))
    File.write(File.join(dir, "lib", "demo.rb"), "module Demo; end\n")
    spec = Gem::Specification.new do |s|
      s.name = "demo"
      s.version = "1.0.0"
      s.summary = "demo"
      s.authors = ["Parsanol"]
      s.files = ["lib/demo.rb"]
      s.platform = Gem::Platform.new(platform)
      s.require_paths = ["lib"]
    end
    filename = "demo-1.0.0-#{platform}.gem"
    Dir.chdir(dir) do
      Gem::DefaultUserInteraction.use_ui(Gem::SilentUI.new) do
        Gem::Package.build(spec, true, false, filename)
      end
    end
    filename
  end

  it "relabels glibc linux platforms as -linux-gnu" do
    %w[x86_64-linux aarch64-linux arm-linux].each do |platform|
      Dir.mktmpdir do |dir|
        source = build_fixture(dir, platform)
        out, err, status = Open3.capture3(RbConfig.ruby, script, source, chdir: dir)
        expect(status.success?).to be(true), err
        gnu = "#{platform}-gnu"
        expected = "demo-1.0.0-#{gnu}.gem"
        expect(out.strip).to eq(expected)
        relabeled = Gem::Package.new(File.join(dir, expected))
        expect(relabeled.spec.platform.to_s).to eq(gnu)
        expect(relabeled.spec.files).to include("lib/demo.rb")
      end
    end
  end

  it "leaves musl and non-linux platforms unchanged" do
    %w[x86_64-linux-musl arm64-darwin].each do |platform|
      Dir.mktmpdir do |dir|
        source = build_fixture(dir, platform)
        out, err, status = Open3.capture3(RbConfig.ruby, script, source, chdir: dir)
        expect(status.success?).to be(true), err
        expect(out.strip).to eq(source)
      end
    end
  end
end
