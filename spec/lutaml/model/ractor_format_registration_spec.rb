# frozen_string_literal: true

require "spec_helper"
require "lutaml/lml"

module RactorFormatRegistrationSpecProbe
  GRAMMAR = File.expand_path("../../lml/fixtures/grammar_lens/ini.parg", __dir__)
  # Named for the guard: a format no other spec registers.
  BOUND_FORMAT = :ractor_guard_ini
  WORKER_BIND_FORMAT = :ractor_guard_worker_lens
  WORKER_REGISTER_FORMAT = :ractor_guard_worker_format
end

# Registration is setup-time, main-only work (lutaml/lutaml#1916):
# FormatRegistry.register defines methods on the main-created Type::Value
# and Serialize classes and pushes onto the shared
# Attribute.format_specific_warn_names, which Ruby refuses from a worker
# (Ractor::IsolationError on 4.1, FrozenError on 4.0.7). GrammarLens.bind
# funnels through it, so a worker bind is refused with the same
# instruction. A lens bound in main stays usable from a worker.
RACTOR_GUARD_LENS = Lutaml::Lml::GrammarLens.bind(
  RactorFormatRegistrationSpecProbe::BOUND_FORMAT,
  grammar: RactorFormatRegistrationSpecProbe::GRAMMAR,
  entry: "main",
  put: { sections: "[{name}]\n", settings: "{key} = {value}\n" },
)

RSpec.describe "Format registration from a worker Ractor" do
  let(:worker_register_format) do
    RactorFormatRegistrationSpecProbe::WORKER_REGISTER_FORMAT
  end
  let(:worker_bind_format) do
    RactorFormatRegistrationSpecProbe::WORKER_BIND_FORMAT
  end
  let(:grammar_path) { RactorFormatRegistrationSpecProbe::GRAMMAR }
  let(:bound_format) { RactorFormatRegistrationSpecProbe::BOUND_FORMAT }

  before do
    skip "Ractor::Port is required" unless defined?(Ractor::Port)
    skip_without_ractor_workers
  end

  it "refuses FormatRegistry.register from a non-main Ractor with a Lutaml::Model::Error" do
    port = Ractor::Port.new
    Ractor.new(port, worker_register_format) do |result_port, format|
      Lutaml::Model::FormatRegistry.register(
        format,
        mapping_class: Class.new,
        adapter_class: nil,
        transformer: Class.new,
      )
      result_port.send([:ok])
    rescue Exception => e # rubocop:disable Lint/RescueException
      result_port.send([:err, e.class, e.message])
    end

    status, error_class, message = port.receive
    expect(status).to eq(:err)
    expect(error_class).to eq(Lutaml::Model::Error)
    expect(message).to include("main Ractor")
    expect(message).to match(/register/i)
    # The refused registration leaves the main registry untouched.
    expect(Lutaml::Model::FormatRegistry.registered?(worker_register_format)).to be(false)
  end

  it "refuses GrammarLens.bind from a non-main Ractor with a Lutaml::Model::Error" do
    port = Ractor::Port.new
    Ractor.new(port, worker_bind_format, grammar_path) do |result_port, format, path|
      Lutaml::Lml::GrammarLens.bind(format, grammar: path, entry: "main")
      result_port.send([:ok])
    rescue Exception => e # rubocop:disable Lint/RescueException
      result_port.send([:err, e.class, e.message])
    end

    status, error_class, message = port.receive
    expect(status).to eq(:err)
    expect(error_class).to eq(Lutaml::Model::Error)
    expect(message).to include("main Ractor")
    expect(Lutaml::Model::FormatRegistry.registered?(worker_bind_format)).to be(false)
  end

  it "keeps binding a lens in the main Ractor" do
    expect(Lutaml::Model::FormatRegistry.registered?(bound_format)).to be(true)
    expect(RACTOR_GUARD_LENS.values("[core]\nname = x\n")).to eq(
      sections: [{ name: "core" }],
      settings: [{ key: "name", value: "x" }],
    )
  end

  it "lets a worker use the lens the main Ractor bound" do
    port = Ractor::Port.new
    Ractor.new(port, bound_format) do |result_port, format|
      lens = Lutaml::Lml::GrammarLens.lens_for(format)
      result_port.send([
                         :ok,
                         Lutaml::Model::FormatRegistry.registered?(format),
                         lens.values("[core]\nname = x\n"),
                       ])
    rescue Exception => e # rubocop:disable Lint/RescueException
      result_port.send([:err, e.class, e.message])
    end

    status, registered, values = port.receive
    expect(status).to eq(:ok)
    expect(registered).to be(true)
    expect(values).to eq(
      sections: [{ name: "core" }],
      settings: [{ key: "name", value: "x" }],
    )
  end
end
