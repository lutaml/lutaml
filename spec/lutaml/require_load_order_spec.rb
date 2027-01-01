# frozen_string: true

require "spec_helper"
require "open3"
require "tmpdir"

# lutaml: every public format entrypoint and `require "lutaml/model"`
# itself must not produce "circular require considered harmful" warnings
# under ruby -w (regression guard after the public-wrapper/internal-format
# restructuring).
RSpec.describe "require load order" do
  it "loads the umbrella gem's engine when lutaml-model comes first" do
    Dir.mktmpdir("lutaml-model", Dir.pwd) do |standalone|
      Dir.mkdir(File.join(standalone, "lutaml"))
      File.write(File.join(standalone, "lutaml/model.rb"),
                 'raise "loaded standalone lutaml-model"')
      lib = File.expand_path("../../lib", __dir__)
      script = <<~RUBY
        require "lutaml"
        Lutaml::Model::Delta.epoch
      RUBY
      _, stderr, status = Open3.capture3(
        RbConfig.ruby, "-I", standalone, "-I", lib, "-e", script
      )

      expect(status).to be_success, stderr
    end
  end

  it "does not eagerly load concurrent-ruby when requiring lutaml/model or lutaml/lml" do
    lib = File.expand_path("../../lib", __dir__)
    script = <<~'RUBY'
      require "lutaml/model"
      require "lutaml/lml"
      loaded = $LOADED_FEATURES.select { |f| f.include?("/concurrent") }
      abort("concurrent-ruby loaded eagerly: #{loaded.first(5).join(', ')}") unless loaded.empty?
    RUBY
    _, stderr, status = Open3.capture3(RbConfig.ruby, "-I", lib, "-e", script)

    expect(status).to be_success, stderr
  end

  it "loads lutaml/model with no circular-require warnings under -w" do
    output = `bundle exec ruby -w -e 'require "lutaml/model"' 2>&1`
    circular = output.lines.count { |l| l.include?("circular require considered harmful") }
    expect(circular).to eq(0),
      "Expected no circular-require warnings, got #{circular}:\n#{output}"
  end

  %w[json key_value yaml toml hash_format jsonl yamls xml].each do |format|
    it "loads lutaml/#{format} standalone without circular-require warnings" do
      output = `bundle exec ruby -w -e 'require "lutaml/#{format}"' 2>&1`
      circular = output.lines.count { |l| l.include?("circular require considered harmful") }
      expect(circular).to eq(0),
        "Expected no circular-require warnings loading lutaml/#{format}, got #{circular}:\n#{output}"
    end
  end
end
