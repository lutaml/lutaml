# frozen_string_literal: true

require 'bigdecimal'
require 'date'
require 'json'
require 'time'
require 'yaml'
require 'lutaml/model'

unless Lutaml::Native.extension_loaded?
  abort "native extension did not load: #{Lutaml::Native.extension_load_error}"
end

# Real models and plan fixtures for host-marshalling parity and deep-document
# safety. No doubles: every value is a real Ruby object.
# rubocop:disable Metrics/MethodLength, Metrics/ModuleLength
module MarshallingParityFixtures
  module_function

  DEEP = 5_000

  class Node < Lutaml::Model::Serializable
    attribute :name, :string
    attribute :child, Node
    attribute :children, Node, collection: true

    key_value do
      map 'name', to: :name
      map 'child', to: :child
      map 'children', to: :children
    end
  end

  class AliasModel < Lutaml::Model::Serializable
    attribute :full_name, :string, default: 'DEFAULT'

    key_value do
      map 'full_name', to: :full_name
      map 'fullName', to: :full_name
    end
  end

  class WrappedString < Lutaml::Model::Type::Value
    def self.cast(value, _options = {})
      value
    end
  end

  class WrappedHash < Lutaml::Model::Type::Value
    def self.cast(value, _options = {})
      value
    end
  end

  def node_plan
    model = 'MarshallingParityFixtures::Node'
    {
      plan_version: 1,
      plans: {
        model => {
          plan_version: 1, format: 'json', model: model, register: nil,
          rows: [
            { kind: 'scalar', wire: 'name', attribute: 'name',
              type: 'string', absent_action: 'set' },
            { kind: 'model', wire: 'child', attribute: 'child',
              plan: model, absent_action: 'set' }
          ],
          unmapped: nil
        }
      }
    }
  end

  def scalar_plan(model, attribute, wire, type)
    {
      plan_version: 1,
      plans: {
        model => {
          plan_version: 1, format: 'json', model: model, register: nil,
          rows: [{ kind: 'scalar', wire: wire, attribute: attribute,
                   type: type, absent_action: 'set' }],
          unmapped: nil
        }
      }
    }
  end

  def temporal_plan
    {
      plan_version: 1,
      plans: {
        'Temporal' => {
          plan_version: 1, format: 'json', model: 'Temporal', register: nil,
          rows: [
            { kind: 'scalar', wire: 'date', attribute: 'date',
              type: 'date', absent_action: 'set' },
            { kind: 'scalar', wire: 'when', attribute: 'when',
              type: 'date_time', absent_action: 'set' },
            { kind: 'scalar', wire: 'time', attribute: 'time',
              type: 'time', absent_action: 'set' },
            { kind: 'scalar', wire: 'clock', attribute: 'clock',
              type: 'time_without_date', absent_action: 'set' }
          ],
          unmapped: nil
        }
      }
    }
  end

  def custom_scalar_plan
    {
      plan_version: 1,
      plans: {
        'Custom' => {
          plan_version: 1, format: 'json', model: 'Custom', register: nil,
          rows: [
            { kind: 'scalar', wire: 'value', attribute: 'value',
              type: { kind: 'value', id: 'WrappedString' },
              absent_action: 'set' }
          ],
          unmapped: nil
        }
      }
    }
  end

  def alias_plan
    {
      plan_version: 1,
      plans: {
        'MarshallingParityFixtures::AliasModel' => {
          plan_version: 1, format: 'json',
          model: 'MarshallingParityFixtures::AliasModel', register: nil,
          rows: [
            { kind: 'scalar', wire: 'full_name', attribute: 'full_name',
              type: 'string', absent_action: 'set', default: 'DEFAULT' },
            { kind: 'scalar', wire: 'fullName', attribute: 'full_name',
              type: 'string', absent_action: 'set', default: 'DEFAULT' }
          ],
          unmapped: nil
        }
      }
    }
  end

  def child_map_plan(child_mappings, keys_only: false, wire_names: nil)
    child_mappings = child_mappings.transform_keys(&:to_s)
    wire_names ||= child_mappings.keys.to_h { |key| [key, key] }
    {
      plan_version: 1,
      plans: {
        'Child' => {
          plan_version: 1, format: 'json', model: 'Child', register: nil,
          rows: [
            { kind: 'scalar', wire: 'id', attribute: 'id',
              type: 'string', absent_action: 'set' },
            { kind: 'scalar', wire: 'label', attribute: 'label',
              type: 'string', absent_action: 'set' },
            { kind: 'scalar', wire: 'extra', attribute: 'extra',
              type: 'string', absent_action: 'set' }
          ],
          unmapped: nil
        },
        'Root' => {
          plan_version: 1, format: 'json', model: 'Root', register: nil,
          rows: [
            { kind: 'child_map', wire: 'items', attribute: 'items',
              child_mappings: child_mappings, wire_names: wire_names,
              paths: child_mappings, keys_only: keys_only,
              attr_type: 'Child', plan: 'Child', collection: true,
              absent_action: 'skip' }
          ],
          unmapped: nil
        }
      }
    }
  end

  def deep_hash(depth)
    document = { 'name' => 'leaf' }
    depth.times { document = { 'name' => 'n', 'child' => document } }
    document
  end

  def deep_model(depth)
    node = Node.new(name: 'leaf')
    depth.times { node = Node.new(name: 'n', child: node) }
    node
  end

  def deep_array(depth)
    value = 'x'
    depth.times { value = [value] }
    value
  end
