# frozen_string_literal: true

require "spec_helper"
require "open3"
require "rbconfig"

# The Ractor/concurrent-ruby boundary: main Ractor caches use lazy
# Concurrent::Map wrappers for thread safety, while worker Ractors must
# never require or reference concurrent-ruby (their caches live in
# Context.local plain Hashes).
RSpec.describe "Ractor and concurrent-ruby architecture boundary" do
  it "keeps concurrent-ruby out of main and worker Ractors" do
    skip_without_ractor_workers if respond_to?(:skip_without_ractor_workers)

    lib = File.expand_path("../../../lib", __dir__)
    script = <<~'RUBY'
      require "lutaml/model"
      class HarmonyModel < Lutaml::Model::Serializable
        attribute :name, :string
        attribute :count, :integer
        json { map "name", to: :name; map "count", to: :count }
      end
      Lutaml.warm_for_ractors!
      abort "concurrent-ruby loaded in main" if defined?(Concurrent)

      worker = Ractor.new do
        abort "concurrent-ruby loaded in worker" if defined?(Concurrent)
        registry = Lutaml::Model::TransformationRegistry.instance
        parsed = HarmonyModel.from_json('{"name":"x","count":2}')
        emitted = HarmonyModel.new(name: "y", count: 3).to_json
        resolved = Lutaml::Model::Register.resolve_for_child(HarmonyModel, nil)
        string_type = Lutaml::Model::GlobalContext.instance.resolve_type(:string)
        [registry.class.name, parsed.name, emitted, resolved,
         string_type.name]
      end
      result = worker.respond_to?(:value) ? worker.value : worker.take
      expected = ["Lutaml::Model::TransformationRegistry", "x",
                  '{"name":"y","count":3}', nil,
                  Lutaml::Model::Type::String.name]
      abort "unexpected worker result: #{result.inspect}" unless result == expected
      abort "concurrent-ruby loaded in main after worker" if defined?(Concurrent)
      puts "OK"
    RUBY

    stdout, stderr, status = Open3.capture3(RbConfig.ruby, "-I", lib, "-e", script)
    expect(status).to be_success, "#{stdout}\n#{stderr}"
    expect(stdout).to include("OK")
  end
end
