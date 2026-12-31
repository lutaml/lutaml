# frozen_string_literal: true

require "optparse"
require "lutaml/model"

module Lutaml
  module Model
    module Lml
      # Command-line entry point for the bundle APIs, LML authoring
      # tools (fmt, lint, LSP package resolution), and the LML Ruby
      # source generator. Import materializes classes in this process;
      # generate-ruby writes standalone Ruby model files.
      class Cli
        USAGE = <<~TEXT
          Usage: lutaml-lml COMMAND
            export <Const...> --require FILE -o bundle.json
            verify <bundle.json>
            import <bundle.json> --namespace NS
            generate-ruby <source> --namespace NS -o DIR
            fmt [--check] PATH...
            lint PATH...
            resolve FILE --registry DIR [-o FILE]
            package pack DIR --name NAME --version V --namespace NS [--entry FILE]
            package verify PATH
            package list REGISTRY_DIR
            import-linkml <schema.yaml> -o model.lml [--model-name NAME] [--report FILE] [--strict]
            export-linkml <model.lml> -o schema.yaml [--name NAME] [--report FILE] [--strict]
            import-pydantic <model.py|schema.json> -o model.lml [--model-name NAME] [--report FILE] [--strict]
            export-pydantic <model.lml> -o model.py [--format python|json-schema] [--root CLASS] [--name NAME] [--report FILE] [--strict]
        TEXT

        def initialize(out: $stdout, err: $stderr)
          @out = out
          @err = err
        end

        def run(argv)
          args = argv.dup
          command = args.shift
          case command
          when "export" then export(args)
          when "verify" then verify(args)
          when "import" then import(args)
          when "generate-ruby" then generate_ruby(args)
          when "fmt" then return fmt(args)
          when "lint" then return lint(args)
          when "resolve" then return resolve(args)
          when "package" then return package(args)
          when "import-linkml" then import_linkml(args)
          when "export-linkml" then export_linkml(args)
          when "import-pydantic" then import_pydantic(args)
          when "export-pydantic" then export_pydantic(args)
          when "-h", "--help" then @out.puts(USAGE)
          else
            raise OptionParser::InvalidArgument,
                  "expected export, verify, import, generate-ruby, fmt, lint, resolve or package"
          end
          0
        rescue RejectedError, OptionParser::ParseError, LoadError, NameError,
               SystemCallError, ArgumentError => e
          @err.puts(e.message.gsub(/\s+/, " ").strip)
          1
        rescue StandardError => e
          raise unless defined?(::Lutaml::Lml) &&
            e.is_a?(::Lutaml::Lml::Error)

          @err.puts(e.message.gsub(/\s+/, " ").strip)
          1
        end

        private

        def fmt(args)
          require "lutaml/lml"
          check = false
          OptionParser.new do |options|
            options.on("--check", "Report files that are not canonical; exit 1") do
              check = true
            end
          end.parse!(args)
          files = targets(args)
          status = 0
          files.each do |path|
            text = File.read(path)
            begin
              formatted = ::Lutaml::Lml.format(text)
            rescue ::Lutaml::Lml::Error => e
              @err.puts(::Lutaml::Lml::Linter.diagnostic_for(e, path).to_s)
              status = 1
              next
            end
            next if formatted == text

            if check
              @err.puts(format_diagnostic(path).to_s)
              status = 1
            else
              File.write(path, formatted)
            end
          end
          status
        end

        def lint(args)
          require "lutaml/lml"
          OptionParser.new.parse!(args)
          files = targets(args)
          status = 0
          files.each do |path|
            ::Lutaml::Lml::Linter.diagnostics(File.read(path), path: path).each do |diagnostic|
              @err.puts(diagnostic.to_s)
              status = 1 if diagnostic.severity == "error"
            end
          end
          status
        end

        def resolve(args)
          require "lutaml/lml"
          registry_dir = nil
          output = nil
          OptionParser.new do |options|
            options.on("--registry DIR") { |dir| registry_dir = dir }
            options.on("-o", "--output FILE") { |file| output = file }
          end.parse!(args)
          raise OptionParser::MissingArgument, "--registry" unless registry_dir
          if args.length != 1
            raise OptionParser::InvalidArgument, "expected one source file"
          end

          path = args.first
          source = File.read(path)
          registry = ::Lutaml::Lml::PackageRegistry.load(registry_dir)
          resolution = ::Lutaml::Lml::PackageResolver.new(registry: registry)
            .resolve(source, path: File.expand_path(path))
          rendered = ::Lutaml::Lml.format(resolution.document)
          if output
            File.write(output, rendered)
          else
            @out.write(rendered)
          end
          0
        rescue ::Lutaml::Lml::Error => e
          @err.puts(e.message.gsub(/\s+/, " ").strip)
          1
        end

        def package(args)
          require "lutaml/lml"
          subcommand = args.shift
          case subcommand
          when "pack" then package_pack(args)
          when "verify" then package_verify(args)
          when "list" then package_list(args)
          when "-h", "--help" then @out.puts(USAGE)
          else
            raise OptionParser::InvalidArgument,
                  "expected package pack, verify or list"
          end
          0
        rescue ::Lutaml::Lml::Error => e
          @err.puts(e.message.gsub(/\s+/, " ").strip)
          1
        end

        def package_pack(args)
          name = version = namespace = entry = nil
          force = false
          OptionParser.new do |options|
            options.on("--name NAME") { |value| name = value }
            options.on("--version V") { |value| version = value }
            options.on("--namespace NS") { |value| namespace = value }
            options.on("--entry FILE") { |value| entry = value }
            options.on("--force", "Overwrite an existing manifest") { force = true }
          end.parse!(args)
          if args.length != 1
            raise OptionParser::InvalidArgument, "expected one package directory"
          end

          raise OptionParser::MissingArgument, "--name" unless name
          raise OptionParser::MissingArgument, "--version" unless version
          raise OptionParser::MissingArgument, "--namespace" unless namespace

          ::Lutaml::Lml::ModelPackage.pack(
            args.first,
            name: name,
            version: version,
            namespace: namespace,
            entry: entry,
            force: force,
          )
        end

        def package_verify(args)
          OptionParser.new.parse!(args)
          if args.length != 1
            raise OptionParser::InvalidArgument, "expected one package or registry directory"
          end

          path = args.first
          if File.file?(File.join(path, ::Lutaml::Lml::PackageRegistry::INDEX_FILE))
            ::Lutaml::Lml::PackageRegistry.load(path)
          else
            ::Lutaml::Lml::ModelPackage.load(path)
          end
        end

        def package_list(args)
          OptionParser.new.parse!(args)
          if args.length != 1
            raise OptionParser::InvalidArgument, "expected one registry directory"
          end

          registry = ::Lutaml::Lml::PackageRegistry.load(args.first)
          registry.packages.sort_by { |pkg| [pkg.name, pkg.version] }.each do |package|
            @out.puts("#{package.name} #{package.version} #{package.digest} #{package.namespace}")
          end
        end

        def targets(args)
          raise OptionParser::MissingArgument, "PATH" if args.empty?

          files = args.flat_map do |path|
            if File.directory?(path)
              Dir.glob(File.join(path, "**", "*.{lml,lutaml}"))
            elsif File.file?(path)
              [path]
            else
              raise OptionParser::InvalidArgument, "no such file or directory: #{path}"
            end
          end.uniq
          raise OptionParser::InvalidArgument, "no .lml or .lutaml files found" if files.empty?

          files
        end

        def format_diagnostic(path)
          ::Lutaml::Lml::Diagnostic.build(
            "format/LML-F01",
            message: "document is not in canonical LML form",
            file: path,
            line: 1,
            column: 1,
            length: 1,
          )
        end

        def export(args)
          requires = []
          output = nil
          parser = OptionParser.new do |options|
            options.on("--require FILE") { |file| requires << file }
            options.on("-o", "--output FILE") { |file| output = file }
          end
          parser.parse!(args)
          raise OptionParser::MissingArgument, "Const" if args.empty?
          raise OptionParser::MissingArgument, "--require" if requires.empty?
          raise OptionParser::MissingArgument, "-o" unless output

          requires.each { |file| require File.expand_path(file) }
          roots = args.map { |name| Object.const_get(name) }
          bundle = Lml.export_bundle(roots)
          File.write(output, bundle.to_json)
        end

        def verify(args)
          OptionParser.new.parse!(args)
          Lml.verify_materialization(read_bundle(args))
        end

        def generate_ruby(args)
          namespace = nil
          output = nil
          parser = OptionParser.new do |options|
            options.on("--namespace NS") { |name| namespace = name }
            options.on("-o", "--output DIR") { |dir| output = dir }
          end
          parser.parse!(args)
          raise OptionParser::MissingArgument, "source" if args.empty?
          raise OptionParser::InvalidArgument, "expected one source argument" if args.length > 1
          raise OptionParser::MissingArgument, "--namespace" unless namespace
          raise OptionParser::MissingArgument, "-o" unless output

          require "lutaml/lml"
          ::Lutaml::Lml.generate_ruby(args.first, namespace: namespace,
                                                  out_dir: output)
        end

        def import(args)
          namespace = nil
          OptionParser.new do |options|
            options.on("--namespace NS") { |name| namespace = name }
          end.parse!(args)
          raise OptionParser::MissingArgument, "--namespace" unless namespace

          source = read_bundle(args)
          Lml.import_bundle(source, namespace: resolve_namespace(namespace))
        end

        def import_linkml(args)
          options = parse_interop_options(args, single: "LinkML schema path")
          require "lutaml/lml"
          result = ::Lutaml::Lml::LinkMl.import(
            File.read(options[:input]),
            model_name: options[:model_name], strict: options[:strict],
          )
          write_interop_outputs(options, result)
        end

        def export_linkml(args)
          options = parse_interop_options(
            args, single: "LML source path", name: true
          )
          require "lutaml/lml"
          result = File.open(options[:input]) do |file|
            ::Lutaml::Lml::LinkMl.export(
              file, name: options[:name], strict: options[:strict]
            )
          end
          write_interop_outputs(options, result)
        end

        def import_pydantic(args)
          options = parse_interop_options(
            args, single: "Pydantic Python or JSON Schema path"
          )
          require "lutaml/lml"
          result = File.open(options[:input]) do |file|
            ::Lutaml::Lml::Pydantic.import(
              file, model_name: options[:model_name], strict: options[:strict]
            )
          end
          write_interop_outputs(options, result)
        end

        def export_pydantic(args)
          options = parse_interop_options(
            args, single: "LML source path", name: true, root: true,
                  format: true
          )
          require "lutaml/lml"
          result = File.open(options[:input]) do |file|
            ::Lutaml::Lml::Pydantic.export(
              file, name: options[:name], format: options[:format],
                    root: options[:root], strict: options[:strict]
            )
          end
          write_interop_outputs(options, result)
        end

        def parse_interop_options(args, single:, name: false, root: false,
                                  format: false)
          options = {
            model_name: nil, output: nil, report: nil, strict: false,
            name: nil, root: nil, format: :python
          }
          parser = OptionParser.new do |opts|
            opts.on("--model-name NAME") { |value| options[:model_name] = value }
            opts.on("-o", "--output FILE") { |value| options[:output] = value }
            opts.on("--report FILE") { |value| options[:report] = value }
            opts.on("--strict") { options[:strict] = true }
            opts.on("--name NAME") { |value| options[:name] = value } if name
            opts.on("--root CLASS") { |value| options[:root] = value } if root
            if format
              opts.on("--format FORMAT") do |value|
                normalized = value.to_s.tr("-", "_").to_sym
                unless %i[python json_schema].include?(normalized)
                  raise OptionParser::InvalidArgument,
                        "expected --format python or json-schema"
                end

                options[:format] = normalized
              end
            end
          end
          parser.parse!(args)
          unless args.length == 1
            raise OptionParser::InvalidArgument, "expected one #{single}"
          end
          raise OptionParser::MissingArgument, "-o" unless options[:output]

          options[:input] = args.first
          options
        end

        def write_interop_outputs(options, result)
          File.write(options[:output], result.output)
          File.write(options[:report], result.report.to_json) if options[:report]
        end

        def read_bundle(args)
          unless args.length == 1
            raise OptionParser::InvalidArgument, "expected one bundle.json path"
          end

          File.read(args.first)
        end

        def resolve_namespace(name)
          unless /\A(?:::)?[A-Z]\w*(?:::[A-Z]\w*)*\z/.match?(name)
            raise OptionParser::InvalidArgument, "invalid namespace #{name}"
          end

          name.delete_prefix("::").split("::").inject(Object) do |parent, part|
            holder = if parent.const_defined?(part, false)
                       parent.const_get(part, false)
                     else
                       parent.const_set(part, Module.new)
                     end
            unless holder.is_a?(Module) && !holder.frozen?
              raise OptionParser::InvalidArgument, "namespace #{name} must be an unfrozen Module"
            end

            holder
          end
        end
      end
    end
  end
end
