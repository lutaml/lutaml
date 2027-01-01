# frozen_string_literal: true

# Deterministic fixtures for the format comparison suite and the phase
# profiler. Every byte is derived from the fixed scale table below: no
# randomness, no clock, no absolute paths. The generator emits the same
# repository tree in JSON, YAML, TOML, XML, and a Ruby Hash, plus a Turtle
# concept document whose label count scales with the tier.

require "digest"
require "fileutils"
require "json"
require_relative "../models/kv_models"

module CompetitiveBench
  module FormatFixtures
    # attribute counts: schemas * entities * attributes.
    SCALES = {
      "small" => { "schemas" => 4, "entities" => 6, "attributes" => 4, "labels" => 10 },
      "medium" => { "schemas" => 12, "entities" => 8, "attributes" => 5, "labels" => 200 },
      "large" => { "schemas" => 32, "entities" => 12, "attributes" => 6, "labels" => 2_000 },
    }.freeze

    KV_FORMATS = %w[json yaml toml xml hash].freeze
    RDF_FORMATS = %w[turtle].freeze

    module_function

    # Canonical repository hash for a scale tier. Keys are wire names; the
    # same shape a JSON document decodes to.
    def repository_data(scale)
      spec = SCALES.fetch(scale)
      {
        "schemas" => Array.new(spec["schemas"]) do |schema_index|
          {
            "name" => format("Schema_%02d", schema_index),
            "version" => format("1.0.%d", schema_index),
            "entities" => Array.new(spec["entities"]) do |entity_index|
              entity = {
                "name" => format("Entity_%02d_%02d", schema_index, entity_index),
                "attributes" => Array.new(spec["attributes"]) do |attr_index|
                  { "name" => format("attr_%02d_%02d_%02d",
                                     schema_index, entity_index, attr_index) }
                end,
              }
              if entity_index.even?
                entity["whereRules"] = [
                  { "label" => format("wr_%02d_%02d", schema_index, entity_index) },
                ]
              end
              entity
            end,
          }
        end,
      }
    end

    def repository_facts(data)
      schemas = data.fetch("schemas")
      entities = schemas.flat_map { |schema| schema.fetch("entities") }
      attributes = entities.flat_map { |entity| entity.fetch("attributes") }
      where_rules = entities.flat_map { |entity| entity["whereRules"] || [] }
      last_schema = schemas.last || {}
      last_entity = last_schema["entities"]&.last || {}
      last_attribute = last_entity["attributes"]&.last || {}
      {
        "schema_count" => schemas.length,
        "entity_count" => entities.length,
        "attribute_count" => attributes.length,
        "where_rule_count" => where_rules.length,
        "first_schema_name" => schemas.first&.fetch("name", nil),
        "last_schema_name" => last_schema["name"],
        "first_version" => schemas.first&.fetch("version", nil),
        "last_version" => last_schema["version"],
        "first_entity_name" => entities.first&.fetch("name", nil),
        "last_attribute_name" => last_attribute["name"],
      }
    end

    # Scale the concept's alternate labels with the tier so parse and emit
    # cost grows without changing the model shape.
    def concept_instance(scale)
      require_relative "../models/rdf_models"
      labels = Array.new(SCALES.fetch(scale)["labels"]) do |index|
        format("alternate label %04d", index)
      end
      CompetitiveBench::RdfModels::Concept.new(
        name: "Benchmark Concept",
        description: "Deterministic concept for the phase profiler",
        code: "bench-001",
        labels: labels,
      )
    end

    def concept_facts(instance)
      labels = Array(instance.labels)
      {
        "name" => instance.name,
        "description" => instance.description,
        "code" => instance.code,
        "label_count" => labels.length,
        "first_label" => labels.first,
        "last_label" => labels.last,
      }
    end

    def data_for(family, scale)
      case family
      when "turtle" then concept_data(scale)
      else repository_data(scale)
      end
    end

    def concept_data(scale)
      instance = concept_instance(scale)
      {
        "name" => instance.name,
        "description" => instance.description,
        "code" => instance.code,
        "labels" => Array(instance.labels),
      }
    end

    def facts_for(family, data)
      case family
      when "turtle" then turtle_facts(data)
      else repository_facts(data)
      end
    end

    def turtle_facts(data)
      labels = Array(data["labels"])
      {
        "name" => data["name"],
        "description" => data["description"],
        "code" => data["code"],
        "label_count" => labels.length,
        "first_label" => labels.first,
        "last_label" => labels.last,
      }
    end

    # Emit the text fixture for a (format, scale) pair.
    def render(format, scale)
      if format == "turtle"
        return concept_instance(scale).to_turtle
      end

      model = CompetitiveBench::KvModels::Repository
      data = repository_data(scale)
      case format
      when "json" then model.from_hash(data).to_json
      when "yaml" then model.from_hash(data).to_yaml
      when "toml" then model.from_hash(data).to_toml
      when "xml" then model.from_hash(data).to_xml
      when "hash" then model.from_hash(data).to_hash
      else
        raise ArgumentError, "unknown fixture format #{format.inspect}"
      end
    end

    def extension(format)
      case format
      when "json" then "json"
      when "yaml" then "yaml"
      when "toml" then "toml"
      when "xml" then "xml"
      when "turtle" then "ttl"
      end
    end

    # Write the requested fixtures under dir and return a map keyed by
    # "format/scale" with path, bytes, sha256, and expected facts.
    def write(dir, formats: (KV_FORMATS + RDF_FORMATS), scales: SCALES.keys)
      entries = {}
      formats.each do |format|
        scales.each do |scale|
          key = "#{format}/#{scale}"
          if format == "hash"
            data = render("hash", scale)
            entries[key] = {
              "id" => key,
              "format" => format,
              "scale" => scale,
              "bytes" => JSON.generate(data).bytesize,
              "sha256" => Digest::SHA256.hexdigest(JSON.generate(data)),
              "data" => data,
              "expected_facts" => facts_for("hash", data),
            }
            next
          end

          text = render(format, scale)
          path = File.join(dir, "formats", format, "#{scale}.#{extension(format)}")
          FileUtils.mkdir_p(File.dirname(path))
          File.write(path, text)
          entries[key] = {
            "id" => key,
            "format" => format,
            "scale" => scale,
            "path" => path,
            "bytes" => text.bytesize,
            "sha256" => Digest::SHA256.hexdigest(text),
            "expected_facts" => expected_facts_for(format, scale),
            "raw_facts" => raw_facts_for(format, scale),
          }
        end
      end
      entries
    end

    def raw_facts_for(format, scale)
      case format
      when "turtle" then turtle_raw_facts(scale)
      when "xml" then xml_raw_facts(scale)
      end
    end

    def expected_facts_for(format, scale)
      if format == "turtle"
        concept_facts(concept_instance(scale))
      else
        repository_facts(repository_data(scale))
      end
    end

    # Facts a raw XML DOM parser can report for the clean repository
    # fixture: root name and element count (attributes are omitted because
    # REXML counts namespace declarations as attributes).
    def xml_raw_facts(scale)
      data = repository_data(scale)
      schemas = data.fetch("schemas")
      entities = schemas.flat_map { |schema| schema.fetch("entities") }
      elements = 1 # repository root
      schemas.each do |schema|
        elements += 1 # <schema>
        schema.fetch("entities").each do |entity|
          elements += 1 # <entity>
          elements += Array(entity["attributes"]).length
          elements += Array(entity["whereRules"]).length
        end
      end
      { "root_name" => "repository", "element_count" => elements }
    end

    def turtle_raw_facts(scale)
      labels = SCALES.fetch(scale).fetch("labels")
      {
        "subject_count" => 1,
        "statement_count" => labels + 4,
        "label_count" => labels,
      }
    end

    # Normalize a parsed wire document (JSON/YAML/TOML/XML/...) into the
    # repository facts. `data` is a string-keyed nested hash after the
    # format's own decoder has run.
    def normalize_repository_data(data)
      schemas = Array(data["schemas"]).map do |schema|
        {
          "name" => schema["name"],
          "version" => schema["version"],
          "entities" => Array(schema["entities"]).map do |entity|
            {
              "name" => entity["name"],
              "attributes" => Array(entity["attributes"]).map do |attr|
                { "name" => attr["name"] }
              end,
              "whereRules" => Array(entity["whereRules"]).map do |rule|
                { "label" => rule["label"] }
              end,
            }
          end,
        }
      end
      { "schemas" => schemas }
    end
  end
end
