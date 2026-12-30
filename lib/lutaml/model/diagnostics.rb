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

      PROFILE = Precono::DeepFreeze.call(
        JSON.parse(
          # The profile is always UTF-8; never decode through
          # Encoding.default_external, which may be a non-UTF-8 locale.
          File.read(
            File.expand_path("diagnostics/profile.json", __dir__),
            encoding: "UTF-8",
          ),
        ),
      )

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
