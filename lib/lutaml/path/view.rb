# frozen_string_literal: true

module Lutaml
  module Path
    # A view bound to a source model at a compiled path. Reading returns
    # the value at the address; writing and collection operations mutate
    # the underlying lutaml-model Serializable, Hash, or Array in place.
    #
    # Views are created with `model.at(path)` (when lutaml-model is
    # loaded) or `Lutaml::Path.view(model, path)`. A view compiles its
    # path once and can project subviews with `view.at(subpath)`.
    class View
      attr_reader :root, :lens

      def initialize(root, path)
        @root = root
        @lens = path.is_a?(Lens) ? path : Lens.compile(path)
      end

      # The value at the addressed path, or nil when no node matches.
      def value
        lens.get(root)
      end
      alias get value

      # Replaces the addressed value (creating a final hash key or
      # appending at an array's end when needed).
      def value=(new_value)
        lens.put(root, new_value)
      end

      # Replaces the addressed value and returns it.
      def set(new_value)
        lens.put(root, new_value)
      end

      # Deletes the addressed value: removes a hash key, removes an array
      # element, or sets a model attribute to nil. Given an index and a
      # collection view, deletes that indexed element. Returns the removed
      # value.
      def delete(index = nil)
        return at(index.to_s).delete unless index.nil?

        lens.delete(root)
      end

      # Deletes the element at `index` of the collection addressed by
      # this view. Returns the removed value.
      def delete_at(index)
        at(index.to_s).delete
      end

      # Inserts into the collection addressed by this view. With a single
      # `value` argument (and optional `at: index`) it appends or inserts
      # at index; the positional `insert(index, value)` form matches
      # Array#insert. Returns the view.
      def insert(value, second = nil, at: nil)
        return insert_at(value, second) unless second.nil?

        lens.insert(root, value, at: at)
        self
      end

      # Inserts `value` at `index` in the collection addressed by this
      # view. Returns the view.
      def insert_at(index, value)
        lens.insert(root, value, at: index)
        self
      end

      # Appends `value` to the collection addressed by this view. Returns
      # the view.
      def append(value)
        lens.insert(root, value)
        self
      end
      alias push append

      # Shallow-merges `value` into the hash or model addressed by this
      # view. Returns the view.
      def merge(value)
        lens.merge(root, value)
        self
      end

      # Returns a subview addressed by `path` relative to this view,
      # still bound to the same root.
      def at(path)
        self.class.new(root, lens.join(Lens.compile(path)))
      end

      # Renders the path address.
      def path
        lens.to_s
      end
      alias to_s path

      def inspect
        "#<#{self.class} #{path}>"
      end
    end
  end
end
