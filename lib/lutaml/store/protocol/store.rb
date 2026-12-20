# frozen_string_literal: true

module Lutaml
  module Store
    module Protocol
      # The store protocol over a key-value adapter (Memory, FileSystem,
      # SQLite, or a remote adapter satisfying the contract):
      #
      # * every put records a {Revision} — the value's canonical digest
      #   and the key's revision number — and journals a `put` record;
      # * reads and writes are conditional on a digest: `get(key,
      #   if_changed:)` answers nil when the stored digest equals the one
      #   the caller holds; `put_if_unchanged` raises {ConflictError} when
      #   the stored digest differs (or the key exists when nil was
      #   expected);
      # * a delete journals a tombstone record;
      # * a generation bump journals a generation marker; every record
      #   carries the epoch it was written in.
      #
      # State is replayed from the journal on open, so a new Store over the
      # same journal and adapter continues the revisions where the previous
      # left off.
      class Store
        attr_reader :adapter, :journal, :generation

        # @param adapter [#get, #set, #delete, #exists?, #keys]
        # @param journal [Journal] the protocol journal (in memory by default)
        # @param digest [#call, nil] the digest basis (Protocol.digest by default)
        def initialize(adapter:, journal: nil, digest: nil)
          @adapter = adapter
          @journal = journal || Journal.new
          @digest = digest || Protocol.method(:digest)
          @state = {}
          @generation = 1
          replay!
        end

        def keys
          @adapter.keys
        end

        def exist?(key)
          @adapter.exists?(key)
        end

        # Read a key's value. With `if_changed:` (the digest the caller
        # already holds), answers nil when the stored digest equals it.
        #
        # @param key [String]
        # @param if_changed [String, nil]
        def get(key, if_changed: nil)
          return nil if if_changed && current_digest(key) == if_changed

          @adapter.get(key)
        end

        # Store a value; records its digest and the key's next revision;
        # journals the put.
        #
        # @return [Revision]
        def put(key, value)
          digest = @digest.call(value)
          @adapter.set(key, value)
          @journal.append(operation: "put", key: key, digest: digest,
                          generation: @generation)
          record(key, digest)
        end

        # Store a value only while the stored digest is `digest` (nil means
        # the key must not exist). Raises {ConflictError} otherwise.
        #
        # @return [Revision]
        def put_if_unchanged(key, value, digest)
          stored = current_digest(key)
          if stored != digest
            raise ConflictError,
                  "digest conflict for #{key.inspect}: expected " \
                  "#{digest.inspect}, stored #{stored.inspect}"
          end

          put(key, value)
        end

        # Delete a key; journals a tombstone (`op` delete) and advances the
        # key's revision.
        #
        # @return [Revision]
        def delete(key)
          @adapter.delete(key)
          @journal.append(operation: "delete", key: key, digest: nil,
                          generation: @generation)
          record(key, nil)
        end

        # The key's current revision stamp, or nil when never written.
        #
        # @return [Revision, nil]
        def revision(key)
          @state[key]
        end

        # The key's current digest, or nil.
        def digest(key)
          current_digest(key)
        end

        # Every journal record after `since` (exclusive), in seq order.
        #
        # @return [Array<JournalEntry>]
        def journal_entries(since: 0)
          @journal.entries(since: since)
        end

        # A generation bump: the epoch moves to the next generation and the
        # journal carries the marker. A reader that sees a different
        # generation adopts the corrected generation wholesale instead of
        # merging records across epochs.
        #
        # @return [JournalEntry]
        def bump_generation!
          @generation += 1
          @journal.bump_generation!(@generation)
        end

        private

        def replay!
          revisions = Hash.new(0)
          @journal.entries.each do |entry|
            if entry.generation_marker?
              @generation = entry.generation if entry.generation
            else
              revisions[entry.key] += 1
              @state[entry.key] = Revision.new(
                digest: entry.put? ? entry.digest : nil,
                revision: revisions[entry.key],
              )
            end
          end
        end

        def record(key, digest)
          revision = (@state[key]&.revision || 0) + 1
          @state[key] = Revision.new(digest: digest, revision: revision)
        end

        def current_digest(key)
          @state[key]&.digest
        end
      end
    end
  end
end
