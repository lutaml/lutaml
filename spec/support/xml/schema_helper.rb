# frozen_string_literal: true

require "net/http"

# The official schemas the compiler specs build from live on
# raw.githubusercontent.com, which now and then answers an HTML error page
# on a shared-runner IP: a live fetch is retried a few times and a body
# that is not a schema is never handed to the compiler (lutaml#1961).
module OfficialSchema
  MAX_ATTEMPTS = 4
  BACKOFF_SECONDS = [1, 3, 9].freeze

  def self.fetch(url)
    attempts = 0
    begin
      attempts += 1
      response = Net::HTTP.get_response(URI(url))
      unless response.is_a?(Net::HTTPSuccess)
        raise "HTTP #{response.code} #{response.message}"
      end

      body = response.body.to_s
      unless schema_body?(body)
        raise "not a schema document (starts with #{body.lstrip[0, 40].inspect})"
      end

      body
    rescue StandardError => e
      raise if attempts >= MAX_ATTEMPTS

      warn "official schema fetch #{url} attempt #{attempts}/#{MAX_ATTEMPTS} failed: " \
           "#{e.class}: #{e.message}"
      sleep BACKOFF_SECONDS[attempts - 1]
      retry
    end
  end

  def self.schema_body?(body)
    body.include?("<xs:schema") || body.include?("<xsd:schema")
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
