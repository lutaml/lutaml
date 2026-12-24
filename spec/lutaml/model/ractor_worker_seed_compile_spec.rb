# frozen_string_literal: true

require "spec_helper"

module RactorWorkerSeedCompileSpecProbe
  class Profile
    include Lutaml::Model::Serialize

    attribute :name, :string
    attribute :revisions, :integer, default: 1
    attribute :tags, :string, collection: true

    key_value do
      map "name", to: :name
      map "revisions", to: :revisions
      map "tags", to: :tags
    end
  end

  class Person
    include Lutaml::Model::Serialize

    attribute :name, :string
    attribute :age, :integer
    attribute :tags, :string, collection: true
    # Unmapped on purpose: the absent pass has an attribute to seed.
    attribute :note, :string

    xml do
      root "person"
      map_element "name", to: :name
      map_element "age", to: :age
      map_element "tag", to: :tags
    end
  end
end

# Seed compilation happens in the main Ractor only: Ruby 4.1 rejects
# class_eval and define_method from a non-main Ractor on a main-created
# class (lutaml/lutaml#1853). A worker reuses a seed the main Ractor
# compiled and interprets the same plan when it finds none, so it never
# modifies the class.
RSpec.describe "Worker-Ractor state seeds" do
  let(:profile_class) { RactorWorkerSeedCompileSpecProbe::Profile }

  before do
    skip "Ractor::Port is required" unless defined?(Ractor::Port)
    skip_without_ractor_workers
    # The class has to be instantiated in the main Ractor first: that is
    # exactly the state Ruby 4.1's isolation check reacts to, while no
    # seed is compiled here so the worker meets an uncompiled class.
    profile_class.new(name: "main")
  end

  it "answers the raw-state markers from the declaration-time readers" do
    instance = profile_class.allocate
    expect(Lutaml::Model::Utils.uninitialized?(instance.__lutaml_raw_name)).to be(true)
    expect(instance.__lutaml_raw_tags).to equal(Lutaml::Model::Serialize::LAZY_EMPTY_COLLECTION)
  end

  it "seeds walk state in a non-main Ractor without modifying the class" do
    json = '{"name":"worker","tags":["a","b"]}'
    port = Ractor::Port.new
    Ractor.new(port, profile_class, json) do |result_port, klass, payload|
      model = klass.from_json(payload)
      result_port.send(
        [:ok, model.name, model.revisions, model.tags,
         model.using_default?(:revisions), model.using_default?(:name),
         klass.method_defined?(:__init_walk_state_defaults_default, false)],
      )
    rescue Exception => e # rubocop:disable Lint/RescueException
      result_port.send([:err, e.class, e.message])
    end
    status, *worker = port.receive
    expect(status).to eq(:ok), worker.join(": ")
    # The worker interpreted the plan; it defined nothing on the class.
    expect(worker.pop).to be(false)

    # Parity with the compiled seed the main Ractor builds afterwards.
    main = profile_class.from_json(json)
    expect(worker).to eq(
      [main.name, main.revisions, main.tags,
       main.using_default?(:revisions), main.using_default?(:name)],
    )
    expect(profile_class.method_defined?(:__init_walk_state_defaults_default, false)).to be(true)
  end

  it "seeds sparse deserialization state in a non-main Ractor" do
    port = Ractor::Port.new
    Ractor.new(port, profile_class) do |result_port, klass|
      instance = klass.allocate
      instance.init_deserialization_state(:default)
      result_port.send(
        [:ok,
         Lutaml::Model::Utils.uninitialized?(instance.__lutaml_raw_name),
         instance.__lutaml_raw_tags.equal?(Lutaml::Model::Serialize::LAZY_EMPTY_COLLECTION),
         klass.method_defined?(:__init_sparse_state_defaults_default, false)],
      )
    rescue Exception => e # rubocop:disable Lint/RescueException
      result_port.send([:err, e.class, e.message])
    end
    status, *payload = port.receive
    expect(status).to eq(:ok), payload.join(": ")
    expect(payload).to eq([true, true, false])
  end

  it "seeds dense deserialization state in a non-main Ractor" do
    port = Ractor::Port.new
    Ractor.new(port, profile_class) do |result_port, klass|
      instance = klass.allocate
      instance.reset_deserialization_state(:default)
      result_port.send(
        [:ok,
         Lutaml::Model::Utils.uninitialized?(instance.__lutaml_raw_name),
         Lutaml::Model::Utils.uninitialized?(instance.__lutaml_raw_revisions),
         instance.__lutaml_raw_tags.equal?(Lutaml::Model::Serialize::LAZY_EMPTY_COLLECTION),
         klass.method_defined?(:__init_state_defaults_default, false)],
      )
    rescue Exception => e # rubocop:disable Lint/RescueException
      result_port.send([:err, e.class, e.message])
    end
    status, *payload = port.receive
    expect(status).to eq(:ok), payload.join(": ")
    expect(payload).to eq([true, true, true, false])
  end

  it "enumerates content attributes in a non-main Ractor without compiling" do
    port = Ractor::Port.new
    Ractor.new(port, profile_class) do |result_port, klass|
      model = klass.from_json('{"name":"worker","revisions":null,"tags":["a"]}')
      result_port.send(
        [:ok, model.lutaml_content_attributes,
         klass.method_defined?(:__lutaml_content_scan_default, false)],
      )
    rescue Exception => e # rubocop:disable Lint/RescueException
      result_port.send([:err, e.class, e.message])
    end
    status, *payload = port.receive
    expect(status).to eq(:ok), payload.join(": ")
    pairs, compiled = payload
    expect(compiled).to be(false)
    expect(pairs).to eq([[:name, "worker"], [:tags, ["a"]]])
  end

  it "reuses the seed the main Ractor compiled" do
    json = '{"name":"main"}'
    profile_class.from_json(json)
    expect(profile_class.method_defined?(:__init_walk_state_defaults_default, false)).to be(true)

    port = Ractor::Port.new
    Ractor.new(port, profile_class, json) do |result_port, klass, payload|
      model = klass.from_json(payload)
      result_port.send([:ok, model.name, model.revisions])
    rescue Exception => e # rubocop:disable Lint/RescueException
      result_port.send([:err, e.class, e.message])
    end
    status, *payload = port.receive
    expect(status).to eq(:ok), payload.join(": ")
    expect(payload).to eq(["main", 1])
  end

  it "ends an XML parse in a non-main Ractor without modifying the class" do
    xml = "<person><name>Ada</name><tag>math</tag></person>"
    person_class = RactorWorkerSeedCompileSpecProbe::Person
    # Instantiated in main, never parsed there: the XML seeds are uncompiled
    # when the worker meets the class.
    person_class.new(name: "main")
    seeds = /(__lutaml_xml_unmatched_nil_|__lutaml_xml_unmapped_absent_)/
    expect(person_class.instance_methods(false).grep(seeds)).to be_empty

    port = Ractor::Port.new
    Ractor.new(port, person_class, xml) do |result_port, klass, payload|
      model = klass.from_xml(payload)
      result_port.send(
        [:ok, model.name, model.age, model.tags, model.note,
         model.using_default?(:age), model.using_default?(:note),
         klass.instance_methods(false).grep(/__lutaml_xml_/)],
      )
    rescue Exception => e # rubocop:disable Lint/RescueException
      result_port.send([:err, e.class, e.message])
    end
    status, *worker = port.receive
    expect(status).to eq(:ok), worker.join(": ")
    # The worker interpreted both seed plans; it defined nothing on the class.
    expect(worker.pop).to be_empty

    # Parity with the main Ractor's own parse afterwards (the compiled
    # seeds, or the plan lane where the bundle carries the leptris engine).
    main = person_class.from_xml(xml)
    expect(worker).to eq(
      [main.name, main.age, main.tags, main.note,
       main.using_default?(:age), main.using_default?(:note)],
    )
  end
end
