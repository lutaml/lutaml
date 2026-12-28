# frozen_string_literal: true

# The official schemas the "official schemas" compiler contexts build from
# are vendored under spec/fixtures/xml/schema/official (sources in its
# README): the live raw.githubusercontent.com fetch answered HTML error
# pages and HTTP 503 often enough to fail the release gate (lutaml#1961).
module OfficialSchema
  DIR = File.expand_path("../../fixtures/xml/schema/official", __dir__)

  def self.dir(relative)
    File.join(DIR, relative)
  end

  def self.read(relative)
    File.read(File.join(DIR, relative))
  end
end

# Check if XSD support is available (now integrated into lutaml)
begin
  require "lutaml/xml/schema/xsd"
  XSD_AVAILABLE = defined?(Lutaml::Xml::Schema::Xsd) ? true : false
rescue LoadError
  XSD_AVAILABLE = false
end

RSpec.configure do |config|
  config.before(:each, :xsd) do
    skip "XSD support not available" unless XSD_AVAILABLE
  end
end
