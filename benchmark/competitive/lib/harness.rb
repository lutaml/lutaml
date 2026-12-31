# frozen_string_literal: true

# Shared infrastructure for the competitive benchmark harness.

require "digest"
require "fileutils"
require "json"
require "open3"
require "rbconfig"
require "tempfile"
require "time"

module CompetitiveBench
  ROOT = File.expand_path("..", __dir__)
  REPO_ROOT = File.expand_path("../../..", __dir__)
  FIXTURES_DIR = File.join(ROOT, "fixtures")
  MODELS_DIR = File.join(ROOT, "models")
  WORKERS_DIR = File.join(ROOT, "workers")
  DEFAULT_OUTPUT_DIR = File.join(ROOT, "results")

  module Subprocess
    Result = Struct.new(:stdout, :stderr, :exitstatus, :wall_ms, :timed_out,
                        keyword_init: true) do
      def success?
        !timed_out && exitstatus == 0
      end
    end

    module_function

    def run(cmd, timeout: 180, env: {}, chdir: nil)
      out = Tempfile.new("lutaml-cb-out")
      err = Tempfile.new("lutaml-cb-err")
      out.close
      err.close

      started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
      spawn_options = { out: out.path, err: err.path, pgroup: true }
      spawn_options[:chdir] = chdir if chdir
      pid = Process.spawn(env, *cmd, **spawn_options)
      timed_out = false
      status = wait_with_timeout(pid, started + timeout)
      if status.nil?
        timed_out = true
        terminate_group(pid)
        status = reap(pid)
      end
      wall_ms = (Process.clock_gettime(Process::CLOCK_MONOTONIC) - started) * 1000

      Result.new(
        stdout: File.read(out.path, encoding: "UTF-8", invalid: :replace,
                                     undef: :replace),
        stderr: File.read(err.path, encoding: "UTF-8", invalid: :replace,
                                     undef: :replace),
        exitstatus: status&.exitstatus,
        wall_ms: wall_ms,
        timed_out: timed_out,
      )
    rescue StandardError => e
      Result.new(stdout: "", stderr: "#{e.class}: #{e.message}", exitstatus: nil,
                 wall_ms: 0.0, timed_out: false)
    ensure
      out&.unlink
      err&.unlink
    end

    def wait_with_timeout(pid, deadline)
      loop do
        _, status = Process.waitpid2(pid, Process::WNOHANG)
        return status if status

        return nil if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline

        sleep 0.02
      end
    rescue Errno::ECHILD
      nil
    end

    def terminate_group(pid)
      Process.kill("-TERM", pid)
      sleep 0.2
      Process.kill("-KILL", pid)
    rescue Errno::ESRCH, Errno::EPERM
      nil
    end

    def reap(pid)
      Process.waitpid2(pid)[1]
    rescue Errno::ECHILD
      nil
    end
  end

  module Stats
    module_function

    def median(values)
      clean = values.compact.sort
      return nil if clean.empty?

      mid = clean.length / 2
      clean.length.odd? ? clean[mid] : (clean[mid - 1] + clean[mid]) / 2.0
    end

    def sum(values)
      values.compact.sum
    end

    def mean(values)
      clean = values.compact
      return nil if clean.empty?

      clean.sum.to_f / clean.length
    end

    def round(value, digits = 3)
      value.nil? ? nil : value.to_f.round(digits)
    end
  end

  module JSONUtil
    module_function

    def read(path)
      JSON.parse(File.read(path, encoding: "UTF-8"))
    end

    def write(path, value)
      FileUtils.mkdir_p(File.dirname(path))
      File.write(path, "#{JSON.pretty_generate(value)}\n")
    end

    def deep_stringify(value)
      case value
      when Hash
        value.each_with_object({}) { |(k, v), h| h[k.to_s] = deep_stringify(v) }
      when Array
        value.map { |item| deep_stringify(item) }
      else
        value
      end
    end
  end

  module Files
    module_function

    def sha256(path)
      Digest::SHA256.file(path).hexdigest
    end

    def fixture_info(manifest)
      entries = []
      manifest.fetch("xml", []).each do |entry|
        path = File.join(FIXTURES_DIR, entry.fetch("path"))
        next unless File.exist?(path)

        entries << {
          "id" => "xml/#{entry.fetch('id')}",
          "path" => relative_to_repo(path),
          "bytes" => File.size(path),
          "sha256" => sha256(path),
          "description" => entry["description"],
        }
      end
      xsd = manifest.fetch("xsd", {})
      [xsd["supported"], xsd["roundtrip"], xsd["unsupported_constructs"]].compact.each do |entry|
        path = File.join(FIXTURES_DIR, entry.fetch("schema"))
        next unless File.exist?(path)

        entries << {
          "id" => "xsd/#{File.basename(path, '.xsd')}",
          "path" => relative_to_repo(path),
          "bytes" => File.size(path),
          "sha256" => sha256(path),
          "description" => "XSD standards fixture (#{entry.fetch('schema')})",
        }
      end
      lml = manifest.fetch("lml", {})
      if lml["model"]
        path = File.join(FIXTURES_DIR, lml.fetch("model"))
        entries << {
          "id" => "lml/publication",
          "path" => relative_to_repo(path),
          "bytes" => File.size(path),
          "sha256" => sha256(path),
          "description" => "Portable LML publication model",
        }
      end
      schema = File.join(FIXTURES_DIR, "json/publication.schema.json")
      if File.exist?(schema)
        entries << {
          "id" => "json/publication.schema",
          "path" => relative_to_repo(schema),
          "bytes" => File.size(schema),
          "sha256" => sha256(schema),
          "description" => "Generated JSON Schema consumed by datamodel-code-generator",
        }
      end
      entries.sort_by { |entry| entry.fetch("id") }
    end

    def relative_to_repo(path)
      expanded = File.expand_path(path)
      prefix = "#{REPO_ROOT}/"
      expanded.start_with?(prefix) ? expanded.delete_prefix(prefix) : expanded
    end
  end
end
