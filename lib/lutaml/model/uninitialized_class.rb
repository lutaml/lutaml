# frozen_string_literal: true

require "singleton"

module Lutaml
  module Model
    class UninitializedClass
      # A frozen singleton is a shareable value, callable from any Ractor.
      INSTANCE = new.freeze

      def self.instance
        INSTANCE
      end

      private_class_method :new

      def to_s
        self
      end

      def inspect
        "uninitialized"
      end

      def uninitialized?
        true
      end

      def match?(_args)
        false
      end

      def include?(_args)
        false
      end

      def gsub(_, _)
        self
      end

      def to_yaml
        nil
      end

      def to_f
        self
      end

      def size
        0
      end

      def encoding
        # same as default encoding for string
        "".encoding
      end

      def method_missing(method, *_args)
        return false if method.end_with?("?")

        nil
      end

      def respond_to_missing?(method_name, _include_private = false)
        method_name.end_with?("?")
      end

      def dup
        self
      end

      def clone
        self
      end
    end
  end
end
