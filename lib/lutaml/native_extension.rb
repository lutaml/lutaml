# frozen_string_literal: true

begin
  require_relative "../lutaml_rs/lutaml_rs_native"
rescue LoadError
  major = RbConfig::CONFIG["MAJOR"]
  minor = RbConfig::CONFIG["MINOR"]
  require_relative "../lutaml_rs/#{major}.#{minor}/lutaml_rs_native"
end
