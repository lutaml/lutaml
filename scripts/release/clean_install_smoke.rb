#!/usr/bin/env ruby
# frozen_string_literal: true

# Clean-install smoke for a freshly installed lutaml gem (lutaml/lutaml#2106).
#
# Runs against the installed gem only: no repository lib on the load path,
# no bundler. Exercises the boot surface a release-train gate must prove:
# model round-trips, LML document/bundle/plan IR export and materialization,
# and the installed version. Invoked by scripts/release/install_smoke.sh and by
# the post-publish clean-install step in .github/workflows/release.yml.

require "json"
require "lutaml/model"
require "lutaml/model/lml"
require "lutaml/model/lml/plan_ir"

module CleanInstallSmoke
  class Entry < Lutaml::Model::Serializable
    attribute :name, :string
    attribute :count, :integer
    attribute :tags, :string, collection: true

    xml do
      element "entry"
      map_attribute "name", to: :name
      map_element "count", to: :count
      map_element "tag", to: :tags
    end

    json do
      map "name", to: :name
      map "count", to: :count
      map "tags", to: :tags
    end
  end
end

checks = []
check = lambda do |condition, message|
  raise "clean-install smoke FAIL: #{message}" unless condition

  checks << message
end

expected_version = ENV.fetch("EXPECTED_LUTAML_VERSION", nil)
if expected_version && expected_version != Lutaml::Model::VERSION
  raise "clean-install smoke FAIL: installed lutaml #{Lutaml::Model::VERSION}, expected #{expected_version}"
end
check.call(!Lutaml::Model::VERSION.empty?, "lutaml version present")

model = CleanInstallSmoke::Entry.new(name: "entry", count: 3, tags: %w[a b])
round_trips = {
  xml: -> { CleanInstallSmoke::Entry.from_xml(model.to_xml) },
  json: -> { CleanInstallSmoke::Entry.from_json(model.to_json) },
  yaml: -> { CleanInstallSmoke::Entry.from_yaml(model.to_yaml) },
  hash: -> { CleanInstallSmoke::Entry.from_hash(model.to_hash) },
}
round_trips.each do |format, parse|
  round = parse.call
  check.call(round.name == "entry", "#{format} round-trip keeps name")
  check.call(round.count == 3, "#{format} round-trip keeps count")
  check.call(Array(round.tags).sort == %w[a b], "#{format} round-trip keeps tags")
end

bundle = Lutaml::Model::Lml.export_bundle([CleanInstallSmoke::Entry])
bundle_json = bundle.to_json
check.call(bundle_json.include?("lml_bundle"), "LML bundle exports")

imported = Lutaml::Model::Lml.import_bundle(bundle_json, namespace: Module.new)
imported_class = imported.fetch("CleanInstallSmoke::Entry@default")
imported_instance = imported_class.new(name: "imported", count: 7, tags: ["x"])
check.call(JSON.parse(imported_instance.to_json).fetch("count") == 7,
           "imported bundle model serializes")

verified_bundle = Lutaml::Model::Lml.verify_materialization(bundle_json)
check.call(verified_bundle.checksum == bundle.checksum, "bundle materialization round-trips")

plan = Lutaml::Model::Lml.export_plan([CleanInstallSmoke::Entry])
loaded_plan = Lutaml::Model::Lml::PlanIR.load(plan.to_json)
check.call(loaded_plan.plan_version == Lutaml::Model::Lml::PlanIR::VERSION, "plan IR version stamp loads")
check.call(loaded_plan.bundle.checksum == bundle.checksum, "plan IR keeps the bundle checksum")

plan_classes = Lutaml::Model::Lml.import_plan(plan.to_json, namespace: Module.new)
plan_instance = plan_classes.fetch("CleanInstallSmoke::Entry@default").new(name: "plan", count: 9, tags: [])
check.call(JSON.parse(plan_instance.to_json).fetch("name") == "plan", "imported plan IR model serializes")

portable = Lutaml::Model::Lml.portable_json(model)
check.call(JSON.parse(portable).fetch("count") == "3", "portable-exact-json-v1 encodes integers as strings")

native = Lutaml::Native.extension_loaded? ? Lutaml::Native.extension_version : nil

if Lutaml::Native.extension_loaded?
  capabilities = Lutaml::Native.native_capabilities
  %i[lml_parse grammar_lens constrained_decoding canonical_equivalence].each do |atom|
    check.call(capabilities.include?(atom), "native extension advertises #{atom}")
  end
  check.call(
    Lutaml::Native.canonical_form("xml", '<r b="2" a="1"/>') == '<r a="1" b="2"></r>',
    "native canonical_form(xml) canonicalizes",
  )
  require "lutaml/lml"
  tree = Lutaml::Native.parse_lml(
    "lml \"1.0\"\nclass Smoke { attribute name, String }\n",
    Lutaml::Lml::Grammar::ARTIFACT_PATH,
    Lutaml::Lml::Grammar::ENTRY,
  )
  check.call(tree.is_a?(Hash), "native parse_lml returns the shape tree")
end
puts JSON.generate(
  runtime: "ruby",
  version: Lutaml::Model::VERSION,
  native_extension: native,
  checks: checks.length,
  status: "PASS",
)
