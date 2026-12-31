# frozen_string_literal: true

module Lutaml
  module Lml
    module Pydantic
      # Reads Pydantic v2 Python model source into the neutral
      # Interop::Schema graph. Supported: BaseModel classes with
      # annotated fields, defaults, Field(alias/pattern/ge/le/gt/lt/
      # min_length/max_length/description/default/default_factory),
      # Annotated and constrained types, list/set/frozenset/tuple
      # collections, Literal value sets, Optional/Union-with-None,
      # str-based Enum classes and simple type aliases. Imperative
      # validators, methods, dict fields, RootModel and non-portable
      # Field options are recorded on the report as refused/lossy.
      class PythonImporter
        PYTHON_TO_LML = {
          "str" => "String",
          "int" => "Integer",
          "float" => "Float",
          "bool" => "Boolean",
          "date" => "Date",
          "datetime" => "date_time",
          "time" => "Time",
        }.freeze

        LOSSY_TYPE_MAPPINGS = {
          "bytes" => ["String", "bytes mapped to String"],
          "Decimal" => ["Float", "Decimal mapped to Float"],
          "UUID" => ["String", "UUID mapped to String"],
          "AnyUrl" => ["String", "AnyUrl mapped to String"],
          "HttpUrl" => ["String", "HttpUrl mapped to String"],
          "EmailStr" => ["String", "EmailStr mapped to String"],
          "Path" => ["String", "Path mapped to String"],
          "IPvAnyAddress" => ["String", "IPvAnyAddress mapped to String"],
        }.freeze

        CONSTRAINED_TYPES = {
          "PositiveInt" => ["Integer", { "exclusive_minimum" => 0 }],
          "NonNegativeInt" => ["Integer", { "minimum_value" => 0 }],
          "NegativeInt" => ["Integer", { "exclusive_maximum" => 0 }],
          "NonPositiveInt" => ["Integer", { "maximum_value" => 0 }],
          "PositiveFloat" => ["Float", { "exclusive_minimum" => 0 }],
          "NonNegativeFloat" => ["Float", { "minimum_value" => 0 }],
          "NegativeFloat" => ["Float", { "exclusive_maximum" => 0 }],
          "NonPositiveFloat" => ["Float", { "maximum_value" => 0 }],
        }.freeze

        STRICT_TYPES = {
          "StrictStr" => "String",
          "StrictInt" => "Integer",
          "StrictFloat" => "Float",
          "StrictBool" => "Boolean",
        }.freeze

        NUMERIC_FIELD_OPTIONS = {
          "ge" => "minimum_value",
          "le" => "maximum_value",
          "gt" => "exclusive_minimum",
          "lt" => "exclusive_maximum",
          "min_length" => "min_length",
          "max_length" => "max_length",
        }.freeze

        REFUSED_FIELD_OPTIONS = %w[
          multiple_of frozen exclude repr validate_default strict
          discriminator union_mode coerce_numbers_to_str allow_inf_nan
          decimal_places max_digits
        ].freeze

        LOSSY_FIELD_OPTIONS = %w[title examples json_schema_extra deprecated].freeze

        VALIDATOR_DECORATORS = %w[
          field_validator model_validator validator root_validator
        ].freeze

        COLLECTION_FACTORIES = %w[list set frozenset tuple].freeze

        ENUM_BASES = %w[Enum IntEnum StrEnum].freeze
        BASE_MIXINS = %w[BaseModel object].freeze
        SKIPPED_HEADS = %w[pass ...].freeze
        PATTERN_KEYS = %w[pattern regex].freeze
        LENGTH_KEYS = %w[min_length max_length].freeze
        LIST_GENERICS = %w[list List Sequence Iterable Collection MutableSequence].freeze
        SET_GENERICS = %w[set Set frozenset FrozenSet].freeze
        DICT_GENERICS = %w[dict Dict Mapping MutableMapping DefaultDict].freeze

        attr_reader :report, :schema

        def initialize(source, model_name: nil, report: nil)
          @source = source
          @model_name = model_name
          @report = report || Interop::Report.new(
            direction: "import", source_format: "pydantic",
            target_format: "lml"
          )
          @schema = Interop::Schema.new
          @class_names = {}
          @enum_names = {}
          @type_names = {}
          @taken_constants = []
          @blocks = []
        end

        def import
          @lines = @source.to_s.lines.map(&:chomp)
          scan_classes
          register_class_names
          register_alias_names
          parse_aliases
          parse_classes
          assign_schema_name
          @schema
        end

        private

        # -- scanning ------------------------------------------------

        def scan_classes
          @lines.each_with_index do |raw, index|
            line = PythonAst.strip_comment(raw)
            next if line.strip.empty?
            next unless line.match?(/\Aclass\s/)

            header = parse_class_header(line)
            next unless header

            block_end = index + 1
            while block_end < @lines.length
              body_line = @lines[block_end]
              stripped = PythonAst.strip_comment(body_line)
              break if !stripped.strip.empty? && indent_of(body_line).zero?

              block_end += 1
            end
            header[:index] = index
            header[:end] = block_end
            @blocks << header
          end
        end

        def parse_class_header(line)
          match = line.match(/\Aclass\s+([A-Za-z_]\w*)\s*(?:\((.*)\))?\s*:\s*\z/)
          return nil unless match

          raw_name = match[1]
          bases = match[2] ? PythonAst.split_top_level(match[2]) : []
          kind = class_kind(bases)
          {
            raw_name: raw_name,
            bases: bases,
            kind: kind,
            enum_int: bases.any? { |base| base_name(base) == "IntEnum" },
          }
        end

        def class_kind(bases)
          names = bases.map { |base| base_name(base) }
          return :enum if names.any? { |name| ENUM_BASES.include?(name) }
          return :root_model if bases.any? { |base| base.match?(/\ARootModel\b/) }
          return :model if names.include?("BaseModel") || names.include?("RootModel")

          :unknown
        end

        def base_name(base)
          stripped = base.to_s.split("[", 2).first.to_s.strip
          stripped.split(".").last.to_s
        end

        def register_class_names
          @blocks.each do |block|
            raw = block[:raw_name]
            map = block[:kind] == :enum ? @enum_names : @class_names
            constant = Interop::Naming.constant_name(
              raw, fallback: block[:kind] == :enum ? "Enum" : "Model"
            )
            if @taken_constants.include?(constant)
              renamed = Interop::Naming.unique_name(constant, @taken_constants)
              @report.add(
                construct: "class", location: "class #{raw}",
                disposition: "normalized",
                detail: "class name #{raw.inspect} collides; renamed to #{renamed.inspect}"
              )
              constant = renamed
            elsif constant != raw
              @report.add(
                construct: "class", location: "class #{raw}",
                disposition: "normalized",
                detail: "class name #{raw.inspect} normalized to #{constant.inspect} for LML"
              )
            end
            @taken_constants << constant
            map[raw] = constant
          end
        end

        def register_alias_names
          each_top_level_statement do |statement, indices|
            next if statement[:kind] != :assignment

            lhs = statement[:lhs]
            rhs = statement[:rhs]
            next unless alias_candidate?(lhs, rhs)

            raw = lhs.to_s.strip
            next unless raw.match?(/\A[A-Za-z_]\w*\z/)
            next if @class_names.key?(raw) || @enum_names.key?(raw)
            next if @type_names.key?(raw)

            constant = Interop::Naming.constant_name(raw, fallback: "Type")
            if @taken_constants.include?(constant)
              constant = Interop::Naming.unique_name(constant, @taken_constants)
            elsif constant != raw
              @report.add(
                construct: "type alias", location: "line #{@lines[indices.first].to_s.strip}",
                disposition: "normalized",
                detail: "type alias #{raw.inspect} normalized to #{constant.inspect} for LML"
              )
            end
            @taken_constants << constant
            @type_names[raw] = constant
          end
        end

        def alias_candidate?(lhs, rhs)
          return true if lhs.to_s.include?("TypeAlias")

          first = rhs.to_s.strip[/\A[A-Za-z_][A-Za-z0-9_.]*/].to_s
          return false if first.empty?
          return true if first.start_with?("Annotated", "typing.Annotated")

          %w[constr conint confloat conlist].include?(first) || first[0] == first[0].to_s.upcase
        end

        # -- top-level statements ------------------------------------

        def each_top_level_statement
          index = 0
          while index < @lines.length
            raw = @lines[index]
            line = PythonAst.strip_comment(raw)
            if line.strip.empty? || !indent_of(raw).zero?
              index += 1
              next
            end
            block = @blocks.find { |entry| entry[:index] == index }
            if block
              index = block[:end]
              next
            end
            if line.match?(/\A(?:async\s+)?def\s/) || line.start_with?("@")
              next_index = consume_indented_block(index)
              yield({ kind: :definition, index: index }, [index])
              index = next_index
              next
            end
            if line.match?(/\A(?:if|for|while|with|try|class)\b/) &&
                line.rstrip.end_with?(":")
              next_index = consume_indented_block(index)
              yield({ kind: :statement, index: index }, [index])
              index = next_index
              next
            end
            logical, last_index, indices = join_logical_lines(index)
            stripped = PythonAst.strip_comment(logical)
            if stripped.start_with?("import ", "from ")
              yield({ kind: :import, index: index }, indices)
            elsif stripped.match?(/\A(?:async\s+)?def\s/) || stripped.start_with?("@")
              yield({ kind: :definition, index: index }, indices)
            elsif (match = stripped.match(/\A([A-Za-z_]\w*)\s*(?::\s*TypeAlias)?\s*=\s*(.+)\z/m))
              yield({ kind: :assignment, index: index, lhs: match[1],
                      rhs: match[2].strip }, indices)
            else
              yield({ kind: :statement, index: index, text: stripped }, indices)
            end
            index = last_index + 1
          end
        end

        def join_logical_lines(start_index)
          parts = []
          indices = []
          depth = 0
          quote = nil
          escaped = false
          index = start_index
          loop do
            raw = @lines[index].to_s
            cleaned = PythonAst.strip_comment(raw)
            indices << index
            parts << cleaned.rstrip.delete_suffix("\\")
            depth, quote, escaped = track_delimiters(cleaned, depth, quote, escaped)
            break if index + 1 >= @lines.length
            break if depth <= 0 && !cleaned.rstrip.end_with?("\\")

            index += 1
          end
          [parts.reject(&:empty?).join(" "), index, indices]
        end

        def track_delimiters(text, depth, quote, escaped)
          text.each_char do |char|
            if quote
              if escaped
                escaped = false
              elsif char == "\\"
                escaped = true
              elsif char == quote
                quote = nil
              end
              next
            end
            case char
            when "'", '"' then quote = char
            when "[", "(", "{" then depth += 1
            when "]", ")", "}" then depth -= 1
            end
          end
          [depth, quote, escaped]
        end

        def parse_aliases
          each_top_level_statement do |statement, indices|
            next unless statement[:kind] == :assignment

            lhs = statement[:lhs].to_s
            raw = lhs.strip
            constant = @type_names[raw]
            unless constant
              record_top_level_ignored(statement, indices)
              next
            end
            node = PythonAst.parse(statement[:rhs])
            spec = interpret_type(node, "type alias #{raw}")
            if spec[:collection] || spec[:value_set].any? || spec[:unsupported]
              @report.add(
                construct: "type alias", location: "type alias #{raw}",
                disposition: "refused",
                detail: "only scalar type aliases map to LML data_type declarations"
              )
              @type_names.delete(raw)
              next
            end
            @schema.types << Interop::TypeDef.new(
              name: constant,
              base: spec[:base_type],
              description: spec[:description],
              facets: spec[:properties].merge(spec[:pattern] ? { "pattern" => spec[:pattern] } : {}),
            )
          end
        end

        def record_top_level_ignored(statement, indices)
          return if statement[:kind] == :import

          if statement[:kind] == :definition
            @report.add(
              construct: "function", location: "line #{indices.first + 1}",
              disposition: "ignored",
              detail: "module-level Python function is not a model declaration"
            )
          elsif statement[:kind] == :statement
            @report.add(
              construct: "statement", location: "line #{indices.first + 1}",
              disposition: "ignored",
              detail: "module-level Python statement is not a model declaration"
            )
          end
        end

        # -- classes -------------------------------------------------

        def parse_classes
          @blocks.each do |block|
            case block[:kind]
            when :enum then parse_enum(block)
            when :root_model then report_root_model(block)
            when :model then parse_model(block, pydantic: true)
            else
              inherits_model = block[:bases].any? do |base|
                @class_names.key?(base_name(base))
              end
              parse_model(block, pydantic: inherits_model)
            end
          end
        end

        def report_root_model(block)
          @report.add(
            construct: "RootModel", location: "class #{block[:raw_name]}",
            disposition: "refused",
            detail: "Pydantic RootModel wraps the document root; LML models declare object classes"
          )
        end

        def parse_model(block, pydantic:)
          raw_name = block[:raw_name]
          name = @class_names[raw_name]
          unless pydantic
            @report.add(
              construct: "class", location: "class #{raw_name}",
              disposition: "refused",
              detail: "class does not inherit BaseModel or Enum; skipped"
            )
            return
          end

          parent = read_parent(block, raw_name)
          klass = Interop::ClassDef.new(name: name, parent: parent)
          body_start = block[:index] + 1
          body_end = block[:end]
          first_body = find_body_indent(body_start, body_end)
          index = body_start
          first_statement = true
          while index < body_end
            raw = @lines[index]
            stripped = PythonAst.strip_comment(raw)
            if stripped.strip.empty?
              index += 1
              next
            end
            indent = indent_of(raw)
            if indent > (first_body || 0)
              index += 1
              next
            end
            if stripped.lstrip.start_with?('"""', "'''") && first_statement
              text, index = read_docstring(index, body_end)
              klass.description = text unless text.empty?
              first_statement = false
              next
            end
            first_statement = false
            head = stripped.lstrip
            if head.start_with?("@")
              index = parse_decorated_member(index, body_end, raw_name)
              next
            end
            if head.match?(/\A(?:async\s+)?def\s/)
              index = parse_decorated_member(index, body_end, raw_name)
              next
            end
            if head.start_with?("class ")
              index = consume_indented_block(index)
              @report.add(
                construct: "nested class", location: "class #{raw_name}",
                disposition: "refused",
                detail: "nested class declarations are not represented in LML"
              )
              next
            end
            if head.start_with?("model_config") && head.match?(/\Amodel_config\s*(?::|=)/)
              logical, index, indices = join_logical_lines(index)
              parse_model_config(logical, raw_name, indices)
              index += 1
              next
            end
            if head == "class Config:" || head.start_with?("class Config(")
              index = consume_indented_block(index)
              @report.add(
                construct: "class Config", location: "class #{raw_name}",
                disposition: "refused",
                detail: "Pydantic v1 inner Config class is not represented in LML"
              )
              next
            end
            if SKIPPED_HEADS.include?(head)
              index += 1
              next
            end
            if head.match?(/\A(?:if|for|while|with|try)\b/) && head.rstrip.end_with?(":")
              index = consume_indented_block(index)
              @report.add(
                construct: "statement", location: "class #{raw_name}",
                disposition: "refused",
                detail: "control-flow statement in a model body is not represented in LML"
              )
              next
            end
            logical, last_index, indices = join_logical_lines(index)
            add_model_field(klass, logical, raw_name, indices)
            index = last_index + 1
          end
          @schema.classes << klass
        end

        def read_parent(block, raw_name)
          parents = block[:bases].reject do |base|
            name = base_name(base)
            BASE_MIXINS.include?(name)
          end
          parent = nil
          parents.each do |base|
            parent_name = base_name(base)
            if parent_name == "Generic"
              @report.add(
                construct: "Generic", location: "class #{raw_name}",
                disposition: "refused",
                detail: "generic Pydantic models are not represented in LML"
              )
              next
            end
            mapped = @class_names[parent_name]
            if mapped.nil?
              @report.add(
                construct: "base class", location: "class #{raw_name}",
                disposition: "refused",
                detail: "base class #{base.inspect} is not a model declared in this source"
              )
              next
            end
            if parent
              @report.add(
                construct: "multiple inheritance", location: "class #{raw_name}",
                disposition: "refused",
                detail: "only the first base class is kept; LML supports single inheritance"
              )
            else
              parent = mapped
            end
          end
          parent
        end

        def find_body_indent(start_index, end_index)
          (start_index...end_index).each do |index|
            raw = @lines[index]
            next if PythonAst.strip_comment(raw).strip.empty?

            return indent_of(raw)
          end
          nil
        end

        def parse_decorated_member(index, body_end, raw_name)
          decorators = []
          while index < body_end
            line = PythonAst.strip_comment(@lines[index]).lstrip
            if line.start_with?("@")
              decorators << line
              index += 1
            else
              break
            end
          end
          if index >= body_end
            report_decorator_only(decorators, raw_name)
            return index
          end
          def_line = PythonAst.strip_comment(@lines[index]).lstrip
          name = def_line[/\A(?:async\s+)?def\s+([A-Za-z_]\w*)/, 1] || "(unknown)"
          block_end = consume_indented_block(index)
          validator = decorators.any? do |decorator|
            VALIDATOR_DECORATORS.any? { |kind| decorator.match?(/\A@\w*#{kind}\b/) }
          end
          if validator
            @report.add(
              construct: "validator", location: "class #{raw_name}.#{name}",
              disposition: "refused",
              detail: "imperative Pydantic validator is not portable to LML; " \
                      "declare Field constraints (pattern, ge, le, min_length, max_length) instead"
            )
          else
            @report.add(
              construct: "method", location: "class #{raw_name}.#{name}",
              disposition: "refused",
              detail: "class method is not represented in LML"
            )
          end
          block_end
        end

        def report_decorator_only(decorators, raw_name)
          return if decorators.empty?

          @report.add(
            construct: "decorator", location: "class #{raw_name}",
            disposition: "refused",
            detail: "decorator without a member is not represented in LML"
          )
        end

        def parse_model_config(logical, raw_name, indices)
          _lhs, rhs = PythonAst.split_assignment(logical)
          node = PythonAst.parse(rhs.to_s)
          entries = config_entries(node)
          if entries.nil?
            @report.add(
              construct: "model_config", location: "class #{raw_name}",
              disposition: "refused",
              detail: "unrecognized model_config expression on line #{indices.first + 1}"
            )
            return
          end
          entries.each do |key, value|
            if key == "populate_by_name"
              @report.add(
                construct: "model_config.populate_by_name",
                location: "class #{raw_name}",
                disposition: "normalized",
                detail: "populate_by_name is implied by LML wire mappings",
              )
            else
              @report.add(
                construct: "model_config.#{key}",
                location: "class #{raw_name}",
                disposition: "refused",
                detail: "Pydantic model configuration #{key.inspect} (#{value.inspect}) " \
                        "is not represented in LML",
              )
            end
          end
        end

        def config_entries(node)
          if node[:kind] == :call && callee_name(node[:callee]) == "ConfigDict"
            node[:kwargs].transform_values { |value| literal_value(value).last }
          elsif node[:kind] == :dict
            entries = {}
            node[:entries].each do |key_node, value_node|
              ok, key = literal_value(key_node)
              return nil unless ok && key.is_a?(String)

              entries[key] = literal_value(value_node).last
            end
            entries
          end
        end

        # -- enums ---------------------------------------------------

        def parse_enum(block)
          raw_name = block[:raw_name]
          name = @enum_names[raw_name]
          if block[:enum_int]
            @report.add(
              construct: "IntEnum", location: "class #{raw_name}",
              disposition: "refused",
              detail: "integer enums are not represented in LML; only string enums map to LML enums"
            )
            return
          end

          enum = Interop::EnumDef.new(name: name)
          seen = []
          body_start = block[:index] + 1
          body_end = block[:end]
          first_body = find_body_indent(body_start, body_end)
          index = body_start
          first_statement = true
          while index < body_end
            raw = @lines[index]
            stripped = PythonAst.strip_comment(raw)
            if stripped.strip.empty?
              index += 1
              next
            end
            if indent_of(raw) > (first_body || 0)
              index += 1
              next
            end
            if stripped.lstrip.start_with?('"""', "'''") && first_statement
              text, index = read_docstring(index, body_end)
              enum.description = text unless text.empty?
              first_statement = false
              next
            end
            first_statement = false
            head = stripped.lstrip
            if SKIPPED_HEADS.include?(head)
              index += 1
              next
            end
            if head.start_with?("@") || head.match?(/\A(?:async\s+)?def\s/)
              index = parse_decorated_member(index, body_end, raw_name)
              next
            end
            if head.start_with?("class ")
              index = consume_indented_block(index)
              @report.add(
                construct: "nested class", location: "class #{raw_name}",
                disposition: "refused",
                detail: "nested declarations are not represented in LML enums"
              )
              next
            end
            logical, last_index, indices = join_logical_lines(index)
            record_enum_member(enum, logical, raw_name, seen, indices)
            index = last_index + 1
          end
          if enum.values.empty?
            @report.add(
              construct: "enum", location: "class #{raw_name}",
              disposition: "refused",
              detail: "empty enum has no members and cannot be compiled by LML"
            )
            return
          end
          @schema.enums << enum
        end

        def record_enum_member(enum, logical, raw_name, seen, indices)
          lhs, rhs = PythonAst.split_assignment(logical)
          lhs = lhs.to_s.split(":", 2).first.to_s.strip
          unless lhs.match?(/\A[A-Za-z_]\w*\z/) && rhs
            @report.add(
              construct: "enum statement", location: "class #{raw_name}",
              disposition: "refused",
              detail: "enum body statement on line #{indices.first + 1} is not a member assignment"
            )
            return
          end
          node = PythonAst.parse(rhs)
          ok, value = literal_value(node)
          unless ok && value.is_a?(String)
            @report.add(
              construct: "enum member", location: "class #{raw_name}.#{lhs}",
              disposition: "refused",
              detail: "non-string enum members are not represented in LML"
            )
            return
          end
          value_name = value.empty? ? lhs : value
          if value_name != lhs
            @report.add(
              construct: "enum member", location: "class #{raw_name}.#{lhs}",
              disposition: "lossy",
              detail: "Python enum member #{lhs.inspect} has value #{value_name.inspect}; " \
                      "LML keeps the value name and the Python member name is not preserved"
            )
          end
          if seen.include?(value_name)
            @report.add(
              construct: "enum member", location: "class #{raw_name}.#{lhs}",
              disposition: "refused",
              detail: "duplicate enum value #{value_name.inspect}"
            )
            return
          end
          seen << value_name
          enum.values << Interop::EnumValue.new(name: value_name)
        end

        # -- fields --------------------------------------------------

        def add_model_field(klass, logical, raw_name, indices)
          location = "class #{raw_name}"
          lhs, rhs = PythonAst.split_assignment(logical)
          match = lhs.match(/\A([A-Za-z_]\w*)\s*:\s*(.+)\z/m)
          unless match
            if lhs.to_s.match?(/\A[A-Za-z_]\w*\s*=\s*/)
              @report.add(
                construct: "class assignment", location: location,
                disposition: "ignored",
                detail: "unannotated class assignment on line #{indices.first + 1} is not a Pydantic field"
              )
            else
              @report.add(
                construct: "statement", location: location,
                disposition: "refused",
                detail: "unrecognized class body statement on line #{indices.first + 1}"
              )
            end
            return
          end
          field_name = match[1]
          annotation_text = match[2].strip
          if field_name.start_with?("_")
            @report.add(
              construct: "private attribute", location: "#{location}.#{field_name}",
              disposition: "refused",
              detail: "private attributes are not represented in LML"
            )
            return
          end
          if annotation_text.start_with?("ClassVar")
            @report.add(
              construct: "ClassVar", location: "#{location}.#{field_name}",
              disposition: "ignored",
              detail: "ClassVar is not a Pydantic model field"
            )
            return
          end

          annotation = PythonAst.parse(annotation_text)
          spec = interpret_type(annotation, "#{location}.#{field_name}")
          return if spec[:collection] == :dict

          default_info = if rhs.nil?
                           spec[:default_info] || {}
                         else
                           raw_default = interpret_default(rhs, "#{location}.#{field_name}")
                           if raw_default.key?(:options)
                             merge_field_default!(spec, raw_default, "#{location}.#{field_name}")
                             spec[:default_info] || {}
                           else
                             raw_default
                           end
                         end
          attribute = build_attribute(field_name, spec, default_info,
                                      "#{location}.#{field_name}")
          return if attribute.nil?

          wire = spec[:alias]
          if wire && !wire.empty? && wire != attribute.name
            entries = klass.mappings["json"] ||= {}
            entries[wire] = attribute.name
          end
          klass.attributes << attribute
        end

        def build_attribute(name, spec, default_info, location)
          if default_info[:unsupported]
            @report.add(
              construct: "default", location: location, disposition: "refused",
              detail: default_info[:detail] || "unsupported default expression"
            )
          end

          values = spec[:value_set]
          properties = spec[:properties].dup
          properties["nullable"] = true if spec[:nullable]
          if spec[:collection] && spec[:collection] != :list
            properties["collection_kind"] = spec[:collection].to_s
          end

          default_set, default, required =
            resolve_default(spec, default_info, location)
          if default_set && default.nil?
            properties["nullable"] = true
          end

          collection = !spec[:collection].nil?
          min = required ? 1 : 0
          max = collection ? nil : 1
          Interop::AttributeDef.new(
            name: name,
            type: spec[:base_type],
            min: min,
            max: max,
            description: spec[:description],
            pattern: spec[:pattern],
            default: default,
            default_set: default_set,
            properties: properties,
            value_set: values,
          )
        end

        def resolve_default(spec, default_info, location)
          if default_info[:unsupported]
            return [false, nil, false]
          end

          factory = default_info[:factory]
          if factory
            if COLLECTION_FACTORIES.include?(factory)
              @report.add(
                construct: "default_factory", location: location,
                disposition: "normalized",
                detail: "default_factory=#{factory} is represented by an optional collection"
              )
              return [false, nil, false]
            end
            @report.add(
              construct: "default_factory", location: location,
              disposition: "refused",
              detail: "default_factory=#{factory} is not portable to LML"
            )
            return [false, nil, false]
          end

          if default_info[:required]
            return [false, nil, true]
          end

          return [false, nil, true] unless default_info.key?(:value)

          value = default_info[:value]
          if spec[:collection]
            if value.is_a?(Array) && value.empty?
              @report.add(
                construct: "default", location: location,
                disposition: "normalized",
                detail: "empty collection default is represented by an optional collection"
              )
              return [false, nil, false]
            end
            @report.add(
              construct: "default", location: location,
              disposition: "refused",
              detail: "collection default values are not portable to LML"
            )
            return [false, nil, false]
          end
          if value.is_a?(Array) || value.is_a?(::Hash)
            @report.add(
              construct: "default", location: location,
              disposition: "refused",
              detail: "structured default values are not portable to LML"
            )
            return [false, nil, false]
          end
          [true, value, false]
        end

        def interpret_default(rhs, location)
          node = PythonAst.parse(rhs)
          interpret_default_node(node, location)
        end

        def interpret_default_node(node, location)
          return { required: true } if node[:kind] == :ellipsis

          if node[:kind] == :call && callee_name(node[:callee]) == "Field"
            return interpret_field_call(node, location)
          end

          ok, value = literal_value(node)
          if ok
            return { value: value }
          end
          if node[:kind] == :name
            return { unsupported: true, detail: "default expression #{node[:name].inspect} is not a literal" }
          end

          { unsupported: true, detail: "default expression is not a portable literal" }
        end

        def interpret_field_call(node, _location)
          spec = {
            default_value: nil, default_present: false,
            required: false, factory: nil, unsupported: false,
            detail: nil, options: {}, alias: nil, description: nil,
            pattern: nil
          }
          unless node[:args].empty?
            arg = node[:args].first
            if node[:args].length > 1
              spec[:unsupported] = true
              spec[:detail] = "Field() accepts one positional default argument"
            end
            if arg[:kind] == :ellipsis
              spec[:required] = true
            else
              ok, value = literal_value(arg)
              if ok
                spec[:default_value] = value
                spec[:default_present] = true
              else
                spec[:unsupported] = true
                spec[:detail] = "Field() positional default is not a literal"
              end
            end
          end
          node[:kwargs].each do |key, value_node|
            if key == "default"
              if value_node[:kind] == :ellipsis
                spec[:required] = true
              else
                ok, value = literal_value(value_node)
                if ok
                  spec[:default_value] = value
                  spec[:default_present] = true
                else
                  spec[:unsupported] = true
                  spec[:detail] = "Field(default=...) is not a literal"
                end
              end
            elsif key == "default_factory"
              spec[:factory] = callee_name(value_node) || value_node[:raw].to_s
            elsif key == "description"
              ok, value = literal_value(value_node)
              spec[:description] = value.to_s if ok
            elsif key == "alias"
              ok, value = literal_value(value_node)
              spec[:alias] = value.to_s if ok
            elsif key == "pattern"
              ok, value = literal_value(value_node)
              if ok
                spec[:pattern] = value.to_s
              else
                spec[:unsupported] = true
                spec[:detail] = "Field(pattern=...) must be a string literal"
              end
            elsif NUMERIC_FIELD_OPTIONS.key?(key)
              ok, value = literal_value(value_node)
              if ok && value.is_a?(Numeric)
                spec[:options][NUMERIC_FIELD_OPTIONS[key]] = value
              else
                spec[:unsupported] = true
                spec[:detail] = "Field(#{key}=...) must be numeric"
              end
            elsif key == "alias_priority"
              spec[:options]["__ignored_alias_priority"] = true
            elsif REFUSED_FIELD_OPTIONS.include?(key)
              spec[:options]["__refused_#{key}"] = true
            elsif LOSSY_FIELD_OPTIONS.include?(key)
              spec[:options]["__lossy_#{key}"] = true
            else
              spec[:options]["__refused_#{key}"] = true
            end
          end
          spec
        end

        def merge_field_default!(spec, call_info, location)
          apply_field_option_findings(call_info, location)
          spec[:properties].merge!(call_info[:options].reject do |key, _|
            key.start_with?("__")
          end)
          spec[:description] ||= call_info[:description]
          spec[:alias] ||= call_info[:alias]
          spec[:pattern] ||= call_info[:pattern]
          if call_info[:default_present] || call_info[:required] || call_info[:factory]
            spec[:default_info] = {
              value: call_info[:default_value],
              required: call_info[:required],
              factory: call_info[:factory],
              unsupported: call_info[:unsupported],
              detail: call_info[:detail],
            }
          elsif call_info[:unsupported]
            spec[:default_info] = {
              unsupported: true, detail: call_info[:detail]
            }
          end
          spec
        end

        def apply_field_option_findings(call_info, location)
          call_info[:options].each_key do |key|
            if key == "__ignored_alias_priority"
              next
            elsif key.start_with?("__refused_")
              name = key.delete_prefix("__refused_")
              detail = if REFUSED_FIELD_OPTIONS.include?(name)
                         "Field(#{name}=...) is a Pydantic validation option with no LML counterpart"
                       else
                         "Field option #{name.inspect} is not represented in LML"
                       end
              @report.add(
                construct: "Field.#{name}", location: location,
                disposition: "refused", detail: detail
              )
            elsif key.start_with?("__lossy_")
              name = key.delete_prefix("__lossy_")
              @report.add(
                construct: "Field.#{name}", location: location,
                disposition: "lossy",
                detail: "Field metadata #{name.inspect} is not represented in LML"
              )
            end
          end
        end

        # -- type interpretation -------------------------------------

        def empty_spec
          {
            base_type: "String",
            collection: nil,
            nullable: false,
            value_set: [],
            properties: {},
            pattern: nil,
            description: nil,
            alias: nil,
            default_info: {},
            unsupported: false,
          }
        end

        def interpret_type(node, location)
          spec = empty_spec
          apply_type_node(spec, node, location)
          spec
        end

        def apply_type_node(spec, node, location)
          return spec if node.nil?

          case node[:kind]
          when :name then apply_named_type(spec, node[:name], location)
          when :attr then apply_named_type(spec, node[:name], location)
          when :string then apply_named_type(spec, node[:value], location)
          when :union then apply_union(spec, node[:options], location)
          when :subscript then apply_subscript(spec, node, location)
          when :call then apply_type_call(spec, node, location)
          when :none, :list, :dict, :int, :float, :bool, :ellipsis
            refuse_type(spec, location, "annotation is not a type expression")
          else
            refuse_type(spec, location, "unsupported annotation expression")
          end
          spec
        end

        def refuse_type(spec, location, detail)
          spec[:unsupported] = true
          @report.add(
            construct: "type", location: location, disposition: "refused",
            detail: detail
          )
        end

        def apply_union(spec, options, location)
          none_nodes, type_nodes = options.partition { |option| none_node?(option) }
          if type_nodes.length > 1
            refuse_type(
              spec, location,
              "Union of #{type_nodes.length} non-None types is not represented in LML"
            )
          end
          spec[:nullable] = true unless none_nodes.empty?
          apply_type_node(spec, type_nodes.first, location) if type_nodes.first
        end

        def none_node?(node)
          node && (node[:kind] == :none ||
            (node[:kind] == :name && %w[None NoneType].include?(node[:name])))
        end

        def apply_subscript(spec, node, location)
          base = callee_name(node[:base])
          args = node[:args]
          case base
          when "Optional"
            if args.length == 1
              spec[:nullable] = true
              apply_type_node(spec, args.first, location)
            else
              refuse_type(spec, location, "Optional expects one type argument")
            end
          when "Union"
            apply_union(spec, args, location)
          when "Literal"
            apply_literal(spec, args, location)
          when *LIST_GENERICS
            if base != "list" && base != "List"
              @report.add(
                construct: "type", location: location, disposition: "normalized",
                detail: "#{base}[...] normalized to list[...]"
              )
            end
            spec[:collection] = :list
            apply_collection_item(spec, args, location, base)
          when *SET_GENERICS
            spec[:collection] = base.include?("frozen") || base == "FrozenSet" ? :frozenset : :set
            apply_collection_item(spec, args, location, base)
          when "tuple", "Tuple"
            if args.length == 2 && args[1][:kind] == :ellipsis
              spec[:collection] = :tuple
              apply_type_node(spec, args[0], location)
            elsif args.empty?
              untyped_collection(spec, :tuple, location)
            else
              refuse_type(
                spec, location,
                "fixed or heterogeneous tuple types are not represented in LML"
              )
            end
          when *DICT_GENERICS
            spec[:collection] = :dict
            refuse_type(
              spec, location,
              "dict/mapping fields are not represented in LML"
            )
          when "Annotated"
            apply_annotated(spec, args, location)
          else
            refuse_type(spec, location, "generic type #{base}[...] is not supported")
          end
        end

        def apply_collection_item(spec, args, location, base)
          if args.empty?
            @report.add(
              construct: "type", location: location, disposition: "normalized",
              detail: "untyped #{base} collection maps to list of String"
            )
            spec[:base_type] = "String"
          elsif args.length > 1
            refuse_type(spec, location, "#{base} expects one item type argument")
          else
            apply_type_node(spec, args.first, location)
          end
        end

        def apply_literal(spec, args, location)
          values = []
          non_string = false
          args.each do |arg|
            ok, value = literal_value(arg)
            unless ok
              refuse_type(
                spec, location,
                "Literal members must be string, number, or boolean literals"
              )
              return
            end
            non_string = true unless value.is_a?(String)
            values << value.to_s
          end
          if non_string
            @report.add(
              construct: "Literal", location: location, disposition: "lossy",
              detail: "non-string Literal values become string enum members in LML"
            )
          end
          spec[:value_set] = values
          spec[:base_type] = "String"
        end

        def apply_annotated(spec, args, location)
          if args.empty?
            refuse_type(spec, location, "Annotated expects a type argument")
            return
          end
          apply_type_node(spec, args[0], location)
          args[1..].each do |metadata|
            apply_annotation_metadata(spec, metadata, location)
          end
        end

        def apply_annotation_metadata(spec, node, location)
          unless node[:kind] == :call
            refuse_type(spec, location, "unsupported Annotated metadata")
            return
          end

          callee = callee_name(node[:callee])
          case callee
          when "Field"
            info = interpret_field_call(node, location)
            merge_field_default!(spec, info, location)
          when "StringConstraints"
            apply_string_constraints(spec, node[:kwargs], location)
          else
            refuse_type(spec, location, "unsupported Annotated metadata #{callee.inspect}")
          end
        end

        def apply_string_constraints(spec, kwargs, location)
          kwargs.each do |key, value_node|
            case key
            when "pattern"
              ok, value = literal_value(value_node)
              spec[:pattern] = value.to_s if ok
            when "min_length", "max_length"
              ok, value = literal_value(value_node)
              spec[:properties][key] = value if ok && value.is_a?(Integer)
            when "strip_whitespace", "to_lower", "to_upper"
              unless literal_value(value_node).last == false
                @report.add(
                  construct: "StringConstraints.#{key}", location: location,
                  disposition: "refused",
                  detail: "StringConstraints.#{key} is not represented in LML"
                )
              end
            when "strict"
              @report.add(
                construct: "StringConstraints.strict", location: location,
                disposition: "lossy",
                detail: "strict string constraints are not represented in LML"
              )
            else
              @report.add(
                construct: "StringConstraints.#{key}", location: location,
                disposition: "refused",
                detail: "StringConstraints option #{key.inspect} is not represented in LML"
              )
            end
          end
          spec[:base_type] = "String"
        end

        def apply_type_call(spec, node, location)
          callee = callee_name(node[:callee])
          case callee
          when "constr"
            spec[:base_type] = "String"
            apply_constraint_call(spec, node[:kwargs], location, "String")
          when "conint"
            spec[:base_type] = "Integer"
            apply_constraint_call(spec, node[:kwargs], location, "Integer")
          when "confloat"
            spec[:base_type] = "Float"
            apply_constraint_call(spec, node[:kwargs], location, "Float")
          when "conlist"
            spec[:collection] = :list
            apply_conlist(spec, node, location)
          else
            refuse_type(spec, location, "type call #{callee.inspect} is not supported")
          end
        end

        def apply_constraint_call(spec, kwargs, location, kind)
          kwargs.each do |key, value_node|
            if NUMERIC_FIELD_OPTIONS.key?(key)
              ok, value = literal_value(value_node)
              if ok && value.is_a?(Numeric)
                spec[:properties][NUMERIC_FIELD_OPTIONS[key]] = value
              else
                refuse_type(spec, location, "#{kind} constraint #{key} must be numeric")
              end
            elsif PATTERN_KEYS.include?(key)
              ok, value = literal_value(value_node)
              spec[:pattern] = value.to_s if ok
            elsif key == "strict"
              @report.add(
                construct: "constraint", location: location,
                disposition: "lossy",
                detail: "strict typing is not represented in LML"
              )
            elsif key == "multiple_of"
              refuse_type(spec, location, "multiple_of is not represented in LML")
            else
              refuse_type(spec, location, "constraint #{key.inspect} is not supported")
            end
          end
        end

        def apply_conlist(spec, node, location)
          if node[:args].empty?
            spec[:base_type] = "String"
            @report.add(
              construct: "type", location: location, disposition: "normalized",
              detail: "conlist without an item type maps to list of String"
            )
          else
            apply_type_node(spec, node[:args].first, location)
          end
          node[:kwargs].each do |key, value_node|
            ok, value = literal_value(value_node)
            if LENGTH_KEYS.include?(key) && ok && value.is_a?(Integer)
              spec[:properties][key] = value
            else
              refuse_type(spec, location, "conlist option #{key.inspect} is not supported")
            end
          end
        end

        def apply_named_type(spec, raw, location)
          name = raw.to_s.split(".").last.to_s
          if PYTHON_TO_LML.key?(name)
            spec[:base_type] = PYTHON_TO_LML[name]
            return
          end
          if LOSSY_TYPE_MAPPINGS.key?(name)
            mapped, detail = LOSSY_TYPE_MAPPINGS[name]
            spec[:base_type] = mapped
            @report.add(
              construct: "type", location: location, disposition: "lossy",
              detail: detail
            )
            return
          end
          if CONSTRAINED_TYPES.key?(name)
            mapped, properties = CONSTRAINED_TYPES[name]
            spec[:base_type] = mapped
            spec[:properties].merge!(properties)
            return
          end
          if STRICT_TYPES.key?(name)
            spec[:base_type] = STRICT_TYPES[name]
            @report.add(
              construct: "type", location: location, disposition: "lossy",
              detail: "strict typing (#{name}) is not represented in LML"
            )
            return
          end

          case name
          when "list", "List", "Sequence", "Iterable" then return untyped_collection(spec, :list, location)
          when "set", "Set" then return untyped_collection(spec, :set, location)
          when "frozenset", "FrozenSet" then return untyped_collection(spec, :frozenset, location)
          when "tuple", "Tuple" then return untyped_collection(spec, :tuple, location)
          when "dict", "Dict", "Mapping", "MutableMapping"
            spec[:collection] = :dict
            refuse_type(spec, location, "dict/mapping fields are not represented in LML")
            return
          when "Any", "object"
            refuse_type(spec, location, "untyped Any/object maps to String in LML")
            spec[:base_type] = "String"
            return
          end

          mapped = @class_names[name] || @enum_names[name] || @type_names[name]
          if mapped
            spec[:base_type] = mapped
            return
          end

          refuse_type(spec, location, "unknown Python type #{raw.inspect}")
          spec[:base_type] = "String"
        end

        def untyped_collection(spec, kind, location)
          spec[:collection] = kind
          spec[:base_type] = "String"
          @report.add(
            construct: "type", location: location, disposition: "normalized",
            detail: "untyped collection maps to a collection of String"
          )
        end

        def callee_name(node)
          return nil if node.nil?

          case node[:kind]
          when :name then node[:name]
          when :attr then node[:name]
          end
        end

        def literal_value(node)
          return [false, nil] if node.nil?

          case node[:kind]
          when :string, :int, :float, :bool then [true, node[:value]]
          when :none then [true, nil]
          when :unary
            ok, value = literal_value(node[:operand])
            return [false, nil] unless ok && value.is_a?(Numeric)

            [true, node[:op] == "-" ? -value : value]
          when :list
            values = []
            node[:items].each do |item|
              ok, value = literal_value(item)
              return [false, nil] unless ok

              values << value
            end
            [true, values]
          when :dict then [false, nil]
          else [false, nil]
          end
        end

        # -- docs ----------------------------------------------------

        def read_docstring(index, body_end)
          raw = @lines[index]
          indent = indent_of(raw)
          stripped = raw.strip
          delimiter = stripped.start_with?('"""') ? '"""' : "'''"
          rest = stripped[3..].to_s
          if (closing = rest.index(delimiter))
            return [rest[0...closing].strip, index + 1]
          end

          collected = [rest]
          index += 1
          while index < body_end
            line = @lines[index]
            if (closing = line.index(delimiter))
              collected << line[0...closing]
              return [dedent(collected.join("\n"), indent).strip, index + 1]
            end
            collected << line
            index += 1
          end
          [dedent(collected.join("\n"), indent).strip, index]
        end

        def dedent(text, indent)
          text.lines.map do |line|
            line.sub(/\A\s{0,#{indent}}/, "")
          end.join
        end

        # -- block helpers -------------------------------------------

        def consume_indented_block(index)
          base = indent_of(@lines[index])
          cursor = index + 1
          while cursor < @lines.length
            line = @lines[cursor]
            stripped = PythonAst.strip_comment(line)
            if stripped.strip.empty?
              cursor += 1
              next
            end
            break if indent_of(line) <= base

            cursor += 1
          end
          cursor
        end

        def indent_of(line)
          line.to_s[/\A */].length
        end

        def assign_schema_name
          raw = @model_name || "PydanticModels"
          name = Interop::Naming.word_name(raw)
          if name != raw
            @report.add(
              construct: "name", location: "name", disposition: "normalized",
              detail: "model name #{raw.inspect} normalized to #{name.inspect} for LML"
            )
          end
          @schema.name = name
        end
      end
    end
  end
end
