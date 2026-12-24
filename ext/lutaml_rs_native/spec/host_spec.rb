# frozen_string_literal: true

require 'bigdecimal'
require 'date'
require 'json'
require 'lutaml/model'

unless Lutaml::Native.extension_loaded?
  abort "native extension did not load: #{Lutaml::Native.extension_load_error}"
end

# Real Lutaml model classes exercising the host construction/emission seam.
# No test doubles: every fixture is a real Serializable instance.
# rubocop:disable-next Metrics/ModuleLength, Metrics/MethodLength
module HostSpecFixtures
  module_function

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

  class NormalizingLeaf < Lutaml::Model::Serializable
    attribute :name, :string

    key_value do
      map 'name', to: :name
    end

    class << self
      attr_reader :construct_calls

      def reset_calls!
        @construct_calls = []
      end

      def new(**kwargs, &)
        (@construct_calls ||= []) << kwargs.keys
        instance = super
        instance.name = instance.name.to_s.strip if instance.name
        instance
      end
    end
  end

  class SealingLeaf < Lutaml::Model::Serializable
    attribute :name, :string
    attribute :rank, :integer

    key_value do
      map 'name', to: :name
      map 'rank', to: :rank
    end

    def self.new(**kwargs, &)
      super.tap(&:freeze)
    end
  end

  class SealedContainer < Lutaml::Model::Serializable
    attribute :items, SealingLeaf, collection: true

    key_value do
      map 'items', to: :items
    end
  end

  class InitLeaf < Lutaml::Model::Serializable
    attribute :name, :string

    key_value do
      map 'name', to: :name
    end

    attr_reader :initialized

    def initialize(attrs = {}, options = {})
      @initialized = true
      super
    end
  end

  class TypedModel < Lutaml::Model::Serializable
    attribute :price, :decimal
    attribute :day, :date

    key_value do
      map 'price', to: :price
      map 'day', to: :day
    end
  end

  class WalkHookLeaf < Lutaml::Model::Serializable
    attribute :name, :string

    key_value do
      map 'name', to: :name
    end

    class << self
      attr_reader :walk_registers

      def reset_calls!
        @walk_registers = []
      end

      def allocate_for_walk(register = nil)
        (@walk_registers ||= []) << register
        super
      end
    end
  end

  class AliasModel < Lutaml::Model::Serializable
    attribute :full_name, :string, default: 'DEFAULT'

    key_value do
      map 'full_name', to: :full_name
      map 'fullName', to: :full_name
    end
  end

  class NewAliasLeaf < Lutaml::Model::Serializable
    attribute :full_name, :string, default: 'DEFAULT'

    key_value do
      map 'full_name', to: :full_name
      map 'fullName', to: :full_name
    end

    class << self
      attr_reader :construct_calls

      def reset_calls!
        @construct_calls = []
      end

      def new(**kwargs, &)
        (@construct_calls ||= []) << kwargs
        super
      end
    end
  end

  class CopyHash < Lutaml::Model::Type::Hash
    def self.cast(value)
      return super if Lutaml::Model::Utils.uninitialized?(value)
      return nil if value.nil?
      return super unless value.is_a?(self)

      value.value
    end

    def self.serialize(value)
      return nil if value.nil?
      return value unless value.is_a?(Hash)

      value.transform_values { |item| item.is_a?(Hash) ? item.dup : item }
    end
  end

  class MetaModel < Lutaml::Model::Serializable
    attribute :meta, CopyHash

    key_value do
      map 'meta', to: :meta
    end
  end

  class ProbeModel < Lutaml::Model::Serializable
    attribute :text, :string
    attribute :x, :float

    key_value do
      map 'text', to: :text
      map 'x', to: :x
    end
  end

  class CyclicNode < Lutaml::Model::Serializable
    attribute :name, :string
    attribute :child, CyclicNode
    attribute :children, CyclicNode, collection: true

    key_value do
      map 'name', to: :name
      map 'child', to: :child
      map 'children', to: :children
    end
  end

  def node_plan
    {
      plan_version: 1,
      plans: {
        'HostSpecFixtures::Node' => {
          plan_version: 1, format: 'json',
          model: 'HostSpecFixtures::Node', register: 'default',
          rows: [
            { kind: 'scalar', wire: 'name', attribute: 'name',
              type: 'string', absent_action: 'set' },
            { kind: 'model', wire: 'child', attribute: 'child',
              plan: 'HostSpecFixtures::Node', absent_action: 'set' },
            { kind: 'model', wire: 'children', attribute: 'children',
              plan: 'HostSpecFixtures::Node', collection: true,
              absent_action: 'set', empty_collection_default: true }
          ],
          unmapped: nil
        }
      }
    }
  end

  def single_scalar_plan(model, attribute, wire, extra_rows: [])
    {
      plan_version: 1,
      plans: {
        model => {
          plan_version: 1, format: 'json', model: model, register: nil,
          rows: [{ kind: 'scalar', wire: wire, attribute: attribute,
                   type: 'string', absent_action: 'set' }, *extra_rows],
          unmapped: nil
        }
      }
    }
  end

  def normalizing_plan
    {
      plan_version: 1,
      plans: {
        'HostSpecFixtures::NormalizingLeaf' => {
          plan_version: 1, format: 'json',
          model: 'HostSpecFixtures::NormalizingLeaf', register: nil,
          rows: [
            { kind: 'scalar', wire: 'name', attribute: 'name',
              type: 'string', absent_action: 'set' },
            { kind: 'scalar', wire: 'missing', attribute: 'missing',
              type: 'string', absent_action: 'set' }
          ],
          unmapped: nil
        }
      }
    }
  end

  def sealed_plan
    {
      plan_version: 1,
      plans: {
        'HostSpecFixtures::SealingLeaf' => {
          plan_version: 1, format: 'json',
          model: 'HostSpecFixtures::SealingLeaf', register: nil,
          rows: [
            { kind: 'scalar', wire: 'name', attribute: 'name',
              type: 'string', absent_action: 'set' },
            { kind: 'scalar', wire: 'rank', attribute: 'rank',
              type: 'integer', absent_action: 'set' }
          ],
          unmapped: nil
        },
        'HostSpecFixtures::SealedContainer' => {
          plan_version: 1, format: 'json',
          model: 'HostSpecFixtures::SealedContainer', register: nil,
          rows: [
            { kind: 'model', wire: 'items', attribute: 'items',
              plan: 'HostSpecFixtures::SealingLeaf', collection: true,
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
        'HostSpecFixtures::AliasModel' => {
          plan_version: 1, format: 'json',
          model: 'HostSpecFixtures::AliasModel', register: nil,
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

  def new_alias_plan
    {
      plan_version: 1,
      plans: {
        'HostSpecFixtures::NewAliasLeaf' => {
          plan_version: 1, format: 'json',
          model: 'HostSpecFixtures::NewAliasLeaf', register: nil,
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

  def typed_plan
    {
      plan_version: 1,
      plans: {
        'HostSpecFixtures::TypedModel' => {
          plan_version: 1, format: 'json',
          model: 'HostSpecFixtures::TypedModel', register: nil,
          rows: [
            { kind: 'scalar', wire: 'price', attribute: 'price',
              type: 'decimal', absent_action: 'set' },
            { kind: 'scalar', wire: 'day', attribute: 'day',
              type: 'date', absent_action: 'set' }
          ],
          unmapped: nil
        }
      }
    }
  end

  def meta_plan
    single_scalar_plan('HostSpecFixtures::MetaModel', 'meta', 'meta')
  end

  def probe_plan
    {
      plan_version: 1,
      plans: {
        'HostSpecFixtures::ProbeModel' => {
          plan_version: 1, format: 'json',
          model: 'HostSpecFixtures::ProbeModel', register: nil,
          rows: [
            { kind: 'scalar', wire: 'text', attribute: 'text',
              type: 'string', absent_action: 'set' },
            { kind: 'scalar', wire: 'x', attribute: 'x',
              type: 'float', absent_action: 'set' }
          ],
          unmapped: nil
        }
      }
    }
  end

  def cyclic_plan
    {
      plan_version: 1,
      plans: {
        'HostSpecFixtures::CyclicNode' => {
          plan_version: 1, format: 'json',
          model: 'HostSpecFixtures::CyclicNode', register: nil,
          rows: [
            { kind: 'scalar', wire: 'name', attribute: 'name',
              type: 'string', absent_action: 'set' },
            { kind: 'model', wire: 'child', attribute: 'child',
              plan: 'HostSpecFixtures::CyclicNode', absent_action: 'set' },
            { kind: 'model', wire: 'children', attribute: 'children',
              plan: 'HostSpecFixtures::CyclicNode', collection: true,
              absent_action: 'set', empty_collection_default: true }
          ],
          unmapped: nil
        }
      }
    }
  end
end

RSpec.describe 'Lutaml::Native host object seam' do
  before do
    Lutaml::Native.clear_plans
    HostSpecFixtures::NormalizingLeaf.reset_calls!
    HostSpecFixtures::NewAliasLeaf.reset_calls!
    HostSpecFixtures::WalkHookLeaf.reset_calls!
  end

  after { Lutaml::Native.clear_plans }

  def register_node
    Lutaml::Native.register_plan(
      'HostSpecFixtures::Node', :json, 'default', 1, HostSpecFixtures.node_plan
    )
  end

  describe 'hydration into real model instances' do
    it 'constructs a real Ruby model graph with parent/root wiring' do
      handle = register_node
      json = JSON.generate(
        'name' => 'root',
        'child' => { 'name' => 'c' },
        'children' => [{ 'name' => 'a' }, { 'name' => 'b' }]
      )

      node = Lutaml::Native.hydrate_kv(handle, json, HostSpecFixtures::Node)

      expect(node).to be_a(HostSpecFixtures::Node)
      expect(node.name).to eq('root')
      expect(node.child).to be_a(HostSpecFixtures::Node)
      expect(node.child.name).to eq('c')
      expect(node.children.map(&:name)).to eq(%w[a b])
      expect(node.children).to all(be_a(HostSpecFixtures::Node))
      expect(node.child.lutaml_parent).to equal(node)
      expect(node.child.lutaml_root).to equal(node)
      expect(node.children.first.lutaml_parent).to equal(node)
      expect(node.children.first.lutaml_root).to equal(node)
    end

    it 'accepts a model: keyword option and the hydrate_models alias' do
      handle = register_node
      json = JSON.generate('name' => 'root', 'children' => [{ 'name' => 'a' }])

      from_option = Lutaml::Native.hydrate_kv(
        handle, json, model: HostSpecFixtures::Node
      )
      from_alias = Lutaml::Native.hydrate_models(
        handle, json, HostSpecFixtures::Node
      )

      expect(from_option).to be_a(HostSpecFixtures::Node)
      expect(from_option.children.map(&:name)).to eq(['a'])
      expect(from_alias).to be_a(HostSpecFixtures::Node)
      expect(from_alias.name).to eq('root')
    end

    it 'routes a custom self.new class through .new(**attrs) (#1596)' do
      handle = Lutaml::Native.register_plan(
        'HostSpecFixtures::NormalizingLeaf', :json, nil, 1,
        HostSpecFixtures.normalizing_plan
      )

      leaf = Lutaml::Native.hydrate_kv(
        handle, JSON.generate('name' => '  alpha  '),
        HostSpecFixtures::NormalizingLeaf
      )

      expect(leaf.name).to eq('alpha')
      expect(HostSpecFixtures::NormalizingLeaf.construct_calls.length).to eq(1)
      keys = HostSpecFixtures::NormalizingLeaf.construct_calls.first
      expect(keys).to include(:name)
      expect(keys).not_to include(:missing)
    end

    it 'hydrates and emits modeled Decimal and Date attributes' do
      handle = Lutaml::Native.register_plan(
        'HostSpecFixtures::TypedModel', :json, nil, 1,
        HostSpecFixtures.typed_plan
      )
      model = Lutaml::Native.hydrate_kv(
        handle, JSON.generate('price' => '1.50', 'day' => '2024-01-02'),
        HostSpecFixtures::TypedModel
      )

      expect(model.price).to be_a(BigDecimal)
      expect(model.price).to eq(BigDecimal('1.5'))
      expect(model.day).to eq(Date.new(2024, 1, 2))
      expect(Lutaml::Native.emit_kv(handle, model)).to eq(
        'price' => '1.5', 'day' => '2024-01-02'
      )
    end

    it 'runs an overridden allocate_for_walk walk hook with the register' do
      handle = Lutaml::Native.register_plan(
        'HostSpecFixtures::WalkHookLeaf', :json, nil, 1,
        HostSpecFixtures.single_scalar_plan(
          'HostSpecFixtures::WalkHookLeaf', 'name', 'name'
        )
      )

      leaf = Lutaml::Native.hydrate_kv(
        handle, JSON.generate('name' => 'hook'),
        HostSpecFixtures::WalkHookLeaf
      )

      expect(leaf.name).to eq('hook')
      expect(HostSpecFixtures::WalkHookLeaf.walk_registers).to eq([:default])
    end

    it 'runs a custom initialize through allocate_for_walk' do
      handle = Lutaml::Native.register_plan(
        'HostSpecFixtures::InitLeaf', :json, nil, 1,
        HostSpecFixtures.single_scalar_plan(
          'HostSpecFixtures::InitLeaf', 'name', 'name'
        )
      )

      leaf = Lutaml::Native.hydrate_kv(
        handle, JSON.generate('name' => 'z'), HostSpecFixtures::InitLeaf
      )

      expect(leaf).to be_a(HostSpecFixtures::InitLeaf)
      expect(leaf.name).to eq('z')
      expect(leaf.initialized).to be(true)
    end

    it 'does not wire parent/root on frozen children' do
      handle = Lutaml::Native.register_plan(
        'HostSpecFixtures::SealedContainer', :json, nil, 1,
        HostSpecFixtures.sealed_plan
      )

      container = Lutaml::Native.hydrate_kv(
        handle, JSON.generate('items' => [{ 'name' => 'alpha', 'rank' => '1' }]),
        HostSpecFixtures::SealedContainer
      )

      expect(container.items.map(&:name)).to eq(['alpha'])
      expect(container.items).to all(be_frozen)
      expect(container.items.first.lutaml_parent).to be_nil
      expect(container.items.first.lutaml_root).to be_nil
    end

    it 'honors the absent-alias using_default? mark guard (#1603)' do
      handle = Lutaml::Native.register_plan(
        'HostSpecFixtures::AliasModel', :json, nil, 1,
        HostSpecFixtures.alias_plan
      )

      aliased = Lutaml::Native.hydrate_kv(
        handle, JSON.generate('fullName' => 'A'), HostSpecFixtures::AliasModel
      )
      blank = Lutaml::Native.hydrate_kv(
        handle, JSON.generate({}), HostSpecFixtures::AliasModel
      )

      expect(aliased.full_name).to eq('A')
      expect(aliased.using_default?(:full_name)).to be(false)
      expect(blank.full_name).to eq('DEFAULT')
    end

    it 'passes present alias attributes once and omits absent ones to custom .new' do
      handle = Lutaml::Native.register_plan(
        'HostSpecFixtures::NewAliasLeaf', :json, nil, 1,
        HostSpecFixtures.new_alias_plan
      )

      leaf = Lutaml::Native.hydrate_kv(
        handle, JSON.generate('fullName' => 'A'),
        HostSpecFixtures::NewAliasLeaf
      )
      blank = Lutaml::Native.hydrate_kv(
        handle, JSON.generate({}), HostSpecFixtures::NewAliasLeaf
      )

      expect(leaf.full_name).to eq('A')
      expect(blank.full_name).to eq('DEFAULT')
      expect(HostSpecFixtures::NewAliasLeaf.construct_calls).to eq(
        [{ full_name: 'A', lutaml_register: :default },
         { lutaml_register: :default }]
      )
    end

    it 'remains GC.stress and GC.compact safe' do
      handle = register_node
      json = JSON.generate(
        'name' => 'root',
        'child' => { 'name' => 'c' },
        'children' => [{ 'name' => 'a' }, { 'name' => 'b' }]
      )
      node = nil
      previous_stress = GC.stress
      begin
        GC.stress = true
        node = Lutaml::Native.hydrate_kv(handle, json, HostSpecFixtures::Node)
        GC.compact if GC.respond_to?(:compact)
        emitted = Lutaml::Native.emit_kv(handle, node)
        expect(emitted['child']['name']).to eq('c')
      ensure
        GC.stress = previous_stress
      end
      expect(node.children.map(&:name)).to eq(%w[a b])
    end

    it 'handles concurrent hydrate/emit calls from Ruby threads' do
      handle = register_node
      json = JSON.generate(
        'name' => 'root',
        'child' => { 'name' => 'c' },
        'children' => [{ 'name' => 'a' }, { 'name' => 'b' }]
      )

      results = Array.new(4) do
        Thread.new do
          10.times.map do
            node = Lutaml::Native.hydrate_kv(
              handle, json, HostSpecFixtures::Node
            )
            [node.name, node.children.map(&:name),
             Lutaml::Native.emit_kv(handle, node)['child']['name']]
          end
        end
      end.map(&:value)

      expected = Array.new(10) { ['root', %w[a b], 'c'] }
      expect(results).to all(eq(expected))
    end
  end

  describe 'emission from real model instances' do
    it 'emits a hydrated model graph through the plan' do
      handle = register_node
      node = Lutaml::Native.hydrate_kv(
        handle,
        JSON.generate(
          'name' => 'root',
          'child' => { 'name' => 'c' },
          'children' => [{ 'name' => 'a' }, { 'name' => 'b' }]
        ),
        HostSpecFixtures::Node
      )

      expect(Lutaml::Native.emit_kv(handle, node)).to eq(
        'name' => 'root',
        'child' => { 'name' => 'c' },
        'children' => [{ 'name' => 'a' }, { 'name' => 'b' }]
      )
      expect(JSON.parse(Lutaml::Native.emit_kv_json(handle, node))).to eq(
        'name' => 'root',
        'child' => { 'name' => 'c' },
        'children' => [{ 'name' => 'a' }, { 'name' => 'b' }]
      )
    end

    it 'honors a Hash-type subclass serialize on emission (#1595)' do
      handle = Lutaml::Native.register_plan(
        'HostSpecFixtures::MetaModel', :json, nil, 1,
        HostSpecFixtures.meta_plan
      )
      model = HostSpecFixtures::MetaModel.from_hash(
        'meta' => { 'a' => { 'b' => 1 } }
      )

      emitted = Lutaml::Native.emit_kv(handle, model)

      expect(emitted['meta']).to eq('a' => { 'b' => 1 })
      expect(emitted['meta']).not_to equal(model.meta)
    end

    it 'raises JSON::GeneratorError for non-finite Floats (#1592)' do
      handle = Lutaml::Native.register_plan(
        'HostSpecFixtures::ProbeModel', :json, nil, 1,
        HostSpecFixtures.probe_plan
      )

      [Float::NAN, Float::INFINITY, -Float::INFINITY].each do |value|
        model = HostSpecFixtures::ProbeModel.new(x: value)
        expect { Lutaml::Native.emit_kv_json(handle, model) }
          .to raise_error(JSON::GeneratorError)
      end
    end

    it 'raises JSON::GeneratorError for invalid UTF-8 strings (#1592)' do
      handle = Lutaml::Native.register_plan(
        'HostSpecFixtures::ProbeModel', :json, nil, 1,
        HostSpecFixtures.probe_plan
      )
      lone_surrogate = (+"\xED\xA0\xBD").force_encoding(Encoding::UTF_8)
      binary = "\xFF\xFE".b

      [lone_surrogate, binary].each do |text|
        model = HostSpecFixtures::ProbeModel.new
        model.text = text
        expect { Lutaml::Native.emit_kv_json(handle, model) }
          .to raise_error(JSON::GeneratorError)
      end
    end

    it 'raises CyclicModelError for a cyclic instance graph (#1303)' do
      handle = Lutaml::Native.register_plan(
        'HostSpecFixtures::CyclicNode', :json, nil, 1,
        HostSpecFixtures.cyclic_plan
      )
      direct = HostSpecFixtures::CyclicNode.new(name: 'a')
      direct.child = direct

      expect { Lutaml::Native.emit_kv(handle, direct) }
        .to raise_error(Lutaml::Native::CyclicModelError, /reachable from itself/)
    end

    it 'emits a shared non-cyclic instance in each position' do
      handle = Lutaml::Native.register_plan(
        'HostSpecFixtures::CyclicNode', :json, nil, 1,
        HostSpecFixtures.cyclic_plan
      )
      shared = HostSpecFixtures::CyclicNode.new(name: 's')
      root = HostSpecFixtures::CyclicNode.new(
        name: 'r', child: shared, children: [shared, shared]
      )

      expect(Lutaml::Native.emit_kv(handle, root)).to eq(
        'name' => 'r',
        'child' => { 'name' => 's' },
        'children' => [{ 'name' => 's' }, { 'name' => 's' }]
      )
    end
  end
end
