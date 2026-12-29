# frozen_string_literal: true

module Lutaml
  module Model
    module Diagnostics
      # Default diagnostic handler: renders each diagnostic to $stderr in
      # LutaML's historical warning format — a bare message for direct
      # warnings, and the logger's "[Lutaml::Model] WARN:<path> <message>"
      # line (yellow on a TTY, as the logger used to color it) for
      # diagnostics carrying the lutaml.path metadata. Log events are
      # discarded (telemetry goes through the channel logger's NullHandler).
      class StderrHandler
        WARN_COLOR = 33

        INSTANCE = new.freeze

        def self.instance
          INSTANCE
        end

        def emit_diagnostic(diagnostic)
          Warning.warn(render(diagnostic))
          nil
        end

        def emit_log_event(_event)
          nil
        end

        private

        def render(diagnostic)
          metadata = diagnostic.metadata
          if metadata.is_a?(::Hash) && metadata.key?("lutaml.path")
            path = metadata["lutaml.path"]
            return colorize(
              "\n[Lutaml::Model] WARN:#{path} #{diagnostic.message}\n",
            )
          end

          plain_message(diagnostic.message)
        end

        def plain_message(message)
          text = message.to_s
          text.end_with?("\n") ? text : "#{text}\n"
        end

        def colorize(message)
          return message unless $stderr.tty?

          "\e[#{WARN_COLOR}m#{message}\e[0m"
        end
      end
    end
  end
end
