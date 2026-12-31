# frozen_string_literal: true

require "spec_helper"
require "open3"

RSpec.describe "Lutaml diagnostics encoding" do
  it "loads the profile under a non-UTF-8 external encoding" do
    lib = File.expand_path("../../../lib", __dir__)
    script = <<~RUBY
      require "lutaml/model"
      class NonUtf8LocaleModel < Lutaml::Model::Serializable
        attribute :a, :string
      end
      NonUtf8LocaleModel.from_hash({ "a" => "x" })
      print "ok"
    RUBY
    stdout, stderr, status = Open3.capture3(
      RbConfig.ruby, "-EEUC-JP:UTF-8", "-I", lib, "-e", script
    )

    expect(status).to be_success, stderr
    expect(stdout).to eq("ok")
  end

  it "loads without reading files through a stubbed File.read" do
    lib = File.expand_path("../../../lib", __dir__)
    script = <<~RUBY
      # Moxml has its own require-time profile read (moxml/moxml-ruby#953);
      # preload it so this subprocess isolates Lutaml's lazy diagnostics load.
      require "precono"
      require "moxml"
      module FileReadStub
        def read(*)
          "<CodeList></CodeList>"
        end
      end
      File.singleton_class.prepend(FileReadStub)
      require "lutaml/model"
      class StubbedFileReadModel < Lutaml::Model::Serializable
        attribute :a, :string
      end
      StubbedFileReadModel.from_hash({ "a" => "x" }).to_json
      print "ok"
    RUBY
    stdout, stderr, status = Open3.capture3(
      RbConfig.ruby, "-I", lib, "-e", script
    )

    expect(status).to be_success, stderr
    expect(stdout).to eq("ok")
  end

  it "keeps the embedded profile equal to diagnostics/profile.json" do
    profile_path = File.expand_path(
      "../../../lib/lutaml/model/diagnostics/profile.json", __dir__
    )
    expect(JSON.parse(File.read(profile_path))).to eq(
      JSON.parse(Lutaml::Model::Diagnostics::PROFILE_JSON),
    )
  end
end
