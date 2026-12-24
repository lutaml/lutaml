# frozen_string_literal: true

module Lutaml
  module Path
    # Adds `model.at(path)` to lutaml Serializable instances, returning
    # a Lutaml::Path::View bound to that model and path.
    module ModelExtensions
      # Returns a View bound to this model at `path`.
      def at(path)
        Lutaml::Path.view(self, path)
      end
    end
  end
end
