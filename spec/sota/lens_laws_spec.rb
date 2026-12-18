# frozen_string_literal: true

require "spec_helper"
require_relative "support/lens_laws_shapes"

RSpec.describe "SOTA Rung 2 lens laws" do
  let(:registry) { SotaLensLaws::Declarations.registry }
  let(:sample_count) { SotaLensLaws.model_sample_count }
  let(:xml_shapes) { SotaLensLaws::Shapes.all_xml }
  let(:kv_shapes) { SotaLensLaws::Shapes.kv_shapes }

  it "pins the five corpora with deterministic generated documents" do
    corpora = SotaLensLaws::Shapes.corpus_shapes
    expect(corpora.map(&:name)).to eq(SotaLensLaws::Shapes.corpus_names)
    expect(corpora.map(&:seed)).to eq([
                                        2_026_121_821, 2_026_121_822, 2_026_121_823,
                                        2_026_121_824, 2_026_121_825
                                      ])

    corpora.each do |shape|
      documents = shape.documents
      expect(documents).not_to be_empty
      expect(documents.any? { |doc| doc.features.include?(:corpus_clean) })
        .to be(true)
      expect(documents.any? { |doc| !doc.residue_tokens.empty? })
        .to be(true)
      expect(shape.documents.map(&:xml)).to eq(documents.map(&:xml))
    end
  end

  SotaLensLaws.available_xml_engines.each do |engine|
    SotaLensLaws::LAWS.each do |law|
      it "#{engine} satisfies #{law} across XML shapes and corpora" do
        runner = SotaLensLaws::Laws.new(
          registry: registry, sample_count: sample_count,
        )
        result = runner.run_xml(engine, xml_shapes, laws: [law])
        expect(result.failures).to be_empty, result.failures.join("\n")
        expect(result.asserted + result.opted_out).to be_positive
      end
    end
  end

  %i[json yaml].each do |format|
    SotaLensLaws.available_kv_adapters(format).each do |adapter|
      SotaLensLaws::LAWS.each do |law|
        it "#{format}/#{adapter} satisfies #{law} across KV shapes" do
          runner = SotaLensLaws::Laws.new(
            registry: registry, sample_count: sample_count,
          )
          result = runner.run_kv(format, adapter, kv_shapes, laws: [law])
          expect(result.failures).to be_empty, result.failures.join("\n")
          expect(result.asserted + result.opted_out).to be_positive
        end
      end
    end
  end

  it "documents every degraded case with a registered clause and fallback" do
    declarations = registry.declarations.values
    expect(declarations).not_to be_empty

    declarations.each do |entry|
      expect(entry.rationale).not_to be_empty
      expect(SotaLensLaws::CLAUSES).to have_key(entry.clause)
      shape = SotaLensLaws::Shapes.find(entry.shape)
      expect(shape).not_to be_nil
      features = shape.documents.flat_map(&:features)
      samples = shape.model_samples(3).flat_map do |model|
        shape.sample_features(model)
      end
      expect(features + samples + [:model_sample]).to include(entry.feature)
    end
    expect(SotaLensLaws::Fallbacks.implemented_clauses)
      .to match_array(SotaLensLaws::CLAUSES.keys)
  end

  it "exercised every registered opt-out through its fallback assertion" do
    available_engines = SotaLensLaws.available_xml_engines
    missing = registry.declarations.values.reject do |entry|
      if entry.engine != :any &&
          SotaLensLaws::Shapes.find(entry.shape).kind == :xml &&
          !available_engines.include?(entry.engine)
        true
      else
        registry.hits[entry.key].positive?
      end
    end
    # Top up when an example is filtered out or the order is randomised.
    missing.group_by do |entry|
      [entry.shape, entry.law, entry.engine]
    end.each_key do |key|
      shape_name, law, engine_key = key
      shape = SotaLensLaws::Shapes.find(shape_name)
      runner = SotaLensLaws::Laws.new(registry: registry, sample_count: 1)
      if shape.kind == :xml
        engines = if engine_key == :any
                    [available_engines.first]
                  elsif available_engines.include?(engine_key)
                    [engine_key]
                  else
                    []
                  end
        engines.compact.each do |engine|
          runner.run_xml(engine, [shape], laws: [law])
        end
      else
        format = :json
        adapter = SotaLensLaws.available_kv_adapters(format).first
        next unless adapter

        runner.run_kv(format, adapter, [shape], laws: [law])
      end
    end
    still_missing = registry.declarations.values.reject do |entry|
      if entry.engine != :any &&
          SotaLensLaws::Shapes.find(entry.shape).kind == :xml &&
          !available_engines.include?(entry.engine)
        true
      else
        registry.hits[entry.key].positive?
      end
    end
    expect(still_missing.map(&:key)).to be_empty
  end

  it "exercises supported complement stability as well as fallbacks" do
    ordered = SotaLensLaws::Shapes.find(:ordered)
    mixed = SotaLensLaws::Shapes.find(:mixed_content)
    raw = SotaLensLaws::Shapes.find(:raw_element)

    [ordered, mixed, raw].each do |shape|
      residue_docs = shape.documents.select do |doc|
        doc.features.include?(:comment_inside) ||
          doc.features.include?(:raw_foreign)
      end
      expect(residue_docs).not_to be_empty
    end

    engine = SotaLensLaws.available_xml_engines.first
    skip "no XML engine available" unless engine

    runner = SotaLensLaws::Laws.new(
      registry: SotaLensLaws::Declarations.fresh_registry,
      sample_count: 1,
    )
    result = runner.run_xml(
      engine, [ordered, mixed, raw], laws: [:complement_stability]
    )
    expect(result.failures).to be_empty, result.failures.join("\n")
    expect(result.asserted).to be_positive
  end
end
