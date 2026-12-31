# frozen_string_literal: true

namespace :stress do
  desc "Repeated JSON load and XML hydration/emission under GC pressure (lutaml#2071)"
  task :engines do
    script = File.expand_path("../../scripts/ci/engine_stress.rb", __dir__)
    root = File.expand_path("../..", __dir__)
    success = system(Gem.ruby, "-Ilib", script, chdir: root)
    raise "Engine stress failed: #{script}" unless success
  end
end
