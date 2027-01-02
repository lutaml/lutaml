# frozen_string_literal: true

require "thor"

module Lutaml
  # The lutaml command-line root (lutaml/lutaml#1573). The root owns only
  # global behavior — help, version, the in-gem LML bundle commands — and
  # the registration seam for family subcommands: a family gem (lutaml-uml,
  # and later others) contributes its Thor class through
  # Lutaml::CLI.register_subcommand, and the root registers every family
  # whose CLI it can require, tolerantly. `lutaml help` works with only
  # the core gem installed and grows as family gems appear in the bundle;
  # a known family command without its gem degrades to an install hint,
  # never a LoadError.
  class CLI < Thor
    # Family gems whose CLI classes the root tries to require at start:
    # [require path, class name, subcommand name, description]. A missing
    # gem is silent here — its command is answered by the not-installed
    # hint below.
    FAMILY_COMMANDS = [
      ["lutaml/uml/cli", "Lutaml::Uml::Cli", "uml",
       "UML repository operations over XMI/QEA/LUR (the lutaml-uml gem)"],
    ].freeze

    # The names family gems own, driving the not-installed hint.
    FAMILY_GEMS = {
      "uml" => "lutaml-uml",
      "xmi" => "lutaml-uml (the deprecated alias of uml)",
    }.freeze

    class << self
      # The seam a family gem's lib hook (or a consumer) calls before
      # CLI.start: register a Thor class under a subcommand name.
      def register_subcommand(thor_class, name, description)
        register(thor_class, name, name, description)
        thor_class
      end

      def registered_subcommand_names
        tasks.keys
      end

      def start(given_args = ARGV, config = {})
        register_family_commands_once
        degrade_missing_family_command!(Array(given_args).first.to_s)
        super
      end

      def register_family_commands_once
        return if @family_registered

        @family_registered = true
        FAMILY_COMMANDS.each do |path, class_name, name, description|
          begin
            require path
          rescue LoadError
            next
          end
          klass = class_name.split("::").reduce(Object) do |mod, part|
            mod.const_get(part)
          end
          register_subcommand(klass, name, description)
        rescue NameError
          next
        end
      end

      private

      # A known family command whose gem never registered: Thor would
      # answer with its generic undefined-command error; give the
      # install hint instead.
      def degrade_missing_family_command!(name)
        command = name.split(/\s/).first
        gem = FAMILY_GEMS[command]
        return if gem.nil? || registered_subcommand_names.include?(command)

        warn "The '#{command}' commands live in the #{gem} gem, which is " \
             "not installed. Add it to your bundle and rerun."
        exit 1
      end
    end

    desc "version", "Print the lutaml gem version"
    def version
      require "lutaml/model/version"
      puts "lutaml #{Lutaml::Model::VERSION}"
    end

    desc "stream-report",
         "Run the native streaming parity and memory report over a generated JSONL/XML corpus or an XML event profile"
    option :format, type: :string, default: "jsonl",
                    enum: %w[jsonl xml],
                    desc: "Record-stream report format: jsonl or xml"
    option :xml_file, type: :string, default: nil,
                      desc: "Profile one XML document through the incremental event stream"
    option :records, type: :numeric, default: 2000,
                     desc: "Number of records to generate"
    option :record_bytes, type: :numeric, default: 256,
                          desc: "Approximate bytes per generated record"
    option :memory_cap_bytes, type: :numeric, default: 4 * 1024 * 1024,
                              desc: "Peak RSS growth ceiling for the streaming run, in bytes"
    option :rss_cap_bytes, type: :numeric, default: 64 * 1024 * 1024,
                           desc: "Peak process RSS ceiling for an XML event profile, in bytes"
    option :output, aliases: "-o", type: :string, default: "table",
                    enum: %w[table json], desc: "Report format: table or json"
    def stream_report
      require "lutaml/model"
      require "lutaml/native/stream_report"
      report = Lutaml::Native::StreamReport.run(
        format: options[:format].to_sym,
        xml_file: options[:xml_file],
        records: options[:records].to_i,
        record_bytes: options[:record_bytes].to_i,
        memory_cap_bytes: options[:memory_cap_bytes].to_i,
        rss_cap_bytes: options[:rss_cap_bytes].to_i,
      )
      if options[:output] == "json"
        puts JSON.generate(report)
      else
        puts Lutaml::Native::StreamReport.format_table(report)
      end
      exit 1 unless report[:passed]
    end

    desc "lml COMMAND ...", "LML commands: export, verify, import, fmt, lint, resolve, package"
    def lml(*args)
      require "lutaml/model/lml/cli"
      code = Lutaml::Model::Lml::Cli.new.run(args)
      exit code unless code.zero?
    end

    desc "export ROOT...", "Export model declarations to JSON Schema, MCP, ODCS, OpenAPI or AsyncAPI"
    def export(*args)
      run_contract_cli(["export", *args])
    end

    desc "contract COMMAND ...", "Contract bridge commands: export, import, validate, diff"
    def contract(*args)
      run_contract_cli(["contract", *args])
    end

    desc "sign ARTIFACT", "Sign an LML bundle or contract artifact with a detached JWS envelope"
    def sign(*args)
      run_contract_cli(["sign", *args])
    end

    desc "verify-bundle ARTIFACT", "Verify a detached signature over an LML bundle or contract artifact"
    def verify_bundle(*args)
      run_contract_cli(["verify-bundle", *args])
    end

    desc "receipt ROOT...", "Issue a validation receipt for a model and an input document"
    def receipt(*args)
      run_contract_cli(["receipt", *args])
    end

    desc "verify-receipt RECEIPT", "Verify a validation receipt against its bundle and input"
    def verify_receipt(*args)
      run_contract_cli(["verify-receipt", *args])
    end

    desc "compare PATH_1 PATH_2",
         "Compare two files using a Lutaml::Model model. Outputs similarity and differences."
    option :model_file, aliases: "-m", type: :string, default: nil,
                        desc: "Path to the Ruby file defining your Lutaml::Model classes (required)"
    option :root_class, aliases: "-r", type: :string, default: nil,
                        desc: "Name of the root model class to use for parsing (required)"
    def compare(path1, path2)
      require "lutaml/model/cli"
      cli = Lutaml::Model::Cli.new(
        [],
        {
          model_file: options[:model_file],
          root_class: options[:root_class],
        },
      )
      cli.compare(path1, path2)
    end

    # Bare `lutaml` (and -h/--help) answers with the help screen instead
    # of Thor's usage error banner.
    def self.normalize_boot_args(given_args)
      argv = Array(given_args)
      return ["help"] if argv.empty? || argv == %w[-h] || argv == %w[--help]

      argv
    end

    private

    def run_contract_cli(argv)
      require "lutaml/contract/cli"
      code = Lutaml::Contract::Cli.new.run(argv)
      exit code unless code.zero?
    end
  end
end
