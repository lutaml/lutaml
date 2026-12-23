# frozen_string_literal: true

require 'json'
require 'lutaml/model'

unless Lutaml::Native.extension_loaded?
  abort "native extension did not load: #{Lutaml::Native.extension_load_error}"
end

RSpec.describe 'Lutaml::Native graph host bindings' do
  let(:fixture) do
    path = File.expand_path('../fixtures/graph/binding_sequence.json', __dir__)
    JSON.parse(File.read(path))
  end
  let(:schema) { fixture.fetch('schema') }

  def expect_graph_error(code)
    yield
    raise 'expected a Lutaml::Native::GraphError'
  rescue Lutaml::Native::GraphError => e
    expect(e.code).to eq(code)
    expect(e).to be_a(Lutaml::Native::Error)
    e
  end

  def replay_protocol(schema)
    graph = Lutaml::Native::Graph.new(schema)
    responses = fixture.fetch('requests').map do |request|
      graph.execute_json(JSON.generate(request))
    end
    [graph, responses]
  end

  def replay_direct(schema)
    graph = Lutaml::Native::Graph.new(JSON.generate(schema))
    root = graph.create('Person@default')
    expect(root.handle).to eq(1)
    expect(root.node_id).to eq(1)
    expect(root.model_id).to eq('Person@default')
    expect(root.name).to be_a(Lutaml::Native::QualifiedName)
    expect(root.name.local_name).to eq('person')
    expect(root.name.namespace_uri).to eq('urn:test:person')
    expect(root.name.to_h).to eq(
      'local_name' => 'person', 'namespace_uri' => 'urn:test:person'
    )

    root.set_attribute('name', 'Alice')
    root.set_attribute('age', 30)
    expect_graph_error(:cast_failed) { root.set_attribute('age', 'not-an-int') }
    expect_graph_error(:unknown_attribute) { root.set_attribute('missing', 'x') }

    address = graph.create('Address@default')
    expect(address.handle).to eq(2)
    root.set_attribute('address', address)
    graph.set_path('address.city', 'Paris')

    friend = graph.create('Person@default', parent: root, attribute: 'friends')
    expect(friend.handle).to eq(3)
    graph.set_path('friends[0].name', 'Bob')
    expect_graph_error(:index_out_of_bounds) { graph.set_path('tags[9]', 'A') }

    root.set_attribute('tags', %w[a b])
    root.insert('tags', 'x', 1)
    graph.move_path('tags', 0, 2)
    graph.remove_path('tags[1]')
    graph.set_path('tags[0]', 'A')

    other = graph.create('Person@default')
    expect(other.handle).to eq(4)
    graph.link(root, other, 'knows')
    graph.link(root, other, 'knows')
    expect_graph_error(:cyclic_reference) { graph.link(other, root) }
    expect_graph_error(:link_not_found) { graph.unlink(root, other, 'other') }
    expect(graph.get_path('tags[0]')).to eq('A')

    child = graph.create('Person@default', parent: root)
    expect(child.handle).to eq(5)
    extra = graph.create('Person@default')
    expect(extra.handle).to eq(6)
    graph.attach_child(root, extra)
    graph.move_child(root, 0, 1)
    graph.remove_child(root, 1)
    expect_graph_error(:index_out_of_bounds) { graph.move_path('tags', 0, 99) }

    graph.add_residue(root, 'kind' => 'comment', 'payload' => 'hello', 'position' => 0)
    root.set_attribute('meta', { 'k' => 'v', 'n' => 2 })
    root.set_attribute(
      { 'by' => 'name', 'namespace_uri' => 'urn:test:labels', 'local_name' => 'display-name' },
      'Dr'
    )
    graph.clear_path('meta')
    graph.remove_path('address.city')
    root.set_attribute('title', 'Ms')
    expect_graph_error(:required_attribute) { root.remove_attribute('title') }
    expect_graph_error(:required_attribute) { graph.remove_path('title') }
    expect_graph_error(:invalid_path) { graph.get_path('tags..name') }

    mentor = graph.create('Person@default', parent: root, attribute: 'mentor')
    expect(mentor.handle).to eq(7)
    mentor_slot = root.attribute('mentor')
    expect(mentor_slot).to be_a(Lutaml::Native::Slot)
    expect(mentor_slot.key.model_id).to eq('Person@default')
    expect(mentor_slot.key.attribute_id).to eq('mentor')
    expect(mentor_slot.name.local_name).to eq('mentor')
    expect(mentor_slot.value).to be_a(Lutaml::Native::SlotValue)
    expect(mentor_slot.value.kind).to eq(:single)
    expect(mentor_slot.value.value).to be_a(Lutaml::Native::GraphValue)
    expect(mentor_slot.value.value.kind).to eq(:node)
    expect(mentor_slot.value.value.node_id).to eq(7)
    expect(mentor_slot.to_h).to eq(
      'key' => { 'model_id' => 'Person@default', 'attribute_id' => 'mentor' },
      'name' => { 'local_name' => 'mentor' },
      'value' => {
        'kind' => 'single',
        'value' => { 'kind' => 'node', 'node' => 7 }
      }
    )
    address_slot = graph.get_path('address.city')
    expect(address_slot).to be_a(Lutaml::Native::Slot)
    expect(address_slot.value.kind).to eq(:absent)
    expect(address_slot.value.absent?).to be(true)

    graph.remove_path('tags')
    name_slot = root.attribute('name')
    expect(name_slot.value.kind).to eq(:single)
    name_value = name_slot.value.value
    expect(name_value).to be_a(Lutaml::Native::GraphValue)
    expect(name_value.kind).to eq(:text)
    expect(name_value.builtin).to eq('string')
    expect(name_value.value).to eq('Alice')
    expect(name_value.to_ruby).to eq('Alice')
    expect(name_slot.to_h).to eq(
      'key' => { 'model_id' => 'Person@default', 'attribute_id' => 'name' },
      'name' => { 'local_name' => 'name' },
      'value' => {
        'kind' => 'single',
        'value' => { 'kind' => 'text', 'builtin' => 'string', 'value' => 'Alice' }
      }
    )

    removable = graph.create('Person@default')
    expect(removable.handle).to eq(8)
    graph.remove_node(removable)
    root.set_attribute('name', 'Alicia')
    [graph, root, child]
  end

  it 'matches the shared Rust kernel responses and snapshot through execute_json' do
    graph, responses = replay_protocol(schema)
    expect(responses).to eq(fixture.fetch('responses'))
    expect(graph.snapshot_json).to eq(fixture.fetch('snapshot'))
    failed_codes = responses.map { |response| JSON.parse(response) }
                             .reject { |response| response['ok'] }
                             .map { |response| response['error']['code'] }
    expect(failed_codes).to eq(
      %w[
        cast_failed unknown_attribute index_out_of_bounds cyclic_reference
        link_not_found index_out_of_bounds required_attribute required_attribute
        invalid_path
      ]
    )
  end

  it 'matches the same snapshot through direct handle-view methods' do
    graph, root, child = replay_direct(schema)
    expect(graph.snapshot_json).to eq(fixture.fetch('direct_snapshot'))
    expect(graph.snapshot_json).to eq(fixture.fetch('snapshot'))

    lens = graph.compile_path('friends[0].name')
    expect(lens).to eq(
      'path' => 'friends[0].name',
      'kind' => 'attribute',
      'node' => 3,
      'model_id' => 'Person@default',
      'attribute_id' => 'name',
      'name' => { 'local_name' => 'name' }
    )
    expect(graph.children(root).map(&:handle)).to eq([6])
    expect(root.children.first.handle).to eq(6)
    expect(child.children).to eq([])
    token = root.residue.first
    expect(token).to be_a(Lutaml::Native::ResidueToken)
    expect(token.kind).to eq('comment')
    expect(token.payload).to eq('hello')
    expect(token.position).to eq(0)
    expect(token.to_h).to eq(
      'kind' => 'comment', 'payload' => 'hello', 'position' => 0
    )
    link = root.links.first
    expect(link).to be_a(Lutaml::Native::Link)
    expect(link.from).to eq(1)
    expect(link.to).to eq(4)
    expect(link.label).to be_a(Lutaml::Native::QualifiedName)
    expect(link.label.local_name).to eq('knows')
    expect(link.to_h).to eq(
      'from' => 1, 'to' => 4, 'label' => { 'local_name' => 'knows' }
    )
    expect(graph.nodes.first.handle).to eq(1)
    friend_slot = graph.get_path('friends[0].name')
    expect(friend_slot).to be_a(Lutaml::Native::Slot)
    expect(friend_slot.value.value.value).to eq('Bob')
  end

  it 'materializes dirty sets, mutation log, and neutral value maps' do
    graph, root, = replay_direct(schema)
    dirty = graph.dirty
    expect(dirty['nodes']).to include(1)
    expect(dirty['attributes'].any? do |entry|
      entry['node'] == 1 &&
        entry['attributes'].any? { |key| key['attribute_id'] == 'name' }
    end).to be(true)
    log = graph.mutation_log
    expect(log.length).to eq(JSON.parse(graph.snapshot_json)['revision'])
    expect(log.first).to be_a(Lutaml::Native::MutationRecord)
    expect(log.first.seq).to eq(1)
    expect(log.first.to_h).to include('seq' => 1, 'op' => 'create')
    graph.clear_dirty
    expect(graph.dirty).to eq('nodes' => [])

    expect(Lutaml::Native.to_neutral('a' => [1, true, nil])).to eq('a' => [1, true, nil])
    expect(Lutaml::Native.from_neutral('a' => [1, true, nil])).to eq('a' => [1, true, nil])
    expect(root.compile_path('')['kind']).to eq('node')
  end

  it 'round-trips snapshots and validates refusals' do
    graph = Lutaml::Native::Graph.from_snapshot(fixture.fetch('snapshot'))
    expect(graph.snapshot_json).to eq(fixture.fetch('snapshot'))
    expect(graph.revision).to eq(JSON.parse(fixture.fetch('snapshot'))['revision'])
    node = graph.node(1)
    expect(node.handle).to eq(1)
    name_slot = node.attribute('name')
    expect(name_slot).to be_a(Lutaml::Native::Slot)
    expect(name_slot.value.value.value).to eq('Alicia')
    typed_node = node.node
    expect(typed_node).to be_a(Lutaml::Native::Node)
    expect(typed_node.id).to eq(1)
    expect(typed_node.model_id).to eq('Person@default')
    expect(typed_node.name).to be_a(Lutaml::Native::QualifiedName)
    expect(typed_node.name.local_name).to eq('person')
    expect(typed_node.slots.map(&:to_h)).to include(name_slot.to_h)
    expect(typed_node.children).to eq([6])
    expect(typed_node.to_h).to include(
      'id' => 1, 'model_id' => 'Person@default'
    )
    expect(graph.schema_json).to eq(Lutaml::Native::Graph.new(schema).schema_json)

    error = expect_graph_error(:invalid_wire) do
      Lutaml::Native::Graph.from_snapshot('{}')
    end
    expect(error.message).to include('invalid_wire')
  end

  it 'reports deterministic error attributes and node handle identity' do
    graph = Lutaml::Native::Graph.new(schema)
    root = graph.create('Person@default')
    error = expect_graph_error(:cast_failed) { root.set_attribute('age', 'x') }
    expect(error.node).to eq(1)
    expect(error.attribute).to eq('age')
    expect(error.path).to be_nil
    path_error = expect_graph_error(:unknown_attribute) do
      root.set_attribute('missing', 'x')
    end
    expect(path_error.attribute).to eq('missing')

    same = graph.node(1)
    expect(same).to eq(root)
    expect(same.hash).to eq(root.hash)
    expect(same.shares_node?(root)).to be(true)
    expect(root).not_to eq(graph.create('Person@default'))
    expect(root.compile_path('')['kind']).to eq('node')
  end

  it 'round-trips typed graph values and records typed inputs' do
    graph = Lutaml::Native::Graph.new(schema)
    root = graph.create('Person@default')
    root.set_attribute('tags', %w[a b])
    entry = root.get_entry('tags', 1)
    expect(entry).to be_a(Lutaml::Native::GraphValue)
    expect(entry.kind).to eq(:text)
    expect(entry.value).to eq('b')
    expect(entry.to_ruby).to eq('b')
    slot = root.attribute('tags')
    expect(slot.value.kind).to eq(:collection)
    expect(slot.value.items.map(&:value)).to eq(%w[a b])

    graph.add_residue(root, 'kind' => 'note', 'payload' => { 'k' => 'v' })
    added = root.residue.first
    expect(added).to be_a(Lutaml::Native::ResidueToken)
    expect(added.to_h).to eq('kind' => 'note', 'payload' => { 'k' => 'v' })
    expect(added.payload).to eq('k' => 'v')
    graph.add_residue(root, added)
    expect(root.residue.length).to eq(2)

    root.set_attribute('name', entry)
    expect(root.attribute('name').value.value.value).to eq('b')
  end


  it 'exposes equality, hashing, and inspect on graph value objects' do
    graph = Lutaml::Native::Graph.new(schema)
    root = graph.create('Person@default')
    root.set_attribute('name', 'Alicia')
    slot = root.attribute('name')
    expect(slot).to eq(root.attribute('name'))
    expect(slot.hash).to eq(root.attribute('name').hash)
    expect(slot.inspect).to include('Lutaml::Native::Slot')
    expect(slot.value).to eq(root.attribute('name').value)
    expect(slot.value.inspect).to include('Lutaml::Native::SlotValue')
    value = slot.value.value
    expect(value).to eq(root.attribute('name').value.value)
    expect(value.hash).to eq(root.attribute('name').value.value.hash)
    expect(value.to_h).to eq(
      'kind' => 'text', 'builtin' => 'string', 'value' => 'Alicia'
    )
    expect(value.inspect).to include('Lutaml::Native::GraphValue')
    expect(root.name).to eq(graph.node(1).name)
    expect(root.name.hash).to eq(graph.node(1).name.hash)
    expect(root.name.inspect).to include('Lutaml::Native::QualifiedName')
    graph.add_residue(root, 'kind' => 'note', 'payload' => 'x')
    token = root.residue.first
    expect(token).to eq(root.residue.first)
    expect(token.hash).to eq(root.residue.first.hash)
    expect(token.inspect).to include('Lutaml::Native::ResidueToken')
    node = root.node
    expect(node).to eq(root.node)
    expect(node.hash).to eq(root.node.hash)
    expect(node.inspect).to include('Lutaml::Native::Node')
  end

end
