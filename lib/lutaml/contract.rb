# frozen_string_literal: true

require "json"
require "lutaml/model"

module Lutaml
  # Agent-facing contract layer over LutaML model declarations
  # (lutaml/lutaml#2100, #2101, #2105).
  #
  # Every contract artifact is derived from the same declarative model
  # graph: the model checksum is the SHA-256 of the canonical declaration
  # projection at the reference profile (reproducible from model classes
  # and from a materialized LML bundle), and the contract identity binds
  # that checksum to the selected profile, encoding and generator
  # version. Artifacts that cannot be derived faithfully are refused with
  # a named error rather than emitted as misleading schemas.
  module Contract
    FORMAT_VERSION = 1
    # The generator version stamped into every contract identity. It is a
    # format version, not the gem version: the same model declarations
    # produce the same identity across gem releases that do not change the
    # contract projection.
    GENERATOR = "lutaml-contract/1"

    autoload :Canonical, "#{__dir__}/contract/canonical"
    autoload :Components, "#{__dir__}/contract/components"
    autoload :ConversionReport, "#{__dir__}/contract/conversion_report"
    autoload :Cli, "#{__dir__}/contract/cli"
    autoload :Diff, "#{__dir__}/contract/diff"
    autoload :Error, "#{__dir__}/contract/errors"
    autoload :Errors, "#{__dir__}/contract/errors"
    autoload :UnsupportedError, "#{__dir__}/contract/errors"
    autoload :ProfileError, "#{__dir__}/contract/errors"
    autoload :SignatureError, "#{__dir__}/contract/errors"
    autoload :ReceiptError, "#{__dir__}/contract/errors"
    autoload :Identity, "#{__dir__}/contract/identity"
    autoload :Importer, "#{__dir__}/contract/importer"
    autoload :ImportResult, "#{__dir__}/contract/import_result"
    autoload :JsonSchema, "#{__dir__}/contract/json_schema"
    autoload :Mcp, "#{__dir__}/contract/mcp"
    autoload :ModelMeta, "#{__dir__}/contract/model_meta"
    autoload :Odcs, "#{__dir__}/contract/odcs"
    autoload :Openapi, "#{__dir__}/contract/openapi"
    autoload :Asyncapi, "#{__dir__}/contract/asyncapi"
    autoload :Profile, "#{__dir__}/contract/profile"
    autoload :Receipt, "#{__dir__}/contract/receipt"
    autoload :Signature, "#{__dir__}/contract/signature"
    autoload :Source, "#{__dir__}/contract/source"
    autoload :Bridge, "#{__dir__}/contract/bridge"

    module_function

    # The versioned identity of a model contract.
    #
    # @param roots [Class, Array<Class>, Lutaml::Lml::LoadedModel]
    # @param profile [Symbol, String] :strict or :permissive
    # @param encoding [Symbol, String] :ruby_native or :portable
    # @return [Lutaml::Contract::Identity]
    def identity(roots, profile: :permissive, encoding: :ruby_native, root: nil,
                 register: nil)
      classes = Source.roots(roots, root: root)
      Identity.build(classes, profile: Profile.fetch(profile, encoding),
                              register: register)
    end

    # JSON Schema 2020-12 text for the model graph.
    #
    # @return [String]
    def json_schema(roots, profile: :permissive, encoding: :ruby_native,
                    pretty: false, **options)
      document = json_schema_hash(roots, profile: profile, encoding: encoding,
                                         **options)
      pretty ? JSON.pretty_generate(document) : JSON.generate(document)
    end

    # JSON Schema 2020-12 document as a Hash.
    def json_schema_hash(roots, **options)
      JsonSchema.export(roots, **options)
    end

    # One MCP tool definition with inputSchema / outputSchema.
    def mcp_tool(input, **options)
      Mcp.tool(input, **options)
    end

    # MCP tool definitions for model roots: { "tools" => [...] }.
    def mcp_tools(roots, **options)
      Mcp.list(roots, **options)
    end

    # ODCS v3.2 contract document as a Hash.
    def odcs(roots, **options)
      Odcs.export(roots, **options)
    end

    # OpenAPI 3.1 document with components.schemas as a Hash.
    def openapi(roots, **options)
      Openapi.export(roots, **options)
    end

    # AsyncAPI 3 document with components.schemas as a Hash.
    def asyncapi(roots, **options)
      Asyncapi.export(roots, **options)
    end

    # Unified contract export across JSON Schema 2020-12, MCP, ODCS,
    # OpenAPI 3.1 and AsyncAPI.
    def export(roots, format:, **options)
      Bridge.export(roots, format: format, **options)
    end

    # Import a contract (JSON Schema 2020-12, OpenAPI 3.1, AsyncAPI, MCP
    # tool definitions, or ODCS v3.2) into an LML model.
    def import(source, **options)
      Importer.import(source, **options)
    end

    # Compare two contract versions and report breaking changes.
    def diff(old_version, new_version, **options)
      Diff.compare(old_version, new_version, **options)
    end

    # Create a detached JWS signature envelope over a model bundle or
    # contract artifact.
    def sign(artifact, key:, **options)
      Signature.sign(artifact, key: key, **options)
    end

    # Verify a detached signature envelope; raises SignatureError on any
    # mismatch.
    def verify_signature(artifact, signature:, keys:, **options)
      Signature.verify!(artifact, signature, keys: keys, **options)
    end

    # Produce a validation receipt for a model and an input document.
    def receipt(roots, input:, **options)
      Receipt.issue(roots, input: input, **options)
    end
  end
end
