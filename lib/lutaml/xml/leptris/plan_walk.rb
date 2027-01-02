# frozen_string_literal: true

module Lutaml
  module Xml
    module Leptris
      # Public consumer surface for the plan fast path: one engine
      # parse + descriptor walk and direct model hydration, bypassing
      # the wrapper-tree construction that dominates large-document
      # consumer paths. The returned object is the mapped model root;
      # collection attributes remain collections on that model.
      module PlanWalk
        class << self
          # Build the plan, walk the document, and hydrate the mapped
          # root. Returns nil when the model is not plan-compilable.
          def call(model_class, xml, options = {})
            register = Lutaml::Model::Config.default_register
            plan = PlanCompiler.compile(model_class, register)
            return nil unless plan
            # A declared data class (`model DataClass`) is built by the
            # interpretive construction path, not the Serializable-bound
            # hydrator (#1208).
            return nil if plan[:declared_model]

            document = ::Leptris::XML.parse(xml)
            root = document.root
            return nil unless root && root.name == plan[:tree][:name]
            return nil if PlanHydrator.xsi_nil_below_root?(root)

            report = ComplementScanner.scan(document, plan)
            if report.residue?
              ComplementScanner.record_clauses(report.clauses)
              return nil
            end

            instance = PlanHydrator.call(model_class, plan,
                                         plan[:descriptor].walk(root),
                                         node: root,
                                         register: register,
                                         child_complements:
                                           report.child_complements,
                                         declaration_plan_mode:
                                           options.fetch(
                                             :import_declaration_plan, :eager
                                           ))
            unless report.child_complements.empty?
              report.child_complements.each_value do |complement|
                ComplementScanner.record_complement(complement)
              end
              return nil
            end
            ComplementScanner.attach_clean(instance, report.complement)
            # The same document metadata from_xml's fast path records —
            # a PlanWalk-parsed root carries the declaration, doctype and
            # encoding a round trip replays, exactly as a from_xml root
            # does (#1360).
            model_class.record_document_metadata(instance, xml, options)
            instance
          end

          # Build the plan and hydrate the mapped root from an already
          # parsed Leptris document (native document or Moxml wrapper),
          # skipping the XML text parse. Returns nil when the model is
          # not plan-compilable or the document does not match.
          def from_document(model_class, document, options = {})
            register = Lutaml::Model::Config.default_register
            plan = PlanCompiler.compile(model_class, register)
            return nil unless plan
            return nil if plan[:declared_model]

            native = native_document(document)
            return nil unless native

            root = native.root
            return nil unless root && root.name == plan[:tree][:name]
            return nil if PlanHydrator.xsi_nil_below_root?(root)

            report = ComplementScanner.scan(native, plan)
            if report.residue?
              ComplementScanner.record_clauses(report.clauses)
              return nil
            end

            instance = PlanHydrator.call(model_class, plan,
                                         plan[:descriptor].walk(root),
                                         node: root,
                                         register: register,
                                         child_complements:
                                           report.child_complements,
                                         declaration_plan_mode:
                                           options.fetch(
                                             :import_declaration_plan, :eager
                                           ))
            unless report.child_complements.empty?
              report.child_complements.each_value do |complement|
                ComplementScanner.record_complement(complement)
              end
              return nil
            end
            ComplementScanner.attach_clean(instance, report.complement)
            if options[:xml]
              model_class.record_document_metadata(instance, options[:xml],
                                                   options)
            end
            instance
          end

          private

          def native_document(document)
            native = document
            while native.respond_to?(:native) &&
                !native.is_a?(::Leptris::XML::Document)
              next_native = native.native
              break if next_native.equal?(native)

              native = next_native
            end
            native.is_a?(::Leptris::XML::Document) ? native : nil
          end
        end
      end
    end
  end
end
