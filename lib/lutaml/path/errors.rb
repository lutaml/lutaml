# frozen_string_literal: true

module Lutaml
  module Path
    class ParseError < StandardError; end

    # Raised when a path parses but the operation asked of it is not
    # implemented. A StandardError, unlike Ruby's NotImplementedError, which
    # descends from ScriptError and so escapes `rescue => e`.
    class ResolutionError < StandardError; end

    # Raised when a single-address operation (a view or a write) resolves
    # a path to more than one node.
    class AmbiguousPathError < ResolutionError; end

    # Raised when a single-address write, delete, or collection operation
    # addresses a path that does not resolve to an existing node.
    class MissingPathError < ResolutionError; end

    # Raised when a path resolves but the requested mutation cannot be
    # applied at that address (for example, inserting into a non-collection).
    class WriteError < ResolutionError; end

    # Raised when patch data is malformed or refers to an unsupported
    # operation.
    class PatchError < StandardError; end
  end
end
