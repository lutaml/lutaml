# frozen_string_literal: true

require "spec_helper"
require "open3"

# Platforms whose bundle has no yeptris gem (Windows: the Gemfile guard
# drops it, and a canon resolution that does not pull it) ride the
# stdlib JSON lane. Custom-type to_json text resolves through the
# engine when it loads, but LoadError is a ScriptError, not a
# StandardError — the fallback must name it or every custom-type JSON
# emission raises.
RSpec.describe "key-value JSON serialization without the yeptris engine" do
  let(:probe) do
    <<~RUBY
      require "lutaml/model"

      module Kernel
        alias_method :__orig_require_no_yep, :require
        def require(name)
          raise LoadError, "cannot load such file -- \#{name}" if name == "yeptris"
          __orig_require_no_yep(name)
        end
      end

      class ProbeString < Lutaml::Model::Type::String; end

      klass = Class.new(Lutaml::Model::Serializable) do
        attribute :text, ProbeString
        key_value { map "text", to: :text }
      end

      puts klass.new(text: "hello").to_json
    RUBY
  end

  it "falls back to the stdlib JSON parser when requiring yeptris raises LoadError" do
    stdout, stderr, status = Open3.capture3(RbConfig.ruby, "-I", "lib", "-e", probe)

    expect(status).to be_success, stderr
    expect(stdout).to eq("{\"text\":\"hello\"}\n")
  end
end
