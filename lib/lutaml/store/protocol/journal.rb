# frozen_string_literal: true

require "monitor"

module Lutaml
  module Store
    module Protocol
      # The ordered journal the store protocol writes: one JSON line per
      # record, `seq` strictly increasing from 1. Backed by a file when
      # `path:` is given (NDJSON, appended one line at a time) and by
      # memory otherwise; the wire lines are the same either way.
      class Journal
        attr_reader :path

        def initialize(path: nil)
          @path = path
          @entries = []
          @monitor = ::Monitor.new
        end

        # Every record after `since` (exclusive), in seq order.
        #
        # @param since [Integer]
        # @return [Array<JournalEntry>]
        def entries(since: 0)
          @monitor.synchronize do
            read_entries.reject { |entry| entry.seq <= since.to_i }
          end
        end

        def last_seq
          @monitor.synchronize { read_entries.last&.seq || 0 }
        end
        alias size last_seq

        # The journal's current generation: the last generation marker's
        # generation, or the latest record's generation, or 1.
        def generation
          @monitor.synchronize { generation_of(read_entries) }
        end

        # Appends one record; seq is assigned here. The generation defaults
        # to the journal's current generation.
        #
        # @return [JournalEntry]
        def append(operation:, key: nil, digest: nil, generation: nil)
          @monitor.synchronize do
            list = read_entries
            entry = JournalEntry.new(
              seq: (list.last&.seq || 0) + 1,
              key: key,
              digest: digest,
              op: operation,
              generation: generation || generation_of(list)
            )
            write_entry(entry)
            entry
          end
        end

        # A generation bump: appends a generation marker. Returns the
        # marker entry.
        #
        # @param generation [Integer, nil] the new epoch; current + 1 by default
        # @return [JournalEntry]
        def bump_generation!(generation = nil)
          @monitor.synchronize do
            list = read_entries
            next_generation = generation || (generation_of(list) + 1)
            entry = JournalEntry.new(
              seq: (list.last&.seq || 0) + 1,
              op: "generation",
              generation: next_generation
            )
            write_entry(entry)
            entry
          end
        end

        private

        def read_entries
          @path ? read_file : @entries
        end

        def read_file
          return [] unless ::File.exist?(@path)

          lines = ::File.readlines(@path, chomp: true)
          lines.reject { |line| line.strip.empty? }
               .map { |line| JournalEntry.from_json(line) }
        end

        def generation_of(list)
          marker = list.reverse.find(&:generation_marker?)
          return marker.generation if marker

          latest = list.reverse.find(&:generation)
          latest ? latest.generation : 1
        end

        def write_entry(entry)
          if @path
            ::File.open(@path, "a") do |file|
              file.flock(::File::LOCK_EX)
              file.puts(JSON.generate(entry.to_hash))
            end
          else
            @entries << entry
          end
          entry
        end
      end
    end
  end
end
