# frozen_string_literal: true

require "canon"
require "json"
require "moxml"
require "rantly"
require "yaml"

# SOTA Rung 2 — executable lens-laws machinery.
#
# The laws are stated over a shape (a model plus its generated
# documents) and a lane (an XML engine or a key-value adapter):
#
# * GetPut: put(get(doc)) is equivalent to doc.
# * PutGet: get(put(model)) is equivalent to model.
# * PutPut: put(get(put(model))) is equivalent to put(model).
# * EditAwarePut: a programmatic mutation projects and only it changes.
# * ComplementStability: unmodeled residue survives get∘put after an edit,
#   where the lane supports it.
#
# A lane that cannot honor a law records the actual degraded behavior via
# opt_out!. The fallback assertion for that clause still runs in place of
# the law, so an opt-out is a checked contract rather than a skip.
module SotaLensLaws
  XSI_NAMESPACE = "http://www.w3.org/2001/XMLSchema-instance"
  XML_NAMESPACE = "http://www.w3.org/XML/1998/namespace"
  XML_PREFIX = "xml"
  LAWS = %i[get_put put_get put_put edit_aware_put complement_stability].freeze
  RESIDUE_LAWS = %i[get_put complement_stability].freeze

  # The registered clauses: each names a documented degradation whose
  # fallback assertion lives in Fallbacks.check_<clause>.
  CLAUSES = {
    comment_dropped: "The lane does not model comments, so put omits them.",
    processing_instruction_dropped:
      "The lane does not model processing instructions, so put omits them.",
    unmodeled_element_dropped:
      "The lane has no rule for this element, so put omits it.",
    mixed_text_dropped:
      "The lane does not model this text node, so put omits it.",
    element_order_normalized:
      "The lane emits mapped children in mapping order rather than input order.",
    empty_omitted:
      "An explicitly empty mapped value is omitted on put.",
    nil_omitted:
      "An explicitly nilled mapped element is omitted on put.",
    absent_materialized:
      "An absent mapped value is materialized in its canonical form on put.",
    state_mark_normalized:
      "An absent-value mark changes across put/get while the value survives.",
    wildcard_capture_only:
      "map_any_element captures unclaimed children but does not re-emit them.",
    singular_overflow_first_wins:
      "A tolerant singular keeps the first occurrence and drops later ones.",
    when_attribute_unmatched_dropped:
      "A discriminator occurrence no when_attribute row covers is dropped.",
    unmodeled_key_dropped:
      "A key-value lane has no mapping for an input key, so put omits it.",
    kv_null_omitted:
      "A default key-value mapping omits explicitly null values on put.",
    kv_empty_omitted:
      "A default key-value mapping omits empty values on put.",
    cdata_unread:
      "A map_content scalar does not read a CDATA node, so the text is empty.",
    content_child_text_array:
      "Child nodes inside map_content flatten into the content text (and may parse as an array).",
    processing_instruction_unreadable:
      "The lane serializes processing instructions but does not parse them back.",
    mixed_absent_content_edit_unprojected:
      "Editing mixed content from an absent text position is dropped by the stale element order.",
  }.freeze

  GeneratedDoc = ::Struct.new(:xml, :features, :residue_tokens, :metadata,
                              keyword_init: true) do
    def initialize(xml:, features: [], residue_tokens: [], metadata: {})
      super(
        xml: xml,
        features: Array(features).map(&:to_sym),
        residue_tokens: Array(residue_tokens).map(&:to_s),
        metadata: metadata,
      )
    end
  end

  OptOut = ::Struct.new(:key, :engine, :shape, :law, :feature, :clause,
                        :rationale, keyword_init: true)

  Context = ::Struct.new(
    :law, :engine, :format, :shape, :doc, :features, :model, :original_model,
    :reparsed, :output, :edit, :oracle, :metadata, :putter, :compare_docs,
    keyword_init: true
  )

  # Deterministic Rantly-backed value generation. The global RNG is
  # restored after every sample block so one shape's draw never leaks
  # into another's sequence.
  module Seeded
    module_function

    def with_rantly(seed)
      previous = Kernel.srand(seed)
      Rantly.singleton.reset
      yield Rantly.singleton
    ensure
      Kernel.srand(previous) if previous
    end

    def tokens
      @tokens ||= [
        "alpha", "a<b", "quote\"x", "üñï", "with space", "amp&", "123",
        "zeta", "fifty", "Δelta"
      ].freeze
    end

    def token(gen, prefix = "sota")
      "#{prefix}-#{gen.sized(gen.range(1, 5)) { gen.string(:alnum) }}"
    end

    def text(gen)
      gen.choose(*tokens)
    end

    def text_or_token(gen, prefix = "sota")
      choice = gen.range(0, 1)
      choice.zero? ? text(gen) : token(gen, prefix)
    end

    def pick(gen, values)
      values.fetch(gen.range(0, values.length - 1))
    end
  end

  # XML document construction uses Moxml's document model — never string
  # concatenation — so generated documents are always well-formed.
  module XmlBuild
    module_function

    def context
      @context ||= begin
        Moxml.new(:nokogiri)
      rescue LoadError, StandardError
        Moxml.new
      end
    end

    class BuiltDocument
      def initialize(document)
        @document = document
      end

      def to_xml(options = {})
        @document.to_xml({ indent: 0 }.merge(options))
      end
    end

    def build(&block)
      BuiltDocument.new(context.build(&block))
    end

    def parse(xml)
      context.parse(xml)
    end

    def inject_outer_comment(xml, content)
      doc = parse(xml)
      doc.root.add_previous_sibling(doc.create_comment(content))
      doc.to_xml
    end

    def inject_outer_pi(xml, target, content)
      doc = parse(xml)
      doc.root.add_previous_sibling(
        doc.create_processing_instruction(target, content),
      )
      doc.to_xml
    end

    def inject_inside_comment(xml, content)
      doc = parse(xml)
      doc.root.add_first_child(doc.create_comment(content))
      doc.to_xml
    end

    def inject_inside_pi(xml, target, content)
      doc = parse(xml)
      doc.root.add_first_child(
        doc.create_processing_instruction(target, content),
      )
      doc.to_xml
    end

    def inject_inside_text(xml, content)
      doc = parse(xml)
      doc.root.add_child(doc.create_text(content))
      doc.to_xml
    end

    def inject_inside_element(xml, name, content)
      doc = parse(xml)
      element = doc.create_element(name)
      element.add_child(doc.create_text(content))
      doc.root.add_child(element)
      doc.to_xml
    end
  end

  # XML equivalence oracle: Canon's spec_friendly profile is the primary
  # oracle. Namespace declaration hoisting differs across engines without
  # changing any expanded name, so a second Canon pass runs over a
  # normalized tree (all namespace declarations hoisted to the root,
  # deterministic prefixes) when the direct pass rejects.
  class XmlOracle
    # Canon's spec_friendly profile ignores element position and comments
    # when configured globally; the spec's note says order and comment
    # claims need their own assertions, so they ride explicitly here.
    CANON_MATCH = {
      element_position: :strict,
      comments: :strict,
    }.freeze

    def initialize
      @parse_context = XmlBuild.context
      @build_context = begin
        Moxml.new(:nokogiri)
      rescue LoadError, StandardError
        Moxml.new
      end
    end

    def equivalent?(left, right)
      return true if left == right

      begin
        return true if canon_equivalent?(left, right)
      rescue StandardError
        # Fall through to the normalized pass.
      end

      begin
        normalized_left = normalize(left)
        normalized_right = normalize(right)
        return true if normalized_left == normalized_right

        canon_equivalent?(normalized_left, normalized_right)
      rescue StandardError
        false
      end
    end

    def normalize(xml)
      source = @parse_context.parse(xml)
      root = source.root
      uri_prefixes = namespace_prefixes(root)
      document = @build_context.create_document
      built = build_element(document, root, uri_prefixes)
      uri_prefixes.each do |uri, prefix|
        next if uri == XML_NAMESPACE

        built.add_namespace(prefix, uri)
      end
      document.root = built
      document.to_xml
    end

    private

    def canon_equivalent?(left, right)
      Canon::Comparison.equivalent?(
        left, right, profile: :spec_friendly, match: CANON_MATCH
      )
    end

    def namespace_prefixes(root)
      uris = []
      collect_namespaces(root, uris)
      prefix_for = {}
      uris.uniq.sort.each_with_index do |uri, index|
        prefix_for[uri] = uri == XML_NAMESPACE ? XML_PREFIX : "n#{index}"
      end
      prefix_for
    end

    def collect_namespaces(element, uris)
      uri = element.namespace_uri
      uris << uri if uri && !uri.empty?
      element.attributes.each do |attribute|
        next if declaration?(attribute)

        attr_uri = attribute.namespace&.uri
        uris << attr_uri if attr_uri && !attr_uri.empty?
      end
      element.children.each do |child|
        collect_namespaces(child, uris) if child.element?
      end
    end

    def declaration?(attribute)
      name = attribute.name.to_s
      name == "xmlns" || name.start_with?("xmlns:")
    end

    def build_element(document, source, prefixes)
      uri = source.namespace_uri
      name = if uri && !uri.empty?
               "#{prefixes.fetch(uri)}:#{local_name(source.name)}"
             else
               local_name(source.name)
             end
      element = document.create_element(name)
      copy_attributes(document, element, source, prefixes)
      copy_children(document, element, source, prefixes)
      element
    end

    def copy_attributes(_document, element, source, prefixes)
      source.attributes.each do |attribute|
        next if declaration?(attribute)

        attr_uri = attribute.namespace&.uri
        attr_name = if attr_uri && !attr_uri.empty?
                      "#{prefixes.fetch(attr_uri)}:#{local_name(attribute.name)}"
                    else
                      local_name(attribute.name)
                    end
        element[attr_name] = attribute.value
      end
    end

    def copy_children(document, element, source, prefixes)
      source.children.each do |child|
        if child.element?
          element.add_child(build_element(document, child, prefixes))
        elsif child.text?
          element.add_child(document.create_text(child.content))
        elsif child.cdata?
          element.add_child(document.create_text(child.content))
        elsif child.comment?
          element.add_child(document.create_comment(child.content))
        elsif child.processing_instruction?
          element.add_child(
            document.create_processing_instruction(child.name, child.content),
          )
        end
      end
    end

    def local_name(name)
      name.to_s.split(":").last
    end
  end

  # Key-value equivalence oracle: both documents parse to the same Ruby
  # structure. Model-level assertions use ComparableModel#same_as? and
  # StructuralDiff (#diff) on the real instances.
  module KvOracle
    module_function

    def parse(format, document)
      case format.to_sym
      when :json
        ::JSON.parse(document)
      when :yaml
        ::YAML.safe_load(document, permitted_classes: [], aliases: false)
      else
        raise ArgumentError, "unsupported KV format: #{format.inspect}"
      end
    end

    def equivalent?(format, left, right)
      parse(format, left) == parse(format, right)
    rescue StandardError
      false
    end
  end

  # Per-lane opt-out registry. Keyed by (engine, shape, law, feature);
  # engine :any covers every lane for that shape. Lookup records hits so
  # the suite can prove every registered clause was actually exercised.
  class Registry
    attr_reader :declarations, :hits

    def initialize
      @declarations = {}
      @hits = ::Hash.new(0)
    end

    def opt_out!(shape:, law:, feature:, clause:, rationale:, engine: :any)
      validate_declaration!(shape, law, feature, clause, rationale, engine)
      key = [engine.to_sym, shape.to_sym, law.to_sym, feature.to_sym]
      if @declarations.key?(key)
        raise ArgumentError, "duplicate opt-out for #{key.inspect}"
      end

      entry = OptOut.new(
        key: key,
        engine: key[0],
        shape: key[1],
        law: key[2],
        feature: key[3],
        clause: clause.to_sym,
        rationale: rationale,
      )
      @declarations[key] = entry
      entry
    end

    def lookup(engine:, shape:, law:, features:)
      Array(features).each do |feature|
        [engine.to_sym, :any].each do |candidate_engine|
          key = [candidate_engine, shape.to_sym, law.to_sym, feature.to_sym]
          if @declarations.key?(key)
            @hits[key] += 1
            return @declarations[key]
          end
        end
      end
      nil
    end

    def clauses_for(clause)
      @declarations.values.select { |entry| entry.clause == clause }
    end

    def exercised_clauses
      hits.select { |_key, count| count.positive? }.keys
        .map { |key| @declarations.fetch(key).clause }.uniq
    end

    private

    def validate_declaration!(shape, law, feature, clause, rationale, engine)
      {
        shape: shape, law: law, feature: feature, engine: engine
      }.each do |part, value|
        next if value.is_a?(::Symbol) || value.is_a?(::String)

        raise ArgumentError, "#{part} must be a Symbol or String"
      end
      raise ArgumentError, "unknown opt-out clause: #{clause.inspect}" unless CLAUSES.key?(clause.to_sym)
      unless rationale.is_a?(::String) && !rationale.strip.empty?
        raise ArgumentError, "opt-out rationale must be a non-empty String"
      end
    end
  end

  # Fallback assertions attached to each registered clause. Each verifies
  # the documented degraded behavior rather than skipping the case.
  module Fallbacks
    module_function

    class Checker
      attr_reader :failures

      def initialize
        @failures = []
      end

      def check(message)
        ok = yield
        @failures << "fallback assertion failed: #{message}" unless ok
      rescue StandardError => e
        @failures << "fallback assertion raised (#{message}): " \
                     "#{e.class}: #{e.message}"
      end
    end

    def verify(clause, context)
      checker = Checker.new
      send(:"check_#{clause}", context, checker)
      checker.failures
    end

    def check_comment_dropped(context, checker)
      check_edit_reflected(context, checker)
      check_residue_absent(context, checker)
      check_mapped_preserved(context, checker)
    end

    def check_processing_instruction_dropped(context, checker)
      check_edit_reflected(context, checker)
      check_residue_absent(context, checker)
      check_mapped_preserved(context, checker)
    end

    def check_unmodeled_element_dropped(context, checker)
      check_edit_reflected(context, checker)
      check_residue_absent(context, checker)
      check_mapped_preserved(context, checker)
    end

    def check_mixed_text_dropped(context, checker)
      check_edit_reflected(context, checker)
      check_residue_absent(context, checker)
      check_mapped_preserved(context, checker)
    end

    def check_cdata_unread(context, checker)
      checker.check("content text read empty from CDATA") do
        context.model.respond_to?(:text) &&
          context.model.text.to_s.empty?
      end
      checker.check("CDATA markup is not emitted") do
        !context.output.to_s.include?("<![CDATA[")
      end
      checker.check("reparsed content text is empty") do
        context.reparsed.respond_to?(:text) &&
          context.reparsed.text.to_s.empty?
      end
    end

    def check_content_child_text_array(context, checker)
      check_edit_reflected(context, checker)
      check_residue_absent(context, checker)
      model_text = context.model.respond_to?(:text) ? context.model.text : nil
      reparsed_text = if context.reparsed.respond_to?(:text)
                        context.reparsed.text
                      end
      checker.check("flattened content text survives") do
        flatten_text(model_text) == flatten_text(reparsed_text)
      end
    end

    def check_mixed_absent_content_edit_unprojected(context, checker)
      new_value = (context.edit || {})[:new].to_s
      checker.check("edited model carries the new content value") do
        Array(context.model.content).include?(new_value)
      end
      checker.check("output does not project the new content value") do
        !new_value.empty? && !context.output.to_s.include?(new_value)
      end
      if (context.edit || {})[:aux]
        checker.check("the auxiliary collection edit is projected") do
          context.output.to_s.include?(context.edit[:aux].to_s)
        end
      end
      entries = context.shape.values_diff(
        context.model, context.reparsed, oracle: context.oracle
      )
      unexpected = entries.reject do |entry|
        entry.path == "content" || entry.path.start_with?("content[")
      end
      checker.check("other mixed content values survive put/get") do
        unexpected.empty?
      end
      check_residue_absent(context, checker)
    end

    def check_processing_instruction_unreadable(context, checker)
      rfc = context.model.respond_to?(:rfc) ? context.model.rfc : nil
      checker.check("model carries the processing instruction data") do
        !rfc.nil? && !(rfc.respond_to?(:empty?) && rfc.empty?)
      end
      checker.check("put emits the processing instruction") do
        context.output.to_s.include?("<?rfc")
      end
      checker.check("get does not read the processing instruction back") do
        reparsed_rfc = if context.reparsed.respond_to?(:rfc)
                         context.reparsed.rfc
                       end
        reparsed_rfc.nil? || reparsed_rfc.empty?
      end
      check_edit_reflected(context, checker)
      entries = context.shape.values_diff(
        context.model, context.reparsed, oracle: context.oracle
      )
      unexpected = entries.reject { |entry| entry.path == "rfc" }
      checker.check("non-PI values survive put/get") { unexpected.empty? }
      return unless context.law == :put_put

      second = context.putter.call(context.reparsed)
      checker.check("second put drops the unread processing instruction") do
        !second.to_s.include?("<?rfc")
      end
    end

    def flatten_text(value)
      case value
      when Array then value.map { |item| flatten_text(item) }.join
      when nil then ""
      else value.to_s
      end
    end

    def check_element_order_normalized(context, checker)
      check_edit_reflected(context, checker)
      check_mapped_preserved(context, checker)
      checker.check("put is idempotent after order normalization") do
        second = context.putter.call(context.reparsed)
        context.compare_docs.call(context.output, second)
      end
    end

    def check_empty_omitted(context, checker)
      metadata = context.metadata || {}
      attribute = metadata[:empty_attr]
      checker.check("mapped empty value was parsed as empty") do
        attribute && context.model.public_send(attribute) == ""
      end
      if metadata[:empty_token]
        checker.check("empty element is omitted from output") do
          !context.output.to_s.include?(metadata[:empty_token])
        end
      end
      checker.check("reparsed empty value is absent") do
        attribute && context.reparsed.public_send(attribute).nil?
      end
      check_edit_reflected(context, checker)
      check_mapped_preserved(
        context, checker, ignore_paths: [attribute].compact,
                          check_marks: false
      )
    end

    def check_nil_omitted(context, checker)
      metadata = context.metadata || {}
      attribute = metadata[:nil_attr]
      checker.check("mapped value was parsed as nil") do
        attribute && context.model.public_send(attribute).nil?
      end
      if metadata[:nil_token]
        checker.check("nilled element is omitted from output") do
          !context.output.to_s.include?(metadata[:nil_token])
        end
      end
      checker.check("reparsed value is nil") do
        attribute && context.reparsed.public_send(attribute).nil?
      end
      check_edit_reflected(context, checker)
      check_mapped_preserved(
        context, checker, ignore_paths: [attribute].compact,
                          check_marks: false
      )
    end

    def check_absent_materialized(context, checker)
      metadata = context.metadata || {}
      if context.shape.kind == :kv
        check_kv_absent_materialized(context, checker, metadata)
      else
        Array(metadata[:materialized_tokens]).each do |token|
          checker.check("materialized token #{token.inspect} present") do
            context.output.to_s.include?(token)
          end
        end
      end
      check_edit_reflected(context, checker)
      check_mapped_preserved(context, checker, check_marks: false)
    end

    def check_state_mark_normalized(context, checker)
      metadata = context.metadata || {}
      attribute = metadata[:mark_attr] || context.shape.state_attributes.first
      check_mapped_preserved(context, checker, check_marks: false)
      checker.check("absent-value mark normalizes for #{attribute.inspect}") do
        attribute &&
          context.model.using_default?(attribute) !=
            context.reparsed.using_default?(attribute)
      end
      check_edit_reflected(context, checker)
    end

    def check_wildcard_capture_only(context, checker)
      attribute = context.shape.wildcard_attribute ||
        (context.metadata || {})[:wildcard_attr] || :others
      parsed_items = context.model.public_send(attribute)
      reparsed_items = context.reparsed.public_send(attribute)
      checker.check("wildcard children were captured by get") do
        !Array(parsed_items).empty?
      end
      checker.check("wildcard children are absent after put/get") do
        Array(reparsed_items).empty?
      end
      check_residue_absent(context, checker)
      check_mapped_preserved(context, checker, ignore_paths: [attribute])
      check_edit_reflected(context, checker)
    end

    def check_singular_overflow_first_wins(context, checker)
      metadata = context.metadata || {}
      first = metadata[:first_value].to_s
      duplicate = metadata[:duplicate_value].to_s
      checker.check("first occurrence survives in output") do
        context.output.to_s.include?(first)
      end
      checker.check("overflow occurrence is dropped from output") do
        !duplicate.empty? && !context.output.to_s.include?(duplicate)
      end
      check_edit_reflected(context, checker)
      check_mapped_preserved(context, checker)
    end

    def check_when_attribute_unmatched_dropped(context, checker)
      metadata = context.metadata || {}
      token = metadata[:unmatched_token].to_s
      checker.check("unmatched discriminator occurrence is absent") do
        !token.empty? && !context.output.to_s.include?(token)
      end
      check_edit_reflected(context, checker)
      check_mapped_preserved(context, checker)
    end

    def check_unmodeled_key_dropped(context, checker)
      metadata = context.metadata || {}
      key = metadata[:extra_key].to_s
      parsed = parse_kv(context, checker)
      checker.check("unmodeled key #{key.inspect} is absent from output") do
        parsed.is_a?(::Hash) && !key.empty? && !parsed.key?(key)
      end
      check_edit_reflected(context, checker)
      check_mapped_preserved(context, checker)
    end

    def check_kv_null_omitted(context, checker)
      metadata = context.metadata || {}
      parsed = parse_kv(context, checker)
      keys = Array(metadata[:null_keys])
      checker.check("default KV mapping omits null keys") do
        parsed.is_a?(::Hash) && keys.all? { |key| !parsed.key?(key) }
      end
      check_mapped_preserved(context, checker)
      check_edit_reflected(context, checker)
    end

    def check_kv_empty_omitted(context, checker)
      metadata = context.metadata || {}
      parsed = parse_kv(context, checker)
      keys = Array(metadata[:empty_keys])
      empty_attrs = Array(metadata[:empty_attrs])
      checker.check("default KV mapping omits empty keys") do
        parsed.is_a?(::Hash) && keys.all? { |key| !parsed.key?(key) }
      end
      checker.check("original mapped values were empty") do
        empty_attrs.all? do |attribute|
          value = context.model.public_send(attribute)
          value.nil? ||
            (value.respond_to?(:empty?) && value.empty?) ||
            (value.is_a?(Lutaml::Model::Serializable) &&
              value.to_hash.values.all?(&:nil?))
        end
      end
      check_edit_reflected(context, checker)
    end

    def check_mapped_preserved(context, checker, ignore_paths: [],
                               check_marks: true)
      entries = context.shape.values_diff(
        context.model, context.reparsed, oracle: context.oracle
      )
      entries = entries.reject do |entry|
        ignore_paths.any? do |path|
          entry.path == path.to_s ||
            entry.path.start_with?("#{path}[") ||
            entry.path.start_with?("#{path}.")
        end
      end
      checker.check("mapped model values survive put/get") { entries.empty? }
      check_state_marks(context, checker) if check_marks
    end

    def check_state_marks(context, checker)
      return unless context.shape.state_attributes.any?

      checker.check("absent-value marks survive put/get") do
        context.shape.state_attributes.all? do |attribute|
          context.model.using_default?(attribute) ==
            context.reparsed.using_default?(attribute)
        end
      end
    end

    def check_edit_reflected(context, checker)
      edit = context.edit
      return unless edit

      new_value = edit[:new].to_s
      checker.check("edit value #{new_value.inspect} is projected") do
        !new_value.empty? && context.output.to_s.include?(new_value)
      end
    end

    def check_residue_absent(context, checker)
      tokens = context.doc ? context.doc.residue_tokens : []
      tokens.each do |token|
        checker.check("residue token #{token.inspect} is dropped") do
          !context.output.to_s.include?(token)
        end
      end
    end

    def check_residue_present(context, checker)
      tokens = context.doc ? context.doc.residue_tokens : []
      tokens.each do |token|
        checker.check("residue token #{token.inspect} survives") do
          context.output.to_s.include?(token)
        end
      end
    end

    def parse_kv(context, checker)
      parsed = nil
      checker.check("key-value output parses") do
        parsed = KvOracle.parse(context.format, context.output)
        true
      end
      parsed
    end

    def check_kv_absent_materialized(context, checker, metadata)
      parsed = parse_kv(context, checker)
      keys = Array(metadata[:materialized_keys])
      checker.check("materialized keys are present with null values") do
        parsed.is_a?(::Hash) &&
          keys.all? { |key| parsed.key?(key) && parsed[key].nil? }
      end
    end

    def implemented_clauses
      CLAUSES.keys.select { |clause| respond_to?(:"check_#{clause}", true) }
    end
  end

  # A mapping shape: a real model class, its generated adversarial
  # documents, and its generated model values.
  class Shape
    attr_reader :name, :kind, :model_class, :seed, :raw_attributes,
                :state_attributes, :wildcard_attribute, :edit_paths

    def initialize(name:, kind:, model_class:, seed:, documents:,
                   model_builder:, edit:, sample_features: nil,
                   raw_attributes: [], state_attributes: [],
                   wildcard_attribute: nil, edit_paths: [],
                   xml_options: {})
      @name = name.to_sym
      @kind = kind.to_sym
      @model_class = model_class
      @seed = seed
      @documents_proc = documents
      @model_builder = model_builder
      @edit_proc = edit
      @sample_features = sample_features
      @raw_attributes = Array(raw_attributes).map(&:to_sym)
      @state_attributes = Array(state_attributes).map(&:to_sym)
      @wildcard_attribute = wildcard_attribute&.to_sym
      @edit_paths = Array(edit_paths).map(&:to_s)
      @xml_options = xml_options
    end

    def documents
      @documents ||= Seeded.with_rantly(seed) do |gen|
        @documents_proc.call(gen)
      end
    end

    def model_samples(count)
      Seeded.with_rantly(seed + 7919) do |gen|
        Array.new(count) { @model_builder.call(gen) }
      end
    end

    def sample_features(model)
      return @sample_features.call(model) if @sample_features

      [:model_sample]
    end

    def apply_edit(model, new_value)
      @edit_proc.call(model, new_value)
    end

    def source_for(doc, format: nil)
      return doc.xml unless kind == :kv

      structure = doc.metadata.fetch(:structure)
      case format.to_sym
      when :json
        ::JSON.generate(structure)
      when :yaml
        ::YAML.dump(structure)
      else
        raise ArgumentError, "unsupported KV format: #{format.inspect}"
      end
    end

    def get(source, format: nil)
      if kind == :kv
        model_class.public_send(:"from_#{format}", source)
      else
        model_class.from_xml(source)
      end
    end

    def put(model, format: nil)
      if kind == :kv
        model.public_send(:"to_#{format}")
      else
        model.to_xml(**@xml_options)
      end
    end

    def putter(format: nil)
      proc { |model| put(model, format: format) }
    end

    def compare_docs(format: nil, oracle: nil)
      if kind == :kv
        proc { |left, right| KvOracle.equivalent?(format, left, right) }
      else
        proc { |left, right| oracle.equivalent?(left, right) }
      end
    end

    def values_diff(left, right, oracle:)
      left.diff(right).reject do |entry|
        raw_attributes.any? { |attribute| raw_path?(entry.path, attribute) } &&
          fragment_equivalent?(entry.left, entry.right, oracle)
      end
    end

    def model_equivalent?(left, right, oracle:, strict_state: false)
      return false unless left.instance_of?(right.class)
      return false unless values_diff(left, right, oracle: oracle).empty?

      if (kind == :kv) && !(left.same_as?(right) && right.same_as?(left))
        return false
      end
      return true unless strict_state

      state_attributes.all? do |attribute|
        left.using_default?(attribute) == right.using_default?(attribute)
      end
    end

    def state_marks_equivalent?(left, right)
      state_attributes.all? do |attribute|
        left.using_default?(attribute) == right.using_default?(attribute)
      end
    end

    private

    def raw_path?(path, attribute)
      path == attribute.to_s ||
        path.start_with?("#{attribute}.") ||
        path.start_with?("#{attribute}[")
    end

    def fragment_equivalent?(left, right, oracle)
      left_string = left.to_s
      right_string = right.to_s
      return left_string == right_string if
        left_string.strip.empty? || right_string.strip.empty?

      oracle.equivalent?(left_string, right_string)
    end
  end

  # One law run's collected outcomes.
  class Result
    attr_reader :failures
    attr_accessor :asserted, :opted_out

    def initialize
      @failures = []
      @asserted = 0
      @opted_out = 0
      @failures_by_law = ::Hash.new { |hash, key| hash[key] = [] }
    end

    def failure!(law, message)
      @failures_by_law[law] << message
      @failures << "[#{law}] #{message}"
    end

    def failure_count
      @failures.length
    end

    def summary
      "asserted=#{@asserted} opted_out=#{@opted_out} " \
        "failures=#{@failures.length}"
    end
  end

  # The law runner: evaluates each law over a shape's documents and model
  # samples, routing opted-out cases through their fallback assertions.
  class Laws
    DEFAULT_SAMPLE_COUNT = 2 unless defined?(DEFAULT_SAMPLE_COUNT)

    attr_reader :registry, :oracle, :sample_count

    def initialize(registry: Registry.new, oracle: XmlOracle.new,
                   sample_count: DEFAULT_SAMPLE_COUNT)
      @registry = registry
      @oracle = oracle
      @sample_count = sample_count
    end

    def run_xml(engine, shapes, laws: LAWS)
      result = Result.new
      Lutaml::Model::Config.with_adapter(xml: engine) do
        shapes.each do |shape|
          laws.each do |law|
            run_law(shape, engine, :xml, law, result)
          end
        end
      end
      result
    end

    def run_kv(format, adapter, shapes, laws: LAWS)
      result = Result.new
      Lutaml::Model::Config.with_adapter(**{ format => adapter }) do
        shapes.each do |shape|
          laws.each do |law|
            run_law(shape, adapter, format, law, result)
          end
        end
      end
      result
    end

    def run_law(shape, engine, format, law, result)
      case law
      when :get_put then run_get_put(shape, engine, format, result)
      when :put_get then run_put_get(shape, engine, format, result)
      when :put_put then run_put_put(shape, engine, format, result)
      when :edit_aware_put
        run_edit_aware_put(shape, engine, format, result)
      when :complement_stability
        run_complement_stability(shape, engine, format, result)
      else
        raise ArgumentError, "unknown lens law: #{law.inspect}"
      end
    end

    private

    def run_get_put(shape, engine, format, result)
      shape.documents.each do |doc|
        opt = lookup(engine, shape, :get_put, doc.features)
        source = shape.source_for(doc, format: format)
        with_case(result, :get_put, engine, shape, doc) do
          model = shape.get(source, format: format)
          output = shape.put(model, format: format)
          if opt
            reparsed = safe_get(shape, output, format)
            context = context_for(
              law: :get_put, engine: engine, format: format, shape: shape,
              doc: doc, model: model, reparsed: reparsed, output: output
            )
            run_fallback(opt, context, result)
          else
            result.asserted += 1
            assert_docs_equivalent(
              result, :get_put, engine, format, shape, doc, source, output
            )
          end
        end
      end
    end

    def run_put_get(shape, engine, format, result)
      shape.documents.each do |doc|
        source = shape.source_for(doc, format: format)
        opt = lookup(engine, shape, :put_get, doc.features)
        with_case(result, :put_get, engine, shape, doc) do
          model = shape.get(source, format: format)
          output = shape.put(model, format: format)
          reparsed = shape.get(output, format: format)
          if opt
            context = context_for(
              law: :put_get, engine: engine, format: format, shape: shape,
              doc: doc, model: model, reparsed: reparsed, output: output
            )
            run_fallback(opt, context, result)
          else
            result.asserted += 1
            assert_models_equivalent(
              result, :put_get, engine, shape, doc, model, reparsed,
              strict_state: true
            )
          end
        end
      end

      shape.model_samples(sample_count).each_with_index do |sample, index|
        features = shape.sample_features(sample)
        opt = lookup(engine, shape, :put_get, features)
        with_case(result, :put_get, engine, shape, nil) do
          output = shape.put(sample, format: format)
          reparsed = shape.get(output, format: format)
          if opt
            context = context_for(
              law: :put_get, engine: engine, format: format, shape: shape,
              doc: nil, features: features, model: sample,
              reparsed: reparsed, output: output
            )
            run_fallback(opt, context, result)
          else
            result.asserted += 1
            assert_models_equivalent(
              result, :put_get, engine, shape,
              pseudo_doc(features, "model sample #{index}"),
              sample, reparsed, strict_state: true
            )
          end
        end
      end
    end

    def run_put_put(shape, engine, format, result)
      shape.documents.each do |doc|
        source = shape.source_for(doc, format: format)
        opt = lookup(engine, shape, :put_put, doc.features)
        with_case(result, :put_put, engine, shape, doc) do
          model = shape.get(source, format: format)
          first = shape.put(model, format: format)
          reparsed = shape.get(first, format: format)
          second = shape.put(reparsed, format: format)
          if opt
            context = context_for(
              law: :put_put, engine: engine, format: format, shape: shape,
              doc: doc, model: model, reparsed: reparsed, output: first
            )
            run_fallback(opt, context, result)
          else
            result.asserted += 1
            assert_docs_equivalent(
              result, :put_put, engine, format, shape, doc, first, second
            )
          end
        end
      end

      shape.model_samples(sample_count).each_with_index do |sample, index|
        features = shape.sample_features(sample)
        opt = lookup(engine, shape, :put_put, features)
        with_case(result, :put_put, engine, shape, nil) do
          first = shape.put(sample, format: format)
          reparsed = shape.get(first, format: format)
          second = shape.put(reparsed, format: format)
          if opt
            context = context_for(
              law: :put_put, engine: engine, format: format, shape: shape,
              doc: nil, features: features, model: sample,
              reparsed: reparsed, output: first
            )
            run_fallback(opt, context, result)
          else
            result.asserted += 1
            assert_docs_equivalent(
              result, :put_put, engine, format, shape,
              pseudo_doc(features, "model sample #{index}"), first, second
            )
          end
        end
      end
    end

    def run_edit_aware_put(shape, engine, format, result)
      shape.documents.each do |doc|
        source = shape.source_for(doc, format: format)
        opt = lookup(engine, shape, :edit_aware_put, doc.features)
        with_case(result, :edit_aware_put, engine, shape, doc) do
          original = shape.get(source, format: format)
          model = shape.get(source, format: format)
          new_value = doc.metadata[:edit_value] || "sota-edited"
          edit = shape.apply_edit(model, new_value)
          output = shape.put(model, format: format)
          reparsed = shape.get(output, format: format)
          if opt
            context = context_for(
              law: :edit_aware_put, engine: engine, format: format,
              shape: shape, doc: doc, model: model,
              original_model: original, reparsed: reparsed, output: output,
              edit: edit
            )
            run_fallback(opt, context, result)
          else
            result.asserted += 1
            assert_edit_projected(
              result, :edit_aware_put, engine, shape, doc,
              original: original, model: model, reparsed: reparsed,
              output: output, edit: edit
            )
          end
        end
      end

      shape.model_samples(sample_count).each_with_index do |sample, index|
        features = shape.sample_features(sample)
        opt = lookup(engine, shape, :edit_aware_put, features)
        with_case(result, :edit_aware_put, engine, shape, nil) do
          new_value = "sota-edit-sample-#{index}"
          edit = shape.apply_edit(sample, new_value)
          output = shape.put(sample, format: format)
          reparsed = shape.get(output, format: format)
          if opt
            context = context_for(
              law: :edit_aware_put, engine: engine, format: format,
              shape: shape, doc: nil, features: features, model: sample,
              reparsed: reparsed, output: output, edit: edit
            )
            run_fallback(opt, context, result)
          else
            result.asserted += 1
            info = pseudo_doc(features, "model sample #{index}")
            assert_edit_projected(
              result, :edit_aware_put, engine, shape, info,
              original: nil, model: sample, reparsed: reparsed,
              output: output, edit: edit
            )
          end
        end
      end
    end

    def run_complement_stability(shape, engine, format, result)
      shape.documents.each do |doc|
        next if doc.residue_tokens.empty?

        source = shape.source_for(doc, format: format)
        opt = lookup(engine, shape, :complement_stability, doc.features)
        with_case(result, :complement_stability, engine, shape, doc) do
          original = shape.get(source, format: format)
          model = shape.get(source, format: format)
          new_value = doc.metadata[:edit_value] || "sota-edited"
          edit = shape.apply_edit(model, new_value)
          output = shape.put(model, format: format)
          reparsed = shape.get(output, format: format)
          if opt
            context = context_for(
              law: :complement_stability, engine: engine, format: format,
              shape: shape, doc: doc, model: model,
              original_model: original, reparsed: reparsed, output: output,
              edit: edit
            )
            run_fallback(opt, context, result)
          else
            result.asserted += 1
            assert_complement_survives(
              result, engine, shape, doc, output: output,
                                          model: model, reparsed: reparsed, edit: edit,
                                          original: original
            )
          end
        end
      end
    end

    def lookup(engine, shape, law, features)
      registry.lookup(
        engine: engine, shape: shape.name, law: law, features: features,
      )
    end

    def with_case(result, law, engine, shape, doc)
      yield
    rescue StandardError => e
      label = case_label(engine, shape, doc)
      result.failure!(
        law,
        "#{label}: raised #{e.class}: #{e.message}\n" \
        "#{Array(e.backtrace).first(4).join("\n")}",
      )
    end

    def case_label(engine, shape, doc)
      parts = [engine.to_s, shape.name.to_s]
      if doc
        features = doc.features.join(",")
        parts << doc.metadata[:label] if doc.metadata[:label]
        parts << "(#{features})" unless features.empty?
        parts << doc.xml.to_s[0, 160].gsub(/\s+/, " ") if doc.xml
      else
        parts << "model sample"
      end
      parts.join(" ")
    end

    def pseudo_doc(features, label)
      GeneratedDoc.new(
        xml: nil, features: features, metadata: { label: label },
      )
    end

    def safe_get(shape, output, format)
      shape.get(output, format: format)
    rescue StandardError
      nil
    end

    def context_for(law:, engine:, format:, shape:, doc:, model:, output:,
                    reparsed: nil, original_model: nil, edit: nil,
                    features: nil)
      Context.new(
        law: law,
        engine: engine,
        format: format,
        shape: shape,
        doc: doc,
        features: doc ? doc.features : Array(features),
        model: model,
        original_model: original_model,
        reparsed: reparsed,
        output: output,
        edit: edit,
        oracle: oracle,
        metadata: doc ? doc.metadata : {},
        putter: shape.putter(format: format),
        compare_docs: shape.compare_docs(format: format, oracle: oracle),
      )
    end

    def run_fallback(opt, context, result)
      result.opted_out += 1
      failures = Fallbacks.verify(opt.clause, context)
      failures.each do |message|
        result.failure!(
          context.law,
          "#{case_label(context.engine, context.shape, context.doc)} " \
          "opt_out(#{opt.clause}): #{message}",
        )
      end
    end

    def assert_docs_equivalent(result, law, engine, format, shape, doc,
                               left, right)
      equivalent = if shape.kind == :kv
                     KvOracle.equivalent?(format, left, right)
                   else
                     oracle.equivalent?(left, right)
                   end
      return if equivalent

      result.failure!(
        law,
        "#{case_label(engine, shape, doc)}: documents differ\n" \
        "left:  #{left.to_s[0, 400]}\nright: #{right.to_s[0, 400]}",
      )
    end

    def assert_models_equivalent(result, law, engine, shape, doc, left, right,
                                 strict_state:)
      return if shape.model_equivalent?(
        left, right, oracle: oracle, strict_state: strict_state
      )

      result.failure!(
        law,
        "#{case_label(engine, shape, doc)}: model differs " \
        "diff=#{left.diff(right).inspect[0, 500]}",
      )
    end

    def assert_edit_projected(result, law, engine, shape, doc, original:,
                              model:, reparsed:, output:, edit:)
      unless shape.model_equivalent?(
        model, reparsed, oracle: oracle, strict_state: false
      )
        result.failure!(
          law,
          "#{case_label(engine, shape, doc)}: edited model differs after " \
          "put/get diff=#{model.diff(reparsed).inspect[0, 500]}",
        )
        return
      end

      new_value = edit[:new].to_s
      unless output.to_s.include?(new_value)
        result.failure!(
          law,
          "#{case_label(engine, shape, doc)}: edit value " \
          "#{new_value.inspect} not projected into output",
        )
      end

      return unless original

      unexpected = unexpected_edit_paths(original, reparsed, shape, edit)
      return if unexpected.empty?

      result.failure!(
        law,
        "#{case_label(engine, shape, doc)}: edit changed unexpected paths " \
        "#{unexpected.inspect}",
      )
    end

    def unexpected_edit_paths(original, reparsed, shape, edit)
      allowed = Array(edit[:paths]).map(&:to_s)
      allowed = shape.edit_paths if allowed.empty?
      entries = shape.values_diff(original, reparsed, oracle: oracle)
      entries.reject do |entry|
        allowed.any? do |path|
          entry.path == path ||
            entry.path.start_with?("#{path}[") ||
            entry.path.start_with?("#{path}.")
        end
      end.map(&:path)
    end

    def assert_complement_survives(result, engine, shape, doc, output:, model:,
                                   reparsed:, edit:, original:)
      if shape.model_equivalent?(model, reparsed, oracle: oracle,
                                                  strict_state: false)
        nil
      else
        result.failure!(
          :complement_stability,
          "#{case_label(engine, shape, doc)}: edited model differs after " \
          "put/get diff=#{model.diff(reparsed).inspect[0, 500]}",
        )
        return
      end

      new_value = edit[:new].to_s
      unless output.to_s.include?(new_value)
        result.failure!(
          :complement_stability,
          "#{case_label(engine, shape, doc)}: edit value " \
          "#{new_value.inspect} not projected into output",
        )
      end

      doc.residue_tokens.each do |token|
        next if output.to_s.include?(token)

        result.failure!(
          :complement_stability,
          "#{case_label(engine, shape, doc)}: residue token " \
          "#{token.inspect} did not survive get∘put after edit",
        )
      end

      unexpected = unexpected_edit_paths(original, reparsed, shape, edit)
      return if unexpected.empty?

      result.failure!(
        :complement_stability,
        "#{case_label(engine, shape, doc)}: complement edit changed " \
        "unexpected paths #{unexpected.inspect}",
      )
    end
  end

  class << self
    def default_registry
      @default_registry ||= Registry.new
    end

    def opt_out!(**kwargs)
      default_registry.opt_out!(**kwargs)
    end

    def model_sample_count
      Integer(ENV.fetch("SOTA_LAWS_SAMPLES", "2"))
    end

    # Availability probes: optional engines are skipped when they cannot be
    # loaded on this platform, never failed.
    def available_xml_engines
      %i[leptris nokogiri ox rexml].select do |engine|
        
        Lutaml::Model::AdapterResolver.resolved_adapter_class(:xml, engine)
        Lutaml::Model::Config.with_adapter(xml: engine) do
          Lutaml::Model::Config.xml_adapter
        end
        true
      rescue LoadError, StandardError
        false
        
      end
    end

    def available_kv_adapters(format)
      types = {
        json: %i[standard oj multi_json yeptris],
        yaml: %i[standard yeptris],
      }.fetch(format.to_sym)
      types.select do |adapter|
        
        Lutaml::Model::AdapterResolver.resolved_adapter_class(format, adapter)
        Lutaml::Model::Config.with_adapter(**{ format => adapter }) do
          Lutaml::Model::Config.public_send(:"#{format}_adapter")
        end
        true
      rescue LoadError, StandardError
        false
        
      end
    end
  end
end
