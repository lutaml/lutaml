# frozen_string_literal: true

module Lutaml
  module Model
    module Type
      autoload :Value, "#{__dir__}/type/value"
      autoload :UninitializedClassGuard,
               "#{__dir__}/type/uninitialized_class_guard"
      autoload :String, "#{__dir__}/type/string"
      autoload :Integer, "#{__dir__}/type/integer"
      autoload :Float, "#{__dir__}/type/float"
      autoload :Date, "#{__dir__}/type/date"
      autoload :Time, "#{__dir__}/type/time"
      autoload :DateTime, "#{__dir__}/type/date_time"
      autoload :TimeWithoutDate, "#{__dir__}/type/time_without_date"
      autoload :Boolean, "#{__dir__}/type/boolean"
      autoload :Decimal, "#{__dir__}/type/decimal"
      autoload :Reference, "#{__dir__}/type/reference"
      autoload :Union, "#{__dir__}/union"
      autoload :Hash, "#{__dir__}/type/hash"
      autoload :Symbol, "#{__dir__}/type/symbol"
      autoload :Duration, "#{__dir__}/type/duration"
      autoload :Uri, "#{__dir__}/type/uri"
      autoload :QName, "#{__dir__}/type/qname"
      autoload :Base64Binary, "#{__dir__}/type/base64_binary"
      autoload :HexBinary, "#{__dir__}/type/hex_binary"
      autoload :MetaschemaPattern, "#{__dir__}/type/metaschema_pattern"
      autoload :EmailAddress, "#{__dir__}/type/email_address"
      autoload :Hostname, "#{__dir__}/type/hostname"
      autoload :IpV4Address, "#{__dir__}/type/ip_v4_address"
      autoload :IpV6Address, "#{__dir__}/type/ip_v6_address"
      autoload :Token, "#{__dir__}/type/token"
      autoload :UriReference, "#{__dir__}/type/uri_reference"
      autoload :Uuid, "#{__dir__}/type/uuid"
      autoload :NonNegativeInteger, "#{__dir__}/type/non_negative_integer"
      autoload :PositiveInteger, "#{__dir__}/type/positive_integer"
      autoload :DateWithTimezone, "#{__dir__}/type/date_with_timezone"
      autoload :DateTimeWithTimezone, "#{__dir__}/type/date_time_with_timezone"
      autoload :DayTimeDuration, "#{__dir__}/type/day_time_duration"
      autoload :YearMonthDuration, "#{__dir__}/type/year_month_duration"
      autoload :GYear, "#{__dir__}/type/g_year"
      autoload :GYearMonth, "#{__dir__}/type/g_year_month"
      autoload :GMonth, "#{__dir__}/type/g_month"
      autoload :GMonthDay, "#{__dir__}/type/g_month_day"
      autoload :GDay, "#{__dir__}/type/g_day"
      autoload :IdRefs, "#{__dir__}/type/id_refs"
      autoload :NmTokens, "#{__dir__}/type/nm_tokens"

      # Error classes (defined in error/type/ but under Type namespace)
      autoload :InvalidValueError, "#{__dir__}/error/type/invalid_value_error"
      autoload :MinBoundError, "#{__dir__}/error/type/min_bound_error"
      autoload :MaxBoundError, "#{__dir__}/error/type/max_bound_error"
      autoload :MinExclusiveError, "#{__dir__}/error/type/min_exclusive_error"
      autoload :MaxExclusiveError, "#{__dir__}/error/type/max_exclusive_error"
      autoload :PatternNotMatchedError,
               "#{__dir__}/error/type/pattern_not_matched_error"
      autoload :MinLengthError, "#{__dir__}/error/type/min_length_error"
      autoload :MaxLengthError, "#{__dir__}/error/type/max_length_error"

      TYPE_CODES = {
        string: "Lutaml::Model::Type::String",
        integer: "Lutaml::Model::Type::Integer",
        float: "Lutaml::Model::Type::Float",
        double: "Lutaml::Model::Type::Float",
        int: "Lutaml::Model::Type::Integer",
        decimal: "Lutaml::Model::Type::Decimal",
        date: "Lutaml::Model::Type::Date",
        time: "Lutaml::Model::Type::Time",
        date_time: "Lutaml::Model::Type::DateTime",
        time_without_date: "Lutaml::Model::Type::TimeWithoutDate",
        boolean: "Lutaml::Model::Type::Boolean",
        reference: "Lutaml::Model::Type::Reference",
        hash: "Lutaml::Model::Type::Hash",
        symbol: "Lutaml::Model::Type::Symbol",
        duration: "Lutaml::Model::Type::Duration",
        uri: "Lutaml::Model::Type::Uri",
        qname: "Lutaml::Model::Type::QName",
        q_name: "Lutaml::Model::Type::QName",
        idrefs: "Lutaml::Model::Type::IdRefs",
        nmtokens: "Lutaml::Model::Type::NmTokens",
        base64_binary: "Lutaml::Model::Type::Base64Binary",
        hex_binary: "Lutaml::Model::Type::HexBinary",
        email_address: "Lutaml::Model::Type::EmailAddress",
        hostname: "Lutaml::Model::Type::Hostname",
        ip_v4_address: "Lutaml::Model::Type::IpV4Address",
        ip_v6_address: "Lutaml::Model::Type::IpV6Address",
        token: "Lutaml::Model::Type::Token",
        uri_reference: "Lutaml::Model::Type::UriReference",
        uuid: "Lutaml::Model::Type::Uuid",
        non_negative_integer: "Lutaml::Model::Type::NonNegativeInteger",
        positive_integer: "Lutaml::Model::Type::PositiveInteger",
        date_with_timezone: "Lutaml::Model::Type::DateWithTimezone",
        date_time_with_timezone: "Lutaml::Model::Type::DateTimeWithTimezone",
        day_time_duration: "Lutaml::Model::Type::DayTimeDuration",
        year_month_duration: "Lutaml::Model::Type::YearMonthDuration",
        g_year: "Lutaml::Model::Type::GYear",
        g_year_month: "Lutaml::Model::Type::GYearMonth",
        g_month: "Lutaml::Model::Type::GMonth",
        g_month_day: "Lutaml::Model::Type::GMonthDay",
        g_day: "Lutaml::Model::Type::GDay",
      }.freeze

      # Fully qualified names of the built-in type classes. Membership is
      # checked by class name so Type.builtin? never resolves every type
      # file (the eager BUILTIN_CLASSES constant loaded all 37 at once).
      BUILTIN_CLASS_NAMES =
        TYPE_CODES.each_value.to_h { |name| [name, true] }.freeze

      class << self
        # @param type [Class] a candidate type class
        # @return [Boolean] whether the class is one of the built-ins
        def builtin?(type)
          type.is_a?(Class) && BUILTIN_CLASS_NAMES.key?(type.name)
        end

        # Register all built-in types into any TypeRegistry.
        #
        # Each built-in registers as a lazy reference resolved on first
        # lookup, so a process loads only the type files it uses.
        #
        # This method is used by the new type resolution architecture.
        # It does NOT depend on the Type module's internal @registry.
        #
        # @param registry [TypeRegistry] The registry to populate
        # @return [void]
        #
        # @example
        #   registry = TypeRegistry.new
        #   Type.register_builtin_types_in(registry)
        #   registry.lookup(:string)  #=> Lutaml::Model::Type::String
        def register_builtin_types_in(registry)
          builtin_registry.each do |type_name, lazy_class|
            registry.register(type_name, lazy_class)
          end
        end

        # Legacy: Register built-in types into Type module's internal registry.
        #
        # @deprecated Use {register_builtin_types_in} instead
        # @return [void]
        def register_builtin_types
          ensure_main_ractor!(:builtin)
          @registry = registry.merge(builtin_registry).freeze
          builtin_registry.each_key do |type_name|
            Lutaml::Model::RegistrationEpoch.bump!(type_name)
          end
          @registry
        end

        # Register a type in the Type module's internal registry.
        #
        # @param type_name [Symbol, String] The type name
        # @param type_class [Class] The type class (must inherit from Value)
        # @return [void]
        # @raise [TypeError] If type_class is not a valid type class
        def register(type_name, type_class)
          unless type_class.is_a?(TypeRegistry::LazyClass) ||
              (type_class.is_a?(Class) && type_class < Value)
            raise TypeError,
                  "class '#{type_class}' is not a valid Lutaml::Model::Type::Value"
          end

          # Declaration-time setup: the registry is the frozen map the
          # main Ractor republishes, and a worker cannot write the
          # module's ivar — fail with the instruction instead of Ruby's
          # raw refusal (lutaml/lutaml#1905).
          ensure_main_ractor!(type_name)

          @registry = registry.merge(type_name.to_sym => type_class).freeze
          Lutaml::Model::RegistrationEpoch.bump!(type_name) if defined?(Lutaml::Model::RegistrationEpoch)
          type_class
        end

        # Look up a type class by name.
        #
        # @param type_name [Symbol, String, Class] The type name or class
        # @return [Class] The type class
        # @raise [UnknownTypeError] If type is not found
        def lookup(type_name)
          return type_name if type_name.is_a?(Class)

          klass = resolve_entry(registry[type_name.to_sym])

          raise UnknownTypeError.new(type_name) unless klass

          klass
        end

        # Look up a type class by name, returning nil if not found.
        # Used by TypeResolver for backward compatibility fallback.
        #
        # @param type_name [Symbol, String, Class] The type name or class
        # @return [Class, nil] The type class or nil if not found
        def lookup_ignoring_fallback(type_name)
          return type_name if type_name.is_a?(Class)

          resolve_entry(registry[type_name.to_sym])
        end

        def registry
          @registry ||= builtin_registry
        end

        # Cast a value to the specified type.
        #
        # @param value [Object] The value to cast
        # @param type [Symbol, String, Class] The target type
        # @return [Object] The cast value
        def cast(value, type)
          return nil if value.nil?

          lookup(type).cast(value)
        end

        # Serialize a value using the specified type.
        #
        # @param value [Object] The value to serialize
        # @param type [Symbol, String, Class] The type
        # @return [Object] The serialized value
        def serialize(value, type)
          return nil if value.nil?

          lookup(type).serialize(value)
        end

        private

        # Frozen map of type name => LazyClass reference. Memoized so
        # every context shares the same lazy references and the map is
        # shareable with worker Ractors.
        def builtin_registry
          @builtin_registry ||= TYPE_CODES.to_h do |type_name, class_name|
            [type_name, TypeRegistry::LazyClass.new(class_name)]
          end.freeze
        end

        def resolve_entry(entry)
          entry.is_a?(TypeRegistry::LazyClass) ? entry.call : entry
        end

        def ensure_main_ractor!(type_name)
          return if Lutaml::Context.main?

          raise Lutaml::Model::Error,
                "Type.register is main-Ractor setup: a non-main Ractor " \
                "cannot register the type :#{type_name}. Register the " \
                "type in the main Ractor — before spawning workers — " \
                "and use the registered type from the workers"
        end
      end
    end
  end
end
