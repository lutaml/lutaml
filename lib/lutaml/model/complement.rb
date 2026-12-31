# frozen_string_literal: true

module Lutaml
  module Model
    # First-class Complement (editing rung 1): the unmodeled residue of a
    # parsed document, carried beside the model instance so that a put
    # merges the model with its complement instead of replacing the
    # document.
    #
    # One Complement lives on each model instance (`model.complement`).
    # Its contents unify the residue previously tracked feature by
    # feature:
    #
    # * ordered entries in source document order (modeled and residue
    #   alike — `entries` / `ordered_entries`),
    # * namespaces seen as URI/prefix pairs (`namespaces`), plus the
    #   prefix spellings actually used for them (`prefix_spellings`),
    # * unknown child elements, bucketed by qualified name
    #   (`unknown_children`),
    # * text, comment and processing-instruction residue
    #   (`text_residue`, `comments`, `processing_instructions`),
    # * document-level residue outside the root element
    #   (`document_residue`: comments/PIs/text before or after the root),
    # * key-value unknown fields (`unknown_fields`) where a KV lane
    #   applies.
    #
    # A model parsed with `from_xml` carries its complement; the
    # explicit with-complement entry point (`from_xml_with_complement`)
    # returns `[model, complement]`. Serialization merges the model and
    # its complement — put is a merge, never a replacement — and edits
    # to the model (setters, programmatic appends, namespace additions)
    # project while the residue re-entangles around them.
    class Complement
      # One entry in the complement's ordered document view.
      class Entry
        attr_reader :kind, :name, :namespace_uri, :namespace_prefix,
                    :attributes, :text, :raw, :location
        attr_accessor :modeled

        def initialize(kind:, name: nil, namespace_uri: nil,
                       namespace_prefix: nil, attributes: nil, text: nil,
                       raw: nil, modeled: false, location: :inside)
          @kind = kind.to_sym
          @name = name
          @namespace_uri = namespace_uri
          @namespace_prefix = namespace_prefix
          @attributes = attributes&.freeze
          @text = text
          @raw = raw
          @modeled = modeled
          @location = location.to_sym
        end

        def text_content
          @text
        end

        def node_type
          @kind
        end

        def element?
          @kind == :element
        end

        def text?
          @kind == :text || @kind == :cdata
        end

        def cdata?
          @kind == :cdata
        end

        def comment?
          @kind == :comment
        end

        def processing_instruction?
          @kind == :processing_instruction
        end

        # True when this entry is document residue — the part of the
        # document the model's mapping does not own.
        def residue?
          !@modeled
        end
        alias unmodeled? residue?

        # The qualified wire spelling: `prefix:name` when a prefix was
        # used, the local name otherwise.
        def qualified_name
          if @namespace_prefix && !@namespace_prefix.empty?
            "#{@namespace_prefix}:#{@name}"
          else
            @name.to_s
          end
        end

        # Identity for re-entangling a residue entry with a legacy
        # element_order entry (which stores its own frozen records).
        def signature
          [@kind, @name, @namespace_uri, @text]
        end

        def to_h
          {
            kind: @kind,
            name: @name,
            namespace_uri: @namespace_uri,
            namespace_prefix: @namespace_prefix,
            attributes: @attributes,
            text: @text,
            raw: @raw,
            modeled: @modeled,
            location: @location,
          }
        end
      end

      # A namespace binding seen while parsing: one URI paired with the
      # prefix the document used for it (nil for the default namespace).
      class NamespaceUse
        attr_reader :uri, :prefix, :declared_at

        def initialize(uri:, prefix: nil, declared_at: nil)
          @uri = uri
          @prefix = prefix
          @declared_at = declared_at
        end

        def default?
          @prefix.nil? || @prefix.empty?
        end

        def to_h
          { uri: @uri, prefix: @prefix, declared_at: @declared_at }
        end
      end

      # Shared frozen empties for the lazy containers below.
      NO_ENTRIES = [].freeze
      NO_NAMESPACES = [].freeze
      NO_HASH = {}.freeze

      attr_reader :format

      # The container readers answer a shared frozen empty value until
      # a first entry of that kind is recorded: most complements carry
      # nothing of most kinds, and allocating seven empty containers
      # per parsed element was the parse's largest single allocation
      # site (every element builds one complement).
      def entries
        @entries || NO_ENTRIES
      end

      def namespaces
        @namespaces || NO_NAMESPACES
      end

      def prefix_spellings
        @prefix_spellings || NO_HASH
      end

      def unknown_children
        @unknown_children || NO_HASH
      end

      def document_residue
        @document_residue || NO_ENTRIES
      end

      def namespace_additions
        @namespace_additions || NO_ENTRIES
      end

      def unknown_fields
        @unknown_fields || NO_HASH
      end

      # @param format [Symbol] the document syntax the complement belongs to
      def initialize(format: :xml)
        @format = format.to_sym
        @nested_residue = false
      end

      def nested_residue?
        @nested_residue
      end

      def nested_residue!
        @nested_residue = true
        self
      end

      alias ordered_entries entries
      alias namespaces_seen namespaces

      # The namespace bindings as [uri, prefix] pairs.
      def namespace_pairs
        namespaces.map { |use| [use.uri, use.prefix] }
      end

      # The residue entries only — the direct-child entries no mapping
      # owns.
      def residue_entries
        return NO_ENTRIES if @entries.nil? || @entries.empty?

        @entries.select(&:residue?)
      end

      def comments
        residue_entries.select(&:comment?)
      end

      def processing_instructions
        residue_entries.select(&:processing_instruction?)
      end

      def text_residue
        residue_entries.select(&:text?)
      end

      def unknown_child_entries
        residue_entries.select(&:element?)
      end

      # Look up a residue entry by its legacy element_order signature,
      # consuming matches in document order through +consumed+.
      def residue_for_signature(signature, consumed)
        residue_entries.each_with_index do |entry, index|
          next if consumed[index]
          next unless entry.signature == signature

          consumed[index] = true
          return entry
        end
        nil
      end

      # Record an entry: it appears in the ordered view and, when it is
      # residue, in the matching bucket.
      def add_entry(entry)
        (@entries ||= []) << entry
        if !entry.modeled && entry.element?
          bucket = ((@unknown_children ||= {})[entry.qualified_name] ||= [])
          bucket << entry
        end
        entry
      end

      # Namespace declarations made on a model element's own root (the
      # element this complement was captured for), re-emitted on put so
      # the source declaration placement survives.
      def root_declarations
        namespaces.select { |use| use.declared_at == :root }
      end

      def add_namespace_use(uri, prefix: nil, declared_at: nil)
        return if uri.nil? || uri.to_s.empty?

        uri = uri.to_s
        uses = (@namespaces ||= [])
        existing = uses.find do |use|
          use.uri == uri && use.prefix == prefix
        end
        unless existing
          uses << NamespaceUse.new(uri: uri, prefix: prefix,
                                   declared_at: declared_at)
        end
        record_prefix_spelling(uri, prefix)
        self
      end

      # Programmatic namespace addition: the declaration is emitted on
      # put and survives the re-parse.
      def add_namespace(uri, prefix = nil, **options)
        prefix = options[:prefix] if options.key?(:prefix)
        return self if uri.nil? || uri.to_s.empty?

        uri = uri.to_s
        use = NamespaceUse.new(uri: uri, prefix: prefix)
        uses = (@namespaces ||= [])
        uses << use unless uses.any? do |existing|
          existing.uri == uri && existing.prefix == prefix
        end
        additions = (@namespace_additions ||= [])
        additions << use unless additions.any? do |added|
          added.uri == uri && added.prefix == prefix
        end
        record_prefix_spelling(uri, prefix)
        self
      end

      def add_document_residue(entry)
        (@document_residue ||= []) << entry
        entry
      end

      def add_unknown_field(key, value)
        (@unknown_fields ||= {})[key] = value
        self
      end

      def record_prefix_spelling(uri, prefix)
        return if uri.nil?

        uri = uri.to_s
        list = ((@prefix_spellings ||= {})[uri] ||= [])
        list << prefix unless list.include?(prefix)
        list
      end

      # Whether the complement carries no residue at all: a clean parsed
      # document's complement answers true even though it records the
      # order/namespace metadata.
      def empty?
        (@entries.nil? || @entries.none?(&:residue?)) &&
          (@document_residue.nil? || @document_residue.empty?) &&
          (@namespace_additions.nil? || @namespace_additions.empty?) &&
          (@unknown_fields.nil? || @unknown_fields.empty?) &&
          !@nested_residue
      end

      # Whether serialization must merge this complement into the output.
      def merge_required?
        !empty?
      end

      # Combine two complements (put is a merge). Returns a new
      # Complement; neither input is mutated.
      def merge(other)
        return self if other.nil?

        merged = Complement.new(format: @format)
        copy_metadata_into(merged, self)
        copy_metadata_into(merged, other)
        merged.nested_residue! if nested_residue? || other.nested_residue?
        merged
      end

      def to_h
        {
          format: @format,
          entries: entries.map(&:to_h),
          namespaces: namespaces.map(&:to_h),
          prefix_spellings: prefix_spellings,
          unknown_children: unknown_children.transform_values do |entries|
            entries.map(&:to_h)
          end,
          document_residue: document_residue.map(&:to_h),
          namespace_additions: namespace_additions.map(&:to_h),
          unknown_fields: unknown_fields,
        }
      end

      def inspect
        "#<#{self.class.name} format=#{@format.inspect} " \
          "entries=#{entries.size} residue=#{residue_entries.size} " \
          "namespaces=#{namespaces.size}>"
      end

      private

      def copy_metadata_into(target, source)
        source.entries.each { |entry| target.add_entry(entry) }
        source.namespaces.each do |use|
          target.add_namespace_use(use.uri, prefix: use.prefix,
                                            declared_at: use.declared_at)
        end
        source.namespace_additions.each do |use|
          target.add_namespace(use.uri, prefix: use.prefix)
        end
        source.document_residue.each do |entry|
          target.add_document_residue(entry)
        end
        source.unknown_fields.each do |key, value|
          target.add_unknown_field(key, value)
        end
      end
    end
  end
end
