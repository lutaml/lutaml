# frozen_string_literal: true

require 'json'
require 'lutaml/model'

unless Lutaml::Native.extension_loaded?
  abort "native extension did not load: #{Lutaml::Native.extension_load_error}"
end

RSpec.describe 'Lutaml::Native document registry wire protocol' do
  let(:fixture) do
    path = File.expand_path('../fixtures/registry/decisions.json', __dir__)
    JSON.parse(File.read(path))
  end

  it 'replays the shared cross-runtime decisions fixture identically' do
    cases = fixture.fetch('cases')
    expect(cases).not_to be_empty
    cases.each do |test_case|
      request = JSON.generate(test_case.fetch('request'))
      response = JSON.parse(Lutaml::Native.registry_detect_json(request))
      expect(response).to eq(test_case.fetch('response')), test_case.fetch('name')
    end
  end

  it 'returns a structured invalid_request error for malformed JSON' do
    response = JSON.parse(Lutaml::Native.registry_detect_json('{not json'))
    expect(response['ok']).to be(false)
    expect(response['error']['kind']).to eq('invalid_request')
  end
end
