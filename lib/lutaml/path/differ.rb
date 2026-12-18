# frozen_string_literal: true

module Lutaml
  module Path
    # Structural diff for plain data (Hash/Array/scalars) and lutaml-model
    # Serializable instances that do not use ComparableModel. Produces
    # path-addressed patch operations; added/removed hash keys and array
    # tail changes become put/delete operations at their paths.
    module Differ
      module_function

      def operations(left, right)
        result = []
        diff_node(left, right, [], result)
        result
      end

      def diff_node(left, right, path, result)
        return if scalar_equal?(left, right)

        case [kind(left), kind(right)]
        when %i[model model] then diff_model_pair(left, right, path, result)
        when %i[hash hash] then diff_hashes(left, right, path, result)
        when %i[array array] then diff_arrays(left, right, path, result)
        else add_put(path, right, result)
        end
      end

      def kind(value)
        return :model if model_instance?(value)
        return :hash if value.is_a?(::Hash)
        return :array if value.is_a?(::Array)

        :scalar
      end

      def diff_model_pair(left, right, path, result)
        if left.instance_of?(right.class)
          diff_models(left, right, path, result)
        else
          add_put(path, right, result)
        end
      end

      def diff_models(left, right, path, result)
        left.class.attributes.each_key do |attr|
          diff_node(left.public_send(attr), right.public_send(attr),
                    path + [attr], result)
        end
      end

      def diff_hashes(left, right, path, result)
        common = left.keys.select { |key| right.key?(key) }
        common.each do |key|
          diff_node(left[key], right[key], path + [key], result)
        end
        diff_hash_additions(left, right, path, result)
        diff_hash_removals(left, right, path, result)
      end

      def diff_hash_additions(left, right, path, result)
        (right.keys - left.keys).each do |key|
          add_put(path + [key], right[key], result)
        end
      end

      def diff_hash_removals(left, right, path, result)
        (left.keys - right.keys).each do |key|
          add_delete(path + [key], result)
        end
      end

      def diff_arrays(left, right, path, result)
        common_length = [left.length, right.length].min
        common_length.times do |index|
          diff_node(left[index], right[index], path + [index], result)
        end
        diff_array_tail(left, right, path, result)
      end

      def diff_array_tail(left, right, path, result)
        if right.length > left.length
          diff_array_additions(left, right, path, result)
        elsif left.length > right.length
          diff_array_removals(left, right, path, result)
        end
      end

      def diff_array_additions(left, right, path, result)
        (left.length...right.length).each do |index|
          add_put(path + [index], right[index], result)
        end
      end

      def diff_array_removals(left, right, path, result)
        (right.length...left.length).to_a.reverse_each do |index|
          add_delete(path + [index], result)
        end
      end

      def add_put(path, value, result)
        result << PatchOperation.new(:put, format_path!(path), value)
      end

      def add_delete(path, result)
        result << PatchOperation.new(:delete, format_path!(path))
      end

      def format_path!(path)
        raise PatchError, "cannot patch a root value in place" if path.empty?

        PatchCompiler.format_path(path)
      end

      def scalar_equal?(left, right)
        left.equal?(right) || left == right
      end

      def model_instance?(value)
        defined?(::Lutaml::Model::Serializable) &&
          value.is_a?(::Lutaml::Model::Serializable)
      end
    end
  end
end
