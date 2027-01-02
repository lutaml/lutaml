# frozen_string_literal: true

# Environment and tool-availability collection for the competitive benchmark.

require "etc"
require_relative "harness"

module CompetitiveBench
  module Environment
    GEM_NAMES = %w[
      lutaml lutaml-rs leptris yeptris teptris moxml nokogiri canon rng
      bigdecimal json_schemer multi_json rspec
    ].freeze

    PYTHON_PACKAGES = %w[
      lutaml pydantic msgspec xsdata linkml datamodel_code_generator
      lxml jsonschema
    ].freeze

    NODE_PACKAGES = %w[lutaml polyxml @polyxml/node].freeze

    module_function

    def collect(options)
      probe_timeout = Integer(ENV.fetch("BENCH_PROBE_TIMEOUT", "60"))
      {
        "collected_at" => Time.now.utc.iso8601,
        "os" => os_info,
        "cpu" => cpu_info,
        "memory_bytes" => memory_bytes,
        "ruby" => ruby_info,
        "gems" => gem_versions,
        "ruby_native" => native_info(probe_timeout),
        "git" => git_info(probe_timeout),
        "python" => python_info(options[:python], probe_timeout),
        "node" => node_info(options[:node], options[:node_modules], probe_timeout),
        "rust" => rust_info(options[:rust_worker], probe_timeout),
        "load_average" => load_average,
      }
    end

    # Probe the bundled native extension in a child process (the parent may
    # load Lutaml before the extension appears, and a probe must never
    # perturb the harness process). Reports the KV/XML plan capabilities.
    def native_info(timeout)
      code = <<~RUBY
        require "json"
        require "lutaml/model"
        puts JSON.generate({
          "loaded" => Lutaml::Native.extension_loaded?,
          "version" => Lutaml::Native.extension_version,
          "kv_plan" => Lutaml::Native.plan_path_compatible?,
          "xml_plan" => Lutaml::Native.xml_plan_compatible?,
          "capabilities" => Lutaml::Native.native_capabilities.map(&:to_s),
          "load_error" => Lutaml::Native.extension_load_error&.message,
        })
      RUBY
      res = Subprocess.run(
        [RbConfig.ruby, "-I", File.join(REPO_ROOT, "lib"), "-e", code],
        timeout: timeout,
      )
      if res.success?
        parsed = JSON.parse(res.stdout.lines.last.to_s)
        parsed["probe_command"] = "ruby -Ilib -e <native extension probe>"
        parsed
      else
        {
          "loaded" => false,
          "error" => failure_message(res),
          "probe_command" => "ruby -Ilib -e <native extension probe>",
        }
      end
    rescue StandardError => e
      { "loaded" => false, "error" => "#{e.class}: #{e.message}" }
    end

    def os_info
      uname = Etc.uname
      "#{uname[:sysname]} #{uname[:release]} #{uname[:version]}".strip
    rescue StandardError
      RbConfig::CONFIG["host_os"].to_s
    end

    def cpu_info
      brand = cpu_brand
      {
        "model" => brand,
        "architecture" => RbConfig::CONFIG["host_cpu"],
        "logical_count" => Etc.nprocessors,
      }
    end

    def cpu_brand
      if RbConfig::CONFIG["host_os"] =~ /darwin/
        out = Subprocess.run(["sysctl", "-n", "machdep.cpu.brand_string"],
                             timeout: 10).stdout.strip
        return out unless out.empty?
      elsif File.readable?("/proc/cpuinfo")
        line = File.foreach("/proc/cpuinfo").find { |l| l.start_with?("model name") }
        return line.split(":", 2).last.strip if line
      end
      RbConfig::CONFIG["host_cpu"]
    rescue StandardError
      RbConfig::CONFIG["host_cpu"]
    end

    def memory_bytes
      if RbConfig::CONFIG["host_os"] =~ /darwin/
        Integer(Subprocess.run(["sysctl", "-n", "hw.memsize"], timeout: 10).stdout.strip)
      elsif File.readable?("/proc/meminfo")
        line = File.foreach("/proc/meminfo").find { |l| l.start_with?("MemTotal:") }
        line.split[1].to_i * 1024 if line
      end
    rescue StandardError
      nil
    end

    def load_average
      if File.readable?("/proc/loadavg")
        File.read("/proc/loadavg").split.first(3)
      elsif RbConfig::CONFIG["host_os"] =~ /darwin/
        fields = Subprocess.run(["sysctl", "-n", "vm.loadavg"], timeout: 10).stdout
        match = fields.match(/\{([\d.\s]+)\}/)
        match ? match[1].split.first(3) : nil
      end
    rescue StandardError
      nil
    end

    def ruby_info
      yjit = begin
        defined?(RubyVM::YJIT) && RubyVM::YJIT.enabled?
      rescue StandardError
        nil
      end
      {
        "version" => RUBY_VERSION,
        "engine" => RUBY_ENGINE,
        "platform" => RUBY_PLATFORM,
        "release_date" => RUBY_RELEASE_DATE,
        "yjit" => yjit,
        "executable" => RbConfig.ruby,
      }
    end

    def gem_versions
      GEM_NAMES.to_h do |name|
        spec = Gem::Specification.find_by_name(name)
        [name, spec.version.to_s]
      rescue Gem::MissingSpecError
        [name, nil]
      end
    end

    def library_version
      path = File.join(REPO_ROOT, "lib/lutaml/model/version.rb")
      return nil unless File.readable?(path)

      File.read(path)[/VERSION\s*=\s*"([^"]+)"/, 1]
    end

    def git_info(timeout)
      commit = git("rev-parse HEAD", timeout).strip
      branch = git("rev-parse --abbrev-ref HEAD", timeout).strip
      dirty = !git("status --porcelain --untracked-files=no", timeout).strip.empty?
      {
        "commit" => commit.empty? ? nil : commit,
        "branch" => branch.empty? ? nil : branch,
        "tracked_changes" => dirty,
      }
    rescue StandardError => e
      { "error" => e.message }
    end

    def git(args, timeout)
      Subprocess.run(["git", "-C", REPO_ROOT, *args.split], timeout: timeout).stdout
    end

    def python_info(executable, timeout)
      probe = python_probe_script
      result = Subprocess.run([executable, "-c", probe], timeout: timeout)
      if result.success?
        parsed = JSON.parse(result.stdout.lines.last.to_s)
        parsed["probe_command"] = "#{executable} -c <package probe>"
        parsed
      else
        {
          "executable" => executable,
          "error" => failure_message(result),
          "packages" => {},
        }
      end
    rescue StandardError => e
      { "executable" => executable, "error" => "#{e.class}: #{e.message}", "packages" => {} }
    end

    def python_probe_script
      packages = PYTHON_PACKAGES.inspect
      <<~PYTHON
        import importlib.util, importlib.metadata, json, sys
        packages = #{packages}
        result = {"executable": sys.executable, "version": sys.version.split()[0], "packages": {}}
        for name in packages:
            spec = importlib.util.find_spec(name)
            if spec is None:
                result["packages"][name] = {"available": False}
                continue
            try:
                version = importlib.metadata.version(name.replace("_", "-"))
            except Exception:
                version = None
            result["packages"][name] = {"available": True, "version": version}
        print(json.dumps(result))
      PYTHON
    end

    def node_info(executable, node_modules, timeout)
      version_res = Subprocess.run([executable, "--version"], timeout: timeout)
      result = {
        "executable" => executable,
        "version" => version_res.stdout.strip,
        "node_modules" => node_modules,
        "packages" => {},
      }
      probe = node_probe_script(node_modules, timeout)
      probed = Subprocess.run([executable, "-e", probe], timeout: timeout)
      if probed.success?
        result["packages"] = JSON.parse(probed.stdout.lines.last.to_s)
      else
        result["probe_error"] = failure_message(probed)
      end
      result
    rescue StandardError => e
      { "executable" => executable, "error" => "#{e.class}: #{e.message}", "packages" => {} }
    end

    def node_probe_script(node_modules, _timeout)
      packages = NODE_PACKAGES.inspect
      <<~JS
        const fs = require("fs");
        const path = require("path");
        const packages = #{packages};
        const base = #{node_modules ? node_modules.inspect : "null"};
        const result = {};
        for (const name of packages) {
          let found = null;
          if (base) {
            const dir = path.join(base, ...name.split("/"), "package.json");
            if (fs.existsSync(dir)) {
              try {
                const pkg = JSON.parse(fs.readFileSync(dir, "utf8"));
                found = { available: true, version: pkg.version || null, path: dir };
              } catch (e) {
                found = { available: true, version: null, path: dir };
              }
            }
          }
          if (!found) {
            try {
              const resolved = require.resolve(name + "/package.json");
              const pkg = JSON.parse(fs.readFileSync(resolved, "utf8"));
              found = { available: true, version: pkg.version || null, path: resolved };
            } catch (e) {
              found = { available: false, reason: e.code || e.message };
            }
          }
          result[name] = found;
        }
        console.log(JSON.stringify(result));
      JS
    end

    def rust_info(worker_binary, timeout)
      cargo = Subprocess.run(["cargo", "--version"], timeout: timeout)
      rustc = Subprocess.run(["rustc", "--version"], timeout: timeout)
      {
        "cargo" => cargo.success? ? cargo.stdout.strip : nil,
        "rustc" => rustc.success? ? rustc.stdout.strip : nil,
        "worker_binary" => worker_binary,
        "worker_built" => worker_binary && File.executable?(worker_binary),
      }
    rescue StandardError => e
      { "error" => "#{e.class}: #{e.message}" }
    end

    def failure_message(result)
      if result.timed_out
        "timed out after #{result.wall_ms.round} ms"
      else
        "exit #{result.exitstatus}: #{result.stderr.to_s.strip[0, 400]}"
      end
    end
  end
end
