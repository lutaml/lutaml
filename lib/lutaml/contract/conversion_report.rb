# frozen_string_literal: true

module Lutaml
  module Contract
    # Records what a contract conversion preserved and what it could not
    # represent, so lossy conversions are explicit rather than silent
    # (lutaml/lutaml#2105).
    class ConversionReport
      Entry = Struct.new(:path, :kind, :detail, keyword_init: true) do
        def to_h
          { "path" => path, "kind" => kind, "detail" => detail }
        end
      end

      attr_reader :lossy_entries, :preserved

      def initialize(lossy_entries: [], preserved: [])
        @lossy_entries = lossy_entries
        @preserved = preserved
      end

      def lossy?
        !@lossy_entries.empty?
      end

      def add_lossy(path, kind, detail)
        @lossy_entries << Entry.new(path: path, kind: kind, detail: detail)
        self
      end

      def add_preserved(detail)
        @preserved << detail unless @preserved.include?(detail)
        self
      end

      def to_h
        {
          "lossy" => lossy?,
          "lossy_entries" => @lossy_entries.map(&:to_h),
          "preserved" => @preserved,
        }
      end
    end
  end
end
