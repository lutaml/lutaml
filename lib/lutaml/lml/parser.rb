# frozen_string_literal: true

module Lutaml
  module Lml
    # The LML parser: raw LML text → parse tree. The grammar lives in
    # grammar/lml.parg (PARG); this class is the Ruby-facing front door.
    # Pipeline-level entry points live on the Lutaml::Lml module
    # (parse / parse_document).
    class Parser
      def self.parse(input, **options)
        new.parse(input, **options)
      end

      # The parse tree for +input+.
      #
      # When the Parsanol native backend is loaded (the default on shipped
      # platforms) the Parsanol batch lane runs and is the faster native
      # lane (about 0.6 ms per RS 3001 fixture versus 5.5 ms for the
      # bundled extension's JSON shape wire, lutaml/lutaml-rs#231). When
      # the Parsanol backend is absent, the Parsanol lane falls back to
      # its pure-Ruby interpreter (about 9 ms on the same fixture) and the
      # bundled extension's native parser (lutaml/lutaml#2139) is selected
      # through `Lutaml::Lml::NativeParse`, which converts the native JSON
      # shape tree to the Parsanol tree shape (symbol capture keys, Slice
      # leaves carrying the source line/column/offset) with verified tree
      # and position parity. A native refusal falls back to the Parsanol
      # artifact lane, which owns the Ruby exception class and structured
      # diagnostic for a rejected source; a fallback that still parses
      # emits one structured warning.
      def parse(input, **_options)
        text = input.to_s
        return Grammar.artifact.parse(Grammar::ENTRY, text) unless
          Lutaml::Context.main? &&
            Lutaml::Native.native_lml_parse_selected?

        native_error = nil
        begin
          tree = NativeParse.tree(text)
          return tree if tree
        rescue StandardError => e
          raise unless Lutaml::Native.native_lane_error?(e)

          native_error = e
        end
        tree = Grammar.artifact.parse(Grammar::ENTRY, text)
        if native_error
          Lutaml::Native.warn_lml_fallback(
            :lml_parse, "#{native_error.class}: #{native_error.message}"
          )
        end
        tree
      end
    end
  end
end
