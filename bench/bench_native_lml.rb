# frozen_string_literal: true

# A/B benchmark and gate for the bundled extension's LML, grammar-lens and
# canonical lanes (lutaml/lutaml#2139).
#
#   bundle exec ruby -Ilib bench/bench_native_lml.rb
#
# Verifies result and digest parity between the bundled extension's native
# entries and their Ruby / Parsanol reference lanes on the shipped
# fixtures, and gates the lanes that are routed:
#
# * XML canonical form, digest and equivalence (`Lutaml::Native` seam over
#   canon-rs) against `Canon::Digest` / `Canon::Comparison`, which are the
#   pure-Ruby reference here;
# * the Ruby LML parser and grammar-lens lanes: when the Parsanol native
#   backend is present they stay on the faster Parsanol batch lane (no
#   regression gate against the direct Parsanol call); when it is absent
#   the bundled native entries are selected and must beat the pure-Ruby
#   Parsanol interpreter.
#
# Prints SKIP (exit 0) when the extension or its grammar/canon capabilities
# are unavailable.

# Canon 0.3.158+ defaults XML C14N to its leptris native implementation;
# the gate compares the native canon-rs lane against the pure-Ruby Canon
# reference, so pin the reference lane to the Ruby C14N processor.
ENV["CANON_C14N_BACKEND"] = "ruby"

require "lutaml/lml"
require "canon"
require "digest"
require "json"
require "stringio"

