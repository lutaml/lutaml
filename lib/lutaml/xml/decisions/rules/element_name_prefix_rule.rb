# frozen_string_literal: true

module Lutaml
  module Xml
    module Decisions
      module Rules
        # Priority -1: The element's mapped name spells a prefix
        #
        # An element rule name such as "m:properties" is serialized under that
        # spelling verbatim, so the element's namespace has to be declared
        # under the same prefix (xmlns:m="…"). A default xmlns declaration
        # would leave the prefix unbound (lutaml#1980).
        #
        # Runs before InheritFromParentRule (priority 0): a prefixed name
        # under a parent that declared the same namespace as its default
        # would otherwise inherit the default format and keep the unbound
        # prefix.
        class ElementNamePrefixRule < DecisionRule
          # Priority -1 - above every other rule except none: the name's
          # spelling cannot be overridden and still be well-formed.
          def priority
            -1
          end

          # Applies when the element has a namespace and its name spells a
          # prefix ("m:properties").
          def applies?(context)
            context.has_namespace? && !context.element_name_prefix.nil?
          end

          # Decision: declare the namespace under the prefix the name spells.
          def decide(context)
            Decision.prefix(
              prefix: context.element_name_prefix,
              namespace_class: context.namespace_class,
              reason: "Priority -1: mapped name spells a prefix - declare the namespace under it",
            )
          end
        end
      end
    end
  end
end
