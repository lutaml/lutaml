# frozen_string_literal: true

require "spec_helper"
require "tmpdir"

RSpec.describe "Lutaml::Store adapters in a non-main Ractor" do
  def ractor_value(ractor)
    ractor.respond_to?(:value) ? ractor.value : ractor.take
  end

  it "resolves an adapter through the published registry in a worker" do
    skip_without_ractor_workers

    outcome = ractor_value(Ractor.new do
      adapter = Lutaml::Store::Adapter.resolve(:memory)
      adapter.class.name
    end)
    expect(outcome).to eq("Lutaml::Store::Adapter::Memory")
  end

  it "keeps a per-Ractor monitor map for the filesystem adapter" do
    skip_without_ractor_workers

    Dir.mktmpdir("lutaml-store-ractors") do |dir|
      lock_path = File.join(dir, ".lock")
      outcome = ractor_value(Ractor.new(lock_path) do |path|
        first = Lutaml::Store::Adapter::FileSystem.monitor_for(path)
        second = Lutaml::Store::Adapter::FileSystem.monitor_for(path)
        [first.class.name, first.equal?(second)]
      end)
      # Ruby 4.1 names the class Thread::Monitor; older Rubies name it
      # Monitor. The per-Ractor map is what matters, not the class name.
      monitor_class_name = ::Monitor.new.class.name
      expect(outcome).to eq([monitor_class_name, true])
    end
  end
end
