# frozen_string_literal: true

require "spec_helper"
require "open3"
require "tmpdir"

RSpec.describe "exe/lutaml-model" do
  it "runs outside a Bundler project" do
    root = File.expand_path("../../..", __dir__)
    exe = File.join(root, "exe", "lutaml-model")
    lib = File.join(root, "lib")

    Dir.mktmpdir do |dir|
      output, status = Bundler.with_unbundled_env do
        Open3.capture2e(
          RbConfig.ruby, "-I", lib, exe, "help", chdir: dir
        )
      end

      expect(output).to include("lutaml-model compare")
      expect(status.success?).to be(true)
    end
  end
end
