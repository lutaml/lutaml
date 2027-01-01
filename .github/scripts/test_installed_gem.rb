# frozen_string_literal: true

# Smoke test for the INSTALLED lutaml gem (parsanol-ruby
# pattern, lutaml#833): runs against the gem's own load paths —
# never the repo — and exercises the boot surface a packaging
# regression would break: every format round-trip.

expected_version = ENV.fetch("EXPECTED_LUTAML_VERSION", nil)
spec =
  if expected_version
    Gem::Specification.find_by_name("lutaml", "= #{expected_version}")
  else
    Gem::Specification.find_by_name("lutaml")
  end
gem_root = spec.full_gem_path
raise "installed lutaml gem not found" unless gem_root

$LOAD_PATH.unshift(File.join(gem_root, "lib"))
require "lutaml/model"

if expected_version && expected_version != Lutaml::Model::VERSION
  raise "installed lutaml version #{Lutaml::Model::VERSION}, expected #{expected_version}"
end

unless Lutaml::Native.extension_loaded?
  raise "native extension not bundled/loaded from the installed lutaml gem"
end

unless Lutaml::Native.capability?(:kv_fused)
  raise "bundled native extension is missing kv_fused capability"
end

# The shipped build enables the grammar and canon features
# (lutaml/lutaml#2139): the LML, grammar-lens and canonical lanes must be
# compiled into the installed extension.
%i[lml_parse grammar_lens constrained_decoding canonical_equivalence].each do |atom|
  unless Lutaml::Native.capability?(atom)
    raise "bundled native extension is missing #{atom} capability"
  end
end

native_canonical = Lutaml::Native.canonical_form("xml", '<r b="2" a="1"/>')
unless native_canonical == '<r a="1" b="2"></r>'
  raise "native canonical_form(xml) returned #{native_canonical.inspect}"
end

lml_artifact = File.join(gem_root, "lib/lutaml/lml/grammar/lml.artifact.json")
lml_tree = Lutaml::Native.parse_lml(
  "lml \"1.0\"\nclass Smoke { attribute name, String }\n",
  lml_artifact,
  "diagram",
)
raise "native parse_lml did not return a tree" unless lml_tree.is_a?(Hash)

lens_artifact = File.join(gem_root, "ext/lutaml_rs_native/fixtures/grammar/ini.parg")
lens_bound = Lutaml::Native.lens_parse_and_bind(lens_artifact, "main", "[core]\nname = x\n")
unless lens_bound.is_a?(Hash) && lens_bound["sections"].is_a?(Array)
  raise "native grammar lens returned #{lens_bound.inspect}"
end

class Smoke < Lutaml::Model::Serializable
  attribute :name, :string
  attribute :count, :integer
  attribute :tags, :string, collection: true

  xml do
    root "smoke"
    map_attribute "name", to: :name
    map_element "count", to: :count
    map_element "tag", to: :tags
  end
end

require "tempfile"
model = Smoke.new(name: "smoke", count: 3, tags: %w[a b])

round_trips = {
  xml: -> { Smoke.from_xml(model.to_xml) },
  json: -> { Smoke.from_json(model.to_json) },
  yaml: -> { Smoke.from_yaml(model.to_yaml) },
  toml: -> { Smoke.from_toml(model.to_toml) },
  hash: -> { Smoke.from_hash(model.to_hash) },
}
round_trips.each do |format, parse|
  round = parse.call
  raise "#{format}: name lost" if round.name != "smoke"
  raise "#{format}: count lost" if round.count != 3
  raise "#{format}: tags lost" if Array(round.tags).sort != %w[a b]
end

puts "installed-gem smoke OK (#{gem_root}, " \
     "lutaml #{Lutaml::Model::VERSION}, native #{Lutaml::Native.extension_version}, " \
     "#{round_trips.keys.join('/')})"
