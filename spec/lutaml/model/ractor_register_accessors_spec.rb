# frozen_string_literal: true

require "spec_helper"

# Register-specific attribute accessors are global read-only model
# state. A worker Ractor never defines them on a main-created class
# (Ruby 4.1 forbids it — lutaml/lutaml#1909): it reuses the accessors a
# main-Ractor prewarm published on the class, or dispatches the very
# same accessor bodies from its own context.
module RactorRegisterAccessorsSpecProbe
  REGISTER = :v2

  # A fresh model per example: one whose :v2 register carries attributes
  # the default register does not, so their accessors are the
  # register-generated ones. Anonymous so no example leaks its class
  # state — or its defined accessors — into another.
  def self.build_model
    klass = Class.new(Lutaml::Model::Serializable) do
      attribute :name, :string

      key_value do
        map "name", to: :name
      end
    end
    record = klass.register_record_for_dsl!(REGISTER)
    record[:attributes][:extra] = Lutaml::Model::Attribute.new(:extra, :string)
    record[:attributes][:revisions] =
      Lutaml::Model::Attribute.new(:revisions, :integer)
    record[:attributes][:tags] =
      Lutaml::Model::Attribute.new(:tags, :string, collection: true)
    klass.publish_ractor_metadata!
    klass
  end
end

RSpec.describe "register accessors across Ractors" do
  before do
    skip_without_ractor_workers
    skip "Ractor::Port is required" unless defined?(Ractor::Port)
  end

  it "instantiates a register-scoped model in a cold worker without defining accessors on the class" do
    klass = RactorRegisterAccessorsSpecProbe.build_model
    # The main Ractor owns instances of the class but never reached the
    # :v2 register — the exact state Ruby 4.1's isolation check reacts to.
    klass.new(name: "main")

    port = Ractor::Port.new
    Ractor.new(port, klass, RactorRegisterAccessorsSpecProbe::REGISTER) do |result_port, model_class, register|
      first = model_class.new(name: "worker", lutaml_register: register)
      first.extra = "first"
      second = model_class.new(name: "worker2", lutaml_register: register)
      second.extra = "second"
      second.revisions = "5"
      second.tags = ["a"]
      second.tags << "b"
      second.tags("c")
      result_port.send(
        [:ok,
         first.extra,
         second.extra,
         second.revisions,
         second.tags,
         second.respond_to?(:extra),
         second.respond_to?(:extra=),
         model_class.method_defined?(:extra, false),
         model_class.method_defined?(:tags, false)],
      )
    rescue Exception => e # rubocop:disable Lint/RescueException
      result_port.send([:err, e.class, e.message])
    end
    status, *payload = port.receive
    expect(status).to eq(:ok), payload.join(": ")
    expect(payload).to eq(["first", "second", 5, ["a", "b", "c"], true, true, false, false])

    # The worker defined nothing on the main-created class.
    expect(klass.method_defined?(:extra, false)).to be(false)
    expect(klass.method_defined?(:tags, false)).to be(false)
  end

  it "uses the register accessors main prewarmed on the class" do
    klass = RactorRegisterAccessorsSpecProbe.build_model
    klass.publish_ractor_state!(RactorRegisterAccessorsSpecProbe::REGISTER)
    expect(klass.method_defined?(:extra, false)).to be(true)
    expect(klass.method_defined?(:tags=, false)).to be(true)

    port = Ractor::Port.new
    Ractor.new(port, klass, RactorRegisterAccessorsSpecProbe::REGISTER) do |result_port, model_class, register|
      model = model_class.new(name: "worker", lutaml_register: register)
      model.extra = "set"
      model.revisions = "5"
      model.tags = ["a"]
      model.tags << "b"
      result_port.send(
        [:ok, model.extra, model.revisions, model.tags,
         model_class.method_defined?(:extra, false),
         model_class.ractor_register_accessor(register, :extra).nil?],
      )
    rescue Exception => e # rubocop:disable Lint/RescueException
      result_port.send([:err, e.class, e.message])
    end
    status, *payload = port.receive
    expect(status).to eq(:ok), payload.join(": ")
    # The published class methods answered; the worker kept no table.
    expect(payload).to eq(["set", 5, ["a", "b"], true, true])
  end

  it "keeps the main Ractor's class-level accessors" do
    klass = RactorRegisterAccessorsSpecProbe.build_model
    instance = klass.new(name: "main", lutaml_register: RactorRegisterAccessorsSpecProbe::REGISTER)

    expect(klass.method_defined?(:extra, false)).to be(true)
    expect(klass.method_defined?(:extra=, false)).to be(true)
    instance.extra = "set"
    expect(instance.extra).to eq("set")
    expect(klass.ractor_register_accessor(RactorRegisterAccessorsSpecProbe::REGISTER, :extra))
      .to be_nil
  end
end
