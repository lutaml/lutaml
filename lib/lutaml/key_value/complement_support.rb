# frozen_string_literal: true

module Lutaml
  module KeyValue
    # Editing rung 1 on the key-value lanes: unmodeled document keys are
    # captured into the instance's Complement (`unknown_fields`) on
    # parse and merged back on put (mapped keys win). A mapping that
    # declares `map_unmapped` keeps its declared catch-all attribute —
    # those keys are modeled, not complement residue.
    module ComplementSupport
      module_function

      def claimed_keys_from_rules(rules)
        claimed = {}
        rules.each do |rule|
          next if rule.nil? || rule.name.nil?

          Array(rule.name).each { |name| claimed[name.to_s] = true }
        end
        claimed
      end

      def claimed_keys_from_rows(rows)
        claimed = {}
        rows.each do |row|
          rule = row[0]
          kind = row[2]
          next if kind == :unmapped || rule.nil? || rule.name.nil?

          Array(rule.name).each { |name| claimed[name.to_s] = true }
        end
        claimed
      end

      def attach(instance, data, mappings, rules, format)
        return if mappings&.unmapped_attribute
        return unless instance.is_a?(::Lutaml::Model::Complementable)
        return unless data.is_a?(::Hash)

        assign_unknown_fields(instance, data, claimed_keys_from_rules(rules),
                              format)
      end

      def attach_in_group_frame(frame, instance, rows)
        return if frame.unmapped
        return unless instance.is_a?(::Lutaml::Model::Complementable)
        return unless frame.doc.is_a?(::Hash)

        assign_unknown_fields(
          instance, frame.doc, claimed_keys_from_rows(rows), frame.format
        )
      end

      def assign_unknown_fields(instance, data, claimed, format)
        unknown = {}
        data.each do |key, value|
          unknown[key] = value unless claimed[key.to_s]
        end
        return if unknown.empty?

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