end

# rubocop:enable Metrics/MethodLength, Metrics/ModuleLength
# rubocop:disable-next Metrics/BlockLength
RSpec.describe 'Ruby host marshalling parity' do
  let(:native) { Lutaml::Native }

  before { native.clear_plans }
  after { native.clear_plans }

  def register(model, format, plan, register: nil, generation: 1)
    native.register_plan(model, format, register, generation, plan)
  end

  def deep_hash_hops(value)
    hops = 0
    current = value
    while current.is_a?(Hash) || current.is_a?(Lutaml::Native::ModelValue)
      child = current[:child] || current['child']
      break unless child

      hops += 1
      current = child
    end
    hops
  end

  def deep_model_hops(node)
    hops = 0
    current = node
    while current
      hops += 1
      current = current.child
    end
    hops
  end

  describe 'deep document conversion' do
    it 'hydrates and emits a 5,000-level Ruby Hash without recursion' do
      handle = register('MarshallingParityFixtures::Node', :json,
                        MarshallingParityFixtures.node_plan)
      document = MarshallingParityFixtures.deep_hash(MarshallingParityFixtures::DEEP)

      hydrated = native.hydrate_kv(handle, document)
      expect(deep_hash_hops(hydrated)).to eq(MarshallingParityFixtures::DEEP)
      current = hydrated
      current = current[:child] while current[:child]
      expect(current[:name]).to eq('leaf')

      emitted = native.emit_kv(handle, hydrated)
      expect(deep_hash_hops(emitted)).to eq(MarshallingParityFixtures::DEEP)
      current = emitted
      current = current['child'] while current['child']
      expect(current['name']).to eq('leaf')
    end

    it 'hydrates and emits a 5,000-level model graph without recursion' do
      handle = register('MarshallingParityFixtures::Node', :json,
                        MarshallingParityFixtures.node_plan)
      root = MarshallingParityFixtures.deep_model(MarshallingParityFixtures::DEEP)

      emitted = native.emit_kv(handle, root)
      expect(deep_hash_hops(emitted)).to eq(MarshallingParityFixtures::DEEP)
      current = emitted
      current = current['child'] while current['child']
      expect(current['name']).to eq('leaf')

      document = MarshallingParityFixtures.deep_hash(MarshallingParityFixtures::DEEP)
      hydrated = native.hydrate_kv(handle, document,
                                   MarshallingParityFixtures::Node)
      expect(deep_model_hops(hydrated)).to eq(MarshallingParityFixtures::DEEP + 1)
      leaf = hydrated
      leaf = leaf.child while leaf.child
      expect(leaf.name).to eq('leaf')
      expect(leaf.lutaml_root).to equal(hydrated)
      expect(leaf.lutaml_parent).not_to be_nil
    end

    it 'converts deep nested arrays inside a hash scalar iteratively' do
      handle = register(
        'Blob', :json,
        MarshallingParityFixtures.scalar_plan('Blob', 'blob', 'blob', 'hash')
      )
      nested = MarshallingParityFixtures.deep_array(MarshallingParityFixtures::DEEP)

      hydrated = native.hydrate_kv(handle, { 'blob' => nested })
      current = hydrated[:blob]
      depth = 0
      singleton = true
      while current.is_a?(Array)
        singleton &&= current.length == 1
        current = current[0]
        depth += 1
      end
      expect([singleton, current, depth])
        .to eq([true, 'x', MarshallingParityFixtures::DEEP])

      emitted = native.emit_kv(handle, hydrated)
      current = emitted['blob']
      depth = 0
      while current.is_a?(Array)
        current = current[0]
        depth += 1
      end
      expect([current, depth])
        .to eq(['x', MarshallingParityFixtures::DEEP])
    end

    it 'stays GC-stress, compaction and thread-safe across conversions' do
      handle = register('MarshallingParityFixtures::Node', :json,
                        MarshallingParityFixtures.node_plan)
      shallow = MarshallingParityFixtures.deep_hash(3)
      previous_stress = GC.stress
      begin
        GC.stress = true
        hydrated = native.hydrate_kv(handle, shallow)
        GC.compact if GC.respond_to?(:compact)
        emitted = native.emit_kv(handle, hydrated)
        expect(deep_hash_hops(emitted)).to eq(3)
      ensure
        GC.stress = previous_stress
      end

      threaded = MarshallingParityFixtures.deep_hash(50)
      results = Array.new(4) do
        Thread.new do
          5.times.map do
            hydrated = native.hydrate_kv(handle, threaded)
            emitted = native.emit_kv(handle, hydrated)
            deep_hash_hops(emitted)
          end
        end
      end.map(&:value)
      expect(results).to all(eq(Array.new(5) { 50 }))
    end
  end

  describe 'scalar conversion parity' do
    it 'converts BigDecimal and Rational values in both directions' do
      decimal = register(
        'DecimalModel', :json,
        MarshallingParityFixtures.scalar_plan(
          'DecimalModel', 'price', 'price', 'decimal'
        )
      )
      rational = register(
        'RationalModel', :json,
        MarshallingParityFixtures.scalar_plan(
          'RationalModel', 'ratio', 'ratio', 'rational'
        )
      )

      hydrated_decimal = native.hydrate_kv(decimal, '{"price":"1.50"}')
      expect(hydrated_decimal[:price]).to be_a(BigDecimal)
      expect(hydrated_decimal[:price]).to eq(BigDecimal('1.5'))

      emitted_decimal = native.emit_kv(decimal, price: BigDecimal('2.50'))
      expect(emitted_decimal).to eq('price' => '2.5')
      expect(native.emit_kv(decimal, hydrated_decimal))
        .to eq('price' => '1.5')

      hydrated_rational = native.hydrate_kv(rational, '{"ratio":"0.5"}')
      expect(hydrated_rational[:ratio]).to be_a(Rational)
      expect(hydrated_rational[:ratio]).to eq(Rational(1, 2))
      expect(native.emit_kv(rational, ratio: Rational(5, 4)))
        .to eq('ratio' => '1.25')
      expect(native.emit_kv(rational, hydrated_rational))
        .to eq('ratio' => '0.5')
    end

    it 'rejects non-finite BigDecimal and nonterminating Rational values' do
      decimal = register(
        'DecimalModel', :json,
        MarshallingParityFixtures.scalar_plan(
          'DecimalModel', 'price', 'price', 'decimal'
        )
      )
      rational = register(
        'RationalModel', :json,
        MarshallingParityFixtures.scalar_plan(
          'RationalModel', 'ratio', 'ratio', 'rational'
        )
      )

      expect { native.emit_kv(decimal, price: BigDecimal('NaN')) }
        .to raise_error(ArgumentError, /non-finite BigDecimal/)
      expect { native.emit_kv(rational, ratio: Rational(1, 3)) }
        .to raise_error(ArgumentError, /plain decimal/)
    end

    it 'converts Date, DateTime and Time builtins to Ruby temporal values' do
      handle = register('Temporal', :json,
                        MarshallingParityFixtures.temporal_plan)
      json = JSON.generate(
        'date' => '2024-01-02',
        'when' => '2024-01-02T03:04:05+08:00',
        'time' => '2024-01-02T03:04:05Z',
        'clock' => '03:04:05'
      )

      hydrated = native.hydrate_kv(handle, json)
      expect(hydrated[:date]).to be_a(Date)
      expect(hydrated[:date]).to eq(Date.new(2024, 1, 2))
      expect(hydrated[:when]).to be_a(DateTime)
      expect(hydrated[:when]).to eq(DateTime.iso8601('2024-01-02T03:04:05+08:00'))
      expect(hydrated[:time]).to be_a(Time)
      expect(hydrated[:time]).to eq(Time.utc(2024, 1, 2, 3, 4, 5))
      expect(hydrated[:clock]).to eq('03:04:05')

      emitted = native.emit_kv(
        handle,
        date: hydrated[:date], when: hydrated[:when],
        time: hydrated[:time], clock: hydrated[:clock]
      )
      expect(emitted).to eq(
        'date' => '2024-01-02',
        'when' => '2024-01-02T03:04:05+08:00',
        'time' => '2024-01-02T03:04:05Z',
        'clock' => '03:04:05'
      )
    end

    it 'accepts YAML Date/Time input values parsed by Psych' do
      handle = register('Temporal', :json,
                        MarshallingParityFixtures.temporal_plan)
      document = YAML.safe_load(
        "date: 2024-01-02\n" \
        "when: 2024-01-02T03:04:05+08:00\n" \
        "time: 2024-01-02T03:04:05Z\n" \
        "clock: \"03:04:05\"\n",
        permitted_classes: [Date, Time, DateTime]
      )
      expect(document['date']).to be_a(Date)
      expect(document['when']).to be_a(Time)

      hydrated = native.hydrate_kv(handle, document)
      expect(hydrated[:date]).to eq(Date.new(2024, 1, 2))
      expect(hydrated[:when]).to be_a(DateTime)
      expect(hydrated[:when].iso8601).to eq('2024-01-02T03:04:05+08:00')
      expect(hydrated[:time]).to eq(Time.utc(2024, 1, 2, 3, 4, 5))
    end

    it 'unrolls custom Type::Value wrappers and refuses unbound custom plans' do
      string_handle = register(
        'WrappedString', :json,
        MarshallingParityFixtures.scalar_plan(
          'WrappedString', 'value', 'value', 'string'
        )
      )
      hash_handle = register(
        'WrappedHash', :json,
        MarshallingParityFixtures.scalar_plan(
          'WrappedHash', 'value', 'value', 'hash'
        )
      )
      wrapped_string = MarshallingParityFixtures::WrappedString.new('wrapped')
      wrapped_hash = MarshallingParityFixtures::WrappedHash.new({ 'a' => 1 })

      expect(native.emit_kv(string_handle, value: wrapped_string))
        .to eq('value' => 'wrapped')
      expect(native.emit_kv(hash_handle, value: wrapped_hash))
        .to eq('value' => { 'a' => 1 })

      custom = register('Custom', :json,
                        MarshallingParityFixtures.custom_scalar_plan)
      expect { native.hydrate_kv(custom, '{"value":"x"}') }
        .to raise_error(Lutaml::Native::UnsupportedPlanShapeError)
    end
  end

  describe 'exotic child_map and alias emission shapes' do
    it 'emits a keys_only child_map from an attribute-keyed array' do
      plan = MarshallingParityFixtures.child_map_plan(
        { 'id' => 'key' }, keys_only: true
      )
      handle = register('Root', :json, plan)
      input = {
        items: [
          { id: 'a', extra: 'v' },
          { id: 'b', extra: 'w' }
        ]
      }
      expect(native.emit_kv(handle, input)).to eq(
        'items' => {
          'a' => { 'extra' => 'v' },
          'b' => { 'extra' => 'w' }
        }
      )
    end

    it 'emits a child_map with a key/value mapping and skips null entries' do
      plan = MarshallingParityFixtures.child_map_plan(
        { 'id' => 'key', 'label' => 'value' }
      )
      handle = register('Root', :json, plan)
      input = {
        items: [
          { id: 'a', label: 'A' },
          nil,
          { id: 'b', label: 'B' }
        ]
      }
      expect(native.emit_kv(handle, input)).to eq(
        'items' => { 'a' => 'A', 'b' => 'B' }
      )
    end

    it 'emits alias rows consistently from both hashes and model instances' do
      handle = register('MarshallingParityFixtures::AliasModel', :json,
                        MarshallingParityFixtures.alias_plan)
      expect(native.emit_kv(handle, full_name: 'A')).to eq(
        'full_name' => 'A', 'fullName' => 'A'
      )

      model = native.hydrate_kv(
        handle, JSON.generate('fullName' => 'A'),
        MarshallingParityFixtures::AliasModel
      )
      expect(model.full_name).to eq('A')
      expect(native.emit_kv(handle, model)).to eq(
        'full_name' => 'A', 'fullName' => 'A'
      )
    end
  end

  describe 'symbols and binary encodings' do
    it 'round-trips Symbols and accepts binary-encoded ASCII strings' do
      symbol_handle = register(
        'SymbolModel', :json,
        MarshallingParityFixtures.scalar_plan(
          'SymbolModel', 'tag', 'tag', 'symbol'
        )
      )
      hydrated = native.hydrate_kv(symbol_handle, '{"tag":":alpha:"}')
      expect(hydrated[:tag]).to eq(:alpha)
      expect(native.emit_kv(symbol_handle, tag: :alpha))
        .to eq('tag' => 'alpha')

      binary_handle = register(
        'BinaryModel', :json,
        MarshallingParityFixtures.scalar_plan(
          'BinaryModel', 'blob', 'blob', 'base64_binary'
        )
      )
      expect(native.emit_kv(binary_handle, blob: 'SGVsbG8='.b))
        .to eq('blob' => 'SGVsbG8=')
      expect { native.emit_kv(binary_handle, blob: "\xFF".b) }
        .to raise_error(ArgumentError, /not valid UTF-8/)
    end
  end

  describe 'error class parity' do
    it 'rejects cyclic Ruby values and non-string/symbol hash keys' do
      handle = register('MarshallingParityFixtures::Node', :json,
                        MarshallingParityFixtures.node_plan)
      cyclic = {}
      cyclic['child'] = cyclic
      expect { native.hydrate_kv(handle, cyclic) }
        .to raise_error(ArgumentError, /cyclic Ruby value/)
      expect { native.hydrate_kv(handle, { 1 => 'x' }) }
        .to raise_error(ArgumentError, /hash keys must be Strings or Symbols/)
      invalid = (+"\xED\xA0\xBD").force_encoding(Encoding::UTF_8)
      expect { native.hydrate_kv(handle, { 'name' => invalid }) }
        .to raise_error(ArgumentError, /not valid UTF-8/)
    end

    it 'raises ArgumentError for non-finite Floats on emission' do
      handle = register(
        'FloatModel', :json,
        MarshallingParityFixtures.scalar_plan(
          'FloatModel', 'ratio', 'ratio', 'float'
        )
      )
      expect { native.emit_kv(handle, ratio: Float::NAN) }
        .to raise_error(ArgumentError, /non-finite Float/)
    end
  end
end
