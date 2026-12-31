# frozen_string_literal: true

require "json"
require "optparse"

module Lutaml
  module Contract
    # Command-line entry point for the contract layer:
    #
    #   lutaml export ROOT... [options]
    #   lutaml contract export|import|validate|diff ...
    #   lutaml sign ARTIFACT [options]
    #   lutaml verify-bundle ARTIFACT --signature SIG [options]
    #   lutaml receipt ROOT... --input FILE [options]
    #   lutaml verify-receipt RECEIPT --input FILE [options]
    class Cli
      USAGE = <<~TEXT
        Usage: lutaml COMMAND
          export ROOT... --require FILE [--format json-schema|mcp|odcs|openapi|asyncapi]
                         [--profile strict|permissive] [--encoding native|portable]
                         [--root NAME] [--lml FILE] [-o FILE] [--compact]
          contract export ... | import SOURCE ... | validate ROOT... ... | diff OLD NEW
          sign ARTIFACT [--key FILE] [--keyring FILE] [--kid ID] [-o FILE]
          verify-bundle ARTIFACT --signature FILE [--key FILE] [--keyring FILE]
          receipt ROOT... --require FILE --input FILE [-o FILE] [--sign-key KEY]
          verify-receipt RECEIPT --input FILE [--bundle FILE] [--keyring FILE]
      TEXT

      CONTRACT_USAGE = <<~TEXT
        Usage: lutaml contract COMMAND
          export ROOT... --require FILE [--format FMT] [-o FILE]
          import SOURCE [--format FMT] [--name NAME] [--root NAME]
                        [-o LML_FILE] [--ruby-dir DIR --namespace NS] [--report FILE]
          validate ROOT... --require FILE --input FILE [--bundle FILE] [-o FILE]
          diff OLD NEW [--profile P] [--encoding E] [--compact]
      TEXT

      def initialize(out: $stdout, err: $stderr)
        @out = out
        @err = err
      end

      def run(argv)
        args = argv.dup
        command = args.shift
        code = case command
               when "export" then export(args)
               when "contract" then contract(args)
               when "sign" then sign(args)
               when "verify-bundle" then verify_bundle(args)
               when "receipt" then receipt(args)
               when "verify-receipt" then verify_receipt(args)
               when "-h", "--help", nil
                 @out.puts(USAGE)
                 0
               else
                 raise OptionParser::InvalidArgument,
                       "expected export, contract, sign, verify-bundle, receipt or verify-receipt"
               end
        code || 0
      rescue OptionParser::ParseError, Error, Lutaml::Model::Lml::RejectedError,
             LoadError, NameError, SystemCallError, ArgumentError,
             JSON::ParserError => e
        @err.puts(e.message.gsub(/\s+/, " ").strip)
        1
      end

      private

      # --- export -------------------------------------------------------

      def export(args)
        return print_help(USAGE) if help_requested?(args)

        options = {
          requires: [], format: "json-schema", profile: :permissive,
          encoding: :ruby_native, output: nil, root: nil, lml: nil,
          pretty: true, id: nil, title: nil, description: nil
        }
        parser = OptionParser.new do |opts|
          opts.on("--require FILE") { |file| options[:requires] << file }
          opts.on("--format FMT") { |value| options[:format] = value }
          opts.on("--profile NAME") { |value| options[:profile] = value }
          opts.on("--encoding NAME") { |value| options[:encoding] = value }
          opts.on("-o", "--output FILE") { |file| options[:output] = file }
          opts.on("--root NAME") { |value| options[:root] = value }
          opts.on("--lml FILE") { |file| options[:lml] = file }
          opts.on("--id ID") { |value| options[:id] = value }
          opts.on("--title TITLE") { |value| options[:title] = value }
          opts.on("--description TEXT") { |value| options[:description] = value }
          opts.on("--compact") { options[:pretty] = false }
        end
        parser.parse!(args)

        roots = resolve_roots(args, options)
        format = Bridge.normalize_format(options[:format])
        doc = Bridge.export(roots, format: format, **export_options(format, options))
        write_json(options[:output], doc, pretty: options[:pretty])
        nil
      end

      def export_options(format, options)
        result = { profile: options[:profile], encoding: options[:encoding] }
        case format
        when "json-schema"
          result[:id] = options[:id] if options[:id]
        when "odcs"
          result[:id] = options[:id] if options[:id]
        end
        if %w[json-schema mcp openapi asyncapi].include?(format)
          result[:title] = options[:title] if options[:title]
          result[:description] = options[:description] if options[:description]
        elsif format == "odcs" && options[:description]
          result[:description] = options[:description]
        end
        result
      end

      def resolve_roots(positional, options)
        if options[:lml]
          options[:requires].each { |file| require File.expand_path(file) }
          require "lutaml/lml"
          loaded = Lutaml::Lml.load(File.read(options[:lml]))
          return Source.roots(loaded, root: options[:root])
        end
        if positional.empty?
          raise OptionParser::MissingArgument, "ROOT (or --lml FILE)"
        end

        options[:requires].each { |file| require File.expand_path(file) }
        positional.map { |name| constantize(name) }
      end

      def constantize(name)
        name.split("::").inject(Object) do |mod, part|
          mod.const_get(part, false)
        end
      end

      # --- contract namespace -------------------------------------------

      def contract(args)
        subcommand = args.shift
        case subcommand
        when "export" then export(args)
        when "import" then contract_import(args)
        when "validate" then validate(args)
        when "diff" then contract_diff(args)
        when "-h", "--help", nil
          @out.puts(CONTRACT_USAGE)
          0
        else
          raise OptionParser::InvalidArgument,
                "expected export, import, validate or diff"
        end
      end

      def contract_import(args)
        return print_help(CONTRACT_USAGE) if help_requested?(args)

        options = {
          format: nil, name: nil, root: nil, output: nil, ruby_dir: nil,
          namespace: nil, report: nil
        }
        parser = OptionParser.new do |opts|
          opts.on("--format FMT") { |value| options[:format] = value }
          opts.on("--name NAME") { |value| options[:name] = value }
          opts.on("--root NAME") { |value| options[:root] = value }
          opts.on("-o", "--output FILE") { |file| options[:output] = file }
          opts.on("--ruby-dir DIR") { |dir| options[:ruby_dir] = dir }
          opts.on("--namespace NS") { |value| options[:namespace] = value }
          opts.on("--report FILE") { |file| options[:report] = file }
        end
        parser.parse!(args)
        unless args.length == 1
          raise OptionParser::InvalidArgument, "expected one SOURCE path"
        end

        result = Importer.import(
          File.read(args.first),
          format: options[:format], name: options[:name], root: options[:root],
        )
        write_text(options[:output], result.lml)
        if options[:ruby_dir]
          unless options[:namespace]
            raise OptionParser::MissingArgument, "--namespace with --ruby-dir"
          end

          result.ruby_source(namespace: options[:namespace], out_dir: options[:ruby_dir])
        end
        if options[:report]
          write_json(options[:report], result.to_h.except("lml"), pretty: true)
        elsif result.report.lossy?
          @err.puts(
            "conversion report: #{result.report.lossy_entries.size} lossy " \
            "item(s); pass --report FILE for details",
          )
        end
        nil
      end

      def contract_diff(args)
        return print_help(CONTRACT_USAGE) if help_requested?(args)

        options = { profile: :permissive, encoding: :ruby_native, pretty: true }
        parser = OptionParser.new do |opts|
          opts.on("--profile NAME") { |value| options[:profile] = value }
          opts.on("--encoding NAME") { |value| options[:encoding] = value }
          opts.on("--compact") { options[:pretty] = false }
        end
        parser.parse!(args)
        unless args.length == 2
          raise OptionParser::InvalidArgument, "expected OLD and NEW contract paths"
        end

        result = Diff.compare(
          File.read(args[0]), File.read(args[1]),
          profile: options[:profile], encoding: options[:encoding]
        )
        write_json(nil, result.to_h, pretty: options[:pretty])
        result.breaking? ? 1 : 0
      end

      # --- validation receipts ------------------------------------------

      def validate(args)
        issue_receipt(args, invalid_exit: 1)
      end

      def receipt(args)
        issue_receipt(args, invalid_exit: 0)
      end

      def issue_receipt(args, invalid_exit:)
        return print_help(USAGE) if help_requested?(args)

        options = {
          requires: [], input: nil, bundle: nil, root: nil,
          profile: :permissive, encoding: :ruby_native, output: nil,
          key: nil, keyring: nil, kid: nil
        }
        parser = OptionParser.new do |opts|
          opts.on("--require FILE") { |file| options[:requires] << file }
          opts.on("--input FILE") { |file| options[:input] = file }
          opts.on("--bundle FILE") { |file| options[:bundle] = file }
          opts.on("--root NAME") { |value| options[:root] = value }
          opts.on("--profile NAME") { |value| options[:profile] = value }
          opts.on("--encoding NAME") { |value| options[:encoding] = value }
          opts.on("-o", "--output FILE") { |file| options[:output] = file }
          opts.on("--sign-key FILE") { |file| options[:key] = file }
          opts.on("--keyring FILE") { |file| options[:keyring] = file }
          opts.on("--kid ID") { |value| options[:kid] = value }
        end
        parser.parse!(args)
        raise OptionParser::MissingArgument, "--input" unless options[:input]

        input = File.read(options[:input])
        signing = signing_key_spec(options)
        issued = if options[:bundle]
                   Receipt.issue_from_bundle(
                     File.read(options[:bundle]),
                     input: input, root: options[:root],
                     profile: options[:profile], encoding: options[:encoding],
                     key: signing, kid: options[:kid]
                   )
                 else
                   roots = resolve_roots(args, options)
                   Receipt.issue(
                     roots, input: input,
                            profile: options[:profile], encoding: options[:encoding],
                            key: signing, kid: options[:kid]
                   )
                 end
        write_json(options[:output], issued.to_h, pretty: true)
        invalid_exit.zero? || issued.valid? ? 0 : invalid_exit
      end

      def signing_key_spec(options)
        spec = options[:key] || options[:keyring]
        return spec unless spec.nil?

        env = ENV.fetch("LUTAML_SIGNING_KEY", nil)
        env.nil? || env.empty? ? nil : env
      end

      def verify_receipt(args)
        return print_help(USAGE) if help_requested?(args)

        options = { input: nil, bundle: nil, key: nil, keyring: nil,
                    revalidate: true, complement: nil }
        parser = OptionParser.new do |opts|
          opts.on("--input FILE") { |file| options[:input] = file }
          opts.on("--bundle FILE") { |file| options[:bundle] = file }
          opts.on("--key FILE") { |file| options[:key] = file }
          opts.on("--keyring FILE") { |file| options[:keyring] = file }
          opts.on("--complement FILE") { |file| options[:complement] = file }
          opts.on("--no-revalidate") { options[:revalidate] = false }
        end
        parser.parse!(args)
        raise OptionParser::MissingArgument, "--input" unless options[:input]
        unless args.length == 1
          raise OptionParser::InvalidArgument, "expected one RECEIPT path"
        end

        keys = options[:key] || options[:keyring] || verification_env_spec
        bundle = options[:bundle] ? File.read(options[:bundle]) : nil
        complement = options[:complement] ? JSON.parse(File.read(options[:complement])) : nil
        verified = Receipt.verify!(
          File.read(args.first),
          bundle: bundle,
          input: File.read(options[:input]),
          complement: complement,
          keys: keys,
          revalidate: options[:revalidate],
        )
        write_json(nil, {
                     "verified" => true,
                     "digest" => verified.digest,
                     "model_checksum" => verified.model_checksum,
                   }, pretty: true)
        nil
      end

      def verification_env_spec
        %w[LUTAML_KEYRING LUTAML_VERIFY_KEY].each do |name|
          value = ENV.fetch(name, nil)
          return value unless value.nil? || value.empty?
        end
        nil
      end

      # --- signatures ----------------------------------------------------

      def sign(args)
        return print_help(USAGE) if help_requested?(args)

        options = { key: nil, keyring: nil, kid: nil, output: nil, pretty: true }
        parser = OptionParser.new do |opts|
          opts.on("--key FILE") { |file| options[:key] = file }
          opts.on("--keyring FILE") { |file| options[:keyring] = file }
          opts.on("--kid ID") { |value| options[:kid] = value }
          opts.on("-o", "--output FILE") { |file| options[:output] = file }
          opts.on("--compact") { options[:pretty] = false }
        end
        parser.parse!(args)
        unless args.length == 1
          raise OptionParser::InvalidArgument, "expected one ARTIFACT path"
        end

        payload = Canonical.payload_from_file(args.first)
        envelope = Signature.sign(
          payload,
          key: options[:key], keyring: options[:keyring], kid: options[:kid],
          env: "LUTAML_SIGNING_KEY"
        )
        write_json(options[:output], envelope.to_h, pretty: options[:pretty])
        nil
      end

      def verify_bundle(args)
        return print_help(USAGE) if help_requested?(args)

        options = { signature: nil, key: nil, keyring: nil }
        parser = OptionParser.new do |opts|
          opts.on("--signature FILE") { |file| options[:signature] = file }
          opts.on("--key FILE") { |file| options[:key] = file }
          opts.on("--keyring FILE") { |file| options[:keyring] = file }
        end
        parser.parse!(args)
        raise OptionParser::MissingArgument, "--signature" unless options[:signature]
        unless args.length == 1
          raise OptionParser::InvalidArgument, "expected one ARTIFACT path"
        end

        payload = Canonical.payload_from_file(args.first)
        keys = options[:key] || options[:keyring] || verification_env_spec
        if keys.nil?
          raise SignatureError.new(
            :missing_key,
            "provide --key or --keyring, or set LUTAML_KEYRING",
          )
        end
        signature = File.read(options[:signature])
        result = Signature.verify!(payload, signature, keys: keys)
        write_json(nil, result.to_h, pretty: true)
        nil
      end

      # --- helpers -------------------------------------------------------

      def help_requested?(args)
        args.include?("-h") || args.include?("--help")
      end

      def print_help(text)
        @out.puts(text)
        nil
      end

      # --- output --------------------------------------------------------

      def write_json(path, document, pretty:)
        text = pretty ? JSON.pretty_generate(document) : JSON.generate(document)
        write_text(path, text)
      end

      def write_text(path, text)
        content = text.end_with?("\n") ? text : "#{text}\n"
        if path
          File.write(path, content)
        else
          @out.write(content)
        end
      end
    end
  end
end
