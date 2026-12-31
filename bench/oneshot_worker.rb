# frozen_string_literal: true

# Child process for bench/bench_oneshot.rb. Runs exactly one cold-start
# operation and prints: cpu_ms, allocated_objects, output_bytes, load_ms.
# Uses no JSON library of its own so the measured process only loads what
# the case needs.

module OneshotWorker
  module_function

  def cpu_time
    Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID)
  end

  def models
    @models ||= begin
      where_rule = Class.new(Lutaml::Model::Serializable) do
        attribute :label, :string
        xml { map_attribute "label", to: :label }
        key_value { map "label", to: :label }
      end
      attr_model = Class.new(Lutaml::Model::Serializable) do
        attribute :name, :string
        xml { map_attribute "name", to: :name }
        key_value { map "name", to: :name }
      end
      entity = Class.new(Lutaml::Model::Serializable) do
        attribute :name, :string
        attribute :attributes, attr_model, collection: true
        attribute :where_rules, where_rule, collection: true
        xml do
          element "entity"
          map_attribute "name", to: :name
          map_element "attribute", to: :attributes
          map_element "whereRule", to: :where_rules
        end
        key_value do
          map "name", to: :name
          map "attributes", to: :attributes
          map "whereRules", to: :where_rules
        end
      end
      schema = Class.new(Lutaml::Model::Serializable) do
        attribute :name, :string
        attribute :version, :string
        attribute :entities, entity, collection: true
        xml do
          element "schema"
          map_attribute "name", to: :name
          map_attribute "version", to: :version
          map_element "entity", to: :entities
        end
        key_value do
          map "name", to: :name
          map "version", to: :version
          map "entities", to: :entities
        end
      end
      repository = Class.new(Lutaml::Model::Serializable) do
        attribute :schemas, schema, collection: true
        xml do
          element "repository"
          map_element "schema", to: :schemas
        end
        key_value { map "schemas", to: :schemas }
      end
      [where_rule, attr_model, entity, schema, repository]
    end
  end

  def fixture_data
    schemas = Array.new(8) do |schema_index|
      entities = Array.new(12) do |entity_index|
        attributes = Array.new(6) do |attr_index|
          { "name" => "attr_#{schema_index}_#{entity_index}_#{attr_index}" }
        end
        entity = {
          "name" => "Entity_#{schema_index}_#{entity_index}",
          "attributes" => attributes,
        }
        entity["whereRules"] = [{ "label" => "wr_#{entity_index}" }] if entity_index.even?
        entity
      end
      schema = {
        "name" => "Schema_#{format('%02d', schema_index)}",
        "entities" => entities,
      }
      schema["version"] = "1.0.#{schema_index}" if schema_index.even?
      schema
    end
    { "schemas" => schemas }
  end

  def configure(lane, adapter)
    config = Lutaml::Model::Config
    config.native_kv_lane = lane.to_sym if lane && !lane.empty? && lane != "-"
    config.xml_adapter_type = adapter.to_sym if adapter && !adapter.empty? && adapter != "-"
  end

  def run_setup(dir)
    require "lutaml/model"
    repository = models.last
    data = fixture_data
    object = repository.from_hash(data)
    json_text = repository.to_json(object)
    xml_text = repository.to_xml(object)
    yaml_text = repository.to_yaml(object)
    File.write(File.join(dir, "fixture.json"), json_text)
    File.write(File.join(dir, "fixture.xml"), xml_text)
    File.write(File.join(dir, "fixture.yaml"), yaml_text)
    parsed_xml = repository.from_xml(xml_text)
    if parsed_xml.schemas.length != data["schemas"].length
      raise "XML fixture round-trip lost schemas: #{parsed_xml.schemas.length}"
    end
  end

  # Each branch measures only the operation; library loading, fixture reads,
  # and setup parses for to_* cases stay outside the timed window.
  def operation(op_name, lane, adapter, path)
    if %w[json_parse json_generate].include?(op_name)
      require "json"
      content = File.read(path)
      if op_name == "json_parse"
        elapsed, allocs, = measure { JSON.parse(content) }
        return [elapsed * 1000, allocs, content.bytesize]
      end

      data = JSON.parse(content)
      elapsed, allocs, output = measure { JSON.generate(data) }
      return [elapsed * 1000, allocs, output.bytesize]
    end
    if %w[psych_load psych_dump].include?(op_name)
      require "json"
      require "yaml"
      content = File.read(path)
      if op_name == "psych_load"
        elapsed, allocs, data = measure { YAML.safe_load(content) }
        return [elapsed * 1000, allocs, data["schemas"].length]
      end

      data = JSON.parse(content)
      elapsed, allocs, output = measure { YAML.dump(data) }
      return [elapsed * 1000, allocs, output.bytesize]
    end

    require "lutaml/model"
    repository = models.last
    configure(lane, adapter)

    case op_name
    when "nokogiri_parse"
      require "nokogiri"
      content = File.read(path)
      elapsed, allocs, doc = measure { Nokogiri::XML(content) }
      [elapsed * 1000, allocs, doc.root.children.length]
    when "nokogiri_to_xml"
      require "nokogiri"
      doc = Nokogiri::XML(File.read(path))
      elapsed, allocs, output = measure { doc.to_xml }
      [elapsed * 1000, allocs, output.bytesize]
    when "from_json"
      content = File.read(path)
      elapsed, allocs, object = measure { repository.from_json(content) }
      [elapsed * 1000, allocs, object.schemas.length]
    when "to_json"
      object = repository.from_json(File.read(path))
      elapsed, allocs, output = measure { repository.to_json(object) }
      [elapsed * 1000, allocs, output.bytesize]
    when "from_xml"
      content = File.read(path)
      elapsed, allocs, object = measure { repository.from_xml(content) }
      [elapsed * 1000, allocs, object.schemas.length]
    when "to_xml"
      object = repository.from_xml(File.read(path))
      elapsed, allocs, output = measure { repository.to_xml(object) }
      [elapsed * 1000, allocs, output.bytesize]
    when "from_yaml"
      content = File.read(path)
      elapsed, allocs, object = measure { repository.from_yaml(content) }
      [elapsed * 1000, allocs, object.schemas.length]
    when "to_yaml"
      object = repository.from_json(File.read(File.join(File.dirname(path), "fixture.json")))
      elapsed, allocs, output = measure { repository.to_yaml(object) }
      [elapsed * 1000, allocs, output.bytesize]
    else
      raise "unknown operation #{op_name.inspect}"
    end
  end

  def measure
    before = GC.stat(:total_allocated_objects)
    started = cpu_time
    value = yield
    elapsed = cpu_time - started
    allocated = GC.stat(:total_allocated_objects) - before
    [elapsed, allocated, value]
  end

  def main(argv)
    script_cpu_start = cpu_time
    first = argv.shift
    if first == "setup"
      run_setup(argv.shift)
      return 0
    end
    return 1 if first.nil?

    op = first
    lane = argv.shift
    adapter = argv.shift
    path = argv.shift
    if op == "startup"
      require "lutaml/model"
      load_ms = (cpu_time - script_cpu_start) * 1000
      $stdout.write("0.0\t0\t0\t#{load_ms}\n")
      return 0
    end

    case op
    when "json_parse", "json_generate"
      require "json"
    when "psych_load", "psych_dump"
      require "json"
      require "yaml"
    when "nokogiri_parse", "nokogiri_to_xml"
      require "nokogiri"
    else
      require "lutaml/model"
      models
    end
    load_ms = (cpu_time - script_cpu_start) * 1000
    elapsed_ms, allocs, bytes = operation(op, lane, adapter, path)
    $stdout.write("#{elapsed_ms}\t#{allocs}\t#{bytes}\t#{load_ms}\n")
    0
  end
end

exit OneshotWorker.main(ARGV.dup) if $PROGRAM_NAME == __FILE__
