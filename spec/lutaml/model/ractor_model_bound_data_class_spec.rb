# frozen_string_literal: true

require "spec_helper"

module RactorModelBoundDataClassSpecProbe
  # A plain data class the main Ractor creates and `model` binds: parsing
  # yields ItemData instances, not Serializable ones (#1969).
  class ItemData
    attr_accessor :code

    def initialize(code = nil)
      @code = code
    end
  end

  class Item < Lutaml::Model::Serializable
    model ItemData

    attribute :code, :string

    xml do
      root "item"
      map_element "code", to: :code
    end
  end

  # Parsed in the main Ractor so the XML lane is loaded there before a worker
  # starts; it never touches ItemData.
  class Warmup < Lutaml::Model::Serializable
    attribute :name, :string

    xml do
      root "warmup"
      map_element "name", to: :name
    end
  end
end

RSpec.describe "a model-backed data class in a worker Ractor (#1969)" do
  def ractor_value(ractor)
    ractor.respond_to?(:value) ? ractor.value : ractor.take
  end

  it "declares the register, parent and root accessors with `model`" do
    klass = RactorModelBoundDataClassSpecProbe::ItemData
    %i[lutaml_register lutaml_parent lutaml_root].each do |accessor|
      expect(klass.method_defined?(accessor)).to be(true), "missing #{accessor}"
      expect(klass.method_defined?("#{accessor}=")).to be(true), "missing #{accessor}="
    end
  end

  it "parses from a worker that never saw the data class being declared" do
    skip_without_ractor_workers
    skip "worker Ractors cannot require before Ruby 3.4 (#1964)" if RUBY_VERSION < "3.4"

    RactorModelBoundDataClassSpecProbe::Warmup.from_xml("<warmup><name>w</name></warmup>")

    outcome = ractor_value(Ractor.new do
      item = RactorModelBoundDataClassSpecProbe::Item.from_xml("<item><code>x</code></item>")
      [item.class, item.code, item.lutaml_register]
    rescue Exception => e # rubocop:disable Lint/RescueException
      [:err, e.class, e.message]
    end)
    expect(outcome.first).to eq(RactorModelBoundDataClassSpecProbe::ItemData), outcome.inspect
    expect(outcome[1]).to eq("x")
    expect(outcome[2]).to eq(Lutaml::Model::Config.default_register)
  end
end
