# frozen_string_literal: true

# Documentation Ruby snippet validator for lutaml/lutaml (#1825).
#
# Syntax-checks every `[source,ruby]` block in README.adoc and docs/**/*.adoc
# (and ```ruby fences in docs Markdown pages) with
# RubyVM::InstructionSequence.compile, emulating what Asciidoctor renders:
# trailing callout markers (`<1>`) are stripped and console prompt lines
# (`> ...`, the convention for example output) are ignored.
#
# Example blocks that are schematic rather than executable Ruby (placeholder
# templates such as `{attribute_name}`, ellipsis sketches, or mixed console
# output) carry the `schematic` role on the source line —
# `[source,ruby,role=schematic]` — and are skipped. In Markdown pages a
# fence is skipped when the preceding line is
# `<!-- docs-snippet: schematic -->`.
#
# Usage:
#   ruby .github/scripts/check_docs_snippets.rb
#
# Exits non-zero, listing every unparseable snippet, when validation fails.

$VERBOSE = nil

EXCLUDED_DIRS = %w[
  docs/_site docs/store/node_modules docs/store/dist docs/vendor
].freeze
ATTR_LINE = /\A\[source,\s*ruby(?:,([^\]]*))?\]\s*\z/
CALLOUT = /[ \t]*<\d+>[ \t]*(?=\n|\z)/
PROMPT = /\A> ?/
SCHEMATIC_MARKER = "<!-- docs-snippet: schematic -->"

def docs_files
  Dir.glob("docs/**/*.adoc").reject do |path|
    EXCLUDED_DIRS.any? { |dir| path.start_with?("#{dir}/") }
  end
end

def schemantic?(attrs)
  attrs.to_s.match?(/\brole\s*=\s*"?schematic"?\b/) ||
    attrs.to_s.split(",").any? { |part| part.strip == "schematic" }
end

def validate_code(code, location, errors)
  return if code.strip.empty?

  RubyVM::InstructionSequence.compile(code, location)
rescue SyntaxError => e
  detail = e.message.lines.map(&:strip)
    .find { |line| line.include?("^") } || e.message.lines.first.to_s.strip
  errors << "#{location}: #{detail}"
end

def strip_console(code)
  code.lines.grep_v(PROMPT).join
end

def check_adoc(file, errors, stats)
  lines = File.readlines(file)
  index = 0
  while index < lines.size
    match = ATTR_LINE.match(lines[index])
    unless match
      index += 1
      next
    end

    block_line = index + 1
    index += 1
    index += 1 while index < lines.size && lines[index].strip.empty?
    delim = lines[index]&.strip
    unless delim&.match?(/\A(-{4,}|\.{4,})\z/)
      errors << "#{file}:#{block_line}: source block has no delimiter"
      next
    end

    index += 1
    body = []
    while index < lines.size && lines[index].strip != delim
      body << lines[index]
      index += 1
    end
    if index >= lines.size
      errors << "#{file}:#{block_line}: unterminated source block"
      next
    end
    index += 1

    if schemantic?(match[1])
      stats[:skipped] += 1
      next
    end

    code = strip_console(body.join).lines.map { |line| line.sub(CALLOUT, "") }.join
    stats[:checked] += 1
    validate_code(code, "#{file}:#{block_line}", errors)
  end
end

def schematic_marker_above?(lines, index)
  cursor = index - 1
  cursor -= 1 while cursor >= 0 && lines[cursor].strip.empty?
  cursor >= 0 && lines[cursor].strip == SCHEMATIC_MARKER
end

def check_markdown(file, errors, stats)
  lines = File.readlines(file)
  index = 0
  while index < lines.size
    if lines[index].match?(/\A```ruby\s*\z/)
      block_line = index + 1
      schemantic = schematic_marker_above?(lines, index)
      index += 1
      body = []
      while index < lines.size && !lines[index].start_with?("```")
        body << lines[index]
        index += 1
      end
      if index >= lines.size
        errors << "#{file}:#{block_line}: unterminated ruby fence"
        next
      end
      if schemantic
        stats[:skipped] += 1
      else
        stats[:checked] += 1
        validate_code(body.join, "#{file}:#{block_line}", errors)
      end
    end
    index += 1
  end
end

errors = []
stats = { checked: 0, skipped: 0 }

if File.exist?("README.adoc")
  check_adoc("README.adoc", errors, stats)
else
  errors << "README.adoc not found"
end

docs_files.each do |file|
  check_adoc(file, errors, stats)
end

Dir.glob("docs/**/*.md").each do |file|
  next if EXCLUDED_DIRS.any? { |dir| file.start_with?("#{dir}/") }

  check_markdown(file, errors, stats)
end

if errors.empty?
  puts "documentation snippets OK " \
       "(#{stats[:checked]} checked, #{stats[:skipped]} schematic skipped)"
else
  abort "#{errors.join("\n")}\n#{errors.size} invalid documentation snippet(s)"
end
