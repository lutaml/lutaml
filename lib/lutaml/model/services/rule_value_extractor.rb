module Lutaml
  module Model
    class RuleValueExtractor < Services::Base
      # Memoized per rule object: the extractor is fresh per node, so
      # the name array rebuilt per node is pure churn (~145k
      # allocations per heroku.json parse). Rules are stable per
      # (class, register); the bounded cache tracks their arrays.
      RULE_NAMES_CACHE = begin
        Lutaml::Model::RuntimeCompatibility.require_native("concurrent")
        Concurrent::Map.new
      end

      # The extractor is pure stateless logic over its arguments; the
      # per-call `new(*args).call` instance (Services::Base's default)
      # allocated an object plus seven ivar writes per rule per element
      # (~24k objects per 60 glossarist documents). The class-level call
      # runs the same walk without the throwaway instance. The instance
      # API is kept for compatibility.
      def self.call(rule, doc, format, attr, register, options, instance_object)
        call_with_presence(rule, doc, format, attr, register, options,
                           instance_object).first
      end

      # Extraction plus whether the value came from the document. The
      # default fallback answers the attribute's declared default for a
      # missing key — the same value an explicit key would yield — and
      # the caller needs the distinction to keep the using-default mark
      # on a defaulted attribute the document does not carry
      # (lutaml/lutaml#1638).
      def self.call_with_presence(rule, doc, format, attr, register,
_options, instance_object)
        cache = if Lutaml::Model::RactorContext.main?
                  RULE_NAMES_CACHE
                else
                  Lutaml::Model::RactorContext.local(:__lutaml_rule_names_cache__, {})
                end
        rule_names = cache[rule] ||=
          rule.multiple_mappings? ? rule.name : [rule.name]

        rule_names.each do |rule_name|
          value, present = rule_value_with_presence(rule, doc, format, attr,
                                                    register, instance_object,
                                                    rule_name)
          return [value, present] if Utils.initialized?(value)
        end

        [Lutaml::Model::UninitializedClass.instance, false]
      end

      def self.rule_value_for(rule, doc, format, attr, register,
instance_object, name)
        rule_value_with_presence(rule, doc, format, attr, register,
                                 instance_object, name).first
      end

      def self.rule_value_with_presence(rule, doc, format, attr, register,
instance_object, name)
        # When name is nil but document is a hash-like object with a single key matching
        # the attribute name, extract that value. This handles the case where
        # map to: :content is used and the document is {"content": "value"}
        # Note: doc may be an Oj-generated Hash which is_a?(Hash) returns false for,
        # so we use respond_to? for the hash-like protocol check.
        if name.nil? && doc.respond_to?(:key?) && doc.respond_to?(:values) && doc.size == 1
          attr_name = rule.to
          if doc.key?(attr_name.to_s) || doc.key?(attr_name.to_sym)
            return [doc.values.first, true]
          end
        end

        return [doc, true] if name.nil? || rule.root_mapping?
        return [convert_to_format(doc, format), true] if rule.raw_mapping?
        # The hash-key probe runs only on hash-like values (#1228): a
        # plain string for a mapped complex attribute flows through to
        # the type's own cast, it never keys a probe.
        if doc.respond_to?(:key?) && Utils.string_or_symbol_key?(doc, name)
          return [Utils.fetch_str_or_sym(doc, name), true]
        end

        # A scalar document for a complex-typed attribute rides to the
        # cast, which coerces it onto the type's content mapping
        # (#1228) — the default-value path would drop it.
        if attr && !doc.is_a?(::Hash)
          resolved = begin
            attr.type(register)
          rescue StandardError
            nil
          end
          return [doc, true] if resolved.is_a?(Class) &&
            resolved.include?(Lutaml::Model::Serialize)
        end

        if attr
          resolved = attr.default_value(register, instance_object)
          return [resolved, false] unless Utils.uninitialized?(resolved)
        end

        [Lutaml::Model::UninitializedClass.instance, false]
      end

      def self.convert_to_format(doc, format)
        adapter = Lutaml::Model::Config.adapter_for(format)
        adapter.new(doc).public_send(:"to_#{format}")
      end

      def initialize(rule, doc, format, attr, register, options,
instance_object)
        super()

        @rule = rule
        @doc = doc
        @format = format
        @attr = attr
        @register = register
        @options = options
        @instance_object = instance_object
      end

      attr_reader :rule, :doc, :format, :attr, :register, :options,
                  :instance_object

      def call
        self.class.call(rule, doc, format, attr, register, options,
                        instance_object)
      end

      private

      def uninitialized_value
        Lutaml::Model::UninitializedClass.instance
      end
    end
  end
end