module NativeLmlBench
  ROOT = File.expand_path("..", __dir__)
  RS3001 = File.join(ROOT, "spec/lml/fixtures/rs3001")
  GRAMMAR_LENS = File.join(ROOT, "spec/lml/fixtures/grammar_lens")
  XML_FIXTURE = File.join(ROOT, "spec/fixtures/complement/oscal-basic-catalog.xml")
  INI_INPUT = "[core]\nname = x\n[extra]\ndebug = true\n"
  ITERATIONS = (ENV["ITERS"] || 25).to_i
  PAIRS = (ENV["PAIRS"] || 2).to_i

  module_function

  def cpu_time
    Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID)
  end

  def digest(value)
    text = value.is_a?(String) ? value : JSON.generate(value)
    Digest::SHA256.hexdigest(text)
  end

  def median(values)
    sorted = values.sort
    mid = sorted.size / 2
    sorted.size.odd? ? sorted[mid] : (sorted[mid - 1] + sorted[mid]) / 2.0
  end

  # Measure two lanes one adjacent call at a time, alternating which lane
  # goes first so load drift affects both lanes within the same pair.
  def paired(label, first, second, iterations)
    [first, second].each { |lane| 3.times { yield(lane) } }
    times = { first => [], second => [] }
    digests = { first => [], second => [] }
    iterations.times do |index|
      order = index.even? ? [first, second] : [second, first]
      order.each do |lane|
        GC.start
        started = cpu_time
        output = yield(lane)
        times[lane] << (cpu_time - started)
        digests[lane] << digest(output)
      end
    end
    same = digests[first].uniq.size == 1 && digests[first] == digests[second]
    ratios = times[first].zip(times[second]).map { |a, b| a / b }
    ratio = median(ratios)
    printf(
      "%<label>-24s %<first>-10s %<a>8.3fms | %<second>-10s %<b>8.3fms | " \
      "%<ratio>6.2fx | digest %<same>s\n",
      label: label, first: first, a: median(times[first]) * 1000,
      second: second, b: median(times[second]) * 1000,
      ratio: ratio, same: same ? "same" : "DIFFER"
    )
    [ratio, same]
  end

  def lane_switch(lane)
    Lutaml::Model::Config.native_kv_lane = lane == :reference ? :ruby : :native
  end

  def main
    Lutaml::Native.extension_loaded?
    unless Lutaml::Native.lml_parse_available? &&
        Lutaml::Native.grammar_lens_available? &&
        Lutaml::Native.canonical_available?
      puts "SKIP: native extension or grammar/canon capabilities unavailable"
      return 0
    end

    failures = []
    sources = Dir.glob(File.join(RS3001, "*.lml")).map do |path|
      File.read(path, encoding: "UTF-8")
    end

    # --- parity checks ------------------------------------------------
    tree_mismatch = sources.count do |source|
      reference = Lutaml::Lml::Transform.new.apply(
        Lutaml::Lml::Grammar.artifact.parse("diagram", source),
      )
      native = Lutaml::Lml::Transform.new.apply(
        Lutaml::Lml::NativeParse.tree(source),
      )
      reference != native
    end
    printf("%<label>-24s %<same>d/%<total>d fixtures identical\n",
           label: "lml-parse-tree", same: sources.length - tree_mismatch,
           total: sources.length)
    if tree_mismatch.positive?
      failures << "lml-parse-tree: #{tree_mismatch} fixture trees differ"
    end

    ini_path = File.join(GRAMMAR_LENS, "ini.parg")
    lens = Lutaml::Lml::GrammarLens.bind(
      :bench_lml_native, grammar: ini_path, entry: "main",
                         put: { sections: "[{name}]\n", settings: "{key} = {value}\n" }
    )
    classes = Lutaml::Lml.compile(StringIO.new(
                                    File.read(File.join(GRAMMAR_LENS, "ini.lml"), encoding: "UTF-8"),
                                  ))
    instance = classes["IniFile"].from_bench_lml_native(INI_INPUT)
    reference_values = lens.artifact.parse_and_bind("main", INI_INPUT,
                                                    mode: :native)
    native_values = Lutaml::Native.native_lens_parse_and_bind(
      ini_path, "main", INI_INPUT
    )
    unless JSON.generate(reference_values) == JSON.generate(native_values)
      failures << "lens-values: native and Parsanol bound maps differ"
    end
    reference_write = lens.write(instance)
    native_write = Lutaml::Native.native_lens_write(
      ini_path, "main", instance.to_hash, lens.put
    )
    unless reference_write == native_write
      failures << "lens-write: native and Ruby rendered templates differ"
    end
    printf("%<label>-24s values %<v>s | write %<w>s\n",
           label: "lens-parity",
           v: JSON.generate(reference_values) == JSON.generate(native_values) ? "same" : "DIFFER",
           w: reference_write == native_write ? "same" : "DIFFER")

    # --- routed lane: XML canonical form / digest / equivalence -------
    xml = File.read(XML_FIXTURE, encoding: "UTF-8")
    other = xml.sub("<catalog", '<catalog data-bench="1"')

    ratio, same = paired("xml-canonical-form", :reference, :native, 30 * PAIRS) do |lane|
      if lane == :reference
        Canon::Digest.canonical_form(xml, :xml)
      else
        Lutaml::Native.canonical_form("xml", xml)
      end
    end
    failures << "xml-canonical-form: digest mismatch" unless same
    failures << "xml-canonical-form: speedup #{ratio.round(2)}x < 3x" if ratio < 3.0

    ratio, same = paired("xml-canonical-digest", :reference, :native, 30 * PAIRS) do |lane|
      if lane == :reference
        Canon::Digest.digest(xml, :xml)
      else
        Lutaml::Native.canonical_digest("xml", xml)
      end
    end
    failures << "xml-canonical-digest: digest mismatch" unless same
    failures << "xml-canonical-digest: speedup #{ratio.round(2)}x < 3x" if ratio < 3.0

    ratio, same = paired("xml-equivalence", :reference, :native, 10 * PAIRS) do |lane|
      if lane == :reference
        Canon::Comparison.equivalent?(xml, other, format: :xml,
                                                  profile: :strict)
      else
        Lutaml::Native.canonical_equivalent_with_profile(
          "xml", xml, other, "strict"
        )
      end
    end
    failures << "xml-equivalence: result mismatch" unless same
    failures << "xml-equivalence: speedup #{ratio.round(2)}x < 2x" if ratio < 2.0

    # --- LML parser / grammar lens routing ----------------------------
    reference_parser = ->(source) do
      Lutaml::Lml::Grammar.artifact.parse("diagram", source)
    end
    routed_parser = ->(source) { Lutaml::Lml::Parser.new.parse(source) }
    source = sources.first

    if Lutaml::Native.native_lml_parse_selected?
      ratio, same = paired("lml-parse-routed", :reference, :routed, 10 * PAIRS) do |lane|
        lane == :reference ? reference_parser.call(source) : routed_parser.call(source)
      end
      failures << "lml-parse-routed: result mismatch" unless same
      failures << "lml-parse-routed: routed lane #{ratio.round(2)}x < 1.2x" if ratio < 1.2
    else
      # Parsanol's native backend is present: the Ruby parser must stay on
      # the Parsanol batch lane with no measurable routing overhead.
      ratio, same = paired("lml-parse-passthrough", :direct, :routed, 10 * PAIRS) do |lane|
        lane == :direct ? reference_parser.call(source) : routed_parser.call(source)
      end
      failures << "lml-parse: result mismatch" unless same
      failures << "lml-parse: routing overhead #{ratio.round(2)}x > 1.2x" if ratio > 1.2
    end

    if Lutaml::Native.native_grammar_lens_selected?
      ratio, same = paired("lens-values-routed", :reference, :routed, 200 * PAIRS) do |lane|
        lane_switch(lane == :reference ? :reference : :auto)
        lens.values(INI_INPUT)
      end
      failures << "lens-values-routed: result mismatch" unless same
      failures << "lens-values-routed: routed lane #{ratio.round(2)}x < 1.2x" if ratio < 1.2
    else
      ratio, same = paired("lens-values-passthrough", :direct, :routed, 200 * PAIRS) do |lane|
        if lane == :direct
          lens.artifact.parse_and_bind("main", INI_INPUT, mode: :native)
        else
          lane_switch(:auto)
          lens.values(INI_INPUT)
        end
      end
      failures << "lens-values: result mismatch" unless same
      failures << "lens-values: routing overhead #{ratio.round(2)}x > 1.2x" if ratio > 1.2
    end

    if failures.empty?
      puts "PASS: native LML/grammar/canonical parity and lane gates satisfied"
      0
    else
      puts "FAIL:"
      failures.each { |failure| puts "  #{failure}" }
      1
    end
  ensure
    Lutaml::Model::Config.native_kv_lane = :auto
  end
end

exit NativeLmlBench.main if $PROGRAM_NAME == __FILE__
