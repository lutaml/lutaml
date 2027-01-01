# frozen_string_literal: true

require "spec_helper"
require "lutaml/native"

# Emission and discrimination edge cases for polymorphic KV mappings on
# the native lane: a programmatically built child whose discriminator is
# absent, unknown or disagrees with its runtime class must still convert
# its case-plan scalar rows with the plan the emitter used (the runtime
# class plan), matching the Ruby lane; boolean false discriminators
# resolve consistently on both lanes.
module NativeKvPolymorphicEmissionSpec
  class Base < Lutaml::Model::Serializable
    attribute :kind, :string
    attribute :name, :string

    key_value do
      map "kind", to: :kind
      map "name", to: :name
    end
  end

  class Dog < Base
    attribute :age, :integer
    attribute :weight, :float
    attribute :bark, :boolean

    key_value do
      map "kind", to: :kind
      map "name", to: :name
      map "age", to: :age
      map "weight", to: :weight
      map "bark", to: :bark
    end
  end

  class ValueZoo < Lutaml::Model::Serializable
    attribute :animal, Base
    attribute :animals, Base, collection: true

    key_value do
      map "animal", to: :animal, polymorphic: {
        attribute: "kind",
        class_map: {
          "dog" => "NativeKvPolymorphicEmissionSpec::Dog",
        },
      }
      map "animals", to: :animals, polymorphic: {
        attribute: "kind",
        class_map: {
          "dog" => "NativeKvPolymorphicEmissionSpec::Dog",
        },
      }
    end
  end

  class ClassBase < Lutaml::Model::Serializable
    attribute :_class, :string, polymorphic_class: true
    attribute :name, :string

    key_value do
      map "_class", to: :_class, polymorphic_map: {
        "NativeKvPolymorphicEmissionSpec::ClassCircle" =>
          "NativeKvPolymorphicEmissionSpec::ClassCircle",
        "NativeKvPolymorphicEmissionSpec::ClassBase" =>
          "NativeKvPolymorphicEmissionSpec::ClassBase",
      }
      map "name", to: :name
    end
  end

  class ClassCircle < ClassBase
    attribute :radius, :integer

    key_value do
      map "_class", to: :_class
      map "name", to: :name
      map "radius", to: :radius
    end
  end

  class ClassDoc < Lutaml::Model::Serializable
    attribute :shape, ClassBase
    attribute :shapes, ClassBase, collection: true

    key_value do
      map "shape", to: :shape
      map "shapes", to: :shapes
    end
  end

  class BoolBase < Lutaml::Model::Serializable
    attribute :kind, :string
    attribute :name, :string

    key_value do
      map "kind", to: :kind
      map "name", to: :name
    end
  end

  class BoolDog < BoolBase
    attribute :bark, :boolean

    key_value { map "bark", to: :bark }
  end

  class BoolZoo < Lutaml::Model::Serializable
    attribute :animal, BoolBase

    key_value do
      map "animal", to: :animal, polymorphic: {
        attribute: "kind",
        class_map: { "false" => "NativeKvPolymorphicEmissionSpec::BoolDog" },
      }
    end
  end

  class BoolClassBase < Lutaml::Model::Serializable
    attribute :_class, :string, polymorphic_class: true
    attribute :name, :string

    key_value do
      map "_class", to: :_class, polymorphic_map: {
        "false" => "NativeKvPolymorphicEmissionSpec::BoolClassDog",
      }
      map "name", to: :name
    end
  end

  class BoolClassDog < BoolClassBase
    attribute :bark, :boolean

    key_value do
      map "_class", to: :_class
      map "name", to: :name
      map "bark", to: :bark
    end
  end

  class BoolClassDoc < Lutaml::Model::Serializable
    attribute :shape, BoolClassBase

    key_value { map "shape", to: :shape }
  end
end

