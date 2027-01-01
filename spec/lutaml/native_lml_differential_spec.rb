# frozen_string_literal: true

require "spec_helper"
require "lutaml/lml"
require "canon"
require "canon/json/jcs"
require "parsanol/parg"
require "digest"
require "json"
require "stringio"

# Differential specs for the bundled extension's LML, grammar-lens and
# canonical lanes (lutaml/lutaml#2139). Every native-lane result is
# compared against the pure-Ruby / Parsanol reference lane on the shipped
# LML corpus: the RS 3001 fixtures, the profile-interchange fixtures
# (including unknown-profile preservation), the grammar-lens fixtures and
# the canonical-format vectors. The extension-less CI leg skips the
# native examples; the compiled native leg exercises them.
module NativeLmlSpecSupport
  ROOT = File.expand_path("../..", __dir__)
  RS3001 = File.join(ROOT, "spec/lml/fixtures/rs3001")
  PROFILES = File.join(ROOT, "spec/lml/fixtures/profiles")
  GRAMMAR_LENS = File.join(ROOT, "spec/lml/fixtures/grammar_lens")
  FLOAT_VECTORS = File.join(
    ROOT, "spec/fixtures/lml_conformance/float_vectors.json"
  )

  INI_INPUT = "[core]\nname = x\n[extra]\ndebug = true\n"

  def rs3001_sources
    Dir.glob(File.join(RS3001, "*.lml")).map do |path|
      [File.basename(path), File.read(path, encoding: "UTF-8")]
    end
  end

  def profile_expectations
    JSON.parse(File.read(File.join(PROFILES, "expectations.json")))
  end

  def profile_source(relative)
    File.read(File.join(PROFILES, relative), encoding: "UTF-8")
  end

  def grammar_fixture(name)
    File.join(GRAMMAR_LENS, name)
  end

  def with_lane(lane)
    old = Lutaml::Model::Config.native_kv_lane
    Lutaml::Model::Config.native_kv_lane = lane
    yield
  ensure
    Lutaml::Model::Config.native_kv_lane = old
  end

  def native_lml_ready?
    Lutaml::Native.extension_loaded? && Lutaml::Native.lml_parse_available?
  end

  def native_canon_ready?
    Lutaml::Native.extension_loaded? && Lutaml::Native.canonical_available?
  end

  # Deep comparison of Parsanol trees: capture keys, array shapes and
  # slice content/offset/line/column must all match.
  def assert_tree_equal(expected, actual, path = "root")
    case expected
    when Parsanol::Slice
      expect(actual).to be_a(Parsanol::Slice), "#{path}: #{actual.class}"
      expect(actual.content).to eq(expected.content), "#{path} content"
      expect(actual.offset).to eq(expected.offset), "#{path} offset"
      expect(actual.line_and_column).to eq(expected.line_and_column),
                                         "#{path} line/column"
    when Hash
      expect(actual).to be_a(Hash), "#{path}: #{actual.class}"
      expect(actual.keys).to match_array(expected.keys), "#{path} keys"
      expected.each do |key, value|
        assert_tree_equal(value, actual[key], "#{path}.#{key}")
      end
    when Array
      expect(actual).to be_a(Array), "#{path}: #{actual.class}"
      expect(actual.length).to eq(expected.length), "#{path} length"
      expected.each_with_index do |value, index|
        assert_tree_equal(value, actual[index], "#{path}[#{index}]")
      end
    else
      expect(actual).to eq(expected), "#{path} value"
    end
  end

  def error_signature
    yield
    [:none, nil, nil]
  rescue StandardError => e
    diagnostic = e.respond_to?(:diagnostic) ? e.diagnostic : nil
    fields = if diagnostic
               %i[code severity file line column message].to_h do |name|
                 value = diagnostic.respond_to?(name) ? diagnostic.public_send(name) : nil
                 [name, value]
               end
             end
    [e.class.name, fields, e.message.lines.first.to_s.strip]
  end
end

