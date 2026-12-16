# frozen_string_literal: true

require "spec_helper"

# A child transformation is compiled once per (class, format, register)
# and served from the shared TransformationRegistry instead of once per
# parent rule. Compiling from each parent walked every simple path of a
# cyclic model graph (exponential: an 8-class complete graph never
# finished) — the graph depth of the XSD schema models hits it hard.
class KVChildCacheLeaf < Lutaml::Model::Serializable
  attribute :label, :string

  key_value do
    map "label", to: :label
  end
end

class KVChildCacheParent < Lutaml::Model::Serializable
  attribute :first, KVChildCacheLeaf
  attribute :second, KVChildCacheLeaf

  key_value do
    map "first", to: :first
    map "second", to: :second
  end
end

class KVChildCacheNode < Lutaml::Model::Serializable
  attribute :name, :string
  attribute :child, "KVChildCacheNode"

  key_value do
    map "name", to: :name
    map "child", to: :child
  end
end

RSpec.describe "key-value child transformation compilation" do
  it "reuses the registry-cached child transformation across rules" do
    parent = KVChildCacheParent.transformation_for(:hash)
    rows = parent.compiled_rules.select do |rule|
      rule.attribute_type == KVChildCacheLeaf
    end

    expect(rows.size).to eq(2)
    expect(rows[0].child_transformation)
      .to equal(rows[1].child_transformation)
    expect(rows[0].child_transformation)
      .to equal(KVChildCacheLeaf.transformation_for(:hash))
  end

  it "compiles a self-referential model without re-entering the cycle" do
    node = KVChildCacheNode.transformation_for(:hash)
    child_rule = node.compiled_rules.find do |rule|
      rule.attribute_type == KVChildCacheNode
    end

    expect(child_rule).not_to be_nil
    expect(child_rule.child_transformation).to be_nil
  end
end
