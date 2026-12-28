# frozen_string_literal: true

# From integration/metanorma, run bundle install and then
# bundle exec rspec table_block.rb to exercise this checkout.
require "metanorma/document"
require "timeout"

RSpec.describe Metanorma::Document::Components::Tables::TableBlock do
  it "deserializes a header and body row within the reported timeout",
     :aggregate_failures do
    input = {
      "thead" => { "tr" => [{ "th" => [{ "id" => "header" }] }] },
      "tbody" => { "tr" => [{ "td" => [{ "id" => "body" }] }] },
    }
    builds = Hash.new(0)
    allow(Lutaml::KeyValue::Transform).to receive(:build_kv_group_plan)
      .and_wrap_original do |method, model, format, register, rows|
        builds[[model, format, register]] += 1
        method.call(model, format, register, rows)
      end

    table = Timeout.timeout(25) { described_class.from_hash(input) }

    expect(table.thead.tr.map { |row| row.th.map(&:id) }).to eq([["header"]])
    expect(table.tbody.tr.map { |row| row.td.map(&:id) }).to eq([["body"]])
    expect(builds.values).to all(eq(1))
  end
end
