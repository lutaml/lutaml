# frozen_string_literal: true

require "spec_helper"
require "tmpdir"

RSpec.describe Lutaml::Store::Protocol do
  describe ".digest" do
    it "is a sha256 token over the canonical serialization" do
      expect(described_class.digest("a")).to match(/\Asha256:[0-9a-f]{64}\z/)
    end

    it "does not depend on hash key order" do
      expect(described_class.digest({ "a" => 1, "b" => [2, 3] }))
        .to eq(described_class.digest({ "b" => [2, 3], "a" => 1 }))
    end

    it "differs when the value differs" do
      expect(described_class.digest("a")).not_to eq(described_class.digest("b"))
    end

    it "digests a LutaML model by its to_hash canonical form" do
      entry = Lutaml::Store::Manifest::Entry.new(key: "k", location: "l")
      expect(described_class.digest(entry))
        .to eq(described_class.digest(entry.to_hash))
    end
  end

  describe Lutaml::Store::Protocol::Journal do
    it "numbers records from 1 and carries the wire fields in order" do
      journal = described_class.new
      first = journal.append(operation: "put", key: "RFC 8446", digest: "sha256:aa")
      second = journal.append(operation: "delete", key: "RFC 8446")
      expect([first.seq, second.seq]).to eq([1, 2])
      expect(first.generation).to eq(1)

      line = JSON.parse(JSON.generate(first.to_hash))
      expect(line.keys).to eq(%w[seq key digest op generation])
    end

    it "persists to NDJSON and continues seq across opens" do
      Dir.mktmpdir do |dir|
        path = File.join(dir, "journal.ndjson")
        journal = described_class.new(path: path)
        journal.append(operation: "put", key: "k", digest: "sha256:aa")
        journal.append(operation: "put", key: "k2", digest: "sha256:bb")
        expect(File.readlines(path).size).to eq(2)

        reopened = described_class.new(path: path)
        expect(reopened.last_seq).to eq(2)
        expect(reopened.entries.map(&:key)).to eq(%w[k k2])
        expect(reopened.entries(since: 1).map(&:seq)).to eq([2])
        expect(reopened.append(operation: "put", key: "k3", digest: "sha256:cc").seq).to eq(3)
      end
    end

    it "tracks generation markers" do
      journal = described_class.new
      journal.append(operation: "put", key: "k", digest: "sha256:aa")
      journal.bump_generation!
      expect(journal.generation).to eq(2)
      expect(journal.entries.last).to be_generation_marker
      expect(journal.append(operation: "put", key: "k", digest: "sha256:bb").generation).to eq(2)
    end
  end

  describe Lutaml::Store::Protocol::Store do
    let(:adapter) { Lutaml::Store::Adapter.resolve(:memory) }
    let(:journal) { Lutaml::Store::Protocol::Journal.new }
    let(:store) { described_class.new(adapter: adapter, journal: journal) }

    it "stamps each put with the digest and the next revision" do
      first = store.put("k", "a")
      expect(first).to have_attributes(
        digest: Lutaml::Store::Protocol.digest("a"), revision: 1
      )
      second = store.put("k", "b")
      expect(second.revision).to eq(2)
      expect(store.revision("k")).to eq(second)
      expect(store.digest("k")).to eq(Lutaml::Store::Protocol.digest("b"))
      expect(store.get("k")).to eq("b")
    end

    it "answers nil on a conditional read when the digest is unchanged" do
      rev = store.put("k", "a")
      expect(store.get("k", if_changed: rev.digest)).to be_nil
      expect(store.get("k", if_changed: "sha256:other")).to eq("a")
    end

    it "writes only when the stored digest is unchanged" do
      rev = store.put("k", "a")
      next_rev = store.put_if_unchanged("k", "b", rev.digest)
      expect(next_rev.revision).to eq(2)

      expect { store.put_if_unchanged("k", "c", rev.digest) }
        .to raise_error(Lutaml::Store::Protocol::ConflictError, /digest conflict/)
    end

    it "creates a new key with put_if_unchanged nil" do
      expect { store.put_if_unchanged("new", "x", nil) }.not_to raise_error
      expect { store.put_if_unchanged("new", "y", nil) }
        .to raise_error(Lutaml::Store::Protocol::ConflictError)
    end

    it "journals a tombstone on delete" do
      store.put("k", "a")
      rev = store.delete("k")
      expect(rev.digest).to be_nil
      expect(rev.revision).to eq(2)
      entry = store.journal_entries.last
      expect(entry).to be_delete
      expect(entry.key).to eq("k")
      expect(entry.digest).to be_nil
      expect(store.get("k")).to be_nil
    end

    it "bumps the generation and journals the marker" do
      store.put("k", "a")
      marker = store.bump_generation!
      expect(store.generation).to eq(2)
      expect(marker).to be_generation_marker
      store.put("k", "b")
      expect(store.journal_entries.last.generation).to eq(2)
    end

    it "replays the journal on open and continues revisions" do
      Dir.mktmpdir do |dir|
        path = File.join(dir, "journal.ndjson")
        fs = Lutaml::Store::Adapter.resolve(:filesystem, path: File.join(dir, "data"))
        first = Lutaml::Store::Protocol::Store.new(
          adapter: fs, journal: Lutaml::Store::Protocol::Journal.new(path: path)
        )
        first.put("k", "a")
        first.put("k2", "b")
        first.bump_generation!

        reopened = Lutaml::Store::Protocol::Store.new(
          adapter: fs, journal: Lutaml::Store::Protocol::Journal.new(path: path)
        )
        expect(reopened.generation).to eq(2)
        expect(reopened.revision("k").revision).to eq(1)
        expect(reopened.digest("k")).to eq(Lutaml::Store::Protocol.digest("a"))
        expect(reopened.put("k", "c").revision).to eq(2)
      end
    end
  end

  describe Lutaml::Store::Protocol::RemoteAdapter do
    let(:remote) { described_class.new }

    it "raises NotImplementedError for every contract method" do
      expect { remote.get("k") }.to raise_error(NotImplementedError)
      expect { remote.get("k", if_changed: "sha256:aa") }.to raise_error(NotImplementedError)
      expect { remote.set("k", "v") }.to raise_error(NotImplementedError)
      expect { remote.put_if_unchanged("k", "v", nil) }.to raise_error(NotImplementedError)
      expect { remote.delete("k") }.to raise_error(NotImplementedError)
      expect { remote.digest("k") }.to raise_error(NotImplementedError)
      expect { remote.journal(since: 0) }.to raise_error(NotImplementedError)
      expect { remote.generation }.to raise_error(NotImplementedError)
    end
  end
end
