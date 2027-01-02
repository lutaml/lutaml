# frozen_string_literal: true

# Microbenchmark: ordered to_xml walk optimization (lutaml#2159).
#
# Measures repeated to_xml (steady state) and from_xml/to_xml round trips
# on small MathML formulas. When the mml source tree is available (set
# MML_DIR, or the sibling plurimath/mml checkout exists) the MathML V3 and
# V4 models are used; otherwise a synthetic ordered model with many mapped
# element rules exercises the same interpretive walk.
#
# Usage:
#   MML_DIR=/path/to/mml bundle exec ruby -Ilib bench/bench_ordered_walk.rb
#   ITERATIONS=50 bundle exec ruby -Ilib bench/bench_ordered_walk.rb

require "digest"
require "bundler/setup"

$LOAD_PATH.unshift(File.expand_path("../lib", __dir__))

require "lutaml/model"

module BenchOrderedWalk
  MML_DIR = ENV["MML_DIR"] ||
    "/Volumes/Source/src/plurimath/mml"
  ITERATIONS = (ENV["ITERATIONS"] || "200").to_i
  SAMPLES = (ENV["SAMPLES"] || "7").to_i
  WARMUP = 3

  module_function

  def mml_available?
    File.file?(File.join(MML_DIR, "lib", "mml.rb"))
  end

  def load_mml
    $LOAD_PATH.unshift(File.join(MML_DIR, "lib"))
    require "mml"
  end

  def formula_small
    <<~XML
      <math xmlns="http://www.w3.org/1998/Math/MathML">
        <mrow>
          <mi>a</mi><mo>+</mo>
          <mfrac>
            <mrow><mi>b</mi><mo>+</mo><mi>c</mi></mrow>
            <mrow><mi>d</mi><mo>+</mo><mi>e</mi></mrow>
          </mfrac>
          <mo>=</mo>
          <msup><mi>x</mi><mn>2</mn></msup>
          <mo>+</mo>
          <msqrt><mrow><mi>y</mi><mo>+</mo><mi>z</mi></mrow></msqrt>
        </mrow>
      </math>
    XML
  end

  def formula_big
    group = <<~XML.strip
      <mrow>
        <mfrac>
          <mrow><mi>a</mi><mo>+</mo><mi>b</mi></mrow>
          <mrow><mi>c</mi><mo>+</mo><mi>d</mi></mrow>
        </mfrac>
        <mo>+</mo>
        <msup><mi>x</mi><mn>2</mn></msup>
        <mo>+</mo>
        <msqrt><mrow><mi>y</mi><mo>+</mo><mi>z</mi></mrow></msqrt>
      </mrow>
    XML
    <<~XML
      <math xmlns="http://www.w3.org/1998/Math/MathML">
        <mrow>
          #{Array.new(4) { group }.join("\n")}
        </mrow>
      </math>
    XML
  end

  def measure_time(iterations, &block)
    GC.start
    GC.disable
    started = Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID)
    iterations.times(&block)
    elapsed = Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID) - started
    GC.enable
    elapsed
  end

  def measure(name, iterations: ITERATIONS, &block)
    WARMUP.times(&block)
    per_op = Array.new(SAMPLES) do
      measure_time(iterations, &block) / iterations
    end
    min = per_op.min
    median = per_op.sort[per_op.length / 2]
    printf "  %<name>-38s min %<min>7.3f ms CPU/op   " \
           "median %<median>7.3f ms CPU/op\n",
           name: name, min: min * 1000, median: median * 1000
    min * 1000
  end

  def bench_cases(cases)
    cases.each do |label, (xml, parse)|
      doc = parse.call(xml)
      output = doc.to_xml
      puts "\n#{label} (#{output.bytesize} B output)"
      puts "  output sha256: #{Digest::SHA256.hexdigest(output)}"
      measure("#{label} to_xml") { doc.to_xml }
      measure("#{label} from_xml") { parse.call(xml) }
      measure("#{label} from_xml+to_xml") { parse.call(xml).to_xml }
    end
  end

  def run_mml
    load_mml
    [3, 4].each do |version|
      parse = ->(xml) { Mml.parse(xml, version: version) }
      bench_cases(
        "MML V#{version} 15-node" => [formula_small, parse],
        "MML V#{version} big" => [formula_big, parse],
      )
    end
  end

  def run_synthetic
    node_class = Class.new(Lutaml::Model::Serializable) do
      attr_names = Array.new(120) { |i| :"e#{i}" }
      attr_names.each { |name| attribute name, :string }
      attribute :label, :string
      attribute :children, self, collection: true

      xml do
        element "node"
        ordered
        map_element "label", to: :label
        map_element "node", to: :children
        attr_names.each { |name| map_element name.to_s, to: name }
      end
    end
    Object.const_set(:BenchOrderedNode, node_class) unless
      defined?(BenchOrderedNode)

    children = (1..14).map do |i|
      "<node><label>n#{i}</label></node>"
    end.join
    xml = "<node><label>root</label>#{children}</node>"
    parse = ->(input) { BenchOrderedNode.from_xml(input) }
    bench_cases("synthetic ordered 15-node" => [xml, parse])
  end

  def run
    puts "Ruby #{RUBY_VERSION} / #{RUBY_PLATFORM} / iterations=#{ITERATIONS} samples=#{SAMPLES}"
    if mml_available?
      run_mml
    else
      puts "mml source not found at #{MML_DIR}; using synthetic ordered model"
      run_synthetic
    end
  end
end

BenchOrderedWalk.run
