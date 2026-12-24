# frozen_string_literal: true

require "spec_helper"
require "open3"

# Strip positions from the output, so that we can compare it with the expected output.
# (Some other specs utilize the inspect of inner objects outside example/*.rb expections)

describe "Regression on" do
  Dir["example/*.rb"].each do |example|
    context example do
      # Generates a product path for a given example file.
      def product_path(str, ext)
        str
          .gsub(".rb", ".#{ext}")
          .gsub("example/", "example/output/")
      end

      it "runs successfully" do
        # Skip if output files don't exist (new examples may not have expected outputs yet)
        skip "No output file found for #{example}" unless Dir["example/output/#{File.basename(
          example, '.rb'
        )}.*"].any?

        # Skip examples that have missing dependencies
        skip_missing_deps = %w[
          example/optimized_erb.rb
        ]
        skip "Missing dependencies" if skip_missing_deps.include?(example)

        _, stdout, stderr = Open3.popen3("ruby #{example}")

        handle_map = {
          stdout => :out,
          stderr => :err,
        }
        expectation_found = handle_map.any? do |io, ext|
          name = product_path(example, ext)

          if File.exist?(name)
            actual_output = io.read.strip
            expected_output = File.read(name).strip
            expect(actual_output).to eq(expected_output)
            true
          end
        end

        unless expectation_found
          raise "Example doesn't have either an .err or an .out file. " \
                "Please create in examples/output!"
        end
      end
    end
  end
end
