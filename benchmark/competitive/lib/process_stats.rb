# frozen_string_literal: true

# Process-level measurement helpers shared by the phase profiler and the
# competitive benchmark harness: CPU/wall clocks, RSS/peak RSS, GC
# counters, and host load classification.

require "rbconfig"

module CompetitiveBench
  module ProcessStats
    module_function

    def cpu_time
      Process.clock_gettime(Process::CLOCK_PROCESS_CPUTIME_ID)
    rescue StandardError
      # Some platforms (Windows Ruby builds) do not expose a process CPU
      # clock; fall back to monotonic wall time so measurements still work.
      wall_time
    end

    def wall_time
      Process.clock_gettime(Process::CLOCK_MONOTONIC)
    end

    # Total Ruby objects allocated so far (monotonic).
    def allocated_objects
      GC.stat(:total_allocated_objects)
    end

    def gc_snapshot
      {
        "total_allocated_objects" => GC.stat(:total_allocated_objects),
        "total_freed_objects" => GC.stat(:total_freed_objects),
        "heap_live_slots" => GC.stat(:heap_live_slots),
        "heap_allocated_pages" => GC.stat(:heap_allocated_pages),
        "major_gc_count" => GC.stat(:major_gc_count),
        "minor_gc_count" => GC.stat(:minor_gc_count),
        "gc_count" => GC.stat(:count),
      }
    end

    # Resident set size in KiB (current, not peak).
    def current_rss_kb
      if File.readable?("/proc/self/status")
        line = File.readlines("/proc/self/status", chomp: true)
                   .find { |l| l.start_with?("VmRSS:") }
        return line.split[1].to_i if line
      end
      out = IO.popen(["ps", "-o", "rss=", "-p", Process.pid.to_s], &:read)
      value = out.to_i
      value.positive? ? value : nil
    rescue StandardError
      nil
    end

    # Peak RSS in KiB. Linux reads VmHWM from /proc; on other platforms
    # (including macOS, where Ruby exposes no getrusage peak without an
    # extra gem) this falls back to the current RSS. The workload records
    # current RSS after the operation alongside this value.
    def peak_rss_kb
      if File.readable?("/proc/self/status")
        line = File.readlines("/proc/self/status", chomp: true)
                   .find { |l| l.start_with?("VmHWM:") }
        return line.split[1].to_i if line
      end

      current_rss_kb
    rescue StandardError
      nil
    end

    def load_average
      if File.readable?("/proc/loadavg")
        File.read("/proc/loadavg").split.first(3).map(&:to_f)
      elsif RbConfig::CONFIG["host_os"] =~ /darwin/
        fields = IO.popen(["sysctl", "-n", "vm.loadavg"], &:read)
        match = fields.match(/\{([\d.\s]+)\}/)
        match ? match[1].split.first(3).map(&:to_f) : nil
      end
    rescue StandardError
      nil
    end

    # Classify the 1-minute load average against a per-logical-CPU
    # budget. "quiet" means the machine has at least half of each CPU
    # free; "loaded" means timings should be read as ratios and
    # directional evidence rather than precise absolute numbers.
    def load_status(load, logical_cpus, quiet_per_cpu: 0.5)
      first = Array(load).first
      return { "status" => "unknown", "load_per_cpu" => nil } if first.nil? || logical_cpus.to_i <= 0

      per_cpu = first.to_f / logical_cpus.to_f
      {
        "status" => per_cpu <= quiet_per_cpu ? "quiet" : "loaded",
        "load_per_cpu" => per_cpu.round(3),
        "quiet_threshold_per_cpu" => quiet_per_cpu,
      }
    end
  end
end
