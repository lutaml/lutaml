# frozen_string_literal: true

module Lutaml
  module Contract
    # Base class for contract-layer failures.
    class Error < StandardError; end

    # A named refusal: the construct has no faithful contract
    # representation, or the artifact cannot be read under the supported
    # dialect. The reason is a stable symbol; the detail is human text.
    class UnsupportedError < Error
      attr_reader :reason, :detail, :location

      def initialize(reason, detail = nil, location: nil)
        @reason = reason
        @detail = detail
        @location = location
        message = "unsupported contract construct: #{reason}"
        message += " (#{detail})" if detail
        message += " at #{location}" if location
        super(message)
      end
    end

    # An unknown profile or encoding.
    class ProfileError < Error; end

    # A signature envelope or key failure. The message never includes key
    # material.
    class SignatureError < Error
      attr_reader :reason

      def initialize(reason, detail = nil)
        @reason = reason
        message = "signature verification failed: #{reason}"
        message += " (#{detail})" if detail
        super(message)
      end
    end

    # A receipt verification failure.
    class ReceiptError < Error
      attr_reader :reason, :location

      def initialize(reason, detail = nil, location: nil)
        @reason = reason
        @location = location
        message = "receipt verification failed: #{reason}"
        message += " (#{detail})" if detail
        message += " at #{location}" if location
        super(message)
      end
    end
  end
end
