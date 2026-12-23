# frozen_string_literal: true

# Documentation link checker for lutaml/lutaml (#1825).
#
# Source mode (always runs): every relative `link:`/`xref:` target in
# README.adoc resolves to a file in the repository, because GitHub renders
# the README from the source tree.
#
# Site mode (one or more SITE_DIR arguments): every internal href/src in a
# built static documentation site resolves to a file in that site's output.
# Covers the Jekyll site (docs/_site) and the store Astro site
# (docs/store/dist).
#
# Usage:
#   ruby .github/scripts/check_docs_links.rb [SITE_DIR ...]
#
# Exits non-zero, listing every broken target, when a link is broken.

require "cgi"
require "pathname"

EXTERNAL_PREFIXES = ["http://", "https://", "mailto:", "tel:", "javascript:",
                     "data:", "//"].freeze
README = "README.adoc"

def external_target?(target)
  target.empty? || target.start_with?("#") ||
    EXTERNAL_PREFIXES.any? { |prefix| target.start_with?(prefix) }
end

def check_readme(errors)
  return errors << "#{README} not found" unless File.exist?(README)

  File.readlines(README).each_with_index do |line, index|
    next if line.lstrip.start_with?("//")

    line.scan(/(?:link|xref):([^\s\[\]]+)\[/).each do |match|
      raw = match[0]
      next if raw.include?("{")

      target = raw.sub(/#.*/, "")
      next if external_target?(target)

      resolved = target.delete_prefix("/")
      candidates = [resolved, "#{resolved}.adoc", "#{resolved}.md",
                    "#{resolved}/index.adoc", "#{resolved}/index.md"]
      next if candidates.any? { |candidate| File.exist?(candidate) }

      errors << "#{README}:#{index + 1}: #{raw}"
    end
  end
end

def site_file?(site_dir, url_path)
  clean = url_path.delete_prefix("/")
  return File.file?(File.join(site_dir, "index.html")) if clean.empty?

  if url_path.end_with?("/")
    File.file?(File.join(site_dir, clean, "index.html"))
  else
    [clean, "#{clean}.html", File.join(clean, "index.html")].any? do |candidate|
      File.file?(File.join(site_dir, candidate))
    end
  end
end

# Resolve a root-relative path either as-is or with the site's baseurl
# prefix (e.g. /lutaml or /lutaml-store) stripped.
def absolute_site_file?(site_dir, url_path)
  return true if site_file?(site_dir, url_path)

  stripped = url_path.sub(%r{\A/[^/]+}, "")
  stripped != url_path && site_file?(site_dir, stripped)
end

def resolve_relative(page_url, target)
  base = if page_url.end_with?("/")
           page_url
         else
           "#{File.dirname(page_url)}/"
         end
  Pathname.new(base + target).cleanpath.to_s
end

def tag_links(html)
  html.scan(/<[a-zA-Z][^>]*>/).flat_map do |tag|
    tag.scan(/\b(?:href|src)\s*=\s*(?:"([^"]*)"|'([^']*)')/).map do |match|
      match[0] || match[1]
    end
  end
end

def check_site(site_dir, errors)
  unless File.directory?(site_dir)
    return errors << "site directory not found: #{site_dir}"
  end

  Dir.glob(File.join(site_dir, "**", "*.html")).each do |file|
    relative = file.delete_prefix("#{site_dir}/")
    page_url = "/#{relative}".sub(%r{/index\.html\z}, "/")
    page_url = "/" if page_url == "/index.html"

    tag_links(File.read(file)).each do |raw|
      next if external_target?(raw)

      target = CGI.unescape(raw.sub(/#.*/, "").sub(/\?.*/, ""))
      next if target.empty?

      resolved = if target.start_with?("/")
                   target
                 else
                   resolve_relative(page_url, target)
                 end

      next if absolute_site_file?(site_dir, resolved)

      errors << "#{relative}: #{raw}"
    end
  end
end

errors = []
check_readme(errors)
ARGV.each { |site_dir| check_site(site_dir, errors) }

if errors.empty?
  puts "documentation links OK"
else
  errors.uniq.each { |error| warn error }
  abort "#{errors.uniq.size} broken documentation link(s)"
end
