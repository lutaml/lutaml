# frozen_string_literal: true

module Lutaml
  module Native
    # Ruby seam over the bundled extension's LML, grammar-lens and
    # canonical lanes (lutaml/lutaml#2139).
    #
    # The extension compiles these entries with the crate's `grammar`
    # and `canon` Cargo features: `canon` is the crate's default
    # feature, shipped builds enable `grammar` as well (`extconf.rb`
    # enables it on Rust >= 1.86 and the release build pins
    # `LUTAML_RS_NATIVE_FEATURES=grammar,canon`):
    #
    # * `grammar` — `parse_lml`, `load_lml_artifact`, `verify_artifact`,
    #   `load_lens`, `lens_parse_and_bind`, `lens_write`, `lens_render`,
    #   `GrammarLens`, `ConstrainedDecoder`, `default_security_bounds`;
    # * `canon` — `canonical_form`, `canonical_digest`,
    #   `canonical_equivalent`, `canonical_equivalent_with_profile`,
    #   `canonical_diff`, `CanonicalDiff`, `CanonicalDifference`.
    #
    # An extension built without those features (an older gem, or a
    # consumer source build with `--no-default-features`) advertises none
    # of the `:lml_parse`, `:grammar_lens`, `:constrained_decoding` and
    # `:canonical_equivalence` atoms. Every probe below then answers false
    # and the pure-Ruby reference lanes remain in place.
    module LmlSeam
      # Extension entry points each lane requires before it is offered.
      LML_PARSE_METHODS = %i[
        parse_lml load_lml_artifact verify_artifact
      ].freeze
      GRAMMAR_LENS_METHODS = %i[
        load_lens lens_parse_and_bind lens_write lens_render
      ].freeze
      CANON_METHODS = %i[
        canonical_form canonical_digest canonical_equivalent canonical_diff
      ].freeze

      # ---- Capability probes (safe without the extension) -----------------

      # Whether the loaded extension exposes the native LML PARG parser
      # (the `grammar` feature).
      def lml_parse_available?
        return @lml_parse_available if defined?(@lml_parse_available)

        @lml_parse_available =
          native_capability_methods?(:lml_parse, LML_PARSE_METHODS)
      end

      # Whether the loaded extension exposes the native grammar-lens lane.
      def grammar_lens_available?
        return @grammar_lens_available if defined?(@grammar_lens_available)

        @grammar_lens_available =
          native_capability_methods?(:grammar_lens, GRAMMAR_LENS_METHODS) &&
          const_defined?(:GrammarLens, false)
      end

      # Whether the loaded extension exposes the constrained decoder.
      def constrained_decoding_available?
        if defined?(@constrained_decoding_available)
          return @constrained_decoding_available
        end

        @constrained_decoding_available =
          native_capability_methods?(:constrained_decoding, []) &&
          const_defined?(:ConstrainedDecoder, false)
      end

      # Whether the Parsanol engine the Ruby LML parser and grammar-lens
      # lanes already ride has its native backend loaded. When it does,
      # those Ruby lanes are the faster native lane and the bundled
      # extension's LML entries stay an opt-in capability; when it does
      # not (a platform without the Parsanol native extension), the Ruby
      # lanes fall through to the pure-Ruby Parsanol interpreter and the
      # bundled native entries are selected instead.
      def parsanol_native_available?
        return @parsanol_native_available if defined?(@parsanol_native_available)

        @parsanol_native_available = begin
          require "parsanol"
          ::Parsanol::Native.available?
        rescue StandardError, LoadError
          false
        end
      end

      # Whether the Ruby LML parser should route through the bundled
      # native parse entry: the extension carries the capability and the
      # faster Parsanol native backend is absent.
      def native_lml_parse_selected?
        return @native_lml_parse_selected if defined?(@native_lml_parse_selected)

        @native_lml_parse_selected =
          lml_parse_available? && !parsanol_native_available?
      end

      # Whether the Ruby grammar-lens lanes should route through the
      # bundled native lens entries: the extension carries the capability
      # and the faster Parsanol native backend is absent.
      def native_grammar_lens_selected?
        if defined?(@native_grammar_lens_selected)
          return @native_grammar_lens_selected
        end

        @native_grammar_lens_selected =
          grammar_lens_available? && !parsanol_native_available?
      end

      # Whether the loaded extension exposes the canon-rs canonical lane
      # (the `canon` feature: canonical forms, digests, equivalence and
      # structured diff over XML, JSON and YAML).
      def canonical_available?
        return @canonical_available if defined?(@canonical_available)

        @canonical_available =
          native_capability_methods?(:canonical_equivalence, CANON_METHODS)
      end

      # ---- Gated entry points ---------------------------------------------
      #
      # Each helper returns NOT_HANDLED when the lane is unavailable or
      # switched off (a non-main Ractor, `Config.native_kv_lane = :ruby`,
      # or an extension compiled without the feature) so the caller can
      # run the pure-Ruby reference lane. Native input/engine failures
      # raise; callers fall back to the Ruby lane so the Ruby exception
      # class and structured diagnostic stay authoritative.

      # Parse LML source text through the bundled extension's PARG parser
      # (`Lutaml::Native.parse_lml`), returning the JSON shape tree.
      def native_parse_lml(source, artifact_path = nil, entry = nil,
                           bounds = nil)
        return NOT_HANDLED unless native_lml_parse_lane?

        parse_lml(source, artifact_path, entry, bounds)
      end

      # Parse and bind a sealed PARG artifact entry in one native call.
      def native_lens_parse_and_bind(artifact_path, entry, input)
        return NOT_HANDLED unless native_grammar_lens_lane?

        lens_parse_and_bind(artifact_path, entry, input)
      end

      # Render a bound value map through the lens's emission templates
      # (the reverse writer) in one native call.
      def native_lens_write(artifact_path, entry, values, templates)
        return NOT_HANDLED unless native_grammar_lens_lane?

        lens_write(artifact_path, entry, values, templates)
      end

      # Whether an exception raised by a native lane is a native refusal
      # the Ruby reference lane may take over. Input/engine refusals and
      # argument errors qualify; `FallbackError` (strict-mode containment)
      # and ordinary Ruby programming errors do not.
      def native_lane_error?(error)
        return false if error.is_a?(FallbackError)
        return true if defined?(Lutaml::Native::Error) &&
          error.is_a?(Lutaml::Native::Error)

        error.is_a?(::ArgumentError)
      end

      # Native canonical form of a document (canon-rs): XML C14N 1.1,
      # RFC 8785 JCS over JSON text, or the deterministic YAML form.
      def native_canonical_form(format, content)
        return NOT_HANDLED unless native_canon_lane?

        canonical_form(format.to_s, content)
      end

      # Native canonical digest (lowercase SHA-256 hex) of a document.
      def native_canonical_digest(format, content)
        return NOT_HANDLED unless native_canon_lane?

        canonical_digest(format.to_s, content)
      end

      # Native canonical-equivalence oracle (`true`/`false`) with an
      # optional named profile (`default`, `strict`, `rendered`,
      # `spec_friendly`, `content_only`, `html4`, `html5`).
      def native_canonical_equivalent?(format, first, second, profile = nil)
        return NOT_HANDLED unless native_canon_lane?

        if profile.nil?
          canonical_equivalent(format.to_s, first, second)
        else
          canonical_equivalent_with_profile(
            format.to_s, first, second, profile.to_s
          )
        end
      end

      # Native structured canonical diff (a `Lutaml::Native::CanonicalDiff`).
      def native_canonical_diff(format, first, second, profile = nil)
        return NOT_HANDLED unless native_canon_lane?

        if profile.nil?
          canonical_diff(format.to_s, first, second)
        else
          canonical_diff(format.to_s, first, second, profile.to_s)
        end
      end

      # Structured warning for an LML/grammar/canon fallback (warns once
      # per operation and reason, like the KV lane's `warn_fallback`).
      def warn_lml_fallback(operation, reason)
        warned = (@warned_lml_fallbacks ||= {})
        key = [operation, reason]
        return if warned.key?(key)

        warned.clear if warned.size >= MAX_PLAN_CACHE_ENTRIES
        warned[key] = true
        Lutaml::Model::Diagnostics.warn(
          code: "LUTAML_NATIVE_FALLBACK",
          message:
            "[Lutaml] native #{operation} fallback; using the pure-Ruby " \
            "lane: #{reason}",
        )
      end

      private

      def native_capability_methods?(atom, required)
        ensure_extension_loaded!
        return false unless @extension_loaded
        return false unless native_capabilities.include?(atom)

        methods = extension_singleton_methods
        required.all? { |name| methods.include?(name) }
      end

      def native_lml_parse_lane?
        lml_lane_enabled? { lml_parse_available? }
      end

      def native_grammar_lens_lane?
        lml_lane_enabled? { grammar_lens_available? }
      end

      def native_canon_lane?
        lml_lane_enabled? { canonical_available? }
      end

      # A native lane runs only in the main Ractor and only when the lane
      # is not switched off; the probe block runs only there, so a worker
      # Ractor never loads or queries the extension. Strict `:native` mode
      # raises when the requirement is not met; every other mode falls
      # back to the Ruby reference lane.
      def lml_lane_enabled?
        return true if Lutaml::Context.main? && configured_lane != :ruby &&
          yield

        if configured_lane == :native && configured_strict?
          raise FallbackError,
                "native LML/grammar/canonical lane requested but the " \
                "extension does not advertise the required capability " \
                "(build with the bundled grammar and canon features)"
        end
        false
      end
    end
  end
end
