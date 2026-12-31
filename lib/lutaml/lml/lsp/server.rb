# frozen_string_literal: true

module Lutaml
  module Lml
    module Lsp
      # The stdio JSON-RPC server. One message at a time; every document
      # change reparses the full text. Errors are contained per message
      # so a broken document never crashes the server.
      class Server
        WORD = /[A-Za-z0-9_:.-]/

        CAPABILITIES = {
          textDocumentSync: 1,
          documentSymbolProvider: true,
          definitionProvider: true,
          referencesProvider: true,
          hoverProvider: true,
          completionProvider: { triggerCharacters: [" ", ":"] },
          documentFormattingProvider: true,
          renameProvider: { prepareProvider: true },
          diagnosticProvider: {
            interFileDependencies: false,
            workspaceDiagnostics: false,
          },
        }.freeze

        def initialize(transport: Transport.new, store: Store.new)
          @transport = transport
          @store = store
          @shutdown = false
          @stopped = false
        end

        # Runs the message loop; returns the process exit code.
        def run
          until @stopped
            message = @transport.read_message
            break if message.nil?

            dispatch(message)
          end
          @shutdown ? 0 : 1
        end

        private

        def dispatch(message)
          id = message["id"]
          method = message["method"]
          params = message["params"] || {}

          case method
          when "initialize" then respond(id, initialize_result)
          when "initialized" then nil
          when "shutdown"
            @shutdown = true
            respond(id, nil)
          when "exit"
            @stopped = true
          when "textDocument/didOpen" then did_open(params)
          when "textDocument/didChange" then did_change(params)
          when "textDocument/didClose" then did_close(params)
          when "textDocument/diagnostic" then respond(id, diagnostic_report(params))
          when "textDocument/documentSymbol" then respond(id, document_symbols(params))
          when "textDocument/definition" then respond(id, definition(params))
          when "textDocument/references" then respond(id, references(params))
          when "textDocument/hover" then respond(id, hover(params))
          when "textDocument/completion" then respond(id, completion(params))
          when "textDocument/formatting" then respond(id, formatting(params))
          when "textDocument/prepareRename" then respond(id, prepare_rename(params))
          when "textDocument/rename" then respond(id, rename(params))
          else
            respond_error(id, -32_601, "Method not found: #{method}") unless id.nil?
          end
        rescue StandardError => e
          respond_error(id, -32_603, e.message) unless id.nil?
        end

        def initialize_result
          {
            capabilities: CAPABILITIES,
            # The LML namespace ships inside lutaml: the gem version is
            # the LML version (the standalone gem is retired).
            serverInfo: { name: "lutaml-lml-lsp", version: Lutaml::Model::VERSION },
          }
        end

        # ---- documents ----

        def did_open(params)
          document = params["textDocument"] || {}
          entry = @store.open(
            uri: document["uri"], text: document["text"].to_s,
            version: document["version"]
          )
          publish(entry)
        end

        def did_change(params)
          document = params["textDocument"] || {}
          changes = params["contentChanges"] || []
          text = changes.last.is_a?(Hash) ? changes.last["text"].to_s : ""
          entry = @store.change(
            uri: document["uri"], text: text, version: document["version"],
          )
          publish(entry) if entry
        end

        def did_close(params)
          document = params["textDocument"] || {}
          uri = document["uri"]
          @store.close(uri)
          @transport.write_message(
            jsonrpc: "2.0", method: "textDocument/publishDiagnostics",
            params: { uri: uri, diagnostics: [] }
          )
        end

        def publish(entry)
          @transport.write_message(
            jsonrpc: "2.0", method: "textDocument/publishDiagnostics",
            params: {
              uri: entry.uri,
              diagnostics: entry.diagnostics.map { |record| Conversions.diagnostic(record) },
            }
          )
        end

        def diagnostic_report(params)
          entry = entry_for(params)
          return { kind: "full", items: [] } unless entry

          {
            kind: "full",
            items: entry.diagnostics.map { |record| Conversions.diagnostic(record) },
          }
        end

        # ---- symbols ----

        def document_symbols(params)
          entry = entry_for(params)
          return [] unless entry&.model

          SymbolIndex.new(entry.model).entries.map do |symbol|
            {
              name: symbol.name,
              kind: SymbolIndex::KINDS.fetch(symbol.kind),
              location: location(entry.uri, symbol.position),
              containerName: symbol.container,
            }.compact
          end
        end

        def definition(params)
          entry = entry_for(params)
          return nil unless entry&.model

          position = params["position"]
          token, = token_span(entry, position)
          return nil if token.empty?

          index = SymbolIndex.new(entry.model)
          locations = resolve(index, token, position)
            .map { |symbol| location(entry.uri, symbol.position) }
          locations.empty? ? nil : locations
        end

        def references(params)
          entry = entry_for(params)
          return [] unless entry&.model

          token, = token_span(entry, params["position"])
          return [] if token.empty?

          index = SymbolIndex.new(entry.model)
          resolved = symbol_token(index, token)
          positions = index.references_for(resolved).map(&:position)
          if params.dig("context", "includeDeclaration")
            positions += index.definitions(resolved).map(&:position)
          end

          positions.compact.map { |position| location(entry.uri, position) }.uniq
        end

        def hover(params)
          entry = entry_for(params)
          return nil unless entry&.model

          position = params["position"]
          token, start_char, finish_char = token_span(entry, position)
          return nil if token.empty?

          index = SymbolIndex.new(entry.model)
          symbol = resolve(index, token, position).first
          value = hover_value(index, symbol, token)
          return nil unless value

          {
            contents: { kind: "markdown", value: value },
            range: span_range(position, start_char, finish_char),
          }
        end

        def hover_value(index, symbol, token)
          return hover_markdown(symbol) if symbol

          mapping = index.mapping_entries.find do |entry|
            entry.record.format.to_s == token
          end
          return mapping_markdown(mapping.record) if mapping

          nil
        end

        def hover_markdown(symbol)
          case symbol.kind
          when :class then class_markdown(symbol.record)
          when :enum then enum_markdown(symbol.record)
          when :field then field_markdown(symbol.record)
          when :namespace then namespace_markdown(symbol.record)
          when :mapping then mapping_markdown(symbol.record)
          when :package then package_markdown(symbol.record)
          when :data_type then data_type_markdown(symbol.record)
          when :instance then instance_markdown(symbol.record)
          when :enum_member then enum_member_markdown(symbol.record)
          else "**#{symbol.name}**"
          end
        end

        def class_markdown(klass)
          text = "```lml\nclass #{klass.name}"
          text << " < #{klass.parent_class}" unless klass.parent_class.to_s.empty?
          text << "\n```"
          append_definition(text, klass.definition)
        end

        def data_type_markdown(data_type)
          text = "```lml\ndata_type #{data_type.name}"
          text << " < #{data_type.type}" unless data_type.type.to_s.empty?
          text << "\n```"
          append_definition(text, data_type.definition)
        end

        def package_markdown(package)
          count = Array(package.classes).size + Array(package.enums).size +
            Array(package.data_types).size
          text = "**package #{package.name}**"
          text << "\n\n#{count} declaration(s)"
          append_definition(text, package.definition)
        end

        def enum_markdown(enum)
          members = Array(enum.attributes).map { |member| member.name.to_s }
          text = "```lml\nenum #{enum.name}\n```"
          text << "\n\nMembers: #{members.join(', ')}" unless members.empty?
          append_definition(text, enum.definition)
        end

        def field_markdown(attribute)
          label = attribute.name.to_s
          type = attribute.type.to_s
          text = "```lml\n#{label}"
          text << ": #{type}" unless type.empty?
          cardinality = attribute.cardinality
          if cardinality
            max = cardinality.max.to_s
            text << " [#{cardinality.min}#{"..#{max}" unless max.empty?}]"
          end
          text << "\n```"
          text << "\n\ndefault: `#{attribute.default}`" if attribute.default
          text << "\npattern: `#{attribute.pattern}`" if attribute.pattern
          text << "\nvalues: #{attribute.value_set.join(', ')}" if Array(attribute.value_set).any?
          append_definition(text, attribute.definition)
          text << "\n\n`null`, `\"\"`, and an unassigned attribute are distinct." if type == "String"
          text
        end

        def instance_markdown(instance)
          label = instance.type.to_s.empty? ? instance.name.to_s : instance.type.to_s
          text = "```lml\ninstance #{label}\n```"
          text << "\n\n#{Array(instance.attributes).size} assignment(s)"
          text
        end

        def enum_member_markdown(member)
          text = "**value #{member.name}**"
          description = Array(member.attributes).find { |attribute| attribute.name == "description" }
          text << "\n\n#{description.type}" if description
          text
        end

        def namespace_markdown(namespace)
          text = "```lml\nnamespace #{namespace.name}"
          text << " \"#{namespace.uri}\"" unless namespace.uri.to_s.empty?
          text << " prefix \"#{namespace.prefix}\"" unless namespace.prefix.to_s.empty?
          text << "\n```"
          text
        end

        def mapping_markdown(mapping)
          text = "```lml\nmapping #{mapping.format} #{mapping.target}".rstrip
          text << "\n```"
          text << "\n\nnamespace: `#{mapping.namespace_ref}`" if mapping.namespace_ref.to_s != ""
          rules = Array(mapping.rules)
          unless rules.empty?
            lines = rules.map do |rule|
              [rule.kind, rule.wire, rule.field].compact.reject(&:empty?).join(" ")
            end
            text << "\n\nRules:"
            lines.each { |line| text << "\n- `#{line}`" }
          end
          text
        end

        def append_definition(text, definition)
          value = definition.to_s
          text << "\n\n#{value}" unless value.empty?
          text
        end

        # ---- completion ----

        def completion(params)
          entry = entry_for(params)
          prefix = completion_prefix(entry, params["position"])
          items = completion_items(entry)
          items = items.select { |item| item[:label].start_with?(prefix) } unless prefix.empty?

          { isIncomplete: false, items: items }
        end

        def completion_items(entry)
          items = Keywords.all.map do |keyword|
            { label: keyword, kind: 14, detail: "LML keyword" }
          end
          return dedupe(items) unless entry&.model

          index = SymbolIndex.new(entry.model)
          index.entity_entries.each do |symbol|
            items << {
              label: symbol.name,
              kind: SymbolIndex::KINDS.fetch(symbol.kind),
              detail: symbol.detail || symbol.container,
            }
          end
          index.attribute_entries.each do |symbol|
            items << { label: symbol.name, kind: 8, detail: symbol.detail }
          end
          dedupe(items)
        end

        def dedupe(items)
          seen = {}
          items.each_with_object([]) do |item, result|
            next if seen[item[:label]]

            seen[item[:label]] = true
            result << item.compact
          end
        end

        # ---- formatting ----

        def formatting(params)
          entry = entry_for(params)
          return nil unless entry&.model

          canonical = Lutaml::Lml.format(entry.text)
          return [] if canonical == entry.text

          [{ range: full_range(entry.text), newText: canonical }]
        rescue ::Lutaml::Lml::Error
          nil
        end

        def full_range(text)
          {
            start: { line: 0, character: 0 },
            end: { line: text.lines.length, character: 0 },
          }
        end

        # ---- rename ----

        def prepare_rename(params)
          entry = entry_for(params)
          return nil unless entry&.model

          position = params["position"]
          token, start_char, finish_char = token_span(entry, position)
          return nil if token.empty?

          index = SymbolIndex.new(entry.model)
          resolved = symbol_token(index, token)
          return nil if symbol_sites(index, resolved, position).empty?
          start_char += token.length - resolved.length

          {
            range: span_range(position, start_char, finish_char),
            placeholder: resolved,
          }
        end

        def rename(params)
          entry = entry_for(params)
          return nil unless entry&.model

          position = params["position"]
          token, = token_span(entry, position)
          new_name = params["newName"].to_s
          return nil if token.empty? || !new_name.match?(/\A[A-Za-z_][A-Za-z0-9_]*\z/)

          index = SymbolIndex.new(entry.model)
          resolved = symbol_token(index, token)
          positions = symbol_sites(index, resolved, position)
          return nil if positions.empty?

          changes = positions.map do |source_position|
            { range: Conversions.range(source_position), newText: new_name }
          end
          { changes: { entry.uri => changes } }
        end

        # A qualified reference (`A::B`) names B at the tail; rename edits
        # the trailing segment rather than replacing the whole qualifier.
        def symbol_token(index, token)
          exact = index.entries.any? do |entry|
            entry.name.to_s == token && entry.kind != :mapping
          end
          return token if exact

          segments = token.split(/::|\./).reject(&:empty?)
          segments.length > 1 ? segments.last : token
        end

        def symbol_sites(index, token, position)
          definitions = resolve(index, token, position)
          if definitions.any? && definitions.all? { |symbol| symbol.kind == :field }
            definitions = index.definitions(token).select { |symbol| symbol.kind == :field }
          end
          positions = definitions.map(&:position) +
            index.references_for(token).map(&:position)
          unique_positions(positions.compact)
        end

        def unique_positions(positions)
          positions.uniq { |position| [position.line, position.column, position.length] }
        end

        # ---- helpers ----

        def entry_for(params)
          document = params["textDocument"] || {}
          @store[document["uri"]]
        end

        def location(uri, position)
          { uri: uri, range: Conversions.range(position) }
        end

        def resolve(index, token, position = nil)
          symbols = index.definitions(token)
          reference = position && reference_covering(index, position)
          if reference&.field == :field
            scoped = symbols.select do |symbol|
              symbol.kind == :field && symbol.container == reference.container
            end
            return scoped unless scoped.empty?
          end
          symbols
        end

        def reference_covering(index, position)
          line = position["line"].to_i
          character = position["character"].to_i
          index.references.find do |reference|
            source = reference.position
            next false unless source
            next false unless source.line.to_i - 1 == line

            start_char = source.column.to_i - 1
            finish_char = start_char + [source.length.to_i, 1].max
            character >= start_char && character <= finish_char
          end
        end

        def token_span(entry, position)
          line = entry.text.lines[position["line"].to_i].to_s
          index = [[position["character"].to_i, 0].max, line.length].min
          start = index
          start -= 1 while start.positive? && line[start - 1].match?(WORD)
          finish = index
          finish += 1 while finish < line.length && line[finish].match?(WORD)
          [line[start...finish].to_s, start, finish]
        end

        def span_range(position, start_char, finish_char)
          {
            start: { line: position["line"].to_i, character: start_char },
            end: { line: position["line"].to_i, character: finish_char },
          }
        end

        def completion_prefix(entry, position)
          return "" unless entry

          line = entry.text.lines[position["line"].to_i].to_s
          before = line[0...[position["character"].to_i, line.length].min].to_s
          before[/[A-Za-z0-9_]*\z/].to_s
        end

        def respond(id, result)
          return if id.nil?

          @transport.write_message(jsonrpc: "2.0", id: id, result: result)
        end

        def respond_error(id, code, message)
          @transport.write_message(
            jsonrpc: "2.0", id: id,
            error: { code: code, message: message }
          )
        end
      end
    end
  end
end
