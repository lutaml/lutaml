module Lutaml
  module Model
    class Logger
      def self.warn(message, path = nil)
        new.call(message, :warn, path)
      end

      # @param [String] old: The name of the deprecated class or method
      # @param [String] replacement: The name of the replacement class or method
      #
      # Outputs a warning message that
      #   Usage of `old` name is deprecated will be removed in the next major
      #   release. Please use the `replacement`` instead.
      def self.warn_future_deprecation(old:, replacement:)
        trace = caller_locations(8..8).first # first locations after the gem's internal files
        new.call(
          "Usage of `#{old}` is deprecated and will be removed in the next major release. Please use `#{replacement}` instead.",
          :warn,
          "#{trace.path}:#{trace.lineno}:",
          code: "LUTAML_DEPRECATION",
        )
      end

      # @param [String] name
      # @param [String] caller_file
      # @param [Integer] caller_line
      #
      # Outputs a warning message that
      #   `<name>` is handled by default. No need to explicitly
      #   define at `<caller_file>:<caller_line>`.
      def self.warn_auto_handling(name:, caller_file:, caller_line:)
        new.call(
          "`#{name}` is handled by default. No need to explicitly define at `#{caller_file}:#{caller_line}`",
          :warn,
        )
      end

      # Emit a Precono::Diagnostic through the Diagnostics API. The default
      # handler renders the historical "[Lutaml::Model] WARN:<path> <message>"
      # line to $stderr; a host replaces it through Diagnostics.with_handler.
      # The lutaml.path metadata key is always present ("" when no path was
      # supplied) so the default sink knows to use the logger line format.
      def call(message, type, path = nil, code: "LUTAML_WARNING")
        Diagnostics.emit(
          code: code,
          message: message,
          severity: type == :error ? "error" : "warning",
          metadata: { "lutaml.path" => path.to_s },
        )
      end
    end
  end
end
