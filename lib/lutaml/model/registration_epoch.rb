# frozen_string_literal: true

module Lutaml
  module Model
    # Tracks a monotonic per-name registration epoch. Negative type-resolution
    # cache entries record the epoch of the name they failed on; when a later
    # registration adds that name, the epoch changes and the failure is retried.
    module RegistrationEpoch
      class << self
        def current(name)
          generations[name.to_sym] || 0
        end

        def bump!(name)
          key = name.to_sym
          generations[key] = current(key) + 1
        end

        private

        def generations
          Lutaml::Context.current.fetch(:lutaml_registration_epoch_generations) { {} }
        end
      end
    end
  end
end
