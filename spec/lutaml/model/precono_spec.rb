# frozen_string_literal: true

require "spec_helper"
require "precono"

RSpec.describe "Lutaml Precono integration" do
  # A real handler recording every message handed to it (no doubles).
  let(:recorder_class) do
    Class.new do
      attr_reader :diagnostics, :events

      def initialize
        @diagnostics = []
        @events = []
      end

      def emit_diagnostic(diagnostic)
        @diagnostics << diagnostic
      end

      def emit_log_event(event)
        @events << event
      end
    end
  end

  let(:sink) { recorder_class.new }

  let(:model_class) do
    Class.new(Lutaml::Model::Serializable) do
      attribute :name, :string

      xml do
        root "item"
        map_element "name", to: :name
      end
    end
  end

  before do
    stub_const("PreconoSpecModel", model_class)
  end

  describe Lutaml::Model::Diagnostics do
    it "declares a valid lutaml profile" do
      profile = Lutaml::Model.precono_profile
      expect(Precono.validate_profile(profile)).to be_empty
      expect(profile["source"]).to eq("lutaml")
      expect(profile["channels"].map { |channel| channel["name"] })
        .to include("lutaml.transform")
    end

    it "exposes a frozen, shareable profile" do
      expect(Lutaml::Model.precono_profile).to be_frozen
      if defined?(Ractor)
        expect(Ractor.shareable?(Lutaml::Model.precono_profile)).to be(true)
      end
    end

    it "exposes the declared channels through the provider API" do
      expect(Lutaml::Model.precono_channels)
        .to eq(Lutaml::Model.precono_profile["channels"])
      expect(described_class.channels.map { |channel| channel["name"] })
        .to include("lutaml.transform")
    end

    it "builds a valid diagnostic for a declared code" do
      diagnostic = described_class.diagnostic(
        code: "LUTAML_DEPRECATION",
        message: "deprecated",
        metadata: { "lutaml.path" => "example.rb:1:" },
      )
      expect(diagnostic).to be_a(Precono::Diagnostic)
      expect(diagnostic.source).to eq("lutaml")
      expect(diagnostic.severity).to eq("warning")
      expect(Precono.validate("diagnostic", diagnostic.to_h)).to be_empty
      expect(
        Precono.validate_with_registry(
          "diagnostic", diagnostic.to_h, [Lutaml::Model.precono_profile]
        ),
      ).to be_empty
    end

    it "rejects an undeclared diagnostic code" do
      expect do
        described_class.diagnostic(code: "LUTAML_NOPE", message: "x")
      end.to raise_error(ArgumentError, /undeclared/)
    end

    it "delivers emitted diagnostics to the configured handler" do
      described_class.with_handler(sink) do
        returned = described_class.warn(
          code: "LUTAML_DEPRECATION",
          message: "deprecated",
          metadata: { "lutaml.path" => "" },
        )
        expect(sink.diagnostics).to eq([returned])
      end
    end

    it "keeps the legacy logger line on stderr through the default handler" do
      expect do
        Lutaml::Model::Logger.warn("Test warning message", "example.rb:123")
      end.to output(
        "\n[Lutaml::Model] WARN:example.rb:123 Test warning message\n",
      ).to_stderr
    end

    it "delivers logger warnings as diagnostics with the path metadata" do
      described_class.with_handler(sink) do
        Lutaml::Model::Logger.warn("Test warning message", "example.rb:123")
      end
      diagnostic = sink.diagnostics.last
      expect(diagnostic).to be_a(Precono::Diagnostic)
      expect(diagnostic.code).to eq("LUTAML_WARNING")
      expect(diagnostic.metadata)
        .to eq({ "lutaml.path" => "example.rb:123" })
      expect(
        Precono.validate_with_registry(
          "diagnostic", diagnostic.to_h, [Lutaml::Model.precono_profile]
        ),
      ).to be_empty
    end

    it "delivers a deprecation warning from an existing site as a diagnostic" do
      described_class.with_handler(sink) do
        Lutaml::Xml::MappingRule.new("test", to: :x, raw: true)
      end
      diagnostic = sink.diagnostics.last
      expect(diagnostic).to be_a(Precono::Diagnostic)
      expect(diagnostic.code).to eq("LUTAML_DEPRECATION")
      expect(diagnostic.message).to match(/DEPRECATED.*raw: :element/)
    end
  end

  describe "channel logging" do
    it "emits a LogEvent on the declared lutaml.transform channel" do
      Lutaml::Model::Diagnostics.with_channel_handler(sink) do
        PreconoSpecModel.from_xml("<item><name>x</name></item>")
      end
      event = sink.events.find { |e| e.channel == "lutaml.transform" }
      expect(event).to be_a(Precono::LogEvent)
      expect(event.level).to eq("debug")
      expect(event.attributes["direction"]).to eq("from")
      expect(event.attributes["format"]).to eq("xml")
      expect(Precono.validate("log_event", event.to_h)).to be_empty
    end

    it "discards telemetry with the default NullHandler" do
      expect(
        Lutaml::Model::Diagnostics.log(
          "lutaml.transform", level: "debug", message: "x"
        ),
      ).to be_nil
    end

    it "rejects undeclared channels" do
      expect do
        Lutaml::Model::Diagnostics.log("lutaml.nope", level: "debug")
      end.to raise_error(ArgumentError, /undeclared channel/)
    end

    it "filters events below the channel's declared level" do
      Lutaml::Model::Diagnostics.with_channel_handler(sink) do
        expect(
          Lutaml::Model::Diagnostics.log("lutaml.transform", level: "trace"),
        ).to be_nil
      end
      expect(sink.events).to be_empty
    end
  end
end
