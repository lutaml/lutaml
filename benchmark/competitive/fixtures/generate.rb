#!/usr/bin/env ruby
# frozen_string_literal: true

# Deterministic generator for the standards-style XML fixtures.
#
# The generated files are committed so a clean checkout runs the harness
# without regeneration. Every value is derived from fixed formulas: no
# randomness, no clock, no absolute paths. Run with --check to verify that the
# committed bytes still match the generator.

require "fileutils"

module CompetitiveBenchFixtures
  ROOT = File.expand_path("xml", __dir__)

  module_function

  def niso_sts
    sections = Array.new(12) do |s|
      paragraphs = Array.new(24) do |p|
        idx = (s * 24) + p + 1
        "Section #{s + 1} paragraph #{p + 1}: deterministic benchmark prose for " \
          "standardised technical publishing, iteration #{idx}, with an " \
          "escaped ampersand &amp; and clause reference 4.#{p + 1}."
      end
      lines = ["    <sec id=\"sec-#{s + 1}\">",
               "      <title>Section #{s + 1}: Benchmark Clause</title>"]
      paragraphs.each { |text| lines << "      <p>#{text}</p>" }
      lines << "    </sec>"
      lines.join("\n")
    end

    contributors = Array.new(6) do |i|
      <<~XML.chomp
        <contrib id="contrib-#{i + 1}">
          <surname>Author #{i + 1}</surname>
          <given-names>Benchmark</given-names>
        </contrib>
      XML
    end

    refs = Array.new(48) do |i|
      "      <ref id=\"ref-#{i + 1}\"><mixed-citation>Author #{i + 1}, " \
        "Benchmark clause #{i + 1}, Journal of Reproducible Benchmarks, 2026.</mixed-citation></ref>"
    end

    <<~XML
      <?xml version="1.0" encoding="UTF-8"?>
      <?bench-niso version="1"?>
      <!-- document comment: synthetic NISO STS-like benchmark fixture -->
      <article xmlns="urn:lutaml:bench:niso-sts"
               xmlns:fin="urn:example:fin"
               article-type="research-article">
        <front>
          <article-meta>
            <article-id>10.1000/bench.niso.2026</article-id>
            <title-group><article-title>Reproducible Benchmarking of Standards-Style XML Documents</article-title></title-group>
      #{contributors.join("\n").gsub(/^/, "      ")}
            <abstract>
              <p>Abstract first paragraph: benchmark workload for a standards-style journal article.</p>
              <p>Abstract second paragraph: mixed residue and exact-value checks accompany throughput.</p>
            </abstract>
            <!-- metadata comment -->
          </article-meta>
        </front>
        <body>
      #{sections.join("\n")}
          <fin:aside>residue aside inside body</fin:aside>
          <!-- body comment -->
        </body>
        <back>
          <ref-list>
      #{refs.join("\n")}
          </ref-list>
        </back>
        <fin:footnote>residue footnote at root</fin:footnote>
        <!-- trailing comment -->
      </article>
    XML
  end

  def oscal_catalog
    groups = Array.new(6) do |g|
      controls = Array.new(12) do |c|
        number = (g * 12) + c + 1
        id = "ac-#{number}"
        parts = Array.new(4) do |p|
          prose = "Control statement #{number} part #{p + 1}: deterministic catalog " \
            "prose describing the required benchmark behaviour and its assessment."
          "    <part id=\"#{id}_smt.#{p + 1}\" name=\"item\"><p>#{prose}</p></part>"
        end
        <<~XML.chomp
          <control id="#{id}">
            <title>Control #{number}: Benchmark Access Rule</title>
            <param id="#{id}_prm_1"><label>organization-defined benchmark parameter #{number}a</label></param>
            <param id="#{id}_prm_2"><label>organization-defined benchmark parameter #{number}b</label></param>
            <part id="#{id}_smt" name="statement"><p>Control statement #{number}: the benchmark shall preserve model fidelity.</p></part>
          #{parts.join("\n").gsub(/^/, "  ")}
          </control>
        XML
      end
      <<~XML.chomp
        <group id="grp-#{g + 1}">
          <title>Benchmark Group #{g + 1}</title>
        #{controls.join("\n").gsub(/^/, "  ")}
        </group>
      XML
    end

    <<~XML
      <?xml version="1.0" encoding="UTF-8"?>
      <?bench-oscal revision="2026-12-31"?>
      <!-- document comment: synthetic OSCAL catalog-like benchmark fixture -->
      <catalog xmlns="http://csrc.nist.gov/ns/oscal/1.0"
               xmlns:ext="urn:example:oscal-ext"
               uuid="11111111-2222-4333-8444-555555555555">
        <metadata>
          <title>Reproducible Benchmark Catalog</title>
          <last-modified>2026-12-31T00:00:00Z</last-modified>
          <version>1.0.0</version>
          <oscal-version>1.1.2</oscal-version>
        </metadata>
        <!-- catalog comment -->
      #{groups.join("\n").gsub(/^/, "  ")}
        <ext:extension>residue extension</ext:extension>
        <!-- trailing comment -->
      </catalog>
    XML
  end

  def ubl_invoice
    lines = Array.new(240) do |i|
      number = i + 1
      line_amount = "#{10**19 + number}.5"
      price_amount = "1234.56789012345678905"
      <<~XML.chomp
        <cac:InvoiceLine>
          <cbc:ID>#{number}</cbc:ID>
          <cbc:InvoicedQuantity unitCode="EA">10.5</cbc:InvoicedQuantity>
          <cbc:LineExtensionAmount currencyID="USD">#{line_amount}</cbc:LineExtensionAmount>
          <cac:Item><cbc:Name>Benchmark Item #{format('%04d', number)}</cbc:Name></cac:Item>
          <cac:Price><cbc:PriceAmount currencyID="USD">#{price_amount}</cbc:PriceAmount></cac:Price>
        </cac:InvoiceLine>
      XML
    end

    <<~XML
      <?xml version="1.0" encoding="UTF-8"?>
      <?bench-ubl profile="invoice-2"?>
      <!-- document comment: synthetic UBL invoice-like benchmark fixture -->
      <Invoice xmlns="urn:oasis:names:specification:ubl:schema:xsd:Invoice-2"
               xmlns:cac="urn:oasis:names:specification:ubl:schema:xsd:CommonAggregateComponents-2"
               xmlns:cbc="urn:oasis:names:specification:ubl:schema:xsd:CommonBasicComponents-2"
               xmlns:ext="urn:example:ubl-ext">
        <cbc:ID>INV-2026-0001</cbc:ID>
        <cbc:IssueDate>2026-12-31</cbc:IssueDate>
        <cbc:DocumentCurrencyCode>USD</cbc:DocumentCurrencyCode>
        <!-- invoice comment -->
      #{lines.join("\n").gsub(/^/, "  ")}
        <ext:signature>residue signature</ext:signature>
        <!-- trailing comment -->
      </Invoice>
    XML
  end

  def publication_instance
    publications = Array.new(200) do |i|
      number = i + 1
      published = format("2026-%02d-%02d", (i % 12) + 1, (i % 28) + 1)
      <<~XML.chomp
        <publication id="pub-#{format('%04d', number)}">
          <title>Benchmark Publication #{format('%04d', number)}</title>
          <status>#{%w[draft review final][i % 3]}</status>
          <issued>#{published}</issued>
          <price>19.99</price>
          <peer-reviewed>#{(i % 2).zero?}</peer-reviewed>
          <author><name>Author #{number}a</name><orcid>0000-0002-#{format('%04d', number)}-0001</orcid></author>
          <author><name>Author #{number}b</name></author>
          <identifier scheme="doi"><value>10.1000/bench.pub.#{format('%04d', number)}</value></identifier>
          <identifier scheme="isbn"><value>978-3-16-148410-#{number % 10}</value></identifier>
        </publication>
      XML
    end

    <<~XML
      <?xml version="1.0" encoding="UTF-8"?>
      <catalog xmlns="https://example.org/lutaml/bench/publication" version="1.0">
      #{publications.join("\n").gsub(/^/, "  ")}
      </catalog>
    XML
  end

  def publication_decimal_instance
    <<~XML
      <?xml version="1.0" encoding="UTF-8"?>
      <catalog xmlns="https://example.org/lutaml/bench/publication" version="1.0">
        <publication id="pub-decimal">
          <title>Exact decimal import check</title>
          <status>final</status>
          <issued>2026-12-31</issued>
          <price>12345678901234567890.5</price>
          <peer-reviewed>true</peer-reviewed>
          <author><name>Ada Lovelace</name></author>
        </publication>
      </catalog>
    XML
  end

  def files
    {
      "niso-sts-like.xml" => niso_sts,
      "oscal-catalog-like.xml" => oscal_catalog,
      "ubl-invoice-like.xml" => ubl_invoice,
      "publication.instance.xml" => publication_instance,
      "publication-decimal.instance.xml" => publication_decimal_instance,
    }
  end

  def write_all
    FileUtils.mkdir_p(ROOT)
    files.each { |name, content| File.binwrite(File.join(ROOT, name), content) }
  end

  def check
    mismatches = files.filter_map do |name, content|
      path = File.join(ROOT, name)
      if !File.exist?(path)
        "#{name}: missing"
      elsif File.binread(path) != content
        "#{name}: differs from generator output"
      end
    end
    mismatches.each { |line| warn line }
    mismatches.empty?
  end
end

if $PROGRAM_NAME == __FILE__
  if ARGV.include?("--check")
    exit(CompetitiveBenchFixtures.check ? 0 : 1)
  end

  CompetitiveBenchFixtures.write_all
  CompetitiveBenchFixtures.files.each_key do |name|
    path = File.join(CompetitiveBenchFixtures::ROOT, name)
    puts "wrote #{path} (#{File.size(path)} bytes)"
  end
end
