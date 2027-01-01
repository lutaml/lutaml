# frozen_string_literal: true

module Lutaml
  module Xml
    # Builder module for XML generation
    module Builder
      autoload :Base, "#{__dir__}/builder/base"
      autoload :RexmlDocumentFormatter,
               "#{__dir__}/builder/rexml_document_formatter"
    end
  end
end
