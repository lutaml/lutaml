# frozen_string_literal: true

require "spec_helper"
require "open3"
require "rbconfig"

# Every spec file must load where an optional native engine cannot
# (for example the leptris gem installed without libleptris for this
# platform). One top-level require that raises at load time aborts the
# whole run with "error occurred outside of examples" before any
# example runs, so a guard belongs in a before hook that skips.
RSpec.describe "the spec suite" do
  it "loads every spec file without an error outside of examples" do
    stdout, stderr, status = Open3.capture3(
      RbConfig.ruby, "-S", "rspec", "--dry-run", "--format", "progress"
    )

    expect(stdout + stderr).not_to include("error occurred outside of examples")
    expect(stdout + stderr).not_to include("errors occurred outside of examples")
    expect(status).to be_success
  end
end