RSpec.describe "Lutaml::Native LML, grammar-lens and canonical lanes" do
  include NativeLmlSpecSupport

  around do |example|
    lane = Lutaml::Model::Config.native_kv_lane
    strict = Lutaml::Model::Config.native_strict
    begin
      example.run
    ensure
      Lutaml::Model::Config.native_kv_lane = lane
      Lutaml::Model::Config.native_strict = strict
    end
  end

  before do
    Lutaml::Model::Config.native_kv_lane = :auto
    Lutaml::Model::Config.native_strict = false
  end

  describe "capability probes" do
    it "answers boolean probes and gates on the lane setting" do
      expect([true, false].include?(Lutaml::Native.lml_parse_available?))
        .to be(true)
      expect([true, false].include?(Lutaml::Native.grammar_lens_available?))
        .to be(true)
      expect([true, false].include?(Lutaml::Native.canonical_available?))
        .to be(true)
      expect([true, false].include?(Lutaml::Native.constrained_decoding_available?))
        .to be(true)
    end

    it "returns NOT_HANDLED from every gated entry when the lane is :ruby" do
      with_lane(:ruby) do
        expect(
          Lutaml::Native.native_parse_lml("lml \"1.0\"\n"),
        ).to equal(Lutaml::Native::NOT_HANDLED)
        expect(
          Lutaml::Native.native_lens_parse_and_bind(
            grammar_fixture("ini.parg"), "main", NativeLmlSpecSupport::INI_INPUT
          ),
        ).to equal(Lutaml::Native::NOT_HANDLED)
        expect(Lutaml::Native.native_canonical_form("xml", "<r/>"))
          .to equal(Lutaml::Native::NOT_HANDLED)
        expect(Lutaml::Native.native_canonical_digest("xml", "<r/>"))
          .to equal(Lutaml::Native::NOT_HANDLED)
        expect(Lutaml::Native.native_canonical_equivalent?("xml", "<r/>", "<r/>"))
          .to equal(Lutaml::Native::NOT_HANDLED)
      end
    end

    it "selects the bundled LML lanes only when the Parsanol native backend is absent" do
      expect([true, false].include?(Lutaml::Native.parsanol_native_available?))
        .to be(true)
      if Lutaml::Native.parsanol_native_available?
        expect(Lutaml::Native.native_lml_parse_selected?).to be(false)
        expect(Lutaml::Native.native_grammar_lens_selected?).to be(false)
      else
        expect(Lutaml::Native.native_lml_parse_selected?)
          .to be(Lutaml::Native.lml_parse_available?)
        expect(Lutaml::Native.native_grammar_lens_selected?)
          .to be(Lutaml::Native.grammar_lens_available?)
      end
    end

    it "classifies native refusals and never treats FallbackError as one" do
      expect(Lutaml::Native.native_lane_error?(ArgumentError.new("x")))
        .to be(true)
      expect(Lutaml::Native.native_lane_error?(RuntimeError.new("x")))
        .to be(false)
      expect(Lutaml::Native.native_lane_error?(Lutaml::Native::FallbackError.new("x")))
        .to be(false)
    end
  end

  describe "LML parse tree parity" do
    before do
      skip "native LML parser unavailable" unless native_lml_ready?
    end

    it "matches the Parsanol tree (slices and positions) on the RS 3001 corpus" do
      rs3001_sources.each do |name, source|
        reference = Lutaml::Lml::Grammar.artifact.parse(
          Lutaml::Lml::Grammar::ENTRY, source
        )
        native = Lutaml::Lml::NativeParse.tree(source)
        expect(native).not_to be_nil, "#{name}: native lane not used"
        assert_tree_equal(reference, native, name)
      end
    end

    it "matches the Parsanol tree across the profile-interchange corpus" do
      files = Dir.glob(File.join(NativeLmlSpecSupport::PROFILES, "**/*.lml")).select do |path|
        File.file?(path)
      end
      expect(files.length).to be >= 50
      files.each do |path|
        source = File.read(path, encoding: "UTF-8")
        reference = Lutaml::Lml::Grammar.artifact.parse(
          Lutaml::Lml::Grammar::ENTRY, source
        )
        native = Lutaml::Lml::NativeParse.tree(source)
        expect(native).not_to be_nil, File.basename(path)
        assert_tree_equal(reference, native, File.basename(path))
        expect(Lutaml::Lml::Transform.new.apply(native))
          .to eq(Lutaml::Lml::Transform.new.apply(reference)),
              "transform for #{File.basename(path)}"
      end
    end

    it "maps native parse failures to the Ruby ParsingError and Diagnostic" do
      sources = [
        "models M { class { } }",
        "class X {\n/* never closed\n",
        "lml \"1.0\"\nclass Broken {",
      ]
      sources.each do |source|
        native_error = error_signature do
          Lutaml::Native.native_parse_lml(
            source, Lutaml::Lml::Grammar::ARTIFACT_PATH,
            Lutaml::Lml::Grammar::ENTRY
          )
        end
        expect(native_error[0]).to eq("Lutaml::Native::ParseError")
        expect(native_error[2]).to match(%r{parse/LML-00[12]})

        ruby_error = error_signature do
          Lutaml::Lml.parse_document(source, resolve_includes: false)
        end
        expect(ruby_error[0]).to match(/\ALutaml::Lml::/)
        expect(ruby_error[1]).to include(
          code: "parse/LML-001",
        ).or include(code: "parse/LML-002")
      end
    end

    it "keeps the Ruby LML parser on the Parsanol batch lane" do
      # The extension's JSON shape tree is an opt-in capability: the
      # Ruby pipeline keeps the Parsanol batch decoder, whose native
      # engine is already Rust (measured ~6x faster than the JSON wire).
      name, source = rs3001_sources.first
      expect(Lutaml::Lml::Parser.new.parse(source)).to be_a(Hash)
      expect(Lutaml::Lml::NativeParse.tree(source)).not_to be_nil, name
    end
  end

  describe "LML document and profile interchange corpus" do
    it "keeps the positive profile fixtures' canonical and JSON goldens" do
      expectations = profile_expectations
      expectations.fetch("positive").each do |relative|
        source = profile_source(relative)
        document = Lutaml::Lml.parse_document(source, resolve_includes: false)
        canonical = Lutaml::Lml.format(document)
        expect(canonical).to eq(
          File.read(File.join(NativeLmlSpecSupport::PROFILES, "expected_canonical", relative),
                    encoding: "UTF-8"),
        ), "canonical golden for #{relative}"
        expect(document.to_json).to eq(
          File.read(File.join(NativeLmlSpecSupport::PROFILES, "expected_json", "#{relative}.json"),
                    encoding: "UTF-8"),
        ), "JSON golden for #{relative}"
        reparsed = Lutaml::Lml.parse_document(canonical, resolve_includes: false)
        expect(Lutaml::Lml.format(reparsed)).to eq(canonical),
                                                 "fixed point for #{relative}"
      end
    end

    it "preserves unknown profiles and their capabilities losslessly" do
      expectations = profile_expectations
      expectations.fetch("unknown_profiles").each do |relative, expected|
        source = profile_source(relative)
        document = Lutaml::Lml.parse_document(source, resolve_includes: false)
        requirement = "#{expected['profile']}/#{expected['version']}"
        expect(document.requires).to include(requirement)
        canonical = Lutaml::Lml.format(document)
        expect(canonical).to eq(
          File.read(File.join(NativeLmlSpecSupport::PROFILES, "expected_canonical", relative),
                    encoding: "UTF-8"),
        ), "canonical preservation for #{relative}"
        reparsed = Lutaml::Lml.parse_document(canonical, resolve_includes: false)
        expect(Lutaml::Lml.format(reparsed)).to eq(canonical),
                                                 "fixed point for #{relative}"
        expect(Lutaml::Lml.validate_profiles(document).capabilities)
          .not_to be_empty
      end
    end
  end

  describe "grammar-lens parity" do
    before do
      skip "native grammar-lens lane unavailable" unless
        native_lml_ready? && Lutaml::Native.grammar_lens_available?
    end

    it "binds every grammar fixture identically to the Parsanol lane" do
      {
        "ini.parg" => ["main", NativeLmlSpecSupport::INI_INPUT],
        "ports.parg" => ["main", "8080"],
        "pubid_gb.parg" => ["main", "GB/T 1.1-2020"],
      }.each do |file, (entry, input)|
        path = grammar_fixture(file)
        native = with_lane(:auto) do
          Lutaml::Native.native_lens_parse_and_bind(path, entry, input)
        end
        expect(native).not_to equal(Lutaml::Native::NOT_HANDLED)
        ruby = Lutaml::Lml::GrammarLens.load_grammar(path)
          .parse_and_bind(entry, input, mode: :ruby)
        expect(
          Lutaml::Native.native_lens_parse_and_bind(path, entry, input),
        ).to eq(native), file
        # The Parsanol lane's bound map is symbol-keyed; the native wire is
        # JSON-shaped, so the serialized forms are the comparison.
        expect(JSON.generate(native)).to eq(JSON.generate(ruby)), file
      end
    end

    it "round-trips a grammar lens through the native writer" do
      path = grammar_fixture("ini.parg")
      lens = Lutaml::Lml::GrammarLens.bind(
        :spec_native_ini, grammar: path, entry: "main",
                          put: { sections: "[{name}]\n", settings: "{key} = {value}\n" }
      )
      classes = Lutaml::Lml.compile(StringIO.new(
                                      File.read(grammar_fixture("ini.lml"), encoding: "UTF-8"),
                                    ))
      native_doc = with_lane(:auto) do
        classes["IniFile"].from_spec_native_ini(NativeLmlSpecSupport::INI_INPUT)
      end
      ruby_doc = with_lane(:ruby) do
        classes["IniFile"].from_spec_native_ini(NativeLmlSpecSupport::INI_INPUT)
      end
      expect(lens.values(NativeLmlSpecSupport::INI_INPUT)).to eq(
        sections: [{ name: "core" }, { name: "extra" }],
        settings: [{ key: "name", value: "x" }, { key: "debug", value: "true" }],
      )
      native_out = with_lane(:auto) { native_doc.to_spec_native_ini }
      ruby_out = with_lane(:ruby) { ruby_doc.to_spec_native_ini }
      expect(native_out).to eq(ruby_out)
      expect(native_out).to eq("[core]\n[extra]\nname = x\ndebug = true\n")
    end

    it "keeps the Ruby error classes for a missing template and bad input" do
      path = grammar_fixture("ini.parg")
      lens = Lutaml::Lml::GrammarLens.bind(
        :spec_native_error, grammar: path, entry: "main",
                            put: { sections: "[{name}]\n" }
      )
      orphan = Struct.new(:to_hash).new(
        { "sections" => [{ "name" => "core" }], "orphan" => "x" },
      )
      native_error = error_signature do
        with_lane(:auto) { lens.write(orphan) }
      end
      ruby_error = error_signature do
        with_lane(:ruby) { lens.write(orphan) }
      end
      expect(native_error).to eq(ruby_error)
      expect(native_error[0]).to eq("Lutaml::Lml::GrammarLens::MissingTemplateError")

      bad_native = error_signature do
        with_lane(:auto) { lens.values("[unclosed") }
      end
      bad_ruby = error_signature do
        with_lane(:ruby) { lens.values("[unclosed") }
      end
      expect(bad_native).to eq(bad_ruby)
    end

    it "keeps inline PARG source grammars on the reference lane" do
      source = File.read(grammar_fixture("ini.parg"), encoding: "UTF-8")
      lens = Lutaml::Lml::GrammarLens.bind(
        :spec_native_inline, grammar: source, entry: "main"
      )
      expect(lens.values(NativeLmlSpecSupport::INI_INPUT)).to eq(
        sections: [{ name: "core" }, { name: "extra" }],
        settings: [{ key: "name", value: "x" }, { key: "debug", value: "true" }],
      )
    end
  end

  describe "canonical lane parity" do
    before do
      skip "native canon lane unavailable" unless native_canon_ready?
    end

    it "matches Canon::Digest XML canonical form and digest on the corpus" do
      xmls = Dir.glob(File.join(NativeLmlSpecSupport::ROOT, "spec/**/*.xml"))
        .select { |path| File.file?(path) && File.size(path) < 200_000 }
        .first(12)
      expect(xmls).not_to be_empty
      checked = 0
      xmls.each do |path|
        xml = File.read(path, encoding: "UTF-8")
        reference = begin
          Canon::Digest.canonical_form(xml, :xml)
        rescue StandardError
          next
        end
        expect(Lutaml::Native.native_canonical_form("xml", xml))
          .to eq(reference), File.basename(path)
        expect(Lutaml::Native.native_canonical_digest("xml", xml))
          .to eq(Digest::SHA256.hexdigest(reference)), File.basename(path)
        checked += 1
      end
      expect(checked).to be >= 5
    end

    it "matches the Canon equivalence oracle across XML profiles" do
      cases = [
        ["<r b=\"2\" a=\"1\"><e/></r>", "<r a=\"1\" b=\"2\"><e></e></r>"],
        ["<r><a>1</a><b>2</b></r>", "<r><b>2</b><a>1</a></r>"],
        ["<r><!-- c --><a/></r>", "<r><a/></r>"],
        ["<r a=\"1\"><a/></r>", "<r a=\"1\"><a/></r>"],
        ["<r a=\"1\"><a/></r>", "<r a=\"2\"><a/></r>"],
      ]
      profiles = %w[strict rendered spec_friendly content_only]
      cases.each_with_index do |(first, second), index|
        profiles.each do |profile|
          reference = Canon::Comparison.equivalent?(
            first, second, format: :xml, profile: profile.to_sym
          )
          native = Lutaml::Native.native_canonical_equivalent?(
            "xml", first, second, profile
          )
          expect(native).to be(reference), "case #{index} #{profile}"
        end
      end
      diff = Lutaml::Native.native_canonical_diff(
        "json", '{"a":1}', '{"a":2}'
      )
      expect(diff).to be_a(Lutaml::Native::CanonicalDiff)
      expect(diff.equivalent?).to be(false)
      expect(diff.differences).not_to be_empty
    end

    it "keeps RFC 8785 canonicalization on the Ruby reference lane" do
      # The bundled canon-rs JCS entry is not faster than the Ruby Canon
      # serializer on measured contract trees (about 0.15 ms versus
      # 0.15 ms for 3.6 KB, 1.01 ms versus 0.97 ms for 50 KB), and its
      # pinned 0.1.2 release rounds exact float ties upward
      # (lutaml/lutaml-rs#233). Contract identities stay on Canon::Json::JCS.
      expect(Lutaml::Contract::Canonical.json({ "b" => 1, "a" => 2 }))
        .to eq('{"a":2,"b":1}')
      expect(
        Lutaml::Contract::Canonical.json({ "v" => 999_999_999_999_998.2 }),
      ).to eq('{"v":999999999999998.2}')
      # Tripwire: canon-rs 0.1.2 (pinned by lutaml-rs 0.1.11) rounds the
      # exact tie upward; the reference lanes must not inherit that byte.
      expect(
        Lutaml::Native.native_canonical_form(
          "json", '{"v":999999999999998.2}'
        ),
      ).to eq('{"v":999999999999998.3}')
    end

    it "preserves Contract::Canonical error classes for invalid input" do
      for_bad = error_signature do
        with_lane(:auto) { Lutaml::Contract::Canonical.json({ "v" => Float::NAN }) }
      end
      expect(for_bad[0]).to eq("Lutaml::Contract::Error")
      expect(for_bad[2]).to include("not canonical JSON")
    end
  end
end
