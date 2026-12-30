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
end
