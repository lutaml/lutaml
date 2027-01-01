# frozen_string_literal: true

# Optional evidence collection for the phase profiler: allocation sites
# (ObjectSpace allocation tracing) and Ruby/C method call counts
# (TracePoint). Evidence runs are deliberately untimed; they slow the
# operation and exist to point at source locations and call counts, not
# to report milliseconds.

require "objspace"

module CompetitiveBench
  module PhaseEvidence
    module_function

    def available?
      ObjectSpace.methods.include?(:trace_object_allocations_start) &&
        ObjectSpace.methods.include?(:trace_object_allocations_clear)
    end

    # Tally live objects allocated during the block by source file:line.
    # GC is disabled for the block so objects allocated and discarded by
    # the operation are still counted; prior allocation records are
    # cleared so pre-existing objects do not appear.
    def allocation_sites(limit: 25, repo_root: nil)
      unless available?
        return { "status" => "unavailable",
                 "reason" => "ObjectSpace allocation tracing unavailable" }
      end

      GC.start
      ObjectSpace.trace_object_allocations_start
      ObjectSpace.trace_object_allocations_clear
      GC.disable
      allocated_before = GC.stat(:total_allocated_objects)
      result = yield
      allocated_delta = GC.stat(:total_allocated_objects) - allocated_before
      ObjectSpace.trace_object_allocations_stop
      traced = true
      counted = 0
      counts = Hash.new(0)
      ObjectSpace.each_object do |object|
        source_file = ObjectSpace.allocation_sourcefile(object)
        next unless source_file

        line = ObjectSpace.allocation_sourceline(object)
        counts[[source_file, line]] += 1
        counted += 1
      end
      {
        "status" => "ok",
        "total_allocated_objects" => allocated_delta,
        "counted_live_objects" => counted,
        "sites" => format_sites(counts, limit, repo_root),
        "result_class" => result.class.name,
      }
    rescue StandardError => e
      {
        "status" => "failed",
        "errors" => ["#{e.class}: #{e.message}"],
      }
    ensure
      GC.enable if defined?(GC)
      if !defined?(traced) && ObjectSpace.methods.include?(:trace_object_allocations_stop)
        ObjectSpace.trace_object_allocations_stop
      end
    end

    def format_sites(counts, limit, repo_root)
      line_cache = {}
      counts.sort_by { |_, count| -count }.first(limit).map do |(file, line), count|
        lines = (line_cache[file] ||= begin
          File.readlines(file, chomp: true, encoding: "UTF-8",
                               invalid: :replace, undef: :replace)
        rescue StandardError
          []
        end)
        source = lines[line.to_i - 1].to_s
        source = source.scrub("?") unless source.valid_encoding?
        {
          "file" => relative_path(file, repo_root),
          "line" => line,
          "count" => count,
          "source" => source.strip[0, 160],
        }
      end
    end

    def relative_path(path, repo_root)
      return path unless repo_root

      prefix = "#{File.expand_path(repo_root)}/"
      expanded = File.expand_path(path)
      expanded.start_with?(prefix) ? expanded.delete_prefix(prefix) : expanded
    rescue StandardError
      path
    end

    # Tally method calls (:call and :c_call) during the block. The key is
    # "event:DefinedClass#method" with the receiver's class name when
    # DefinedClass is a singleton class.
    def method_calls(limit: 25)
      counts = Hash.new { |hash, key| hash[key] = 0 }
      trace = TracePoint.new(:call, :c_call) do |tp|
        klass = tp.defined_class
        label = klass.respond_to?(:name) && klass.name ? klass.name : klass.inspect
        counts["#{tp.event}:#{label}##{tp.method_id}"] += 1
      end
      trace.enable { yield }
      {
        "status" => "ok",
        "total_calls" => counts.values.sum,
        "calls" => counts.sort_by { |_, count| -count }.first(limit).map do |(method, count)|
          { "method" => method, "count" => count }
        end,
      }
    rescue StandardError => e
      {
        "status" => "failed",
        "errors" => ["#{e.class}: #{e.message}"],
      }
    end
  end
end
