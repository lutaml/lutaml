# frozen_string_literal: true

# Verify every built platform artifact before a release publishes it
# (lutaml/lutaml#1819): the gems whose platforms cannot execute natively
# on GitHub runners (musl, 32-bit ARM) and the lib-only x64-mingw32
# stub get their payload checked here instead of a smoke install.
require "rubygems/package"

EXPECTED_PLATFORMS = %w[
  aarch64-linux-gnu
  aarch64-linux-musl
  arm-linux-gnu
  arm-linux-musl
  x86_64-linux-gnu
  x86_64-linux-musl
  arm64-darwin
  x86_64-darwin
  x64-mingw-ucrt
  aarch64-mingw-ucrt
  x64-mingw32
].freeze

NATIVE_BINARY = /lutaml_rs_native\.(?:so|bundle|dll)\z/

pkg_dir = ARGV[0] or abort "usage: verify_platform_artifacts.rb <pkg dir>"
gems = Dir[File.join(pkg_dir, "*.gem")]
abort "no gem artifacts found in #{pkg_dir}" if gems.empty?

versions = {}
problems = []

EXPECTED_PLATFORMS.each do |platform|
  path = gems.find { |g| File.basename(g).end_with?("-#{platform}.gem") }
  unless path
    problems << "missing artifact for platform #{platform}"
    next
  end

  begin
    package = Gem::Package.new(path)
    spec = package.spec
    versions[spec.version] = path
    unless spec.platform.to_s == platform
      problems << "#{File.basename(path)} declares platform #{spec.platform}"
    end
    contents = package.contents
    unless contents.include?("lib/lutaml/model/version.rb")
      problems << "#{File.basename(path)} has no lib/lutaml/model/version.rb"
    end
    native = contents.grep(NATIVE_BINARY)
    if platform == "x64-mingw32"
      unless native.empty?
        problems << "#{File.basename(path)} stub must not carry a native binary"
      end
    elsif native.empty?
      problems << "#{File.basename(path)} carries no native extension binary"
    end
  rescue StandardError => e
    problems << "#{File.basename(path)} is not a valid gem: #{e.message}"
  end
end

if versions.size > 1
  problems << "artifacts carry different versions: #{versions.keys.sort.join(', ')}"
end

if problems.empty?
  puts "verified #{EXPECTED_PLATFORMS.size} platform artifacts for lutaml " \
       "#{versions.keys.first}"
else
  problems.each { |problem| warn "::error::#{problem}" }
  exit 1
end
