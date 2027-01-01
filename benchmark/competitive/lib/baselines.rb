# frozen_string_literal: true

# Raw parser/serializer baselines and availability probes shared by the
# competitive benchmark suites and the phase-level profiler.
#
# These are deliberately library-level baselines (JSON.parse, Oj.load,
# Psych.safe_load, Nokogiri::XML, RDF::Turtle::Reader, ...): they parse a
# wire document to a raw structure without schema-driven model binding or
# complement capture. They exist to show what the engine alone costs and
# what a raw parser preserves, never as substitutes for model binding.

require "json"
require "yaml"
require "date"
require "bigdecimal"
require_relative "format_fixtures"

module CompetitiveBench
  module Baselines
    PSYCH_PERMITTED = [Date, Time, DateTime, Symbol, ::Hash, Array, BigDecimal].freeze

    ENGINE_LABELS = {
      "stdlib_json" => "stdlib JSON",
      "oj" => "Oj",
      "yeptris_json" => "yeptris JSON engine",
      "psych" => "Psych (YAML)",
      "yeptris_yaml" => "yeptris YAML engine",
      "tomlib" => "Tomlib (TOML)",
      "toml_rb" => "toml-rb (TOML)",
      "teptris" => "teptris TOML engine",
      "rdf_turtle" => "RDF::Turtle",
      "nokogiri" => "Nokogiri",
      "rexml" => "REXML",
      "leptris" => "leptris",
      "ox" => "Ox",
    }.freeze

    # Raw KV baselines per format: [engine key, probe engine].
    RAW_KV_ENGINES = {
      "json" => %w[stdlib_json oj yeptris_json],
      "yaml" => %w[psych yeptris_yaml],
      "toml" => %w[tomlib toml_rb teptris],
    }.freeze

    RAW_XML_ENGINES = %w[leptris nokogiri rexml ox].freeze

    RAW_RDF_ENGINES = %w[rdf_turtle].freeze

    PROBE_ENGINES = %w[
      stdlib_json oj yeptris_json psych yeptris_yaml tomlib toml_rb teptris
      rdf_turtle nokogiri rexml leptris ox
    ].freeze

    ENGINE_PROBE_NAMES = {
      "yeptris_json" => "yeptris",
      "yeptris_yaml" => "yeptris",
    }.freeze

    module_function

    # ---------------------------------------------------------- availability

    def probe(engine)
      @probes ||= {}
      return @probes[engine] if @probes.key?(engine)

      @probes[engine] = probe_uncached(engine)
    end

    def probe_uncached(engine)
      require_engine(engine)
      version = engine_version(engine)
      smoke_check(engine)
      {
        "key" => engine,
        "label" => ENGINE_LABELS.fetch(engine, engine),
        "status" => "available",
        "version" => version,
        "probe" => "#{engine} parse/emit smoke check",
        "reason" => nil,
      }
    rescue LoadError, StandardError => e
      {
        "key" => engine,
        "label" => ENGINE_LABELS.fetch(engine, engine),
        "status" => "unavailable",
        "version" => nil,
        "probe" => "#{engine} probe",
        "reason" => "#{e.class}: #{e.message.to_s.lines.first.to_s.strip}",
      }
    end

    def available?(engine)
      probe(engine)["status"] == "available"
    end

    def require_engine(engine)
      case engine
      when "stdlib_json" then nil # json is required above
      when "oj" then require "oj"
      when "yeptris_json" then require "yeptris"
      when "psych" then nil # yaml/psych is required above
      when "yeptris_yaml" then require "yeptris"
      when "tomlib" then require "tomlib"
      when "toml_rb" then require "toml-rb"
      when "teptris" then require "teptris"
      when "rdf_turtle" then require "rdf/turtle"
      when "nokogiri" then require "nokogiri"
      when "rexml" then require "rexml/document"
      when "leptris" then require "leptris"
      when "ox" then require "ox"
      else raise ArgumentError, "unknown baseline engine #{engine.inspect}"
      end
    end

    def engine_version(engine)
      case engine
      when "stdlib_json" then defined?(::JSON::VERSION) ? ::JSON::VERSION : nil
      when "oj" then ::Oj::VERSION
      when "yeptris_json", "yeptris_yaml" then ::Yeptris::VERSION
      when "psych" then ::Psych::VERSION
      when "tomlib" then gem_version("tomlib")
      when "toml_rb" then gem_version("toml-rb") || gem_version("toml_rb")
      when "teptris" then ::Teptris::VERSION
      when "rdf_turtle" then ::RDF::Turtle::VERSION
      when "nokogiri" then ::Nokogiri::VERSION
      when "rexml" then ::REXML::VERSION
      when "leptris" then ::Leptris::VERSION
      when "ox" then ::Ox::VERSION
      end
    rescue StandardError
      nil
    end

    def gem_version(name)
      Gem::Specification.find_by_name(name).version.to_s
    rescue StandardError
      nil
    end

    def smoke_check(engine)
      case engine
      when "stdlib_json" then ::JSON.parse('{"a":1}')
      when "oj" then ::Oj.load('{"a":1}')
      when "yeptris_json" then ::Yeptris::JSON.load('{"a":1}')
      when "psych" then ::YAML.safe_load("a: 1")
      when "yeptris_yaml" then ::Yeptris::YAML.load("a: 1", schema: :compat_11)
      when "tomlib" then ::Tomlib.load("a = 1")
      when "toml_rb" then ::TomlRB.parse("a = 1")
      when "teptris" then ::Teptris::TOML.load("a = 1")
      when "rdf_turtle" then raw_turtle_parse("@prefix ex: <http://example.org/> . ex:a ex:b 1 .")
      when "nokogiri" then parse_xml_raw("nokogiri", "<a/>")
      when "rexml" then parse_xml_raw("rexml", "<a/>")
      when "leptris" then parse_xml_raw("leptris", "<a/>")
      when "ox"
        doc = parse_xml_raw("ox", "<a/>")
        emit_xml_raw("ox", doc)
      end
    end

    # --------------------------------------------------------------- raw KV

    def raw_kv_specs(format)
      if format == "turtle"
        return RAW_RDF_ENGINES.map do |engine|
          { "key" => engine, "label" => ENGINE_LABELS.fetch(engine), "engine" => engine }
        end
      end

      engines = RAW_KV_ENGINES.fetch(format, [])
      engines.map do |engine|
        {
          "key" => engine,
          "label" => ENGINE_LABELS.fetch(engine),
          "engine" => engine,
        }
      end
    end

    def parse_kv(engine, format, text)
      require_engine(engine)
      case engine
      when "stdlib_json" then ::JSON.parse(text)
      when "oj" then ::Oj.load(text)
      when "yeptris_json" then ::Yeptris::JSON.load(text)
      when "psych"
        ::YAML.safe_load(text, permitted_classes: PSYCH_PERMITTED, aliases: true)
      when "yeptris_yaml" then ::Yeptris::YAML.load(text, schema: :compat_11)
      when "tomlib" then ::Tomlib.load(text)
      when "toml_rb" then ::TomlRB.parse(text)
      when "teptris" then ::Teptris::TOML.load(text)
      when "rdf_turtle" then raw_turtle_parse(text)
      else raise ArgumentError, "unknown raw KV engine #{engine.inspect}"
      end
    end

    def dump_kv(engine, format, data)
      require_engine(engine)
      case engine
      when "stdlib_json" then ::JSON.generate(data)
      when "oj" then ::Oj.dump(data)
      when "yeptris_json" then ::Yeptris::JSON.dump(data)
      when "psych" then ::YAML.dump(data)
      when "yeptris_yaml"
        require "yeptris/psych"
        ::Yeptris::Psych.dump(data)
      when "tomlib" then ::Tomlib.dump(data)
      when "toml_rb" then ::TomlRB.dump(data)
      when "teptris" then ::Teptris::TOML.dump(data)
      when "rdf_turtle" then raw_turtle_dump(data)
      else raise ArgumentError, "unknown raw KV engine #{engine.inspect}"
      end
    end

    def raw_turtle_parse(text)
      require "rdf/turtle"
      graph = ::RDF::Graph.new
      ::RDF::Turtle::Reader.new(text).each_statement do |statement|
        graph << statement
      end
      graph
    end

    def raw_turtle_dump(graph)
      require "rdf/turtle"
      ::RDF::Turtle::Writer.buffer do |writer|
        graph.each_statement { |statement| writer << statement }
      end
    end

    # -------------------------------------------------------------- raw XML

    def parse_xml_raw(engine, text)
      case engine
      when "leptris"
        require "leptris"
        kwargs = {}
        params = ::Leptris::XML.method(:parse).parameters.map { |_, key| key }
        kwargs[:strict] = true if params.include?(:strict)
        kwargs[:recover] = false if params.include?(:recover)
        ::Leptris::XML.parse(text, **kwargs)
      when "nokogiri"
        require "nokogiri"
        ::Nokogiri::XML(text) { |config| config.strict.nonet }
      when "rexml"
        require "rexml/document"
        ::REXML::Document.new(text)
      when "ox"
        require "ox"
        ::Ox.load(text, mode: :generic, with_xml: true)
      else
        raise ArgumentError, "unknown raw XML engine #{engine.inspect}"
      end
    end

    def emit_xml_raw(engine, document)
      case engine
      when "leptris" then document.to_xml
      when "nokogiri" then document.to_xml
      when "rexml" then document.to_s
      when "ox" then ::Ox.dump(document, with_xml: true)
      else raise ArgumentError, "unknown raw XML engine #{engine.inspect}"
      end
    end

    def xml_raw_facts(engine, document)
      case engine
      when "leptris"
        root = document.root
        {
          "root_name" => root&.name.to_s,
          "element_count" => document.xpath("//*").length,
        }
      when "nokogiri"
        {
          "root_name" => document.root&.name.to_s,
          "element_count" => document.xpath("//*").length,
        }
      when "rexml"
        count = 1
        document.root&.each_recursive { |node| count += 1 if node.is_a?(::REXML::Element) }
        {
          "root_name" => document.root&.name.to_s,
          "element_count" => count,
        }
      when "ox"
        # Ox generic nodes are plain Ruby objects; count via a conservative
        # traversal of the document root when present.
        root = document.respond_to?(:root) ? document.root : document
        count = ox_count(root)
        {
          "root_name" => ox_root_name(root),
          "element_count" => count,
        }
      end
    end

    def ox_count(node)
      return 0 unless node.respond_to?(:nodes)
      return 1 + Array(node.nodes).sum { |child| ox_count(child) } if node.respond_to?(:value) && node.value.is_a?(String)

      1
    end

    def ox_root_name(node)
      return nil unless node.respond_to?(:value)

      node.value.to_s
    end

    # ------------------------------------------------------ independent decode

    # Decode a serialized output with a library independent of the lane
    # under test. Used by harness gates for the format suite.
    def independent_decode(format, text)
      case format
      when "json" then ::JSON.parse(text)
      when "yaml"
        ::YAML.safe_load(text, permitted_classes: PSYCH_PERMITTED, aliases: true)
      when "toml"
        begin
          ::Tomlib.load(text)
        rescue NameError, LoadError
          require "toml-rb"
          ::TomlRB.parse(text)
        end
      when "turtle"
        raw_turtle_parse(text)
      else
        raise ArgumentError, "no independent decoder for #{format.inspect}"
      end
    end

    def turtle_graph_facts(graph)
      labels = graph.query([nil, ::RDF::URI("http://www.w3.org/2004/02/skos/core#altLabel"), nil]).count
      {
        "subject_count" => graph.subjects.uniq.length,
        "statement_count" => graph.count,
        "label_count" => labels,
      }
    end
  end
end
