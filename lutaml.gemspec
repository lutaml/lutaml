require_relative "lib/lutaml/model/version"

Gem::Specification.new do |spec|
  spec.name = "lutaml"
  spec.version = Lutaml::Model::VERSION
  spec.authors = ["Ribose Inc."]
  spec.email = ["open.source@ribose.com"]

  spec.summary = "LutaML: declarative data models and multi-format serialization for Ruby"
  spec.description = <<~DESCRIPTION
    LutaML is a universal bidirectional layer between information models and
    their representations: declarative Ruby models, XML/JSON/YAML/TOML/Hash
    serialization, schema generation, validation, executable lens laws, and a
    bundled Rust native lane.
  DESCRIPTION

  spec.homepage = "https://github.com/lutaml/lutaml"
  spec.license = "BSD-2-Clause"

  spec.bindir = "exe"
  spec.require_paths = ["lib"]
  spec.extensions = ["ext/lutaml_rs_native/extconf.rb"]
  spec.required_ruby_version = Gem::Requirement.new(">= 3.0.0")

  spec.files = Dir.chdir(File.expand_path(__dir__)) do
    root_files = %w[
      README.adoc RELEASE_NOTES.adoc LICENSE.md CODE_OF_CONDUCT.md
    ].select { |f| File.file?(f) }
    tree = Dir.glob(
      "{lib,exe,ext,schema,schemas,sig}/**/*",
      File::FNM_DOTMATCH,
    ).reject do |f|
      File.directory?(f) ||
        f.start_with?(
          "ext/lutaml_rs_native/spec/",
          "ext/lutaml_rs_native/target/",
          "ext/lutaml_rs_native/tmp/",
        )
    end
    (root_files + tree).sort
  end
  spec.executables = spec.files.grep(%r{^exe/}) { |f| File.basename(f) }

  spec.add_dependency "base64", ">= 0.1.1"
  spec.add_dependency "bigdecimal"
  spec.add_dependency "canon"
  spec.add_dependency "concurrent-ruby"
  spec.add_dependency "liquid", "~> 5.14"
  spec.add_dependency "moxml", "~> 0.6.55"
  spec.add_dependency "ostruct"
  spec.add_dependency "parsanol", "~> 1.7"
  spec.add_dependency "precono", "~> 0.1"
  spec.add_dependency "rb_sys", "~> 0.9.130"
  spec.add_dependency "rubyzip", "~> 3.7"
  spec.add_dependency "thor", "~> 1.4"

  spec.metadata["rubygems_mfa_required"] = "true"
  spec.metadata["homepage_uri"] = spec.homepage
  spec.metadata["source_code_uri"] = "https://github.com/lutaml/lutaml"
  spec.metadata["bug_tracker_uri"] = "https://github.com/lutaml/lutaml/issues"
  spec.metadata["changelog_uri"] = "https://github.com/lutaml/lutaml/releases"
  spec.metadata["documentation_uri"] = "https://www.lutaml.org/guide/"
end
