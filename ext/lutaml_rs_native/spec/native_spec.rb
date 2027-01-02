# frozen_string_literal: true

require 'json'
require 'lutaml/model'

unless Lutaml::Native.extension_loaded?
  abort "native extension did not load: #{Lutaml::Native.extension_load_error}"
end

# Fixture builders for the Lutaml::Native specs. Each call returns fresh real
# Ruby objects (Hashes/Arrays) — no test doubles.
# rubocop:disable-next Metrics/ModuleLength, Metrics/MethodLength
module NativeSpecFixtures
  module_function

  def node_plan
    {
      plan_version: 1,
      plans: {
        'node@default' => {
          plan_version: 1,
          format: 'json',
          model: 'Node',
          register: 'default',
          rows: [
            { kind: 'scalar', wire: 'name', attribute: 'name',
              type: 'string', absent_action: 'set' },
            { kind: 'model', wire: 'child', attribute: 'child',
              plan: 'node@default', absent_action: 'set' },
            { kind: 'model', wire: 'children', attribute: 'children',
              plan: 'node@default', collection: true,
              absent_action: 'set', empty_collection_default: true,
              render_empty: 'as_empty' }
          ],
          unmapped: nil
        }
      }
    }
  end

  def policy_plan
    {
      plan_version: 1,
      plans: {
        'policy' => {
          plan_version: 1,
          format: 'json',
          model: 'Policy',
          register: nil,
          rows: [
            { kind: 'scalar', wire: 'nil', attribute: 'present_nil',
              type: 'string', absent_action: 'set' },
            { kind: 'scalar', wire: 'missing', attribute: 'absent_set',
              type: 'string', absent_action: 'set' },
            { kind: 'scalar', wire: 'd', attribute: 'with_default',
              type: 'integer', absent_action: 'set', default: '7' },
            { kind: 'scalar', wire: 'skip', attribute: 'skip_me',
              type: 'string', absent_action: 'skip' },
            { kind: 'scalar', wire: 'full_name', attribute: 'full_name',
              type: 'string', absent_action: 'set' },
            { kind: 'scalar', wire: 'fullName', attribute: 'full_name',
              type: 'string', absent_action: 'set' },
            { kind: 'scalar', wire: 'items', attribute: 'items',
              type: 'string', collection: true,
              absent_action: 'set', empty_collection_default: true }
          ],
          unmapped: nil
        }
      }
    }
  end

  def render_plan
    {
      plan_version: 1,
      plans: {
        'render' => {
          plan_version: 1,
          format: 'json',
          model: 'Render',
          register: nil,
          rows: [
            { kind: 'scalar', wire: 'omit', attribute: 'omit',
              type: 'string', absent_action: 'skip', render_nil: 'omit' },
            { kind: 'scalar', wire: 'as_nil', attribute: 'as_nil',
              type: 'string', absent_action: 'skip', render_nil: 'as_nil' },
            { kind: 'scalar', wire: 'as_empty', attribute: 'as_empty',
              type: 'string', absent_action: 'skip', render_nil: 'as_empty' },
            { kind: 'scalar', wire: 'as_blank', attribute: 'as_blank',
              type: 'string', absent_action: 'skip', render_nil: 'as_blank' },
            { kind: 'scalar', wire: 'coll_empty', attribute: 'coll_empty',
              type: 'string', collection: true,
              absent_action: 'skip', render_nil: 'as_empty' },
            { kind: 'scalar', wire: 'count', attribute: 'count',
              type: 'integer', absent_action: 'set' },
            { kind: 'scalar', wire: 'ratio', attribute: 'ratio',
              type: 'float', absent_action: 'set' }
          ],
          unmapped: nil
        }
      }
    }
  end

  def extra_plan
    {
      plan_version: 1,
      plans: {
        'extra' => {
          plan_version: 1,
          format: 'json',
          model: 'Extra',
          register: nil,
          rows: [
            { kind: 'scalar', wire: 'known', attribute: 'known',
              type: 'string', absent_action: 'skip' }
          ],
          unmapped: { target: 'extra', claimed: ['known'] }
        }
      }
    }
  end

  def walk_plan
    {
      plan_version: 1,
      plans: {
        'walk' => {
          plan_version: 1,
          format: 'json',
          model: 'Walk',
          register: nil,
          rows: [
            { kind: 'scalar', wire: 'walk', attribute: 'walk',
              type: 'string', absent_action: 'walk' }
          ],
          unmapped: nil
        }
      }
    }
  end

  def child_map_plan
    {
      plan_version: 1,
      plans: {
        'schema' => {
          plan_version: 1,
          format: 'json',
          model: 'Schema',
          register: nil,
          rows: [
            { kind: 'scalar', wire: 'id', attribute: 'id',
              type: 'string', absent_action: 'set' },
            { kind: 'scalar', wire: 'path', attribute: 'path',
              type: 'string', absent_action: 'set' },
            { kind: 'scalar', wire: 'name', attribute: 'name',
              type: 'string', absent_action: 'set' }
          ],
          unmapped: nil
        },
        'schemas' => {
          plan_version: 1,
          format: 'json',
          model: 'Schemas',
          register: nil,
          rows: [
            { kind: 'scalar', wire: 'type', attribute: 'type',
              type: 'string', absent_action: 'set' },
            {
              kind: 'child_map',
              wire: 'schemas',
              attribute: 'schemas',
              child_mappings: {
                'id' => 'key',
                'name' => %w[path name],
                'path' => %w[path link]
              },
              wire_names: { 'id' => 'id', 'name' => 'name', 'path' => 'path' },
              paths: {
                'id' => 'key',
                'name' => %w[path name],
                'path' => %w[path link]
              },
              keys_only: false,
              attr_type: 'Schema',
              plan: 'schema',
              collection: true,
              absent_action: 'skip'
            }
          ],
          unmapped: nil
        }
      }
    }
  end

  def polymorphic_plan
    {
      plan_version: 1,
      plans: {
        'base' => {
          plan_version: 1,
          format: 'hash',
          model: 'Base',
          register: nil,
          rows: [
            { kind: 'scalar', wire: '_class', attribute: 'kind',
              type: 'string', absent_action: 'set' },
            { kind: 'scalar', wire: 'name', attribute: 'name',
              type: 'string', absent_action: 'set' },
            {
              kind: 'model',
              wire: 'child',
              attribute: 'child',
              plan: 'base',
              polymorphic_map: {
                discriminator: '_class',
                cases: { 'Concrete' => 'concrete' }
              },
              absent_action: 'set'
            }
          ],
          unmapped: nil
        },
        'concrete' => {
          plan_version: 1,
          format: 'hash',
          model: 'Concrete',
          register: nil,
          rows: [
            { kind: 'scalar', wire: '_class', attribute: 'kind',
              type: 'string', absent_action: 'set' },
            { kind: 'scalar', wire: 'name', attribute: 'name',
              type: 'string', absent_action: 'set' },
            { kind: 'scalar', wire: 'extra', attribute: 'extra',
              type: 'integer', absent_action: 'set' }
          ],
          unmapped: nil
        }
      }
    }
  end

  # An object exposing to_hash, to exercise the object-conversion entry.
  class HashLikeInput
    def initialize(hash)
      @hash = hash
    end

    def to_hash
      @hash
    end
  end

  def grammar_fixture(name)
    File.expand_path("../fixtures/grammar/#{name}", __dir__)
  end

  def xml_plan
    {
      plan_version: 1,
      plans: {
        'NativeXmlSpecRecord@default' => {
          plan_version: 1,
          format: 'xml',
          model: 'NativeXmlSpecRecord',
          register: 'default',
          root: 'record',
          rows: [
            { kind: 'attribute', attribute: 'id', spelling: ['id'], type: 'string' },
            { kind: 'scalar', attribute: 'title', spelling: ['title'], type: 'string' },
            { kind: 'collection_native', attribute: 'tags', spelling: ['tag'],
              type: 'string', collection: true }
          ]
        }
      }
    }
  end