RSpec.describe "Native KV polymorphic emission and discrimination" do
  around do |example|
    lane = Lutaml::Model::Config.native_kv_lane
    strict = Lutaml::Model::Config.native_strict
    min_nodes = Lutaml::Model::Config.native_kv_min_nodes
    min_bytes = Lutaml::Model::Config.native_kv_min_bytes
    begin
      example.run
    ensure
      Lutaml::Model::Config.native_kv_lane = lane
      Lutaml::Model::Config.native_strict = strict
      Lutaml::Model::Config.native_kv_min_nodes = min_nodes
      Lutaml::Model::Config.native_kv_min_bytes = min_bytes
      Lutaml::Native.clear_cached_plans! if defined?(Lutaml::Native)
    end
  end

  before do
    skip "lutaml_rs native extension is not available" unless
      Lutaml::Native.plan_path_compatible?
  end

  def use_lane(lane, strict: false)
    Lutaml::Model::Config.native_kv_lane = lane
    Lutaml::Model::Config.native_strict = strict
    Lutaml::Model::Config.native_kv_min_nodes = 0
    Lutaml::Model::Config.native_kv_min_bytes = 0
    yield
  end

  def render_in(lane, model_class, instance, strict: false)
    use_lane(lane, strict: strict) do
      {
        json: model_class.to_json(instance),
        hash: model_class.to_hash(instance),
      }
    end
  end

  def expect_emit_parity(model_class, instance, formats: %i[json hash])
    ruby = render_in(:ruby, model_class, instance)
    native = render_in(:auto, model_class, instance, strict: true)
    formats.each do |format|
      expect(native[format]).to eq(ruby[format]), "#{format} parity"
    end
    native
  end

  it "emits case-plan scalar typing for children with no discriminator" do
    zoo = NativeKvPolymorphicEmissionSpec::ValueZoo.new(
      animal: NativeKvPolymorphicEmissionSpec::Dog.new(
        name: "d", age: 5, weight: 2.5, bark: true,
      ),
      animals: [
        NativeKvPolymorphicEmissionSpec::Dog.new(
          name: "e", age: 7, weight: 1.5, bark: false,
        ),
      ],
    )

    out = expect_emit_parity(NativeKvPolymorphicEmissionSpec::ValueZoo, zoo)
    expect(out[:json]).to include('"age":5', '"weight":2.5', '"bark":true')
    expect(out[:json]).to include('"age":7', '"weight":1.5')
  end

  it "emits case-plan scalar typing for an unknown or mismatched discriminator" do
    unknown = NativeKvPolymorphicEmissionSpec::ValueZoo.new(
      animal: NativeKvPolymorphicEmissionSpec::Dog.new(
        kind: "unknown", name: "d", age: 5, weight: 2.5,
      ),
    )
    expect_emit_parity(NativeKvPolymorphicEmissionSpec::ValueZoo, unknown)

    class_doc = NativeKvPolymorphicEmissionSpec::ClassDoc.new(
      shape: NativeKvPolymorphicEmissionSpec::ClassCircle.new(
        _class: "NativeKvPolymorphicEmissionSpec::ClassBase",
        name: "c",
        radius: 4,
      ),
      shapes: [
        NativeKvPolymorphicEmissionSpec::ClassCircle.new(
          name: "bare", radius: 6,
        ),
      ],
    )
    out = expect_emit_parity(
      NativeKvPolymorphicEmissionSpec::ClassDoc, class_doc
    )
    expect(out[:json]).to include('"radius":4', '"radius":6')
  end

  it "hydrates boolean false discriminators consistently on both lanes" do
    value_json = '{"animal":{"kind":false,"name":"f","bark":true}}'
    ruby_value = use_lane(:ruby) do
      NativeKvPolymorphicEmissionSpec::BoolZoo.from_json(value_json)
    end
    native_value = use_lane(:auto, strict: true) do
      NativeKvPolymorphicEmissionSpec::BoolZoo.from_json(value_json)
    end
    expect(ruby_value.animal).to be_a(NativeKvPolymorphicEmissionSpec::BoolDog)
    expect(native_value.animal).to be_a(NativeKvPolymorphicEmissionSpec::BoolDog)
    expect(native_value.animal.bark).to eq(ruby_value.animal.bark)

    class_json = '{"shape":{"_class":false,"name":"f","bark":true}}'
    ruby_class = use_lane(:ruby) do
      NativeKvPolymorphicEmissionSpec::BoolClassDoc.from_json(class_json)
    end
    native_class = use_lane(:auto, strict: true) do
      NativeKvPolymorphicEmissionSpec::BoolClassDoc.from_json(class_json)
    end
    expect(ruby_class.shape).to be_a(
      NativeKvPolymorphicEmissionSpec::BoolClassDog,
    )
    expect(native_class.shape).to be_a(
      NativeKvPolymorphicEmissionSpec::BoolClassDog,
    )
    expect(native_class.shape.bark).to eq(ruby_class.shape.bark)
  end
end
