# frozen_string_literal: true

require "bundler/gem_tasks"

begin
  require "digest/sha2"
  require "fileutils"
  require "rb_sys/extensiontask"

  gemspec = Gem::Specification.load("lutaml.gemspec")

  # The glibc Linux gems carry the libc-explicit -linux-gnu suffix: a bare
  # `-linux` platform also matches a musl host (Gem::Platform#=== treats the
  # unversioned linux platform as compatible with -linux-musl), which lets
  # Alpine resolve the glibc gem over the -linux-musl one.
  NATIVE_PLATFORMS = %w[
    aarch64-linux-gnu
    aarch64-linux-musl
    aarch64-mingw-ucrt
    arm-linux-gnu
    arm-linux-musl
    arm64-darwin
    x64-mingw-ucrt
    x86_64-darwin
    x86_64-linux-gnu
    x86_64-linux-musl
  ].freeze

  class NestedExtensionTask < RbSys::ExtensionTask
    EXTENSION_DIR = File.expand_path("ext/lutaml_rs_native")

    def cargo_metadata
      @cargo_metadata ||= Dir.chdir(EXTENSION_DIR) { super }
    end
  end

  NestedExtensionTask.new("lutaml-rs-native", gemspec) do |ext|
    ext.lib_dir = "lib/lutaml_rs"
    ext.cross_compile = true
    ext.cross_platform = if ENV["RUBY_TARGET"]
                           [ENV["RUBY_TARGET"]]
                         else
                           NATIVE_PLATFORMS
                         end
  end

  desc "Build the source gem for the RUBY platform"
  task "gem:native:any" => %w[build]

  desc "Generate SHA512 checksums for every gem in pkg/ into checksums/"
  task :checksums do
    FileUtils.mkdir_p("checksums")
    gems = Dir["pkg/*.gem"]
    raise "no gems found in pkg/ — build one first" if gems.empty?

    gems.each do |gem_file|
      checksum = Digest::SHA512.file(gem_file).hexdigest
      target = File.join("checksums", "#{File.basename(gem_file)}.sha512")
      File.write(target, "#{checksum}\n")
      puts "wrote #{target}"
    end
  end

  desc "Build the source gem and write its checksum"
  task "gem:native:any:checksum" => %w[gem:native:any checksums]
rescue LoadError
  # Dev-only: the rake-compiler-dock image carries production dependencies
  # only and still has to load this Rakefile for cross-gem builds.
end

# Guard the rspec/rubocop requires so the file loads with only `rake` +
# `bundler` available.
begin
  require "rspec/core/rake_task"
  RSpec::Core::RakeTask.new(:spec)
rescue LoadError
end

begin
  require "rubocop/rake_task"
  RuboCop::RakeTask.new
rescue LoadError
end

Dir.glob("lib/tasks/**/*.rake").each { |r| load r }

task default: %i[spec rubocop]
