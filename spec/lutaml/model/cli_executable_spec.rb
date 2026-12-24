# frozen_string_literal: true

require "spec_helper"
require "open3"
require "tmpdir"

RSpec.describe "exe/lutaml-model" do
  it "runs outside a Bundler project" do
    root = File.expand_path("../../..", __dir__)
    exe = File.join(root, "exe", "lutaml-model")
    lib = File.join(root, "lib")
    # A vendored bundle (bundle config path vendor/bundle — the release
    # gate) keeps its gems off the default GEM_PATH. Expose the gems this
    # process loaded, as a `gem install`ed CLI would find them; what this
    # test checks is that the exe itself does not need bundler/setup.
    gem_path = ([File.join(Bundler.bundle_path.to_s, "ruby",
                          RbConfig::CONFIG["ruby_version"])] + Gem.path)
      .uniq.join(File::PATH_SEPARATOR)

    Dir.mktmpdir do |dir|
      output, status = Bundler.with_unbundled_env do
        Open3.capture2e(
          { "GEM_PATH" => gem_path },
          RbConfig.ruby, "-I", lib, exe, "help", chdir: dir
        )
      end

      expect(output).to include("lutaml-model compare")
      expect(status.success?).to be(true)
    end
  end
end
