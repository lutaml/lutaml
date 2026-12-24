# frozen_string_literal: true

require "spec_helper"
require "lutaml/lml"
require "lutaml/xml/schema/xsd"

module RactorWorkerStateSpecProbe
  class Target < Lutaml::Model::Serializable
    attribute :id, :string

    key_value { map "id", to: :id }
  end

  class Document < Lutaml::Model::Serializable
    attribute :thing, Lutaml::Model::Type::Reference,
              ref_model_class: "RactorWorkerStateSpecProbe::Target",
              ref_key_attribute: :id

    key_value { map "thing", to: :thing }
  end
end

def worker_state_result(&probe)
  ractor = Ractor.new(&probe)
  ractor.respond_to?(:value) ? ractor.value : ractor.take
end

# Module-level memo state is main-Ractor state: a non-main Ractor can
# neither read an unshareable memo off a class nor write its own. Each
# surface the Ractor audit confirmed (lutaml/lutaml#1900-#1904) keeps
# its memo in Context in a worker — per-Ractor runtime state, or global
# read-only content loaded once per Ractor — so the operation answers.
RSpec.describe "Worker-Ractor module state" do
  before do
    skip_without_ractor_workers
  end

  it "converts names through the Utils memos in a worker" do
    # Main warms its own memo first: the worker must not read it.
    expect(Lutaml::Model::Utils.camel_case("warm_up")).to eq("WarmUp")

    expect(worker_state_result do
      [Lutaml::Model::Utils.camel_case("baz_qux"),
       Lutaml::Model::Utils.snake_case("BazQux")]
    end).to eq(["BazQux", "baz_qux"])
  end

  it "builds the XSD validator's moxml context in a worker" do
    Lutaml::Xml::XsdValidator.context

    klass = worker_state_result { Lutaml::Xml::XsdValidator.context.class.name }
    expect(klass).to eq(Lutaml::Xml::XsdValidator.context.class.name)
  end

  it "reads the LML grammar in a worker" do
    version = Lutaml::Lml::Grammar.version

    expect(worker_state_result do
      [Lutaml::Lml::Grammar.version, Lutaml::Lml::Grammar.artifact.class.name]
    end).to eq([version, Lutaml::Lml::Grammar.artifact.class.name])
  end

  it "runs an instrumented block in a worker without touching the subscribers" do
    Lutaml::Model::Instrumentation.enabled = true
    events = []
    Lutaml::Model::Instrumentation.subscribe(:to) { |event| events << event }

    expect(worker_state_result do
      Lutaml::Model::Instrumentation.instrument(:to, model: "X", format: :json) { :done }
    end).to eq(:done)
    # The worker's block is not an event the main Ractor's subscribers see.
    expect(events).to be_empty
    Lutaml::Model::Instrumentation.instrument(:to, model: "X", format: :json) { :main }
    expect(events.size).to eq(1)
  ensure
    Lutaml::Model::Instrumentation.reset!
  end

  it "resolves a reference whose target the same worker parsed" do
    RactorWorkerStateSpecProbe::Target.from_json('{"id":"t1"}')
    main = RactorWorkerStateSpecProbe::Document.from_json('{"thing":"t1"}')
    expect(main.thing.id).to eq("t1")

    resolved = worker_state_result do
      RactorWorkerStateSpecProbe::Target.from_json('{"id":"t1"}')
      document = RactorWorkerStateSpecProbe::Document.from_json('{"thing":"t1"}')
      # A target parsed in another Ractor is not in this Ractor's store.
      [document.thing.id,
       RactorWorkerStateSpecProbe::Document.from_json('{"thing":"t2"}').thing]
    end
    expect(resolved).to eq(["t1", nil])
  end

  it "reads the LML builder registry in a worker" do
    registry = Lutaml::Lml::DocumentBuilder.default_registry

    expect(worker_state_result do
      Lutaml::Lml::DocumentBuilder.default_registry.keys
    end).to eq(registry.keys)
  end

  it "keeps the XSD schema import bookkeeping per Ractor" do
    Lutaml::Xml::Schema::Xsd::Schema.processed_schemas

    expect(worker_state_result do
      [Lutaml::Xml::Schema::Xsd::Schema.processed_schemas,
       Lutaml::Xml::Schema::Xsd::Schema.in_progress]
    end).to eq([{}, []])
  end
end
