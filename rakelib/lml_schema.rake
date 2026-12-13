# frozen_string_literal: true

require "fileutils"
require "json"

module LmlTransferSchema
  def self.path
    File.expand_path("../schemas/lml/lml-document-#{version}.schema.json", __dir__)
  end

  def self.version
    lib = File.expand_path("../lib", __dir__)
    $LOAD_PATH.unshift(lib) unless $LOAD_PATH.first == lib
    require "lutaml/lml"

    Lutaml::Lml::Grammar.version
  end

  def self.generate
    id = "https://www.lutaml.org/schemas/lml/#{File.basename(path)}"
    output = Lutaml::Model::Schema::JsonSchema.generate(Lutaml::Lml::Document, id: id)
    schema = JSON.parse(output)
    schema["x-lml-version"] = version
    "#{JSON.pretty_generate(schema)}\n"
  end
end

namespace :lml do
  desc "Regenerate the versioned LML document JSON Schema"
  task :schema do
    path = LmlTransferSchema.path
    FileUtils.mkdir_p(File.dirname(path))
    File.binwrite(path, LmlTransferSchema.generate)
  end
end