end

class NativeXmlSpecRecord
  include Lutaml::Model::Serialize
  attribute :id, :string
  attribute :title, :string
  attribute :tags, :string, collection: true

  xml do
    element 'record'
    map_attribute 'id', to: :id
    map_element 'title', to: :title
    map_element 'tag', to: :tags
  end
end

RSpec.describe Lutaml::Native do
  before { described_class.clear_plans }
  after { described_class.clear_plans }

  def register_node(generation: 1, plan: NativeSpecFixtures.node_plan)
    described_class.register_plan('Node', :json, 'default', generation, plan)
  end

  describe 'identity and capabilities' do
    it 'reports the crate version' do
      expect(described_class.version).to match(/\A\d+\.\d+\.\d+\z/)
      expect(described_class::VERSION).to eq(described_class.version)
      expect(described_class.contract_version).to eq(1)
    end

    it 'claims only implemented lanes as symbols' do
      capabilities = described_class.capabilities
      expect(capabilities).to all(be_a(Symbol))
      expect(capabilities).to include(:kv_hydrate, :kv_emit, :kv_fused, :graph, :registry, :xml_plan)
      expect(capabilities).not_to include(:xml_hydrate, :xml_emit)
      expect(capabilities - %i[kv_hydrate kv_emit kv_fused graph registry xml_plan
                               stream stream_jsonl stream_yamls stream_xml
                               lml_parse grammar_lens constrained_decoding canonical_equivalence])
        .to be_empty
    end

    it 'omits the grammar lanes without the grammar feature' do
      next if described_class.capabilities.include?(:grammar_lens)

      expect(described_class).not_to respond_to(:parse_lml)
      expect(described_class).not_to respond_to(:verify_artifact)
      expect(described_class.const_defined?(:GrammarLens)).to be(false)
      expect(described_class.const_defined?(:ConstrainedDecoder)).to be(false)
    end
  end

  describe 'plan registration and handle caching' do
    it 'wraps a registered plan in a PlanHandle keyed by the plan tuple' do
      handle = register_node
      expect(handle).to be_a(Lutaml::Native::PlanHandle)
      expect(handle.model_id).to eq('Node')
      expect(handle.format).to eq(:json)
      expect(handle.register).to eq('default')
      expect(handle.context_generation).to eq(1)
      expect(handle.plan_id).to eq('node@default')
      expect(handle.plan_version).to eq(1)
      expect(handle.plan_count).to eq(1)
      expect(handle.key).to eq(['Node', :json, 'default', 1])
    end

    it 'reuses the cached handle for the same key' do
      handle = register_node
      resolved = described_class.resolve_plan('Node', :json, 'default', 1)
      expect(resolved).to equal(handle)
      expect(resolved).to eq(handle)
      expect(resolved.hash).to eq(handle.hash)
      expect(described_class.plan_cache_size).to eq(1)
    end

    it 'misses for a different register or context generation' do
      register_node
      expect(described_class.resolve_plan('Node', :json, 'default', 2)).to be_nil
      expect(described_class.resolve_plan('Node', :json, 'other', 1)).to be_nil
      expect(described_class.resolve_plan('Other', :json, 'default', 1)).to be_nil
    end

    it 'accepts JSON text and nil registers' do
      handle = described_class.register_plan(
        'Policy', :json, nil, 7, JSON.generate(NativeSpecFixtures.policy_plan)
      )
      expect(handle.register).to be_nil
      expect(handle.context_generation).to eq(7)
      expect(described_class.resolve_plan('Policy', :json, nil, 7)).to equal(handle)
    end

    it 'replaces the cached handle on re-registration' do
      old = register_node
      replacement = register_node
      expect(replacement).not_to equal(old)
      expect(described_class.resolve_plan('Node', :json, 'default', 1)).to equal(replacement)
      expect(replacement).to eq(replacement)
    end

    it 'retires cached handles on clear_plans' do
      first = register_node
      described_class.register_plan(
        'Policy', :json, nil, 1, NativeSpecFixtures.policy_plan
      )
      expect(described_class.clear_plans).to eq(2)
      expect(described_class.plan_cache_size).to eq(0)
      expect(described_class.resolve_plan('Node', :json, 'default', 1)).to be_nil
      # Existing handles still hold their immutable plan graph.
      expect(described_class.hydrate_kv(first, '{"name":"kept"}')[:name]).to eq('kept')
    end

    it 'survives GC compaction with the handle cached' do
      handle = register_node
      GC.start
      GC.compact if GC.respond_to?(:compact)
      expect(described_class.resolve_plan('Node', :json, 'default', 1)).to equal(handle)
      expect(described_class.hydrate_kv(handle, '{"name":"x"}')[:name]).to eq('x')
    end
  end

  describe 'KV hydration' do
    it 'hydrates JSON into nested Ruby hashes with collection order' do
      handle = register_node
      json = JSON.generate(
        'name' => 'root',
        'child' => { 'name' => 'c' },
        'children' => [{ 'name' => 'a' }, { 'name' => 'b' }]
      )
      hydrated = described_class.hydrate_kv(handle, json)
      expect(hydrated).to eq(
        name: 'root',
        child: { name: 'c', child: nil, children: [] },
        children: [
          { name: 'a', child: nil, children: [] },
          { name: 'b', child: nil, children: [] }
        ]
      )
    end

    it 'returns typed model values with attribute readers and legacy hash access' do
      handle = register_node
      hydrated = described_class.hydrate_kv(
        handle,
        JSON.generate(
          'name' => 'root',
          'child' => { 'name' => 'c' },
          'children' => [{ 'name' => 'a' }, { 'name' => 'b' }]
        )
      )
      expect(hydrated).to be_a(Lutaml::Native::ModelValue)
      expect(hydrated.model).to eq('Node')
      expect(hydrated.name).to eq('root')
      expect(hydrated.child).to be_a(Lutaml::Native::ModelValue)
      expect(hydrated.child.name).to eq('c')
      expect(hydrated.children.map(&:name)).to eq(%w[a b])
      expect(hydrated.attribute_names).to include(:name, :child, :children)
      expect(hydrated.key?(:name)).to be(true)
      expect(hydrated[:name]).to eq('root')
      expect(hydrated.to_h).to eq(
        name: 'root',
        child: { name: 'c', child: nil, children: [] },
        children: [
          { name: 'a', child: nil, children: [] },
          { name: 'b', child: nil, children: [] }
        ]
      )
      expect(hydrated).to eq(hydrated.to_h)
      expect(hydrated.to_hash).to eq(hydrated.to_h)
      expect(hydrated.inspect).to include('Lutaml::Native::ModelValue')
      expect(hydrated).to respond_to(:name)
      expect(hydrated).not_to respond_to(:missing)
      expect { hydrated.missing }.to raise_error(NoMethodError)
    end

    it 'hydrates a Ruby Hash input identically to JSON' do
      handle = described_class.register_plan(
        'Policy', :json, nil, 1, NativeSpecFixtures.policy_plan
      )
      expected = {
        present_nil: nil,
        absent_set: nil,
        with_default: 7,
        full_name: 'A',
        items: []
      }
      from_json = described_class.hydrate_kv(
        handle, JSON.generate('nil' => nil, 'fullName' => 'A', 'items' => [])
      )
      from_hash = described_class.hydrate_kv(
        handle, { 'nil' => nil, 'fullName' => 'A', 'items' => [] }
      )
      expect(from_json).to eq(expected)
      expect(from_hash).to eq(expected)
      expect(from_json.key?(:skip_me)).to be(false)
    end

    it 'preserves exact integer and decimal spellings' do
      handle = register_node
      plan = NativeSpecFixtures.render_plan
      render = described_class.register_plan('Render', :json, nil, 1, plan)
      hydrated = described_class.hydrate_kv(
        render, JSON.generate(
                  'count' => '900719925474099312345678',
                  'ratio' => '1.0e20'
                )
      )
      expect(hydrated[:count]).to eq(900_719_925_474_099_312_345_678)
      expect(hydrated[:ratio]).to eq(1.0e20)
      expect(handle).to be_a(Lutaml::Native::PlanHandle)
    end

    it 'hydrates child_map rows' do
      handle = described_class.register_plan(
        'Schemas', :json, nil, 1, NativeSpecFixtures.child_map_plan
      )
      hydrated = described_class.hydrate_kv(
        handle,
        JSON.generate(
          'type' => 'object',
          'schemas' => {
            'sch1' => { 'path' => { 'link' => 'https://one', 'name' => 'one' } },
            'sch2' => { 'path' => { 'link' => 'https://two', 'name' => 'two' } }
          }
        )
      )
      expect(hydrated[:type]).to eq('object')
      expect(hydrated[:schemas].map { |s| [s[:id], s[:name], s[:path]] }).to eq(
        [
          ['sch1', 'one', 'https://one'],
          ['sch2', 'two', 'https://two']
        ]
      )
    end

    it 'hydrates polymorphic model rows by discriminator' do
      handle = described_class.register_plan(
        'Base', :hash, nil, 1, NativeSpecFixtures.polymorphic_plan
      )
      hydrated = described_class.hydrate_kv(
        handle,
        JSON.generate(
          '_class' => 'Base',
          'name' => 'root',
          'child' => { '_class' => 'Concrete', 'name' => 'c', 'extra' => '5' }
        )
      )
      expect(hydrated).to eq(
        kind: 'Base',
        name: 'root',
        child: { kind: 'Concrete', name: 'c', extra: 5 }
      )
    end
  end

  describe 'KV emission' do
    it 'round-trips a hydrated node graph through emit_kv and emit_kv_json' do
      handle = register_node
      hydrated = described_class.hydrate_kv(
        handle,
        JSON.generate(
          'name' => 'root',
          'child' => { 'name' => 'c' },
          'children' => [{ 'name' => 'a' }, { 'name' => 'b' }]
        )
      )
      expected = {
        'name' => 'root',
        'child' => { 'name' => 'c', 'children' => [] },
        'children' => [
          { 'name' => 'a', 'children' => [] },
          { 'name' => 'b', 'children' => [] }
        ]
      }
      expect(described_class.emit_kv(handle, hydrated)).to eq(expected)
      expect(
        JSON.parse(described_class.emit_kv_json(handle, hydrated))
      ).to eq(expected)
    end

    it 'accepts an object exposing to_hash' do
      handle = register_node
      input = NativeSpecFixtures::HashLikeInput.new(
        { name: 'root', children: [{ name: 'a' }] }
      )
      expect(described_class.emit_kv(handle, input)).to eq(
        'name' => 'root',
        'children' => [{ 'name' => 'a', 'children' => [] }]
      )
    end

    it 'applies render_nil policies and keeps exact number spellings' do
      handle = described_class.register_plan(
        'Render', :json, nil, 1, NativeSpecFixtures.render_plan
      )
      emitted = described_class.emit_kv(
        handle,
        count: 9_007_199_254_740_993,
        ratio: '1.0e20'
      )
      expect(emitted).to eq(
        'as_nil' => nil,
        'as_empty' => '',
        'as_blank' => '',
        'coll_empty' => [],
        'count' => '9007199254740993',
        'ratio' => '1.0e20'
      )
      expect(emitted).not_to have_key('omit')
      json = described_class.emit_kv_json(
        handle,
        count: 9_007_199_254_740_993,
        ratio: '1.0e20'
      )
      expect(json).to include('"count":"9007199254740993"')
      expect(json).to include('"ratio":"1.0e20"')
      expect(JSON.parse(json)).to eq(emitted)
    end

    it 'preserves exact number spellings for unmapped extras' do
      handle = described_class.register_plan(
        'Extra', :json, nil, 1, NativeSpecFixtures.extra_plan
      )
      input = { known: 'k', extra: { 'other' => 'x', 'ratio' => 1e20 } }
      json = described_class.emit_kv_json(handle, input)
      expect(json).to include('"ratio":1.0e20')
      expect(JSON.parse(json)).to eq(
        'known' => 'k', 'other' => 'x', 'ratio' => 1.0e20
      )
      expect(described_class.emit_kv(handle, input)).to eq(
        'known' => 'k', 'other' => 'x', 'ratio' => 1.0e20
      )
    end

    it 'emits child_map rows back into their nested wire shape' do
      handle = described_class.register_plan(
        'Schemas', :json, nil, 1, NativeSpecFixtures.child_map_plan
      )
      hydrated = described_class.hydrate_kv(
        handle,
        JSON.generate(
          'type' => 'object',
          'schemas' => {
            'sch1' => { 'path' => { 'link' => 'https://one', 'name' => 'one' } },
            'sch2' => { 'path' => { 'link' => 'https://two', 'name' => 'two' } }
          }
        )
      )
      expect(described_class.emit_kv(handle, hydrated)).to eq(
        'type' => 'object',
        'schemas' => {
          'sch1' => { 'path' => { 'name' => 'one', 'link' => 'https://one' } },
          'sch2' => { 'path' => { 'name' => 'two', 'link' => 'https://two' } }
        }
      )
    end

    it 'emits polymorphic model rows' do
      handle = described_class.register_plan(
        'Base', :hash, nil, 1, NativeSpecFixtures.polymorphic_plan
      )
      hydrated = described_class.hydrate_kv(
        handle,
        JSON.generate(
          '_class' => 'Base',
          'name' => 'root',
          'child' => { '_class' => 'Concrete', 'name' => 'c', 'extra' => '5' }
        )
      )
      expect(described_class.emit_kv(handle, hydrated)).to eq(
        '_class' => 'Base',
        'name' => 'root',
        'child' => { '_class' => 'Concrete', 'name' => 'c', 'extra' => '5' }
      )
    end
  end

  describe 'failure containment' do
    it 'raises ArgumentError for an invalid plan JSON string' do
      expect do
        described_class.register_plan('Node', :json, 'default', 1, '{not json')
      end.to raise_error(ArgumentError, /invalid plan/)
    end

    it 'raises ArgumentError when no plan matches the key' do
      expect do
        described_class.register_plan('Other', :json, 'default', 1,
                                      NativeSpecFixtures.node_plan)
      end.to raise_error(ArgumentError, /no plan for model/)
    end

    it 'raises ArgumentError for an unknown plan format and non-plan input' do
      expect do
        described_class.register_plan('Node', :csv, 'default', 1,
                                      NativeSpecFixtures.node_plan)
      end.to raise_error(ArgumentError, /unknown plan format/)
      expect do
        described_class.register_plan('Node', :json, 'default', 1, 42)
      end.to raise_error(ArgumentError, /plan must be a JSON String or a Hash/)
    end

    it 'raises the dedicated error class for malformed XML plans' do
      expect do
        described_class.register_plan('Node', :xml, 'default', 1,
                                      NativeSpecFixtures.node_plan)
      end.to raise_error(ArgumentError, /no plan for model/)
    end

    it 'raises ArgumentError for malformed hydrate input' do
      handle = register_node
      expect { described_class.hydrate_kv(handle, '{') }
        .to raise_error(ArgumentError, /invalid input/)
      expect { described_class.hydrate_kv(handle, '[]') }
        .to raise_error(ArgumentError, /document must be an object/)
    end

    it 'raises the unsupported-plan-shape error for refused executor shapes' do
      handle = described_class.register_plan(
        'Walk', :json, nil, 1, NativeSpecFixtures.walk_plan
      )
      expect { described_class.hydrate_kv(handle, '{}') }
        .to raise_error(Lutaml::Native::UnsupportedPlanShapeError, /fallback/)
      expect { described_class.hydrate_kv(handle, {}) }
        .to raise_error(Lutaml::Native::UnsupportedPlanShapeError)
    end

    it 'raises the unsupported-plan-shape error for an unresolved polymorphic child' do
      handle = described_class.register_plan(
        'Base', :hash, nil, 1, NativeSpecFixtures.polymorphic_plan
      )
      expect do
        described_class.hydrate_kv(
          handle,
          JSON.generate(
            '_class' => 'Base', 'name' => 'root', 'child' => { 'name' => 'c' }
          )
        )
      end.to raise_error(Lutaml::Native::UnsupportedPlanShapeError)
    end

    it 'raises ArgumentError for an unsupported emit input value' do
      handle = register_node
      expect { described_class.emit_kv(handle, Object.new) }
        .to raise_error(ArgumentError, /unsupported Ruby value/)
    end

    it 'raises TypeError for a non-PlanHandle argument' do
      expect { described_class.hydrate_kv(Object.new, '{}') }
        .to raise_error(TypeError)
    end

    it 'defines a dedicated exception hierarchy under Lutaml::Native' do
      expect(Lutaml::Native::UnsupportedPlanShapeError)
        .to be < Lutaml::Native::Error
      expect(Lutaml::Native::CyclicModelError).to be < Lutaml::Native::Error
      expect(Lutaml::Native::ParseError).to be < Lutaml::Native::Error
      expect(Lutaml::Native::ArtifactError).to be < Lutaml::Native::Error
      expect(Lutaml::Native::Error).to be < StandardError
    end
  end

  if described_class.capabilities.include?(:grammar_lens)
    describe 'grammar feature entries' do
      let(:ini) { NativeSpecFixtures.grammar_fixture('ini.parg') }
      let(:ini_input) { "[core]\nname = x\n[extra]\ndebug = true\n" }
      let(:templates) do
        {
          'sections' => "[{name}]\n",
          'settings' => "{key} = {value}\n",
          'comments' => '{text}'
        }
      end

      it 'verifies a PARG artifact and reports its identity' do
        identity = described_class.verify_artifact(ini)
        expect(identity).to be_a(Lutaml::Native::ArtifactIdentity)
        expect(identity.source_hash).to match(/\A[0-9a-f]{64}\z/)
        expect(identity.semantics_hash).to start_with('sha256:')
        expect(identity.grammar_name).to eq('IniBound')
        expect(identity.entry_names).to eq(['main'])
        expect(identity.packed?).to be(false)
        expect(identity.to_h).to include(
          source_hash: identity.source_hash,
          semantics_hash: identity.semantics_hash,
          grammar_name: 'IniBound',
          entry_names: ['main'],
          packed: false
        )
        expect(identity.inspect).to include('Lutaml::Native::ArtifactIdentity')
      end

      it 'reports default and lens security bounds as typed objects' do
        bounds = described_class.default_security_bounds
        expect(bounds).to be_a(Lutaml::Native::SecurityBounds)
        expect(bounds.max_input_bytes).to eq(16 * 1024 * 1024)
        expect(bounds.max_tree_depth).to eq(65_536)
        expect(bounds.to_h).to include(max_nodes: 1_000_000)
        lens = Lutaml::Native::GrammarLens.load(ini, 'main', {}, nil, bounds)
        expect(lens.bounds).to be_a(Lutaml::Native::SecurityBounds)
        expect(lens.bounds).to eq(bounds)
        expect(lens.bounds.max_nodes).to eq(1_000_000)
        lml_artifact = NativeSpecFixtures.grammar_fixture('lml.artifact.json')
        described_class.load_lml_artifact(lml_artifact)
        source = <<~LML
          lml "1.0"
          models Ini {
            class Setting {
              attribute key, String { cardinality 1 }
            }
          }
        LML
        expect(described_class.parse_lml(source, lml_artifact, nil, bounds))
          .to be_a(Hash)
      end

      it 'maps artifact load failures to ArtifactError' do
        expect { described_class.verify_artifact('/no/such/artifact.parg') }
          .to raise_error(Lutaml::Native::ArtifactError)
      end

      it 'runs lens parse_and_bind directly to Ruby values' do
        bound = described_class.lens_parse_and_bind(ini, 'main', ini_input)
        expect(bound).to eq(
          'sections' => [{ 'name' => 'core' }, { 'name' => 'extra' }],
          'settings' => [
            { 'key' => 'name', 'value' => 'x' },
            { 'key' => 'debug', 'value' => 'true' }
          ]
        )
        ports = described_class.lens_parse_and_bind(
          NativeSpecFixtures.grammar_fixture('ports.parg'), 'main', '8080'
        )
        expect(ports).to eq('port' => 8080)
      end

      it 'loads a GrammarLens, writes through templates, and round-trips' do
        lens = Lutaml::Native::GrammarLens.load(ini, 'main', templates)
        expect(lens).to be_a(Lutaml::Native::GrammarLens)
        expect(lens.entry).to eq('main')
        expect(lens.grammar_name).to eq('IniBound')
        expect(lens.entry_names).to eq(['main'])
        expect(lens.writer_available?).to be(true)

        bound = lens.parse_and_bind(ini_input)
        expect(bound['sections'].map { |s| s['name'] }).to eq(%w[core extra])
        rendered = lens.write(bound)
        expect(rendered).to eq("[core]\n[extra]\nname = x\ndebug = true\n")
        expect(lens.parse_and_bind(rendered)).to eq(bound)
        expect(
          described_class.lens_write(ini, 'main', bound, templates)
        ).to eq(rendered)
      end

      it 'reports lens parse and template failures with clear errors' do
        lens = Lutaml::Native::GrammarLens.load(ini, 'main', templates)
        expect { lens.parse_and_bind('[unclosed') }
          .to raise_error(Lutaml::Native::ParseError)
        expect { lens.write('orphan' => 'x') }
          .to raise_error(ArgumentError, /no emission template/)
        expect do
          Lutaml::Native::GrammarLens.load(ini, 'missing', templates)
        end.to raise_error(ArgumentError, /does not define entry/)
      end

      it 'parses LML text and paths through the native parser' do
        lml_artifact = NativeSpecFixtures.grammar_fixture('lml.artifact.json')
        identity = described_class.load_lml_artifact(lml_artifact)
        expect(identity).to be_a(Lutaml::Native::ArtifactIdentity)
        expect(identity.entry).to eq('diagram')
        expect(identity.entry_names).to include('diagram')
        expect(identity.to_h[:entry]).to eq('diagram')

        source = <<~LML
          lml "1.0"
          models Ini {
            class Setting {
              attribute key, String { cardinality 1 }
            }
          }
        LML
        tree = described_class.parse_lml(source)
        expect(tree).to be_a(Hash)
        expect(JSON.generate(tree)).to include('Setting')
        expect(JSON.generate(tree)).to include('key')

        fixture_path = NativeSpecFixtures.grammar_fixture(
          'rs3001/01_class_tail_comment.lml'
        )
        expect(described_class.parse_lml(fixture_path)).to be_a(Hash)
        expect(described_class.parse_lml(source, lml_artifact)).to be_a(Hash)
      end

      it 'maps LML parse failures to ParseError with structured codes' do
        lml_artifact = NativeSpecFixtures.grammar_fixture('lml.artifact.json')
        described_class.load_lml_artifact(lml_artifact)
        expect { described_class.parse_lml('models M { class { } }') }
          .to raise_error(Lutaml::Native::ParseError, %r{parse/LML-001})
        expect { described_class.parse_lml("class X {\n/* never closed\n") }
          .to raise_error(Lutaml::Native::ParseError, %r{parse/LML-002})
      end

      it 'derives the constrained decoder descriptor and refuses a stale identity' do
        golden = JSON.parse(
          File.read(
            File.expand_path(
              '../fixtures/grammar/constrained_states.json', __dir__
            )
          )
        )
        files = {
          'ini' => 'ini.parg',
          'ports' => 'ports.parg',
          'pubid' => 'pubid_gb.parg'
        }
        golden['descriptors'].each do |name, pin|
          decoder = Lutaml::Native::ConstrainedDecoder.load(
            NativeSpecFixtures.grammar_fixture(files.fetch(name)),
            pin['entry']
          )
          descriptor = decoder.descriptor
          expect(descriptor['format']).to eq(pin['format'])
          expect(descriptor['root']).to eq(pin['root'])
          expect(descriptor['grammar']).to eq(pin['grammar'])
          expect(descriptor['version']).to eq(pin['version'])
          expect(descriptor['source_hash']).to eq(pin['source_hash'])
          expect(descriptor['semantics_hash']).to eq(pin['semantics_hash'])
          expect(descriptor['checksum']).to eq(pin['checksum'])
          expect(descriptor['terminals'].length).to eq(pin['terminal_count'])
          expect(descriptor['bindings'].length).to eq(pin['binding_count'])
          expect(descriptor['descriptor_sha256']).to eq(pin['descriptor_sha256'])
          identity = decoder.identity
          expect(identity).to be_a(Lutaml::Native::ArtifactIdentity)
          expect(identity.source_hash).to eq(pin['source_hash'])
          expect(identity.semantics_hash).to eq(pin['semantics_hash'])
          expect(identity.checksum).to eq(pin['checksum'])
          expect(identity.to_h).to eq(
            source_hash: pin['source_hash'],
            semantics_hash: pin['semantics_hash'],
            checksum: pin['checksum']
          )
          expect(decoder.entry).to eq(pin['entry'])
        end

        ini = NativeSpecFixtures.grammar_fixture('ini.parg')
        ports = NativeSpecFixtures.grammar_fixture('ports.parg')
        identity = Lutaml::Native::ConstrainedDecoder.load(ini, 'main').identity
        expect do
          Lutaml::Native::ConstrainedDecoder.load(ports, 'main', identity)
        end.to raise_error(Lutaml::Native::ArtifactError, /identity mismatch/)
      end

      it 'matches the shared golden states and allowed tokens' do
        golden = JSON.parse(
          File.read(
            File.expand_path(
              '../fixtures/grammar/constrained_states.json', __dir__
            )
          )
        )
        files = {
          'ini' => 'ini.parg',
          'ports' => 'ports.parg',
          'pubid' => 'pubid_gb.parg'
        }
        decoders = {}
        golden['cases'].each do |item|
          decoder = decoders[item['grammar']] ||=
            Lutaml::Native::ConstrainedDecoder.load(
              NativeSpecFixtures.grammar_fixture(files.fetch(item['grammar'])),
              item['entry']
            )
          expect(decoder.state(item['prefix'])).to eq(item['state'])
          expect(
            decoder.allowed_tokens(item['prefix'], item['vocabulary'])
          ).to eq(item['allowed_tokens'])
        end

        pubid = Lutaml::Native::ConstrainedDecoder.load(
          NativeSpecFixtures.grammar_fixture('pubid_gb.parg'), 'main'
        )
        generated = pubid.generate(%w[GB/T] + [' ', '1.1', '-2020'], 8)
        expect(generated).to eq(
          'text' => 'GB/T 1.1',
          'tokens' => ['GB/T', ' ', '1.1'],
          'complete' => true
        )
        full = pubid.generate(['GB/T 1.1-2020'], 4)
        expect(full).to eq(
          'text' => 'GB/T 1.1-2020',
          'tokens' => ['GB/T 1.1-2020'],
          'complete' => true
        )
      end
    end
  else
    describe 'grammar feature gating' do
      it 'does not expose grammar lane symbols' do
        expect(described_class.capabilities).not_to include(:lml_parse, :grammar_lens)
      end
    end
  end

  describe 'XML plan lane' do
    let(:xml) do
      '<record id="7"><title>t</title><tag>a</tag><tag>b</tag></record>'
    end

    def register_xml
      described_class.register_plan(
        'NativeXmlSpecRecord', :xml, 'default', 1,
        NativeSpecFixtures.xml_plan
      )
    end

    it 'registers and hydrates an XML plan into real model instances' do
      handle = register_xml
      expect(handle.format).to eq(:xml)
      instance = described_class.hydrate_xml(
        handle, xml, NativeXmlSpecRecord
      )
      expect(instance).to be_a(NativeXmlSpecRecord)
      expect(instance.id).to eq('7')
      expect(instance.title).to eq('t')
      expect(instance.tags).to eq(%w[a b])
    end

    it 'hydrates an XML plan into the typed ModelValue wrapper' do
      handle = register_xml
      wrapped = described_class.hydrate_xml(handle, xml)
      expect(wrapped).to be_a(described_class::ModelValue)
      expect(wrapped.to_h).to include(
        id: '7', title: 't', tags: %w[a b]
      )
    end

    it 'emits a real model instance through the XML plan' do
      handle = register_xml
      instance = NativeXmlSpecRecord.new(
        id: '7', title: 't', tags: %w[a b]
      )
      emitted = described_class.emit_xml(handle, instance)
      expect(emitted).to eq(instance.to_xml)
      expect(emitted).to include('<title>t</title>')
      expect(emitted).to include('<tag>a</tag>')
    end

    it 'round-trips through hydrate_xml and emit_xml' do
      handle = register_xml
      instance = described_class.hydrate_xml(
        handle, xml, NativeXmlSpecRecord
      )
      expect(described_class.emit_xml(handle, instance))
        .to eq(NativeXmlSpecRecord.from_xml(xml).to_xml)
    end

    it 'rejects a root element that does not match the plan' do
      handle = register_xml
      expect do
        described_class.hydrate_xml(handle, '<other/>', NativeXmlSpecRecord)
      end.to raise_error(ArgumentError, /expected root element <record>/)
    end

    it 'rejects malformed XML input' do
      handle = register_xml
      expect do
        described_class.hydrate_xml(handle, '<record><title></record>')
      end.to raise_error(ArgumentError, /invalid XML/)
    end

    it 'requires an XML plan handle for the XML entries' do
      handle = register_node
      expect { described_class.hydrate_xml(handle, xml) }
        .to raise_error(Lutaml::Native::UnsupportedPlanShapeError, /XML plan handle/)
    end

    it 'requires a model instance for emit_xml' do
      handle = register_xml
      expect { described_class.emit_xml(handle, { id: '7' }) }
        .to raise_error(ArgumentError, /Serialize instance/)
      expect { described_class.emit_xml(handle, NativeXmlSpecRecord.new, :json) }
        .to raise_error(ArgumentError, /xml format/)
    end
  end

  if described_class.capabilities.include?(:canonical_equivalence)
    describe 'canon feature entries' do
      it 'exposes canonical forms, digests, equivalence and structured diff' do
        expect(described_class.canonical_form('xml', '<r b="2" a="1"/>'))
          .to eq('<r a="1" b="2"></r>')
        expect(described_class.canonical_digest('xml', '<r b="2" a="1"/>'))
          .to eq('c26e858d13007de4510422bd23a80bd7fd6bababd661a242586896ab2fae7023')
        expect(
          described_class.canonical_equivalent('json', '{"b":2,"a":1}', '{"a":1,"b":2}')
        ).to be(true)
        expect(described_class.canonical_equivalent('json', '{"a":1}', '{"a":2}'))
          .to be(false)
        expect(
          described_class.canonical_equivalent_with_profile(
            'json', '{"a":1,"b":2}', '{"b":2,"a":1}', 'strict'
          )
        ).to be(false)
        diff = described_class.canonical_diff('json', '{"a":1}', '{"a":2}')
        expect(diff).to be_a(Lutaml::Native::CanonicalDiff)
        expect(diff.equivalent?).to be(false)
        expect(diff.format).to eq('json')
        expect(diff.profile).to eq('default')
        difference = diff.differences.first
        expect(difference).to be_a(Lutaml::Native::CanonicalDifference)
        expect(difference.path).to eq('a')
        expect(difference.dimension).not_to be_empty
        expect(difference.code).not_to be_empty
        expect(difference.reason).not_to be_empty
        expect([true, false]).to include(difference.normative?)
        expect(diff.to_h).to include(
          format: 'json', profile: 'default', equivalent: false
        )
        expect(diff).to eq(
          described_class.canonical_diff('json', '{"a":1}', '{"a":2}')
        )
        expect(diff.inspect).to include('Lutaml::Native::CanonicalDiff')
        expect { described_class.canonical_form('toml', 'a = 1') }
          .to raise_error(ArgumentError, /unsupported canonical format/)
      end
    end
  else
    describe 'canon feature gating' do
      it 'does not expose canon entries without the canon feature' do
        expect(described_class).not_to respond_to(:canonical_form)
        expect(described_class.capabilities).not_to include(:canonical_equivalence)
      end
    end
  end
end
