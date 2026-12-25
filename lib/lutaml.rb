# frozen_string_literal: true

require "erb"
require "lutaml/model"

# Ruby 3.4's ERB reads ERB::NOT_GIVEN on every ERB.new call. The sentinel is
# a plain Object, which a non-main Ractor may not read; a frozen Object is
# Ractor-shareable. Freeze it in the main Ractor at load so a worker can
# compile a template (lutaml/lutaml#1927).
if defined?(ERB) && ERB.const_defined?(:NOT_GIVEN, false)
  ERB.const_get(:NOT_GIVEN).freeze
end

module Lutaml
  autoload :CLI, "lutaml/cli"
  autoload :Path, "lutaml/path"
end
