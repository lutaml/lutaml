# frozen_string_literal: true

require "spec_helper"
require "lutaml/lml"
require "json"
require "json_schemer"

# LML profile interchange (lutaml/lutaml#2111, LutaML Profile 1):
# canonical LML carries language-profile data (primmel, selagraph) as
# standard LML constructs; unknown/foreign profiles survive parse -> dump
# -> parse losslessly; malformed manifests and conflicting versions
# produce structured diagnostics with the normative LML-PROF-* codes;
# capabilities are declared and queryable.
RSpec.describe "LML profile interchange" do
  let(:profiles_dir) { File.expand_path("../../fixtures/profiles", __dir__) }
  let(:expectations) { JSON.parse(File.read(File.join(profiles_dir, "expectations.json"))) }
  let(:manifest_schema) do
    JSON.parse(File.read(File.expand_path("../../../../schemas/lml/lml-profile-manifest-1.0.0.schema.json", __dir__)))
  end

  def fixture_path(relative)
    File.join(profiles_dir, relative)
  end

  def parse_fixture(relative)
    Lutaml::Lml.parse_document(File.read(fixture_path(relative)),
                               resolve_includes: false)
  end

  def resolution_for(relative, registry: nil)
    Lutaml::Lml.validate_profiles(parse_fixture(relative), registry: registry)
  end

  describe "conformance corpus" do
    it "pins the four LutaML Profile 1 conformance classes with fixtures" do
      classes = expectations.fetch("conformance_classes")
      expect(classes.keys).to contain_exactly(
        "core_lml", "own_profile", "foreign_profile_preservation",
        "capability_declaration"
      )
      classes.each_value { |patterns| expect(patterns).not_to be_empty }
      classes.each do |name, patterns|
        patterns.each do |pattern|
          path = File.expand_path(pattern, profiles_dir)
          expect(Dir.glob(path)).not_to be_empty, "class #{name} pattern #{pattern}"
        end
      end
      expect(expectations.fetch("contract")).to include("LutaML Profile 1")
    end

    it "round-trips every core LML fixture through canonical and JSON forms" do
      paths = Dir.glob(File.expand_path("../rs3001/*.lml", profiles_dir))
      expect(paths.length).to be >= 26
      paths.each do |path|
        source = File.read(path)
        document = Lutaml::Lml.parse_document(source)
        canonical = Lutaml::Lml.format(document)
        expect(Lutaml::Lml.format(Lutaml::Lml.parse_document(canonical)))
          .to eq(canonical), "canonical fixed point for #{File.basename(path)}"
        json = document.to_json
        reloaded = Lutaml::Lml::Document.from_json(json)
        expect(Lutaml::Lml.format(reloaded)).to eq(canonical),
                                               "JSON transfer fixed point for #{File.basename(path)}"
      end
    end

    it "keeps the positive fixtures' canonical and JSON goldens in sync" do
      expectations.fetch("positive").each do |relative|
        source = File.read(fixture_path(relative))
        document = Lutaml::Lml.parse_document(source, resolve_includes: false)
        canonical = Lutaml::Lml.format(document)

        expect(canonical).to eq(File.read(fixture_path("expected_canonical/#{relative}"))),
                             "canonical golden for #{relative}"
        expect(document.to_json)
          .to eq(File.read(fixture_path("expected_json/#{relative}.json"))),
               "JSON golden for #{relative}"

        # Load -> dump -> load fixed points.
        reparsed = Lutaml::Lml.parse_document(canonical, resolve_includes: false)
        expect(Lutaml::Lml.format(reparsed)).to eq(canonical),
                                                 "canonical fixed point for #{relative}"
        reloaded = Lutaml::Lml::Document.from_json(document.to_json)
        expect(Lutaml::Lml.format(reloaded)).to eq(canonical),
                                                "JSON round-trip for #{relative}"
      end
    end
  end

  describe "profile manifests" do
    it "parses and validates every manifest fixture against the contract" do
      schemer = JSONSchemer.schema(manifest_schema)
      expectations.fetch("manifests").each do |relative|
        profile = Lutaml::Lml.load_profile_manifest(fixture_path(relative))
        expect(profile).to be_a(Lutaml::Lml::Profile)
        expect(profile.name).to match(/\A[a-z][a-z0-9-]*\z/)
        expect(profile.version).to match(/\A[0-9]+(?:\.[0-9]+)+\z/)
        expect(profile.constructs).not_to be_empty
        expect(profile.constructs).to eq(profile.constructs.sort)
        expect(profile.constructs.uniq).to eq(profile.constructs)
        errors = schemer.validate(profile.to_hash).to_a
        expect(errors).to be_empty, "#{relative}: #{errors.inspect}"
      end
    end

    it "ships the reserved primmel and selagraph manifests" do
      registry = Lutaml::Lml::ProfileRegistry.builtin
      expect(registry.profile_names).to contain_exactly("primmel", "selagraph")

      primmel = registry.resolve("primmel", "1.0")
      expect(primmel.name).to eq("primmel")
      expect(primmel.namespace).to eq("primmel")
      expect(primmel.uri).to eq("urn:primmel:vocab:")
      expect(primmel.evaluator).to eq("primmel-runtime")
      expect(primmel.constructs).to eq(["primmel::Check", "primmel::Requirement"])

      selagraph = registry.resolve("selagraph", "1.0")
      expect(selagraph.namespace).to eq("selm")
      expect(selagraph.uri).to eq("https://www.selagraph.org/ns/selm#")
      expect(selagraph.evaluator).to eq("selagraph-engine")
      expect(selagraph.constructs).to eq(["selm::Document", "selm::Section"])

      # The base built-in manifests must be the normative fixtures.
      expect(Lutaml::Lml.format(Lutaml::Lml.parse_document(File.read(fixture_path("primmel/profile.lml")), resolve_includes: false)))
        .to eq(Lutaml::Lml.format(Lutaml::Lml.parse_document(File.read(File.expand_path("../../../../lib/lutaml/lml/profiles/primmel.lml", __dir__)), resolve_includes: false)))
      expect(Lutaml::Lml.format(Lutaml::Lml.parse_document(File.read(fixture_path("selm/profile.lml")), resolve_includes: false)))
        .to eq(Lutaml::Lml.format(Lutaml::Lml.parse_document(File.read(File.expand_path("../../../../lib/lutaml/lml/profiles/selagraph.lml", __dir__)), resolve_includes: false)))

      declaration = registry.capability_declaration
      expect(declaration["profiles"].map { |entry| entry["name"] })
        .to contain_exactly("primmel", "selagraph")
      expect(declaration["evaluators"])
        .to contain_exactly("primmel-runtime", "selagraph-engine")
    end

    it "rejects malformed manifests with structured diagnostics" do
      path = fixture_path("negative/malformed-manifest-missing-field.lml")
      expect { Lutaml::Lml.load_profile_manifest(path) }
        .to raise_error(Lutaml::Lml::Profile::Error) { |error|
          expect(error.diagnostic).to be_a(Lutaml::Lml::Diagnostic)
          expect(error.diagnostic.code).to eq("LML-PROF-MANIFEST-INVALID")
          expect(error.diagnostic.severity).to eq("error")
          expect(error.diagnostic.operation).to eq("validate")
          expect(error.diagnostic.message).to include("uri")
        }

      resolution = resolution_for("negative/malformed-manifest-missing-field.lml")
      expect(resolution).not_to be_valid
      expect(resolution.errors.map(&:code)).to include("LML-PROF-MANIFEST-INVALID")
      diagnostic = resolution.errors.first
      expect(diagnostic.profile_fields).to include(
        "code" => "LML-PROF-MANIFEST-INVALID",
        "severity" => "error",
        "operation" => "validate",
      )
      expect(diagnostic.line).not_to be_nil
    end

    it "rejects a manifest whose reserved namespace URI differs" do
      doc = parse_fixture("negative/malformed-manifest-reserved-uri.lml")
      expect { Lutaml::Lml.load_profile_manifest(doc) }
        .to raise_error(Lutaml::Lml::Profile::Error) { |error|
          expect(error.diagnostic.code).to eq("LML-PROF-CONFLICT")
          expect(error.diagnostic.message).to include("urn:primmel:vocab:")
        }
    end

    it "rejects unknown constructs and unsorted construct lists" do
      unknown = resolution_for("negative/malformed-manifest-construct-unknown.lml")
      expect(unknown.errors.map(&:code)).to eq(["LML-PROF-CONSTRUCT-UNKNOWN"])

      unsorted = resolution_for("negative/malformed-manifest-unsorted-constructs.lml")
      expect(unsorted.errors.map(&:code)).to eq(["LML-PROF-MANIFEST-INVALID"])
    end

    it "rejects duplicate and conflicting profile versions" do
      expect(resolution_for("negative/conflicting-profile-versions.lml").errors.map(&:code).uniq)
        .to eq(["LML-PROF-CONFLICT"])
      expect(resolution_for("negative/duplicate-profile-requirement.lml").errors.map(&:code).uniq)
        .to eq(["LML-PROF-CONFLICT"])

      registry = Lutaml::Lml::ProfileRegistry.builtin
      expect do
        registry.register(Lutaml::Lml::Profile.coerce(
                            { "name" => "acme", "version" => "2.0", "namespace" => "acme",
                              "uri" => "urn:acme:vocab:", "constructs" => ["acme::Widget"] },
                          ))
      end.not_to raise_error
      expect(registry.resolve("acme", "2.0").version).to eq("2.0")
      expect do
        registry.register(Lutaml::Lml::Profile.coerce(
                            { "name" => "acme", "version" => "2.0", "namespace" => "acme",
                              "uri" => "urn:acme:vocab:", "constructs" => ["acme::Widget"] },
                          ))
      end.to raise_error(Lutaml::Lml::Profile::Error, /already registered/)
      expect do
        registry.register(Lutaml::Lml::Profile.coerce(
                            { "name" => "acme", "version" => "3.0", "namespace" => "acme",
                              "uri" => "urn:other:acme:", "constructs" => ["acme::Widget"] },
                          ))
      end.to raise_error(Lutaml::Lml::Profile::Error, /conflict/)
    end
  end

  describe "negative profile fixtures" do
    it "reports the expected structured diagnostics" do
      expectations.fetch("negative").each do |relative, expected|
        resolution = resolution_for(relative)
        actual = resolution.diagnostics.map(&:code).uniq.sort
        expect(actual).to eq(expected.fetch("resolver_codes").uniq.sort),
                           "#{relative}: #{resolution.diagnostics.map(&:to_s).inspect}"
        expect(resolution.valid?).to eq(expected.fetch("resolver_valid")),
                                        "#{relative} validity"
        resolution.diagnostics.each do |diagnostic|
          expect(diagnostic.operation).to match(/\A(validate|parse|canonicalize|execute)\z/)
          expect(diagnostic.severity).to match(/\A(warning|error)\z/)
        end

        next unless expected.key?("manifest_codes")

        expect do
          Lutaml::Lml.load_profile_manifest(parse_fixture(relative))
        end.to raise_error(Lutaml::Lml::Profile::Error) { |error|
          expect(error.diagnostic.code).to eq(expected.fetch("manifest_codes").first),
                                           "#{relative} manifest diagnostic"
        }
      end
    end

    it "rejects a namespace declaration whose URI disagrees with the manifest" do
      resolution = resolution_for("negative/namespace-uri-mismatch.lml")
      expect(resolution.errors.map(&:code).uniq).to eq(["LML-PROF-CONFLICT"])
      expect(resolution.errors.first.message).to include("urn:primmel:vocab:")
    end

    it "reports an unknown version as an unknown profile" do
      resolution = resolution_for("negative/unknown-version.lml")
      expect(resolution).to be_valid
      expect(resolution.warnings.map(&:code).uniq).to eq(["LML-PROF-UNKNOWN-PROFILE"])
      expect(resolution.capabilities.first).to include(
        "name" => "primmel", "version" => "9.9", "available" => false,
      )

      execution = Lutaml::Lml.execute_profiles(parse_fixture("negative/unknown-version.lml"))
      expect(execution.errors.map(&:code)).to eq(["LML-PROF-UNKNOWN-PROFILE"])
    end

    it "refuses malformed profile requirements" do
      resolution = resolution_for("negative/invalid-profile-requirement.lml")
      expect(resolution.errors.map(&:code)).to eq(["LML-PROF-UNKNOWN-PROFILE"])
    end
  end

  describe "own-profile documents" do
    it "declares the namespace and exact requirement and resolves capabilities" do
      resolution = resolution_for("primmel/document.lml")
      expect(resolution).to be_valid
      expect(resolution.diagnostics).to be_empty
      expect(resolution.requirements.map(&:to_s)).to eq(["primmel/1.0"])
      expect(resolution.profiles.map(&:name)).to eq(["primmel"])
      expect(resolution.capabilities.first["available"]).to be(true)
      expect(resolution.capabilities.first["constructs"]).to include(
        "primmel::Requirement", "primmel::Check"
      )
    end

    it "resolves the selagraph profile through the selm namespace" do
      resolution = resolution_for("selm/document.lml")
      expect(resolution).to be_valid
      expect(resolution.diagnostics).to be_empty
      expect(resolution.requirements.map(&:to_s)).to eq(["selagraph/1.0"])
      expect(resolution.profiles.map(&:name)).to eq(["selagraph"])
      expect(resolution.profiles.first.namespace).to eq("selm")
      expect(resolution.capabilities.first["uri"])
        .to eq("https://www.selagraph.org/ns/selm#")
    end

    it "resolves a mixed-profile document and declares both capabilities" do
      resolution = resolution_for("mixed/document.lml")
      expect(resolution).to be_valid
      expect(resolution.requirements.map(&:to_s))
        .to eq(["primmel/1.0", "selagraph/1.0"])
      expect(resolution.capabilities.map { |entry| entry["name"] })
        .to contain_exactly("primmel", "selagraph")
    end

    it "preserves profile constructs, references and namespaces in the AST and canonical form" do
      doc = parse_fixture("primmel/document.lml")
      expect(doc.requires).to eq(["primmel/1.0"])
      expect(doc.namespaces.map { |ns| [ns.name, ns.uri, ns.prefix] })
        .to eq([["PrimmelNamespace", "urn:primmel:vocab:", "primmel"]])
      instances = doc.instances.instances
      expect(instances.map(&:type)).to eq(["primmel::Requirement", "primmel::Check"])
      check = instances.last
      expect(check.attributes.map(&:name)).to include("id", "expression", "posture")
      canonical = Lutaml::Lml.format(doc)
      expect(canonical).to include("require \"primmel/1.0\"")
      expect(canonical).to include("namespace PrimmelNamespace")
      expect(canonical).to include("instance \"REQ_001\" primmel::Requirement")
      expect(canonical).to include("ref:(PrimmelRequirements.CHK_001)")
    end

    it "refuses execution of a known profile with an unknown evaluator unless delegated" do
      execution = Lutaml::Lml.execute_profiles(parse_fixture("primmel/document.lml"))
      expect(execution).not_to be_valid
      diagnostic = execution.errors.first
      expect(diagnostic.code).to eq("LML-PROF-UNKNOWN-EVALUATOR")
      expect(diagnostic.profile_fields).to include(
        "code" => "LML-PROF-UNKNOWN-EVALUATOR",
        "severity" => "error",
        "operation" => "execute",
        "profile" => "primmel",
        "version" => "1.0",
        "namespace" => "primmel",
        "uri" => "urn:primmel:vocab:",
        "delegation" => "primmel-runtime",
      )
      delegated = Lutaml::Lml.execute_profiles(
        parse_fixture("primmel/document.lml"),
        delegated_evaluators: ["primmel-runtime"],
      )
      expect(delegated).to be_valid
    end
  end

  describe "unknown and foreign profiles" do
    it "parses, preserves and canonically re-emits unknown profiles losslessly" do
      expectations.fetch("unknown_profiles").each do |relative, expected|
        document = parse_fixture(relative)
        requirement = "#{expected['profile']}/#{expected['version']}"
        expect(document.requires).to include(requirement)

        canonical = Lutaml::Lml.format(document)
        reparsed = Lutaml::Lml.parse_document(canonical, resolve_includes: false)
        expect(Lutaml::Lml.format(reparsed)).to eq(canonical),
                                                 "canonical fixed point for #{relative}"
        expect(Lutaml::Lml.format(Lutaml::Lml::Document.from_json(document.to_json)))
          .to eq(canonical), "JSON preservation for #{relative}"
        expect(canonical).to eq(File.read(fixture_path("expected_canonical/#{relative}"))),
                             "canonical golden for #{relative}"
      end
    end

    it "preserves foreign classes, instances, attributes, references and comments" do
      doc = parse_fixture("unknown-rich.lml")
      expect(doc.namespaces.map { |ns| [ns.name, ns.uri, ns.prefix] })
        .to eq([["AcmeNamespace", "urn:acme:vocab:", "acme"]])
      expect(doc.classes.map(&:name)).to include("acme::Widget")
      instance = doc.instance
      expect(instance.type).to eq("acme::Widget")
      expect(instance.attributes.map(&:name)).to include(
        "name", "label", "origin", "related", "meta", "Comment"
      )
      related = instance.attributes.find { |attribute| attribute.name == "related" }
      expect(related.reference.path).to eq("Widgets.w0")
      canonical = Lutaml::Lml.format(doc)
      expect(canonical).to include("class acme::Widget")
      expect(canonical).to include("# the first widget")
      expect(canonical).to include("ref:(Widgets.w0)")
    end

    it "reports an unknown profile as a preservation warning, not a failure" do
      resolution = resolution_for("unknown/document.lml")
      expect(resolution).to be_valid
      warning = resolution.warnings.first
      expect(warning.code).to eq("LML-PROF-UNKNOWN-PROFILE")
      expect(warning.profile_fields).to include(
        "code" => "LML-PROF-UNKNOWN-PROFILE",
        "severity" => "warning",
        "operation" => "validate",
        "profile" => "acme",
        "version" => "2.0",
        "namespace" => "acme",
        "uri" => "urn:acme:vocab:",
      )
      expect(resolution.unknown.map(&:to_s)).to eq(["acme/2.0"])
      expect(resolution.capabilities.first).to include(
        "name" => "acme", "version" => "2.0", "namespace" => "acme",
        "uri" => "urn:acme:vocab:", "available" => false, "required" => true
      )
    end

    it "refuses execution of a foreign profile with the contract diagnostic" do
      expected = JSON.parse(File.read(fixture_path(expectations.fetch("execution_diagnostic_fixture"))))
      execution = Lutaml::Lml.execute_profiles(
        parse_fixture(expectations.fetch("unknown_document")),
      )
      expect(execution).not_to be_valid
      expect(execution.errors.length).to eq(1)
      expect(execution.errors.first.profile_fields).to eq(expected)
    end

    it "declares capability data from an inline foreign manifest" do
      resolution = resolution_for("foreign-manifest.lml")
      expect(resolution).to be_valid
      expect(resolution.warnings.map(&:code)).to eq(["LML-PROF-UNKNOWN-PROFILE"])
      expect(resolution.capabilities.first).to include(
        "name" => "acme", "version" => "2.0", "namespace" => "acme",
        "uri" => "urn:acme:vocab:", "evaluator" => "acme-runtime",
        "constructs" => ["acme::Widget"], "available" => false,
        "required" => true, "declared" => true
      )
    end

    it "becomes an available capability once the foreign manifest is registered" do
      registry = Lutaml::Lml::ProfileRegistry.builtin
      profile = Lutaml::Lml.load_profile_manifest(fixture_path("foreign-manifest.lml"))
      registry.register(profile)

      resolution = Lutaml::Lml.validate_profiles(parse_fixture("unknown/document.lml"),
                                                 registry: registry)
      expect(resolution).to be_valid
      expect(resolution.diagnostics).to be_empty
      expect(resolution.profiles.map(&:name)).to eq(["acme"])
      expect(resolution.capabilities.first).to include(
        "name" => "acme", "version" => "2.0", "available" => true,
      )
    end
  end

  describe "capability declaration API" do
    it "queries registered capabilities and document capabilities" do
      registry = Lutaml::Lml::ProfileRegistry.builtin
      caps = registry.capabilities
      expect(caps.map { |entry| entry["name"] }).to contain_exactly("primmel", "selagraph")
      caps.each do |entry|
        expect(entry["available"]).to be(true)
        expect(entry["namespace"]).not_to be_empty
        expect(entry["uri"]).not_to be_empty
        expect(entry["constructs"]).to all(be_a(String))
        expect(entry["evaluator"]).not_to be_empty
      end

      declaration = registry.capability_declaration
      expect(declaration["evaluators"]).to contain_exactly("primmel-runtime", "selagraph-engine")

      document = parse_fixture("mixed/document.lml")
      document_caps = Lutaml::Lml.profile_capabilities(document, registry: registry)
      expect(document_caps.map { |entry| entry["name"] }).to contain_exactly("primmel", "selagraph")
      expect(document_caps).to all(include("required" => true, "available" => true))
    end

    it "exposes profile requirement parsing on the module API" do
      requirements = Lutaml::Lml.profile_requirements(
        File.read(fixture_path("mixed/document.lml")),
      )
      expect(requirements.map(&:to_s)).to eq(["primmel/1.0", "selagraph/1.0"])
    end

    it "registers a profile in the context registry" do
      Lutaml::Lml.reset_profile_registry!
      expect(Lutaml::Lml.profile_capabilities.map { |entry| entry["name"] })
        .to contain_exactly("primmel", "selagraph")

      profile = Lutaml::Lml.load_profile_manifest(fixture_path("foreign-manifest.lml"))
      Lutaml::Lml.register_profile(profile)
      expect(Lutaml::Lml.profile_capabilities.map { |entry| entry["name"] })
        .to include("acme")
      expect(Lutaml::Lml.profile_capability_declaration["evaluators"])
        .to include("acme-runtime")
    ensure
      Lutaml::Lml.reset_profile_registry!
    end
  end
end
