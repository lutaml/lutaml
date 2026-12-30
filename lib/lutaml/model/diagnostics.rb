# frozen_string_literal: true

require "json"
require "precono"
require_relative "diagnostics/null_handler"
require_relative "diagnostics/stderr_handler"
require_relative "diagnostics/channel_logger"

module Lutaml
  module Model
    # Precono integration for LutaML: the lutaml profile fragment, its
    # declared channels, diagnostic emission and per-Ractor channel logging.
    #
    # Libraries never print directly. A warning becomes a Precono::Diagnostic
    # delivered to the current handler; the default StderrHandler writes the
    # message to $stderr in the library's historical format. Telemetry goes
    # through a declared channel (e.g. "lutaml.transform") to the current
    # Ractor's ChannelLogger, whose default NullHandler discards events. A
    # host replaces either handler through the provider API (handler= /
    # channel_handler=, or the scoped with_handler / with_channel_handler).
    module Diagnostics
      SOURCE = "lutaml"

      # Embedded so requiring the library performs no file I/O through the
      # caller's `File` constant (a consumer may stub `File.read`) and does
      # not depend on the process external encoding.
      PROFILE_JSON = <<~JSON
        {
          "profile": "lutaml",
          "profile_version": "0.1.0",
          "schema_version": "0.1.0",
          "source": "lutaml",
          "description": "LutaML — declarative data models and multi-format serialization (XML, JSON, YAML, TOML, Hash, and more).",
          "code_prefixes": ["LUTAML_"],
          "codes": {
            "LUTAML_DEPRECATION": {
              "source": "lutaml",
              "default_severity": "warning",
              "summary": "A deprecated LutaML API or option was used.",
              "doc_url": "https://www.precono.org/docs/"
            },
            "LUTAML_WARNING": {
              "source": "lutaml",
              "default_severity": "warning",
              "summary": "A LutaML warning emitted through the library logger or a generic warning site.",
              "doc_url": "https://www.precono.org/docs/"
            },
            "LUTAML_AMBIGUOUS_MAPPING": {
              "source": "lutaml",
              "default_severity": "warning",
              "summary": "An attribute alias, attribute, or mapping rule is ambiguous; no value is bound.",
              "doc_url": "https://www.precono.org/docs/"
            },
            "LUTAML_PARSE_WARNING": {
              "source": "lutaml",
              "default_severity": "warning",
              "summary": "Part of an input stream could not be parsed and was skipped.",
              "doc_url": "https://www.precono.org/docs/"
            },
            "LUTAML_NATIVE_FALLBACK": {
              "source": "lutaml",
              "default_severity": "warning",
              "summary": "The native emission or key-value lane fell back to the Ruby/DOM lane.",
              "doc_url": "https://www.precono.org/docs/"
            },
            "LUTAML_STORE_WARNING": {
              "source": "lutaml",
              "default_severity": "warning",
              "summary": "A store or package transport operation reported a non-fatal error.",
              "doc_url": "https://www.precono.org/docs/"
            },
            "LUTAML_SCHEMA_WARNING": {
              "source": "lutaml",
              "default_severity": "warning",
              "summary": "An XSD schema assembly or validation warning.",
              "doc_url": "https://www.precono.org/docs/"
            },
            "LUTAML_REGISTRATION_WARNING": {
              "source": "lutaml",
              "default_severity": "warning",
              "summary": "A format or type registration was repeated or overwritten.",
              "doc_url": "https://www.precono.org/docs/"
            }
          },
          "extensions": {
            "lutaml.path": {
              "type": "string",
              "description": "Caller file:line path reported with a logger warning.",
              "applies_to": ["Diagnostic"]
            }
          },
          "channels": [
            {
              "name": "lutaml.transform",
              "level": "debug",
              "source": "lutaml",
              "description": "Model/data transform telemetry (data_to_model / model_to_data)."
            }
          ]
        }
      JSON

      PROFILE = Precono::DeepFreeze.call(JSON.parse(PROFILE_JSON))

      HANDLER_SLOT = :__lutaml_diagnostics_handler__
      CHANNEL_HANDLER_SLOT = :__lutaml_diagnostics_channel_handler__
      CHANNEL_LOGGER_SLOT = :__lutaml_diagnostics_channel_logger__

      class << self
        # ---- Provider API ------------------------------------------------

        # The frozen profile fragment from precono-schema (profiles/lutaml.json).
        def profile
          PROFILE
        end

        # The channels declared by the profile.
        def channels
          PROFILE["channels"]
        end

        # ---- Diagnostic sink (host configurable, per Ractor) --------------

        # The current Ractor's diagnostic handler. Defaults to StderrHandler,
        # which keeps the historical warning output on $stderr.
        def handler
          Lutaml::Context.local_read(HANDLER_SLOT) || StderrHandler.instance
        end

        # Install the current Ractor's diagnostic handler.
        def handler=(sink)
          Lutaml::Context.local_set(HANDLER_SLOT, sink)
          sink
        end

        # Run the block with +sink+ as the current Ractor's diagnostic handler.
        def with_handler(sink)
          previous = handler
          self.handler = sink
          yield sink
        ensure
          self.handler = previous
        end

        # ---- Channel logger (per Ractor, NullHandler default) -------------

        # The current Ractor's channel event handler. Defaults to NullHandler.
        def channel_handler
          Lutaml::Context.local_read(CHANNEL_HANDLER_SLOT) ||
            NullHandler.instance
        end

        # Install the current Ractor's channel event handler.
        def channel_handler=(sink)
          Lutaml::Context.local_set(CHANNEL_HANDLER_SLOT, sink)
          Lutaml::Context.local_set(CHANNEL_LOGGER_SLOT, nil)
          sink
        end

        # Run the block with +sink+ as the current Ractor's channel handler.
        def with_channel_handler(sink)
          previous = channel_handler
          self.channel_handler = sink
          yield sink
        ensure
          self.channel_handler = previous
        end

        # The current Ractor's channel logger, materialised from the frozen
        # profile and the Ractor's channel handler.
        def channel_logger
          cached = Lutaml::Context.local_read(CHANNEL_LOGGER_SLOT)
          return cached if cached

          logger = ChannelLogger.new(profile: PROFILE,
                                     handler: channel_handler)
          Lutaml::Context.local_set(CHANNEL_LOGGER_SLOT, logger)
          logger
        end

        # Whether a channel handler other than the discarding default is
        # installed for the current Ractor. Hot emitters check this first
        # so the telemetry-off default builds no event arguments.
        def channel_logging_enabled?
          !channel_handler.equal?(NullHandler.instance)
        end

        # ---- Emit --------------------------------------------------------

        # Build a validated Precono::Diagnostic for a code declared by the
        # lutaml profile.
        def diagnostic(code:, message:, **options)
          entry = PROFILE["codes"][code]
          unless entry
            raise ArgumentError,
                  "undeclared lutaml diagnostic code: #{code.inspect}"
          end

          Precono::Diagnostic.new(
            code: code,
            severity: options.delete(:severity) ||
              entry["default_severity"] || "warning",
            message: message,
            source: SOURCE,
            **options,
          )
        end

        # Build a diagnostic and deliver it to the current handler. Returns
        # the diagnostic value.
        def emit(code:, message:, **options)
          record = diagnostic(code: code, message: message, **options)
          handler.emit_diagnostic(record)
          record
        end

        # Emit a warning diagnostic (severity "warning").
        def warn(code:, message:, **options)
          emit(code: code, message: message, severity: "warning", **options)
        end

        # Emit a telemetry event on a declared channel through the current
        # Ractor's channel logger. Returns the Precono::LogEvent, or nil when
        # the event is filtered or the handler is NullHandler.
        def log(channel, level: "info", message: nil, attributes: nil,
                correlation_id: nil)
          channel_logger.log(
            channel,
            level: level,
            message: message,
            attributes: attributes,
            correlation_id: correlation_id,
          )
        end
      end
    end
  end
end
