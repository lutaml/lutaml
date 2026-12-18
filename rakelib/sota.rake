# frozen_string_literal: true

begin
  require "rspec/core/rake_task"

  namespace :sota do
    desc "Run the executable SOTA lens-laws property suite"
    RSpec::Core::RakeTask.new(:laws) do |task|
      task.pattern = "spec/sota/**/*_spec.rb"
      task.verbose = false
    end
  end
rescue LoadError
  # rspec is absent (library-only bundles); the task is unavailable.
end
