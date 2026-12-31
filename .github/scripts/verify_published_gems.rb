#!/usr/bin/env ruby
# frozen_string_literal: true

# Post-publish verification for a release: poll RubyGems until every
# expected platform artifact (10 native platforms, the x64-mingw32 stub,
# and the source gem) appears for the version, is not yanked, and carries
# the same SHA-256 as the locally built artifact.
require "digest"
require "json"
require "net/http"
require "uri"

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
  ruby
].freeze

ATTEMPTS = Integer(ENV.fetch("VERIFY_ATTEMPTS", "20"))
INTERVAL = Integer(ENV.fetch("VERIFY_INTERVAL", "30"))

def fetch_versions
  uri = URI("https://rubygems.org/api/v1/versions/lutaml.json")
  response = Net::HTTP.get_response(uri)
  unless response.is_a?(Net::HTTPSuccess)
    raise "RubyGems API returned #{response.code}: #{response.message}"
  end

  JSON.parse(response.body)
end

version, pkg_dir = ARGV
abort "usage: verify_published_gems.rb VERSION PKG_DIR" if version.to_s.empty? || pkg_dir.to_s.empty?

# A `bump_type=skip` release republishes an existing version; a rebuilt gem
# can differ byte-for-byte from the artifact already on RubyGems, so SHA
# equality is not expected there. Fresh releases still require it.
allow_mismatch = ENV["ALLOW_REPUSH_MISMATCH"] == "true"
write_checksums = ENV["WRITE_PUBLISHED_CHECKSUMS"] == "true"

expected_files = EXPECTED_PLATFORMS.to_h do |platform|
  filename =
    if platform == "ruby"
      "lutaml-#{version}.gem"
    else
      "lutaml-#{version}-#{platform}.gem"
    end
  [platform, filename]
end

local_shas = expected_files.to_h do |platform, filename|
  path = File.join(pkg_dir, filename)
  abort "missing local artifact #{filename} in #{pkg_dir}" unless File.file?(path)

  [platform, Digest::SHA256.file(path).hexdigest]
end

last_problem = nil
ATTEMPTS.times do |attempt|
  begin
    entries = fetch_versions.select { |entry| entry["number"] == version }
    by_platform = entries.to_h { |entry| [entry["platform"], entry] }
    missing = EXPECTED_PLATFORMS - by_platform.keys
    yanked = EXPECTED_PLATFORMS.select do |platform|
      by_platform.dig(platform, "yanked")
    end
    mismatched = EXPECTED_PLATFORMS.filter_map do |platform|
      entry = by_platform[platform]
      next unless entry
      next unless entry["sha"] && entry["sha"] != local_shas[platform]

      "#{platform} (#{entry['sha']} != #{local_shas[platform]})"
    end
    if allow_mismatch && !mismatched.empty?
      puts "repush/skip mode: published artifacts differ from rebuilt local " \
           "gems (#{mismatched.size}); verifying presence only"
      mismatched = []
    end
    if missing.empty? && yanked.empty? && mismatched.empty?
      if write_checksums
        lines = EXPECTED_PLATFORMS.map do |platform|
          sha = by_platform.dig(platform, "sha")
          abort "::error::RubyGems API has no SHA-256 for #{platform}" unless sha

          "#{sha}  #{expected_files[platform]}"
        end
        File.write(File.join(pkg_dir, "CHECKSUMS"), "#{lines.join("\n")}\n")
        puts "wrote #{File.join(pkg_dir, 'CHECKSUMS')} from published SHA-256 values"
      end
      puts "verified #{EXPECTED_PLATFORMS.size} published lutaml #{version} " \
           "artifacts on RubyGems"
      exit 0
    end
    last_problem = [
      ("missing: #{missing.join(', ')}" unless missing.empty?),
      ("yanked: #{yanked.join(', ')}" unless yanked.empty?),
      ("sha mismatch: #{mismatched.join(', ')}" unless mismatched.empty?),
    ].compact.join("; ")
  rescue StandardError => e
    last_problem = "API error: #{e.message}"
  end
  if attempt + 1 < ATTEMPTS
    puts "waiting for published artifacts (#{attempt + 1}/#{ATTEMPTS}): #{last_problem}"
    sleep INTERVAL
  end
end

abort "::error::lutaml #{version} did not verify on RubyGems: #{last_problem}"
