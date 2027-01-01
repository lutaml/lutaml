# frozen_string_literal: true

module Lutaml
  module KeyValue
    # Editing rung 1 on the key-value lanes: unmodeled document keys are
    # captured into the instance's Complement (`unknown_fields`) on
    # parse and merged back on put (mapped keys win). A mapping that
    # declares `map_unmapped` keeps its declared catch-all attribute —
    # those keys are modeled, not complement residue.
    module ComplementSupport
      # Small rule/key products are checked by a names scan, which needs
      # no claimed-key Hash or per-rule Array in the common all-mapped
      # case; larger ones build the Hash for O(keys) lookup.
      SCAN_PRODUCT_LIMIT = 64

      module_function

      def claimed_keys_from_rules(rules)
        claimed = {}
        rules.each do |rule|
          next if rule.nil? || rule.name.nil?

          claim_rule_names(rule, claimed)
        end
        claimed
      end

      def claimed_keys_from_rows(rows)
        claimed = {}
        rows.each do |row|
          rule = row[0]
          kind = row[2]
          next if kind == :unmapped || rule.nil? || rule.name.nil?

          claim_rule_names(rule, claimed)
        end
        claimed
      end

      def attach(instance, data, mappings, rules, format)
        return if mappings&.unmapped_attribute
        return unless instance.is_a?(::Lutaml::Model::Complementable)
        return unless data.is_a?(::Hash)

        assign_unknown_fields_from_rules(instance, data, rules, format)
      end

      def attach_in_group_frame(frame, instance, rows)
        return if frame.unmapped
        return unless instance.is_a?(::Lutaml::Model::Complementable)
        return unless frame.doc.is_a?(::Hash)

        assign_unknown_fields_from_rows(instance, frame.doc, rows, frame.format)
      end

      def assign_unknown_fields_from_rules(instance, data, rules, format)
        return if data.empty?

        if data.length * rules.length > SCAN_PRODUCT_LIMIT
          assign_unknown_fields(
            instance, data, claimed_keys_from_rules(rules), format
          )
          return
        end

        unknown = nil
        data.each do |key, value|
          next if rules_claim_key?(rules, key.to_s)

          (unknown ||= {})[key] = value
        end
        return unless unknown

        attach_unknown_fields(instance, unknown, format)
      end

      def assign_unknown_fields_from_rows(instance, data, rows, format)
        return if data.empty?

        if data.length * rows.length > SCAN_PRODUCT_LIMIT
          assign_unknown_fields(
            instance, data, claimed_keys_from_rows(rows), format
          )
          return
        end

        unknown = nil
        data.each do |key, value|
          next if rows_claim_key?(rows, key.to_s)

          (unknown ||= {})[key] = value
        end
        return unless unknown

        attach_unknown_fields(instance, unknown, format)
      end

      # The native plan rows carry the wire key on the row and the rule
      # beside it (`row.kind`, `row.wire`, `row.rule`).
      def assign_unknown_fields_from_plan_rows(instance, data, rows, format)
        return if data.empty?

        if data.length * rows.length > SCAN_PRODUCT_LIMIT
          claimed = {}
          rows.each do |row|
            next if row.kind == :unmapped

            claimed[row.wire.to_s] = true if row.wire
            rule = row.rule
            next if rule.nil? || rule.name.nil?

            claim_rule_names(rule, claimed)
          end
          assign_unknown_fields(instance, data, claimed, format)
          return
        end

        unknown = nil
        data.each do |key, value|
          next if plan_rows_claim_key?(rows, key.to_s)

          (unknown ||= {})[key] = value
        end
        return unless unknown

        attach_unknown_fields(instance, unknown, format)
      end

      def assign_unknown_fields(instance, data, claimed, format)
        return if data.empty?

        if claimed.empty?
          attach_unknown_fields(instance, data, format)
          return
        end

        unknown = nil
        data.each do |key, value|
          next if claimed[key.to_s]

          (unknown ||= {})[key] = value
        end
        return unless unknown

        attach_unknown_fields(instance, unknown, format)
      end

      def claim_rule_names(rule, claimed)
        if rule.is_a?(::Lutaml::Model::MappingRule)
          rule.name_strings.each { |name| claimed[name] = true }
          return
        end

        names = rule.name
        if names.is_a?(::Array)
          names.each { |name| claimed[name.to_s] = true }
        else
          claimed[names.to_s] = true
        end
      end

      # Index loops, not blocks: a block with a non-local return here
      # allocated internal objects per scanned key on the hot path.
      def rules_claim_key?(rules, key)
        i = 0
        while i < rules.length
          rule = rules[i]
          i += 1
          next if rule.nil? || rule.name.nil?

          return true if rule_claims_key?(rule, key)
        end
        false
      end

      def rows_claim_key?(rows, key)
        i = 0
        while i < rows.length
          row = rows[i]
          i += 1
          rule = row[0]
          next if row[2] == :unmapped || rule.nil? || rule.name.nil?

          return true if rule_claims_key?(rule, key)
        end
        false
      end

      def plan_rows_claim_key?(rows, key)
        i = 0
        while i < rows.length
          row = rows[i]
          i += 1
          next if row.kind == :unmapped

          return true if row.wire && row.wire.to_s == key

          rule = row.rule
          next if rule.nil? || rule.name.nil?

          return true if rule_claims_key?(rule, key)
        end
        false
      end

      def rule_claims_key?(rule, key)
        names = rule.name
        if rule.is_a?(::Lutaml::Model::MappingRule)
          # A String name is already its wire spelling; multi-name and
          # symbol rules use the rule's memoized normalized array.
          return names == key if names.is_a?(::String)

          strings = rule.name_strings
          return strings[0] == key if strings.length == 1

          return strings.include?(key)
        end

        if names.is_a?(::Array)
          names.any? { |name| name.to_s == key }
        else
          names.to_s == key
        end
      end

      def attach_unknown_fields(instance, unknown, format)
        complement = ::Lutaml::Model::Complement.new(format: format)
        unknown.each { |key, value| complement.add_unknown_field(key, value) }
        instance.complement = complement
      end

      # Merge an instance's complement unknown fields (and an explicit
      # complement option) into a rendered hash: mapped keys win over
      # complement residue.
      def merge_into(instance, target, explicit = nil)
        own = if instance.is_a?(::Lutaml::Model::Complementable)
                instance.complement
              end
        merged = if own && explicit.is_a?(::Lutaml::Model::Complement)
                   own.merge(explicit)
                 else
                   explicit.is_a?(::Lutaml::Model::Complement) ? explicit : own
                 end
        return if merged.nil? || merged.unknown_fields.empty?

        merged.unknown_fields.each do |key, value|
          next if target.key?(key) || target.key?(key.to_s) ||
            target.key?(key.to_sym)

          target[key] = value
        end
      end
    end
  end
end
