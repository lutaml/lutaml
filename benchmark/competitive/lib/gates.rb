# frozen_string_literal: true

# Independent correctness/fidelity gates over benchmark outputs.
#
# Gates read the fixture manifest expectations and the produced artifact; they
# do not use the lane under test to judge itself.

require "nokogiri"
require_relative "harness"

module CompetitiveBench
  module Gates
    module_function

    def parse_xml(text)
      doc = Nokogiri::XML(text) { |config| config.strict.nonet }
      return [nil, "empty document"] if doc.root.nil?

      [doc, nil]
    rescue Nokogiri::XML::SyntaxError => e
      [nil, e.message]
    end

    def evaluate_fidelity(source_path, output_path, fidelity)
      source_doc, source_error = parse_xml(File.read(source_path, encoding: "UTF-8"))
      return [gate_failed("well-formed", "valid XML source", source_error)] if source_error

      unless output_path && File.exist?(output_path)
        return [gate_failed("output-produced", false, true)]
      end

      output_doc, output_error = parse_xml(File.read(output_path, encoding: "UTF-8"))
      if output_error
        return [gate_failed("well-formed", true, false, "parse error: #{output_error}")]
      end

      gates = [gate_passed("well-formed")]
      gates << comments_gate(source_doc, output_doc, fidelity["comments"])
      gates << processing_instructions_gate(source_doc, output_doc,
                                            fidelity["processing_instructions"])
      gates << namespaces_gate(output_doc, fidelity["namespaces"],
                               fidelity["allow_prefix_aliases"])
      gates << cdata_gate(output_doc, fidelity["cdata"])
      gates << unknown_elements_gate(output_doc, fidelity["unknown_elements"])
      gates << exact_decimals_gate(output_doc, fidelity["exact_decimals"])
      gates << mixed_order_gate(output_doc, fidelity["mixed_order"])
      if fidelity["tree_equivalent"]
        gates << tree_equivalence_gate(source_doc, output_doc)
      end
      gates.compact.flatten(1)
    end

    def comments_gate(_source_doc, output_doc, expected)
      return nil if expected.nil?

      actual = output_doc.xpath("//comment()").map(&:content)
      return gate_passed("comments-preserved", expected: expected, actual: actual) if actual == expected

      gate_failed("comments-preserved", expected, actual)
    end

    def processing_instructions_gate(_source_doc, output_doc, expected)
      return nil if expected.nil?

      actual = output_doc.xpath("//processing-instruction()").map do |node|
        { "target" => node.name, "content" => node.content }
      end
      expected_list = expected.map { |entry| JSONUtil.deep_stringify(entry) }
      if actual == expected_list
        return gate_passed("processing-instructions-preserved", expected: expected_list,
                                                               actual: actual)
      end

      gate_failed("processing-instructions-preserved", expected_list, actual)
    end

    def namespaces_gate(output_doc, expected, allow_aliases = false)
      return nil if expected.nil?

      actual = {}
      output_doc.xpath("//*").each do |element|
        element.namespace_definitions.each do |ns|
          key = ns.prefix.to_s
          actual[key] ||= ns.href
        end
      end
      mismatches = expected.reject do |prefix, uri|
        actual[prefix] == uri || (allow_aliases && actual.value?(uri))
      end
      if mismatches.empty?
        return gate_passed("namespace-bindings-preserved", expected: expected, actual: actual)
      end

      gate_failed("namespace-bindings-preserved", expected, actual)
    end

    def cdata_gate(output_doc, expected)
      return nil if expected.nil?

      cdata_contents = output_doc.xpath("//node()")
                                   .select { |node| node.is_a?(Nokogiri::XML::CDATA) }
                                   .map(&:content)
      missing = expected.reject { |snippet| cdata_contents.include?(snippet) }
      if missing.empty?
        return gate_passed("cdata-preserved", expected: expected, actual: cdata_contents)
      end

      gate_failed("cdata-preserved", expected,
                  { "actual" => cdata_contents, "missing" => missing })
    end

    def unknown_elements_gate(output_doc, expected)
      return nil if expected.nil?

      details = expected.map do |entry|
        name = entry.fetch("name")
        uri = entry["namespace"]
        text = entry["text"]
        safe_name = name.to_s.gsub("'", "")
        nodes = output_doc.xpath("//*[local-name()='#{safe_name}']")
        match = nodes.find do |node|
          (uri.nil? || node.namespace&.href.to_s == uri) &&
            (text.nil? || node.text == text)
        end
        { "name" => name, "namespace" => uri, "text" => text,
          "found" => !match.nil?, "actual" => nodes.map(&:text) }
      end
      missing = details.reject { |detail| detail.fetch("found") }
      if missing.empty?
        return gate_passed("unknown-elements-preserved", expected: expected, actual: details)
      end

      gate_failed("unknown-elements-preserved", expected, details)
    end

    def exact_decimals_gate(output_doc, expected)
      return nil if expected.nil?

      details = expected.map do |entry|
        xpath = entry.fetch("xpath")
        expected_value = entry.fetch("value")
        nodes = output_doc.xpath(xpath)
        actual_values = nodes.map(&:text)
        { "xpath" => xpath, "expected" => expected_value,
          "actual" => actual_values.first,
          "all_actual" => actual_values,
          "found" => actual_values.first == expected_value }
      end
      missing = details.reject { |detail| detail.fetch("found") }
      if missing.empty?
        return gate_passed("exact-decimals-preserved", expected: expected, actual: details)
      end

      gate_failed("exact-decimals-preserved", expected, details)
    end

    def mixed_order_gate(output_doc, expected)
      return nil if expected.nil?

      details = expected.each_with_index.map do |entry, index|
        node = output_doc.xpath(entry.fetch("xpath")).first
        tokens = node ? node.children.map { |child| mixed_token(child) } : []
        {
          "name" => "mixed-order-#{index + 1}",
          "xpath" => entry.fetch("xpath"),
          "expected" => entry.fetch("tokens"),
          "actual" => tokens,
          "found" => tokens == entry.fetch("tokens"),
        }
      end
      gates = details.map do |detail|
        if detail.fetch("found")
          gate_passed(detail.fetch("name"), expected: detail["expected"],
                                              actual: detail["actual"])
        else
          gate_failed(detail.fetch("name"), detail["expected"], detail["actual"])
        end
      end
      gates
    end

    def mixed_token(node)
      case node
      when Nokogiri::XML::Element then "element:#{node.name}"
      when Nokogiri::XML::Comment then "comment:#{node.content}"
      when Nokogiri::XML::ProcessingInstruction then "pi:#{node.name}"
      when Nokogiri::XML::CDATA then "cdata:#{node.content}"
      when Nokogiri::XML::Text then "text:#{node.content}"
      else "other:#{node.class.name}"
      end
    end

    def tree_equivalence_gate(source_doc, output_doc)
      expected = canonical_document(source_doc)
      actual = canonical_document(output_doc)
      if expected == actual
        return gate_passed("tree-equivalent")
      end

      gate_failed("tree-equivalent", "structural match",
                  diff_summary(expected, actual))
    end

    def canonical_document(doc)
      children = doc.children.filter_map { |child| canonical_node(child) }
      { "children" => children }
    end

    def canonical_node(node)
      case node
      when Nokogiri::XML::Element
        attrs = node.attribute_nodes.map do |attr|
          [attr.namespace&.href.to_s, attr.name, attr.value]
        end.sort
        children = node.children.filter_map { |child| canonical_node(child) }
        ["element", node.namespace&.href.to_s, node.name, attrs, children]
      when Nokogiri::XML::CDATA
        ["cdata", node.content]
      when Nokogiri::XML::Text
        return nil if node.content.strip.empty?

        ["text", node.content]
      when Nokogiri::XML::Comment
        ["comment", node.content]
      when Nokogiri::XML::ProcessingInstruction
        ["pi", node.name, node.content]
      end
    end

    def diff_summary(expected, actual)
      exp = flatten_canonical(expected)
      act = flatten_canonical(actual)
      exp.each_with_index do |item, index|
        next if act[index] == item

        return "first difference at index #{index}: expected #{summarize(item)}, " \
               "got #{summarize(act[index])}"
      end
      return "expected #{exp.length} nodes, got #{act.length}" if exp.length != act.length

      "structural mismatch"
    end

    def flatten_canonical(value)
      case value
      when Array
        type = value.first
        if %w[element text cdata comment pi].include?(type)
          [summarize(value)]
        else
          value.flat_map { |item| flatten_canonical(item) }
        end
      when Hash
        value.values.flat_map { |item| flatten_canonical(item) }
      else
        [value]
      end
    end

    def summarize(value)
      text = value.inspect
      text.length > 140 ? "#{text[0, 137]}..." : text
    end

    def evaluate_facts(expected, actual)
      return [] if expected.nil? || expected.empty?

      actual_hash = actual || {}
      expected.each_with_object([]) do |(key, expected_value), gates|
        expected_norm = normalize_fact(expected_value)
        actual_norm = normalize_fact(actual_hash[key])
        if expected_norm == actual_norm
          gates << gate_passed("fact:#{key}", expected: expected_norm, actual: actual_norm)
        else
          gates << gate_failed("fact:#{key}", expected_norm, actual_norm)
        end
      end
    end

    def normalize_fact(value)
      case value
      when Array then value.map { |item| item.to_s }
      when TrueClass, FalseClass then value
      when NilClass then nil
      when Float then value.to_s
      else value.to_s
      end
    end

    def gate_passed(name, expected: nil, actual: nil)
      gate(name, true, expected, actual)
    end

    def gate_failed(name, expected, actual, detail = nil)
      gate(name, false, expected, actual, detail)
    end

    def gate(name, passed, expected, actual, detail = nil)
      result = {
        "name" => name,
        "passed" => passed,
        "expected" => expected,
        "actual" => actual,
      }
      result["detail"] = detail if detail
      result
    end

    def summarize_gates(gates)
      all = Array(gates)
      passed = all.count { |g| g["passed"] }
      {
        "total" => all.length,
        "passed" => passed,
        "failed" => all.length - passed,
      }
    end
  end
end
