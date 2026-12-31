# frozen_string_literal: true

module Lutaml
  module Lml
    module Pydantic
      # A tiny Python expression parser for the Pydantic v2 annotation and
      # literal subset the importer understands: names (with dotted
      # attributes), subscripts (list[T], Optional[T], ...), calls with
      # positional and keyword arguments (Field(...), constr(...)),
      # string/number/bool/None/ellipsis/list/dict literals, unary minus
      # and `|` unions. Anything outside that subset parses to an
      # `:unsupported` node so the caller reports it instead of guessing.
      module PythonAst
        module_function

        ASSIGNMENT_EXCLUDED_PREVIOUS = %w[= ! < >].freeze
        QUOTE_CHARS = ['"', "'"].freeze
        SIGN_CHARS = ["-", "+"].freeze

        # @param text [String]
        # @return [Hash] AST node
        def parse(text)
          parser = Parser.new(text.to_s)
          node = parser.parse_expression
          parser.skip_space
          if parser.eof?
            node
          else
            { kind: :unsupported, raw: text.to_s }
          end
        rescue StandardError
          { kind: :unsupported, raw: text.to_s }
        end

        # Split +text+ on top-level +separator+ characters (outside
        # brackets, braces, parentheses and string literals).
        def split_top_level(text, separator = ",")
          parts = []
          current = +""
          depth = 0
          quote = nil
          escaped = false
          text.to_s.each_char do |char|
            if quote
              current << char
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
            when "'", '"'
              quote = char
              current << char
            when "[", "(", "{" then depth += 1
            when "]", ")", "}" then depth -= 1
            else
              if char == separator && depth.zero?
                parts << current.strip
                current = +""
                next
              end
            end
            current << char
          end
          parts << current.strip unless current.strip.empty?
          parts
        end

        # Split a field line at its first top-level single `=` (skipping
        # ==, !=, <=, >= and => in strings).
        def split_assignment(text)
          depth = 0
          quote = nil
          escaped = false
          chars = text.to_s.chars
          chars.each_with_index do |char, index|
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
            when "="
              next unless depth.zero?

              previous = index.positive? ? chars[index - 1] : nil
              following = chars[index + 1]
              next if ASSIGNMENT_EXCLUDED_PREVIOUS.include?(previous) || following == "="

              return [text.to_s[0...index].strip, text.to_s[(index + 1)..].strip]
            end
          end
          [text.to_s.strip, nil]
        end

        # Remove a trailing `# comment` outside string literals.
        def strip_comment(line)
          quote = nil
          escaped = false
          result = +""
          line.to_s.each_char do |char|
            if quote
              result << char
              if escaped
                escaped = false
              elsif char == "\\"
                escaped = true
              elsif char == quote
                quote = nil
              end
            elsif char == "#"
              break
            else
              result << char
              quote = char if QUOTE_CHARS.include?(char)
            end
          end
          result.rstrip
        end

        class Parser
          def initialize(text)
            @text = text
            @index = 0
          end

          def eof?
            @index >= @text.length
          end

          def skip_space
            while @index < @text.length && @text[@index].match?(/\s/)
              @index += 1
            end
          end

          def peek
            @text[@index]
          end

          def parse_expression
            left = parse_atom
            skip_space
            options = [left]
            while peek == "|"
              @index += 1
              options << parse_atom
              skip_space
            end
            options.length == 1 ? left : { kind: :union, options: options }
          end

          def parse_atom
            skip_space
            node = parse_primary
            loop do
              skip_space
              case peek
              when "."
                @index += 1
                name = parse_identifier
                node = { kind: :attr, base: node, name: name }
              when "["
                @index += 1
                args = parse_argument_list("]")
                node = { kind: :subscript, base: node, args: args }
              when "("
                @index += 1
                args, kwargs = parse_call_arguments
                node = { kind: :call, callee: node, args: args, kwargs: kwargs }
              else
                break
              end
            end
            node
          end

          def parse_primary
            skip_space
            char = peek
            if char.nil?
              return { kind: :unsupported, raw: "" }
            elsif QUOTE_CHARS.include?(char)
              node = parse_string
              return node if node
            elsif @text[@index, 3] == "..."
              @index += 3
              return { kind: :ellipsis }
            elsif char == "["
              @index += 1
              items = parse_argument_list("]")
              return { kind: :list, items: items }
            elsif char == "{"
              return parse_dict
            elsif char == "("
              @index += 1
              inner = parse_expression
              skip_space
              if peek == ")"
                @index += 1
                return inner
              end
              return { kind: :unsupported, raw: @text }
            elsif SIGN_CHARS.include?(char)
              @index += 1
              operand = parse_atom
              return { kind: :unary, op: char, operand: operand }
            elsif char.match?(/[0-9]/)
              return parse_number
            elsif char.match?(/[rRbBuUfF]/) && %w[' "].include?(@text[@index + 1])
              node = parse_string
              return node if node
            elsif char.match?(/[A-Za-z_]/)
              identifier = parse_identifier
              return keyword_node(identifier)
            end

            { kind: :unsupported, raw: @text[@index..] }
          end

          def parse_argument_list(closing)
            items = []
            skip_space
            if peek == closing
              @index += 1
              return items
            end
            loop do
              items << parse_expression
              skip_space
              if peek == ","
                @index += 1
                skip_space
                if peek == closing
                  @index += 1
                  return items
                end
              elsif peek == closing
                @index += 1
                return items
              else
                raise ArgumentError, "unterminated list"
              end
            end
          end

          def parse_call_arguments
            args = []
            kwargs = {}
            skip_space
            if peek == ")"
              @index += 1
              return [args, kwargs]
            end
            loop do
              skip_space
              if @text[@index, 2] == "**" || peek == "*"
                raise ArgumentError, "starred argument"
              end

              if keyword_ahead?
                name = parse_identifier
                skip_space
                @index += 1 # "="
                kwargs[name] = parse_expression
              else
                args << parse_expression
              end
              skip_space
              if peek == ","
                @index += 1
                skip_space
                if peek == ")"
                  @index += 1
                  return [args, kwargs]
                end
              elsif peek == ")"
                @index += 1
                return [args, kwargs]
              else
                raise ArgumentError, "unterminated call"
              end
            end
          end

          def keyword_ahead?
            saved = @index
            skip_space
            return false unless peek&.match?(/[A-Za-z_]/)

            parse_identifier
            skip_space
            result = peek == "=" && @text[@index, 2] != "=="
            @index = saved
            result
          rescue ArgumentError
            @index = saved
            false
          end

          def parse_string
            prefix = ""
            if %w[r u f b].include?(peek.to_s.downcase) &&
                %w[' "].include?(@text[@index + 1])
              prefix = peek
              @index += 1
              return { kind: :unsupported, raw: @text } if prefix.downcase == "f"
            end
            quote = peek
            @index += 1
            result = +""
            while @index < @text.length
              char = @text[@index]
              if char == "\\"
                @index += 1
                next_char = @text[@index]
                result << unescape(next_char, prefix.downcase == "r")
                @index += 1
              elsif char == quote
                @index += 1
                return { kind: :string, value: result }
              else
                result << char
                @index += 1
              end
            end
            nil
          end

          def unescape(char, raw)
            return "\\#{char}" if raw

            case char
            when "n" then "\n"
            when "t" then "\t"
            when "r" then "\r"
            when "\\" then "\\"
            when "'" then "'"
            when '"' then '"'
            else char.to_s
            end
          end

          def parse_number
            match = @text[@index..].match(/\A-?(?:\d+\.\d+|\d+)(?:[eE][+-]?\d+)?/)
            @index += match[0].length
            if match[0].include?(".") || match[0].match?(/[eE]/)
              { kind: :float, value: match[0].to_f }
            else
              { kind: :int, value: match[0].to_i }
            end
          end

          def parse_dict
            @index += 1
            entries = {}
            skip_space
            if peek == "}"
              @index += 1
              return { kind: :dict, entries: entries }
            end
            loop do
              key = parse_expression
              skip_space
              raise ArgumentError, "expected colon" unless peek == ":"

              @index += 1
              value = parse_expression
              entries[key] = value
              skip_space
              if peek == ","
                @index += 1
                skip_space
                if peek == "}"
                  @index += 1
                  return { kind: :dict, entries: entries }
                end
              elsif peek == "}"
                @index += 1
                return { kind: :dict, entries: entries }
              else
                raise ArgumentError, "unterminated dict"
              end
            end
          end

          def parse_identifier
            match = @text[@index..].match(/\A[A-Za-z_][A-Za-z0-9_]*/)
            raise ArgumentError, "expected identifier" unless match

            @index += match[0].length
            match[0]
          end

          def keyword_node(identifier)
            case identifier
            when "True" then { kind: :bool, value: true }
            when "False" then { kind: :bool, value: false }
            when "None" then { kind: :none }
            else { kind: :name, name: identifier }
            end
          end
        end
      end
    end
  end
end
