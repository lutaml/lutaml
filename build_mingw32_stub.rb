# frozen_string_literal: true

require "rubygems/package"

# Builds the lib-only x64-mingw32 platform stub so the platform matrix stays
# resolver-complete for legacy-MinGW users (pure-Ruby lane, no extension).
spec = Gem::Specification.load("lutaml.gemspec")
spec.platform = Gem::Platform.new("x64-mingw32")
spec.extensions = []
spec.files = spec.files.reject do |path|
  path.start_with?("ext/lutaml_rs_native/")
end
Gem::Package.build(spec)
