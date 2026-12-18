# frozen_string_literal: true

require "parsanol"
require_relative "path/version"
require_relative "path/errors"
require_relative "path/parser"
require_relative "path/transformer"
require_relative "path/path_segment"
require_relative "path/condition"
require_relative "path/step"
# abstract_path must precede element_path: `class ElementPath < AbstractPath`
# resolves the constant at class-definition time.
require_relative "path/abstract_path"
require_relative "path/element_path"
require_relative "path/instance_path"
require_relative "path/resolver"

module Lutaml
  module Path
    autoload :Lens, "lutaml/path/lens"
    autoload :View, "lutaml/path/view"
    autoload :Patch, "lutaml/path/patch"
    autoload :Differ, "lutaml/path/differ"
    autoload :ModelExtensions, "lutaml/path/model_extensions"

    def self.parse(input)
      tree = Parser.new.parse(input)
      Transformer.new.apply(tree)
    rescue Parsanol::ParseFailed => e
      raise ParseError, e.message
    rescue SystemStackError
      # Transforming deeply nested conditions can also exhaust the stack.
      raise ParseError, "expression nests too deeply to parse"
    end

    # Resolves an instance data path against model instance data: a
    # lutaml-model Serializable instance, a hash, or collections
    # thereof. The path may be a parsed InstancePath or an instance
    # path string.
    def self.resolve(root, path)
      path = parse_instance(path) if path.is_a?(::String)
      Resolver.resolve(root, path)
    end

    # Parses an input explicitly as an instance data path.
    def self.parse_instance(input)
      tree = Parser.new.parse(input)
      Transformer.new.apply(tree)
    rescue Parsanol::ParseFailed => e
      raise ParseError, e.message
    rescue SystemStackError
      raise ParseError, "expression nests too deeply to parse"
    end

    # Compiles a path expression into a reusable, single-address Lens.
    # Compilation parses the path once; the returned Lens is frozen and
    # may be reused against any root whose shape matches the path.
    def self.compile(path)
      Lens.compile(path)
    end

    # Returns a View bound to `root` at `path`. A view reads, replaces,
    # deletes, and inserts at its address; changes are applied to `root`.
    def self.view(root, path)
      View.new(root, path)
    end

    # Builds a Patch that transforms `left` into `right` by diffing the
    # two structures. ComparableModel instances are diffed through their
    # StructuralDiff entries; all other structures use the structural
    # differ.
    def self.patch(left, right)
      if comparable_pair?(left, right)
        Patch.from_entries(left.diff(right))
      else
        Patch.new(Differ.operations(left, right))
      end
    end

    # Applies a Patch (or its Hash representation) to `model`, mutating
    # it in place and returning it.
    def self.apply(model, patch)
      patch = Patch.from_h(patch) if patch.is_a?(::Hash)
      patch.apply(model)
    end

    # True when both values are ComparableModel instances of the same
    # concrete class.
    def self.comparable_pair?(left, right)
      defined?(::Lutaml::Model::ComparableModel) &&
        left.is_a?(::Lutaml::Model::ComparableModel) &&
        right.is_a?(::Lutaml::Model::ComparableModel) &&
        left.instance_of?(right.class)
    end

    # Adds the `at` instance method to lutaml-model Serializable subclasses
    # when the dependency is loaded. Idempotent and safe to call repeatedly.
    def self.install_model_extensions!
      return unless defined?(::Lutaml::Model::Serializable)

      serializable = ::Lutaml::Model::Serializable
      return if serializable.ancestors.include?(ModelExtensions)

      serializable.include(ModelExtensions)
      nil
    end

    # Watches Lutaml::Model for the Serializable constant to finish loading,
    # since `require "lutaml/model"` may happen after this gem is loaded.
    def self.hook_model_constant!
      return if @model_hooked || !defined?(::Lutaml::Model)

      @model_hooked = true
      ::Lutaml::Model.singleton_class.prepend(ModelConstantHook)
    end
  end

  # Watches for lutaml-model's Serializable class becoming loaded and installs
  # the model extension.
  module ModelConstantHook
    private

    def const_added(name)
      super
      return unless name == :Serializable && autoload?(:Serializable).nil?

      Lutaml::Path.install_model_extensions!
    end
  end

  # Hook Model constant assignment so `require "lutaml/model"` after this
  # gem's load still gains `model.at(path)`.
  def self.const_added(name)
    super
    return unless name == :Model

    Path.hook_model_constant!
    Path.install_model_extensions!
  end
end

Lutaml::Path.hook_model_constant!
Lutaml::Path.install_model_extensions!
