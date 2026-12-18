# frozen_string_literal: true

require_relative "lens_laws"

module SotaLensLaws
  # ---- namespaces ----

  class NsA < Lutaml::Xml::W3c::XmlNamespace
    uri "urn:sota:a"
    prefix_default "a"
    element_form_default :qualified
  end

  class NsB < Lutaml::Xml::W3c::XmlNamespace
    uri "urn:sota:b"
    prefix_default "w"
    element_form_default :qualified
  end

  class NsXmi < Lutaml::Xml::W3c::XmlNamespace
    uri "http://www.omg.org/spec/XMI/20131001"
    prefix_default "xmi"
    element_form_default :qualified
  end

  class NsUml < Lutaml::Xml::W3c::XmlNamespace
    uri "http://www.omg.org/spec/UML/20131001"
    prefix_default "uml"
    element_form_default :qualified
  end

  class NsSts < Lutaml::Xml::W3c::XmlNamespace
    uri "urn:iso:std:iso:10218:-1:ed-1:en"
    element_form_default :qualified
  end

  class NsNiso < Lutaml::Xml::W3c::XmlNamespace
    uri "http://www.niso.org/schemas/ali/1.0/"
    element_form_default :qualified
  end

  class NsUnitsml < Lutaml::Xml::W3c::XmlNamespace
    uri "http://unitsml.nist.gov/unitsml-v0.9.19"
    element_form_default :qualified
  end

  class NsMml < Lutaml::Xml::W3c::XmlNamespace
    uri "http://www.w3.org/1998/Math/MathML"
    element_form_default :qualified
  end

  # ---- XML model shapes ----

  class PlainDoc < Lutaml::Model::Serializable
    attribute :id, :string
    attribute :title, :string
    attribute :note, :string
    attribute :tags, :string, collection: true

    xml do
      element "record"
      map_attribute "id", to: :id
      map_element "title", to: :title
      map_element "note", to: :note
      map_element "tag", to: :tags
    end
  end

  class OrderedDoc < Lutaml::Model::Serializable
    attribute :alpha, :string
    attribute :beta, :string
    attribute :items, :string, collection: true

    xml do
      element "container"
      ordered
      map_element "alpha", to: :alpha
      map_element "beta", to: :beta
      map_element "item", to: :items
    end
  end

  class NamespacedDoc < Lutaml::Model::Serializable
    attribute :title, :string
    attribute :note, :string

    xml do
      element "root"
      namespace NsA
      map_element "title", to: :title
      map_element "note", to: :note
    end
  end

  class DualA < Lutaml::Model::Serializable
    attribute :v, :string

    xml do
      element "rPr"
      namespace NsA
      map_element "v", to: :v
    end
  end

  class DualB < Lutaml::Model::Serializable
    attribute :v, :string

    xml do
      element "rPr"
      namespace NsB
      map_element "v", to: :v
    end
  end

  class DualDoc < Lutaml::Model::Serializable
    attribute :math, DualA
    attribute :word, DualB

    xml do
      element "r"
      namespace NsA
      map_element "rPr", to: :math
      map_element "rPr", to: :word
    end
  end

  class MixedDoc < Lutaml::Model::Serializable
    attribute :content, :string, collection: true
    attribute :em, :string, collection: true

    xml do
      element "mixed"
      mixed_content
      map_content to: :content
      map_element "em", to: :em
    end
  end

  class ContentDoc < Lutaml::Model::Serializable
    attribute :text, :string

    xml do
      element "content"
      map_content to: :text
    end
  end

  class WildcardDoc < Lutaml::Model::Serializable
    attribute :label, :string
    attribute :others, :string, collection: true

    xml do
      element "wild"
      map_element "label", to: :label
      map_any_element to: :others
    end
  end

  class WhenComponent < Lutaml::Model::Serializable
    attribute :text, :string

    xml do
      element "component"
      map_element "text", to: :text
    end
  end

  class WhenDoc < Lutaml::Model::Serializable
    attribute :guidance, WhenComponent, collection: true
    attribute :purpose, WhenComponent, collection: true

    xml do
      element "requirement"
      map_element "component", to: :guidance,
                               when_attribute: { "type" => "guidance" }
      map_element "component", to: :purpose,
                               when_attribute: { "type" => "purpose" }
    end
  end

  class RefItem < Lutaml::Model::Serializable
    attribute :v, :string

    xml do
      element "ref"
      map_content to: :v
    end
  end

  class ToleranceDoc < Lutaml::Model::Serializable
    attribute :ref, RefItem, singular_tolerance: :first
    attribute :name, :string

    xml do
      element "tolerance"
      map_element "name", to: :name
      map_element "ref", to: :ref
    end
  end

  class RawDoc < Lutaml::Model::Serializable
    attribute :name, :string
    attribute :foreign, :string

    xml do
      element "raw"
      map_element "name", to: :name
      map_element "foreign-residue", to: :foreign, raw: :element
    end
  end

  class PiDoc < Lutaml::Model::Serializable
    attribute :name, :string
    attribute :rfc, :hash

    xml do
      element "pi-doc"
      map_element "name", to: :name
      map_processing_instruction "rfc", to: :rfc
    end
  end

  class StatesDoc < Lutaml::Model::Serializable
    attribute :blank, :string
    attribute :nilled, :string
    attribute :omitted, :string

    xml do
      element "states"
      map_element "blank", to: :blank,
                           render_empty: :as_blank, render_nil: false
      map_element "nilled", to: :nilled, render_nil: :as_nil
      map_element "omitted", to: :omitted
    end
  end

  class DeepLeaf < Lutaml::Model::Serializable
    attribute :text, :string

    xml do
      element "leaf"
      map_element "text", to: :text
    end
  end

  class DeepN4 < Lutaml::Model::Serializable
    attribute :child, DeepLeaf

    xml do
      element "n4"
      map_element "leaf", to: :child
    end
  end

  class DeepN3 < Lutaml::Model::Serializable
    attribute :child, DeepN4

    xml do
      element "n3"
      map_element "n4", to: :child
    end
  end

  class DeepN2 < Lutaml::Model::Serializable
    attribute :child, DeepN3

    xml do
      element "n2"
      map_element "n3", to: :child
    end
  end

  class DeepRoot < Lutaml::Model::Serializable
    attribute :child, DeepN2

    xml do
      element "deep"
      map_element "n2", to: :child
    end
  end

  # ---- KV model shapes ----

  class KvFullChild < Lutaml::Model::Serializable
    attribute :label, :string
    attribute :count, :integer

    key_value do
      map "label", to: :label, render_nil: true, render_empty: true
      map "count", to: :count, render_nil: true, render_empty: true
    end
  end

  class KvFullDoc < Lutaml::Model::Serializable
    attribute :name, :string
    attribute :age, :integer
    attribute :tags, :string, collection: true
    attribute :child, KvFullChild
    attribute :note, :string

    key_value do
      map "name", to: :name, render_nil: true, render_empty: true
      map "age", to: :age, render_nil: true, render_empty: true
      map "tags", to: :tags, render_nil: true, render_empty: true
      map "child", to: :child, render_nil: true, render_empty: true
      map "note", to: :note, render_nil: true, render_empty: true
    end
  end

  class KvDefaultChild < Lutaml::Model::Serializable
    attribute :label, :string
    attribute :count, :integer

    key_value do
      map "label", to: :label
      map "count", to: :count
    end
  end

  class KvDefaultDoc < Lutaml::Model::Serializable
    attribute :name, :string
    attribute :age, :integer
    attribute :tags, :string, collection: true
    attribute :child, KvDefaultChild
    attribute :note, :string

    key_value do
      map "name", to: :name
      map "age", to: :age
      map "tags", to: :tags
      map "child", to: :child
      map "note", to: :note
    end
  end

  # ---- corpus models ----

  class XmiDocumentation < Lutaml::Model::Serializable
    attribute :exporter, :string

    xml do
      element "Documentation"
      namespace NsXmi
      map_attribute "exporter", to: :exporter
    end
  end

  class XmiPackagedElement < Lutaml::Model::Serializable
    attribute :name, :string

    xml do
      element "packagedElement"
      namespace NsUml
      map_attribute "name", to: :name
    end
  end

  class XmiModel < Lutaml::Model::Serializable
    attribute :name, :string
    attribute :elements, XmiPackagedElement, collection: true

    xml do
      element "Model"
      namespace NsUml
      map_attribute "name", to: :name
      map_element "packagedElement", to: :elements
    end
  end

  class XmiRoot < Lutaml::Model::Serializable
    attribute :documentation, XmiDocumentation
    attribute :model, XmiModel

    xml do
      element "XMI"
      namespace NsXmi
      map_element "Documentation", to: :documentation
      map_element "Model", to: :model
    end
  end

  class StsFront < Lutaml::Model::Serializable
    attribute :title, :string

    xml do
      element "front"
      namespace NsSts
      map_element "title", to: :title
    end
  end

  class StsBody < Lutaml::Model::Serializable
    attribute :p, :string

    xml do
      element "body"
      namespace NsSts
      map_element "p", to: :p
    end
  end

  class StsRoot < Lutaml::Model::Serializable
    attribute :front, StsFront
    attribute :body, StsBody

    xml do
      element "standard"
      namespace NsSts
      map_element "front", to: :front
      map_element "body", to: :body
    end
  end

  class NisoFront < Lutaml::Model::Serializable
    attribute :title, :string

    xml do
      element "front"
      namespace NsNiso
      map_element "title", to: :title
    end
  end

  class NisoBody < Lutaml::Model::Serializable
    attribute :p, :string

    xml do
      element "body"
      namespace NsNiso
      map_element "p", to: :p
    end
  end

  class NisoRoot < Lutaml::Model::Serializable
    attribute :front, NisoFront
    attribute :body, NisoBody

    xml do
      element "article"
      namespace NsNiso
      map_element "front", to: :front
      map_element "body", to: :body
    end
  end

  class UnitsmlUnit < Lutaml::Model::Serializable
    attribute :name, :string
    attribute :symbol, :string

    xml do
      element "unit"
      namespace NsUnitsml
      map_element "name", to: :name
      map_element "symbol", to: :symbol
    end
  end

  class UnitsmlRoot < Lutaml::Model::Serializable
    attribute :unit, UnitsmlUnit

    xml do
      element "unitsml"
      namespace NsUnitsml
      map_element "unit", to: :unit
    end
  end

  class MmlMrow < Lutaml::Model::Serializable
    attribute :mi, :string, collection: true
    attribute :mo, :string, collection: true
    attribute :mn, :string, collection: true

    xml do
      element "mrow"
      namespace NsMml
      map_element "mi", to: :mi
      map_element "mo", to: :mo
      map_element "mn", to: :mn
    end
  end

  class MmlRoot < Lutaml::Model::Serializable
    attribute :mrow, MmlMrow

    xml do
      element "math"
      namespace NsMml
      map_element "mrow", to: :mrow
    end
  end

  # ---- document builders ----

  module ShapeBuilders
    module_function

    RESIDUE_COMMENT_OUTER = "<!--sota-outer-comment-->"
    RESIDUE_COMMENT_INSIDE = "<!--sota-inside-comment-->"
    RESIDUE_PI_OUTER = "<?sota-residue"
    RESIDUE_UNKNOWN = "sota-unknown"
    RESIDUE_MIXED_TEXT = "SOTA-MIXED-TEXT"

    def doc(xml, features, edit_value, residue_tokens: [], metadata: {})
      GeneratedDoc.new(
        xml: xml,
        features: features,
        residue_tokens: residue_tokens,
        metadata: { edit_value: edit_value }.merge(metadata),
      )
    end

    def xml_doc(features, edit_value, residue_tokens: [], metadata: {})
      proc do |xml|
        doc(xml, features, edit_value,
            residue_tokens: residue_tokens, metadata: metadata)
      end
    end

    def with_generic_residues(base, edit_value, include: nil)
      features = include || %i[
        comment_outer pi_outer comment_inside unknown_inside mixed_text
      ]
      docs = []
      if features.include?(:comment_outer)
        docs << doc(
          XmlBuild.inject_outer_comment(base, "sota-outer-comment"),
          [:comment_outer], edit_value,
          residue_tokens: [RESIDUE_COMMENT_OUTER],
          metadata: { label: "comment_outer" }
        )
      end
      if features.include?(:pi_outer)
        docs << doc(
          XmlBuild.inject_outer_pi(base, "sota-residue", "data"),
          [:pi_outer], edit_value,
          residue_tokens: [RESIDUE_PI_OUTER],
          metadata: { label: "pi_outer" }
        )
      end
      if features.include?(:comment_inside)
        docs << doc(
          XmlBuild.inject_inside_comment(base, "sota-inside-comment"),
          [:comment_inside], edit_value,
          residue_tokens: [RESIDUE_COMMENT_INSIDE],
          metadata: { label: "comment_inside" }
        )
      end
      if features.include?(:unknown_inside)
        docs << doc(
          XmlBuild.inject_inside_element(base, "sota-unknown", "residue"),
          [:unknown_inside], edit_value,
          residue_tokens: [RESIDUE_UNKNOWN],
          metadata: { label: "unknown_inside" }
        )
      end
      if features.include?(:mixed_text)
        docs << doc(
          XmlBuild.inject_inside_text(base, RESIDUE_MIXED_TEXT),
          [:mixed_text], edit_value,
          residue_tokens: [RESIDUE_MIXED_TEXT],
          metadata: { label: "mixed_text" }
        )
      end
      docs
    end

    # ---- plain unordered ----

    def plain_documents(gen)
      id = Seeded.token(gen, "id")
      title = Seeded.text_or_token(gen, "title")
      note = Seeded.token(gen, "note")
      tags = Array.new(gen.range(1, 2)) { Seeded.token(gen, "tag") }
      edit_value = Seeded.token(gen, "edit")

      base = plain_xml(id, title, note, tags)
      docs = [
        doc(base, [:clean], edit_value, metadata: { label: "clean" }),
      ]

      omitted = XmlBuild.build do
        element("record", { "id" => id }) do
          element("note") { text(note) }
          tags.each { |tag| element("tag") { text(tag) } }
        end
      end.to_xml
      docs << doc(omitted, [:omitted], edit_value, metadata: { label: "omitted" })

      reversed = XmlBuild.build do
        element("record", { "id" => id }) do
          tags.reverse.each { |tag| element("tag") { text(tag) } }
          element("note") { text(note) }
          element("title") { text(title) }
        end
      end.to_xml
      docs << doc(reversed, [:reordered], edit_value,
                  metadata: { label: "reordered" })

      cdata = XmlBuild.build do
        element("record", { "id" => id }) do
          element("title") { cdata("a<b") }
          element("note") { text(note) }
          tags.each { |tag| element("tag") { text(tag) } }
        end
      end.to_xml
      docs << doc(cdata, [:cdata], edit_value, metadata: { label: "cdata" })

      empty_scalar = XmlBuild.build do
        element("record", { "id" => id }) do
          element("title")
          element("note") { text(note) }
          tags.each { |tag| element("tag") { text(tag) } }
        end
      end.to_xml
      docs << doc(empty_scalar, [:empty_scalar], edit_value,
                  metadata: { label: "empty_scalar", empty_attr: :title,
                              empty_token: "<title" })

      docs.concat(
        with_generic_residues(base, edit_value, include: %i[
                                comment_outer pi_outer comment_inside unknown_inside mixed_text
                              ]),
      )
      docs
    end

    def plain_xml(id, title, note, tags)
      XmlBuild.build do
        element("record", { "id" => id }) do
          element("title") { text(title) }
          element("note") { text(note) }
          tags.each { |tag| element("tag") { text(tag) } }
        end
      end.to_xml
    end

    # ---- ordered ----

    def ordered_documents(gen)
      alpha = Seeded.text_or_token(gen, "alpha")
      beta = Seeded.token(gen, "beta")
      items = Array.new(gen.range(1, 2)) { Seeded.token(gen, "item") }
      edit_value = Seeded.token(gen, "edit")

      base = XmlBuild.build do
        element("container") do
          element("beta") { text(beta) }
          items.each { |item| element("item") { text(item) } }
          element("alpha") { text(alpha) }
        end
      end.to_xml
      docs = [
        doc(base, [:clean], edit_value, metadata: { label: "clean" }),
      ]

      omitted = XmlBuild.build do
        element("container") { element("alpha") { text(alpha) } }
      end.to_xml
      docs << doc(omitted, [:omitted], edit_value, metadata: { label: "omitted" })

      empty_scalar = XmlBuild.build do
        element("container") do
          element("alpha") { text(alpha) }
          element("beta")
        end
      end.to_xml
      docs << doc(empty_scalar, [:empty_scalar], edit_value,
                  metadata: { label: "empty_scalar", empty_attr: :beta,
                              empty_token: "<beta" })

      docs.concat(
        with_generic_residues(base, edit_value, include: %i[
                                comment_outer pi_outer comment_inside unknown_inside mixed_text
                              ]),
      )
      docs
    end

    # ---- namespaced ----

    def namespaced_documents(gen)
      title = Seeded.text_or_token(gen, "title")
      note = Seeded.token(gen, "note")
      edit_value = Seeded.token(gen, "edit")

      default = XmlBuild.build do
        element("root", { "xmlns" => NsA.uri }) do
          element("title") { text(title) }
          element("note") { text(note) }
        end
      end.to_xml
      prefixed = XmlBuild.build do
        element("a:root", { "xmlns:a" => NsA.uri }) do
          element("a:title") { text(title) }
          element("a:note") { text(note) }
        end
      end.to_xml
      arbitrary = XmlBuild.build do
        element("z:root", { "xmlns:z" => NsA.uri }) do
          element("z:title") { text(title) }
          element("z:note") { text(note) }
        end
      end.to_xml
      mixed = XmlBuild.build do
        element("root", { "xmlns" => NsA.uri, "xmlns:p" => NsA.uri }) do
          element("title") { text(title) }
          element("p:note") { text(note) }
        end
      end.to_xml

      docs = [
        doc(default, %i[ns_default clean], edit_value,
            metadata: { label: "default_ns" }),
        doc(prefixed, %i[ns_prefixed clean], edit_value,
            metadata: { label: "prefixed_ns" }),
        doc(arbitrary, [:ns_arbitrary], edit_value,
            metadata: { label: "arbitrary_prefix" }),
        doc(mixed, [:ns_mixed_form], edit_value,
            metadata: { label: "mixed_ns_form" }),
      ]
      docs.concat(
        with_generic_residues(default, edit_value, include: %i[
                                comment_outer pi_outer comment_inside unknown_inside mixed_text
                              ]),
      )
      docs
    end

    # ---- dual namespace ----

    def dual_documents(gen)
      a = Seeded.token(gen, "math")
      b = Seeded.token(gen, "word")
      edit_value = Seeded.token(gen, "edit")

      base = XmlBuild.build do
        element(
          "a:r",
          { "xmlns:a" => NsA.uri, "xmlns:w" => NsB.uri },
        ) do
          element("a:rPr") { element("a:v") { text(a) } }
          element("w:rPr") { element("w:v") { text(b) } }
        end
      end.to_xml
      docs = [
        doc(base, [:dual_ns], edit_value, metadata: { label: "dual_ns" }),
      ]
      docs.concat(
        with_generic_residues(base, edit_value, include: %i[
                                comment_outer pi_outer comment_inside unknown_inside mixed_text
                              ]),
      )
      docs
    end

    # ---- mixed content ----

    def mixed_documents(gen)
      text_one = Seeded.token(gen, "before")
      text_two = Seeded.token(gen, "after")
      em_one = Seeded.token(gen, "em")
      edit_value = Seeded.token(gen, "edit")

      base = XmlBuild.build do
        element("mixed") do
          text(text_one)
          element("em") { text(em_one) }
          text(text_two)
        end
      end.to_xml
      docs = [
        doc(base, [:clean], edit_value, metadata: { label: "clean" }),
      ]
      cdata = XmlBuild.build do
        element("mixed") do
          element("em") { cdata("a<b") }
        end
      end.to_xml
      docs << doc(cdata, [:cdata], edit_value, metadata: { label: "cdata" })
      docs.concat(
        with_generic_residues(base, edit_value, include: %i[
                                comment_outer pi_outer comment_inside unknown_inside
                              ]),
      )
      docs
    end

    # ---- content ----

    def content_documents(gen)
      text_value = Seeded.text_or_token(gen, "content")
      edit_value = Seeded.token(gen, "edit")

      base = XmlBuild.build do
        element("content") { text(text_value) }
      end.to_xml
      docs = [
        doc(base, [:clean], edit_value, metadata: { label: "clean" }),
      ]
      cdata = XmlBuild.build do
        element("content") { cdata("a<b") }
      end.to_xml
      docs << doc(cdata, [:cdata], edit_value, metadata: { label: "cdata" })
      docs.concat(
        with_generic_residues(base, edit_value, include: %i[
                                comment_outer pi_outer comment_inside unknown_inside
                              ]),
      )
      docs
    end

    # ---- wildcard ----

    def wildcard_documents(gen)
      label = Seeded.token(gen, "label")
      edit_value = Seeded.token(gen, "edit")

      base = XmlBuild.build do
        element("wild") { element("label") { text(label) } }
      end.to_xml
      docs = [
        doc(base, [:clean], edit_value, metadata: { label: "clean" }),
      ]

      capture = XmlBuild.build do
        element("wild") do
          element("label") { text(label) }
          element("sota-wild-residue") { text("first-residue") }
          element("sota-wild-extra") { text("second-residue") }
        end
      end.to_xml
      docs << doc(capture, [:wildcard_capture], edit_value,
                  residue_tokens: ["sota-wild-residue", "sota-wild-extra"],
                  metadata: { label: "wildcard_capture",
                              wildcard_attr: :others })

      docs.concat(
        with_generic_residues(base, edit_value, include: %i[
                                comment_outer pi_outer comment_inside mixed_text
                              ]),
      )
      docs
    end

    # ---- when_attribute ----

    def when_documents(gen)
      g1 = Seeded.token(gen, "g")
      p1 = Seeded.token(gen, "p")
      edit_value = Seeded.token(gen, "edit")

      base = XmlBuild.build do
        element("requirement") do
          element("component", { "type" => "guidance" }) do
            element("text") { text(g1) }
          end
          element("component", { "type" => "purpose" }) do
            element("text") { text(p1) }
          end
        end
      end.to_xml
      docs = [
        doc(base, [:clean], edit_value, metadata: { label: "clean" }),
      ]

      interleaved = XmlBuild.build do
        element("requirement") do
          element("component", { "type" => "purpose" }) do
            element("text") { text(p1) }
          end
          element("component", { "type" => "guidance" }) do
            element("text") { text(g1) }
          end
        end
      end.to_xml
      docs << doc(interleaved, [:interleaved], edit_value,
                  metadata: { label: "interleaved" })

      unmatched = XmlBuild.build do
        element("requirement") do
          element("component", { "type" => "guidance" }) do
            element("text") { text(g1) }
          end
          element("component", { "type" => "unmatched-type" }) do
            element("text") { text("SOTA-UNMATCHED") }
          end
        end
      end.to_xml
      docs << doc(unmatched, [:when_unmatched], edit_value,
                  residue_tokens: ["SOTA-UNMATCHED"],
                  metadata: { label: "unmatched",
                              unmatched_token: "SOTA-UNMATCHED" })

      docs.concat(
        with_generic_residues(base, edit_value, include: %i[
                                comment_outer pi_outer comment_inside unknown_inside mixed_text
                              ]),
      )
      docs
    end

    # ---- singular_tolerance ----

    def tolerance_documents(gen)
      name = Seeded.token(gen, "name")
      first_ref = Seeded.token(gen, "ref")
      second_ref = Seeded.token(gen, "overflow")
      edit_value = Seeded.token(gen, "edit")

      base = XmlBuild.build do
        element("tolerance") do
          element("name") { text(name) }
          element("ref") { text(first_ref) }
        end
      end.to_xml
      docs = [
        doc(base, [:clean], edit_value, metadata: { label: "clean" }),
      ]

      duplicate = XmlBuild.build do
        element("tolerance") do
          element("name") { text(name) }
          element("ref") { text(first_ref) }
          element("ref") { text(second_ref) }
        end
      end.to_xml
      docs << doc(duplicate, [:singular_duplicate], edit_value,
                  residue_tokens: [second_ref],
                  metadata: { label: "duplicate", first_value: first_ref,
                              duplicate_value: second_ref })

      docs.concat(
        with_generic_residues(base, edit_value, include: %i[
                                comment_outer pi_outer comment_inside unknown_inside mixed_text
                              ]),
      )
      docs
    end

    # ---- raw element ----

    def raw_documents(gen)
      name = Seeded.token(gen, "name")
      inner = Seeded.token(gen, "raw")
      edit_value = Seeded.token(gen, "edit")

      base = XmlBuild.build do
        element("raw") { element("name") { text(name) } }
      end.to_xml
      XmlBuild.build do
        element(
          "foreign-residue",
          { "xmlns" => "urn:sota:foreign", "kind" => "opaque" },
        ) do
          element("inner") { text(inner) }
        end
      end.to_xml
      complete = XmlBuild.build do
        element("raw") do
          element("name") { text(name) }
          element(
            "foreign-residue",
            { "xmlns" => "urn:sota:foreign", "kind" => "opaque" },
          ) do
            element("inner") { text(inner) }
          end
        end
      end.to_xml
      docs = [
        doc(base, [:clean], edit_value, metadata: { label: "clean" }),
        doc(complete, [:raw_foreign], edit_value,
            residue_tokens: ["foreign-residue"],
            metadata: { label: "raw_foreign" }),
      ]
      empty_foreign = XmlBuild.build do
        element("raw") do
          element("name") { text(name) }
          element("foreign-residue")
        end
      end.to_xml
      docs << doc(empty_foreign, [:raw_empty], edit_value,
                  residue_tokens: ["foreign-residue"],
                  metadata: { label: "raw_empty" })
      docs.concat(
        with_generic_residues(base, edit_value, include: %i[
                                comment_outer pi_outer comment_inside unknown_inside mixed_text
                              ]),
      )
      docs
    end

    # ---- processing instructions ----

    def pi_documents(gen)
      name = Seeded.token(gen, "name")
      pi_value = Seeded.token(gen, "pi")
      edit_value = Seeded.token(gen, "edit")

      base = XmlBuild.build do
        element("pi-doc") { element("name") { text(name) } }
      end.to_xml
      docs = [
        doc(base, [:clean], edit_value, metadata: { label: "clean" }),
      ]

      top_pi = XmlBuild.build do
        processing_instruction("rfc", %(strict="#{pi_value}"))
        element("pi-doc") { element("name") { text(name) } }
      end.to_xml
      docs << doc(top_pi, [:pi_top], edit_value,
                  residue_tokens: ["<?rfc"],
                  metadata: { label: "pi_top" })

      inside_pi = XmlBuild.build do
        element("pi-doc") do
          element("name") { text(name) }
          processing_instruction("rfc", %(compact="#{pi_value}"))
        end
      end.to_xml
      docs << doc(inside_pi, [:pi_inside], edit_value,
                  residue_tokens: ["<?rfc"],
                  metadata: { label: "pi_inside" })

      docs.concat(
        with_generic_residues(base, edit_value, include: %i[
                                comment_outer comment_inside unknown_inside mixed_text
                              ]),
      )
      docs
    end

    # ---- empty-vs-nil-vs-omitted states ----

    def states_documents(gen)
      value = Seeded.token(gen, "value")
      edit_value = Seeded.token(gen, "edit")

      canonical = states_xml do |builder|
        builder.element("blank")
        builder.element("nilled", { "xsi:nil" => "true" })
      end
      docs = [
        doc(canonical, [:states_canonical], edit_value,
            metadata: { label: "canonical" }),
      ]

      omitted_nilled = XmlBuild.build do
        element("states") do
          element("blank")
          element("omitted") { text(value) }
        end
      end.to_xml
      docs << doc(omitted_nilled, [:states_omitted_nilled], edit_value,
                  metadata: { label: "omitted_nilled",
                              materialized_tokens: ["nilled", "xsi:nil"] })

      just_omitted = XmlBuild.build do
        element("states") { element("omitted") { text(value) } }
      end.to_xml
      docs << doc(just_omitted, [:states_omitted_nilled], edit_value,
                  metadata: { label: "just_omitted",
                              materialized_tokens: ["nilled", "xsi:nil"] })

      empty_plain = states_xml do |builder|
        builder.element("blank")
        builder.element("nilled", { "xsi:nil" => "true" })
        builder.element("omitted")
      end
      docs << doc(empty_plain, [:states_empty_plain], edit_value,
                  metadata: { label: "empty_plain", empty_attr: :omitted,
                              empty_token: "<omitted" })

      nil_blank = states_xml do |builder|
        builder.element("blank", { "xsi:nil" => "true" })
        builder.element("nilled", { "xsi:nil" => "true" })
      end
      docs << doc(nil_blank, [:states_nil_blank], edit_value,
                  metadata: { label: "nil_blank", nil_attr: :blank,
                              nil_token: "<blank", mark_attr: :blank })

      docs.concat(
        with_generic_residues(canonical, edit_value, include: %i[
                                comment_outer pi_outer comment_inside unknown_inside mixed_text
                              ]),
      )
      docs
    end

    # Moxml's builder yields the builder as self; build the states document
    # with the xsi declaration on the root.
    def states_xml(&block)
      XmlBuild.build do
        element(
          "states",
          { "xmlns:xsi" => SotaLensLaws::XSI_NAMESPACE },
        ) do
          yield(self)
        end
      end.to_xml
    end

    # ---- deep nesting ----

    def deep_documents(gen)
      text_value = Seeded.token(gen, "deep")
      edit_value = Seeded.token(gen, "edit")

      base = XmlBuild.build do
        element("deep") do
          element("n2") do
            element("n3") do
              element("n4") do
                element("leaf") { element("text") { text(text_value) } }
              end
            end
          end
        end
      end.to_xml
      docs = [
        doc(base, [:clean], edit_value, metadata: { label: "clean" }),
      ]
      docs.concat(
        with_generic_residues(base, edit_value, include: %i[
                                comment_outer pi_outer comment_inside unknown_inside mixed_text
                              ]),
      )
      docs
    end

    # ---- corpora ----

    def xmi_documents(gen)
      exporter = Seeded.token(gen, "exporter")
      model_name = Seeded.token(gen, "model")
      class_name = Seeded.token(gen, "class")
      edit_value = Seeded.token(gen, "edit")

      base = XmlBuild.build do
        element(
          "xmi:XMI",
          { "xmlns:xmi" => NsXmi.uri, "xmlns:uml" => NsUml.uri },
        ) do
          element("xmi:Documentation", { "exporter" => exporter })
          element("uml:Model", { "name" => model_name }) do
            element("uml:packagedElement", { "name" => class_name })
          end
        end
      end.to_xml
      docs = [doc(base, [:corpus_clean], edit_value,
                  metadata: { label: "xmi" })]
      docs.concat(
        with_generic_residues(base, edit_value, include: %i[
                                comment_outer pi_outer comment_inside unknown_inside
                              ]),
      )
      docs
    end

    def sts_documents(gen)
      title = Seeded.token(gen, "title")
      para = Seeded.token(gen, "para")
      edit_value = Seeded.token(gen, "edit")

      base = XmlBuild.build do
        element("standard", { "xmlns" => NsSts.uri }) do
          element("front") { element("title") { text(title) } }
          element("body") { element("p") { text(para) } }
        end
      end.to_xml
      docs = [doc(base, [:corpus_clean], edit_value,
                  metadata: { label: "sts" })]
      docs.concat(
        with_generic_residues(base, edit_value, include: %i[
                                comment_outer pi_outer comment_inside unknown_inside
                              ]),
      )
      docs
    end

    def niso_documents(gen)
      title = Seeded.token(gen, "title")
      para = Seeded.token(gen, "para")
      edit_value = Seeded.token(gen, "edit")

      base = XmlBuild.build do
        element("article", { "xmlns" => NsNiso.uri }) do
          element("front") { element("title") { text(title) } }
          element("body") { element("p") { text(para) } }
        end
      end.to_xml
      docs = [doc(base, [:corpus_clean], edit_value,
                  metadata: { label: "niso" })]
      docs.concat(
        with_generic_residues(base, edit_value, include: %i[
                                comment_outer pi_outer comment_inside unknown_inside
                              ]),
      )
      docs
    end

    def unitsml_documents(gen)
      name = Seeded.token(gen, "name")
      symbol = Seeded.token(gen, "symbol")
      edit_value = Seeded.token(gen, "edit")

      base = XmlBuild.build do
        element("unitsml", { "xmlns" => NsUnitsml.uri }) do
          element("unit") do
            element("name") { text(name) }
            element("symbol") { text(symbol) }
          end
        end
      end.to_xml
      docs = [doc(base, [:corpus_clean], edit_value,
                  metadata: { label: "unitsml" })]
      docs.concat(
        with_generic_residues(base, edit_value, include: %i[
                                comment_outer pi_outer comment_inside unknown_inside
                              ]),
      )
      docs
    end

    def mml_documents(gen)
      mi = Seeded.token(gen, "mi")
      mo = Seeded.pick(gen, ["+", "-", "*"])
      mn = Seeded.pick(gen, %w[1 2 3 7])
      edit_value = Seeded.token(gen, "edit")

      base = XmlBuild.build do
        element("math", { "xmlns" => NsMml.uri }) do
          element("mrow") do
            element("mi") { text(mi) }
            element("mo") { text(mo) }
            element("mn") { text(mn) }
          end
        end
      end.to_xml
      docs = [doc(base, [:corpus_clean], edit_value,
                  metadata: { label: "mml" })]
      docs.concat(
        with_generic_residues(base, edit_value, include: %i[
                                comment_outer pi_outer comment_inside unknown_inside
                              ]),
      )
      docs
    end

    # ---- KV documents ----

    def kv_full_documents(gen)
      name = Seeded.token(gen, "name")
      age = gen.range(1, 90)
      tags = Array.new(gen.range(1, 2)) { Seeded.token(gen, "tag") }
      label = Seeded.token(gen, "label")
      count = gen.range(1, 20)
      note = Seeded.token(gen, "note")
      edit_value = Seeded.token(gen, "edit")
      extra_key = "sotaUnmodeled#{gen.range(1, 9)}"

      full = {
        "name" => name, "age" => age, "tags" => tags,
        "child" => { "label" => label, "count" => count },
        "note" => note
      }
      [
        kv_doc(full, [:clean], edit_value, label: "clean"),
        kv_doc(
          {
            "name" => nil, "age" => nil, "tags" => nil,
            "child" => nil, "note" => nil
          },
          [:values_null], edit_value, label: "nulls"
        ),
        kv_doc(
          {
            "name" => "",
            "age" => nil,
            "tags" => [],
            "child" => { "label" => "", "count" => nil },
            "note" => nil,
          },
          [:empty_values], edit_value, label: "empty_values"
        ),
        kv_doc(
          {},
          [:omitted_keys], edit_value,
          label: "omitted_keys",
          metadata: { materialized_keys: %w[name age tags child note] }
        ),
        kv_doc(
          full.merge(extra_key => "extra-value"),
          [:unmodeled_key], edit_value,
          residue_tokens: [extra_key],
          label: "unmodeled_key",
          metadata: { extra_key: extra_key }
        ),
      ]
      
    end

    def kv_default_documents(gen)
      name = Seeded.token(gen, "name")
      age = gen.range(1, 90)
      tags = Array.new(gen.range(1, 2)) { Seeded.token(gen, "tag") }
      label = Seeded.token(gen, "label")
      count = gen.range(1, 20)
      note = Seeded.token(gen, "note")
      edit_value = Seeded.token(gen, "edit")
      extra_key = "sotaUnmodeled#{gen.range(1, 9)}"

      full = {
        "name" => name, "age" => age, "tags" => tags,
        "child" => { "label" => label, "count" => count },
        "note" => note
      }
      [
        kv_doc(full, [:clean], edit_value, label: "clean"),
        kv_doc(
          {
            "name" => nil, "age" => nil, "tags" => nil,
            "child" => nil, "note" => nil
          },
          [:kv_null], edit_value,
          label: "nulls",
          metadata: { null_keys: %w[name age tags child note] }
        ),
        kv_doc(
          { "name" => "", "tags" => [] },
          [:kv_empty], edit_value,
          label: "empty_string",
          metadata: { empty_keys: %w[name tags],
                      empty_attrs: %i[name tags] }
        ),
        kv_doc(
          { "child" => { "label" => nil, "count" => nil } },
          [:kv_empty], edit_value,
          label: "empty_child",
          metadata: { empty_keys: %w[child], empty_attrs: %i[child] }
        ),
        kv_doc(
          full.merge(extra_key => "extra-value"),
          [:unmodeled_key], edit_value,
          residue_tokens: [extra_key],
          label: "unmodeled_key",
          metadata: { extra_key: extra_key }
        ),
      ]
      
    end

    def kv_doc(structure, features, edit_value, label:,
               residue_tokens: [], metadata: {})
      GeneratedDoc.new(
        xml: nil,
        features: features,
        residue_tokens: residue_tokens,
        metadata: {
          structure: structure,
          edit_value: edit_value,
          label: label,
        }.merge(metadata),
      )
    end

    # ---- model sample builders ----

    def plain_sample(gen)
      PlainDoc.new(
        id: Seeded.token(gen, "id"),
        title: Seeded.text_or_token(gen, "title"),
        note: Seeded.token(gen, "note"),
        tags: Array.new(gen.range(1, 2)) { Seeded.token(gen, "tag") },
      )
    end

    def ordered_sample(gen)
      OrderedDoc.new(
        alpha: Seeded.text_or_token(gen, "alpha"),
        beta: Seeded.token(gen, "beta"),
        items: Array.new(gen.range(1, 2)) { Seeded.token(gen, "item") },
      )
    end

    def namespaced_sample(gen)
      NamespacedDoc.new(
        title: Seeded.text_or_token(gen, "title"),
        note: Seeded.token(gen, "note"),
      )
    end

    def dual_sample(gen)
      DualDoc.new(
        math: DualA.new(v: Seeded.token(gen, "math")),
        word: DualB.new(v: Seeded.token(gen, "word")),
      )
    end

    def mixed_sample(gen)
      MixedDoc.new(
        content: [Seeded.token(gen, "before"), Seeded.token(gen, "after")],
        em: Array.new(gen.range(1, 2)) { Seeded.token(gen, "em") },
      )
    end

    def content_sample(gen)
      ContentDoc.new(text: Seeded.text_or_token(gen, "content"))
    end

    def wildcard_sample(gen)
      WildcardDoc.new(
        label: Seeded.token(gen, "label"),
        others: Array.new(gen.range(1, 2)) { Seeded.token(gen, "other") },
      )
    end

    def when_sample(gen)
      WhenDoc.new(
        guidance: [WhenComponent.new(text: Seeded.token(gen, "g"))],
        purpose: [WhenComponent.new(text: Seeded.token(gen, "p"))],
      )
    end

    def tolerance_sample(gen)
      ToleranceDoc.new(
        name: Seeded.token(gen, "name"),
        ref: RefItem.new(v: Seeded.token(gen, "ref")),
      )
    end

    def raw_sample(gen)
      foreign = XmlBuild.build do
        element("foreign-residue") do
          element("inner") { text(Seeded.token(gen, "raw")) }
        end
      end.to_xml
      RawDoc.new(name: Seeded.token(gen, "name"), foreign: foreign)
    end

    def pi_sample(gen)
      PiDoc.new(
        name: Seeded.token(gen, "name"),
        rfc: { "strict" => Seeded.token(gen, "yes") },
      )
    end

    def states_sample(gen)
      StatesDoc.new(
        blank: "",
        nilled: nil,
        omitted: Seeded.token(gen, "value"),
      )
    end

    def deep_sample(gen)
      leaf = DeepLeaf.new(text: Seeded.token(gen, "deep"))
      DeepRoot.new(child: DeepN2.new(child: DeepN3.new(
        child: DeepN4.new(child: leaf),
      )))
    end

    def xmi_sample(gen)
      XmiRoot.new(
        documentation: XmiDocumentation.new(
          exporter: Seeded.token(gen, "exporter"),
        ),
        model: XmiModel.new(
          name: Seeded.token(gen, "model"),
          elements: [
            XmiPackagedElement.new(name: Seeded.token(gen, "class")),
          ],
        ),
      )
    end

    def sts_sample(gen)
      StsRoot.new(
        front: StsFront.new(title: Seeded.token(gen, "title")),
        body: StsBody.new(p: Seeded.token(gen, "para")),
      )
    end

    def niso_sample(gen)
      NisoRoot.new(
        front: NisoFront.new(title: Seeded.token(gen, "title")),
        body: NisoBody.new(p: Seeded.token(gen, "para")),
      )
    end

    def unitsml_sample(gen)
      UnitsmlRoot.new(
        unit: UnitsmlUnit.new(
          name: Seeded.token(gen, "name"),
          symbol: Seeded.token(gen, "symbol"),
        ),
      )
    end

    def mml_sample(gen)
      MmlRoot.new(
        mrow: MmlMrow.new(
          mi: [Seeded.token(gen, "mi")],
          mo: [Seeded.pick(gen, ["+", "-", "*"])],
          mn: [Seeded.pick(gen, %w[1 2 3 7])],
        ),
      )
    end

    def kv_full_sample(gen)
      KvFullDoc.new(
        name: Seeded.token(gen, "name"),
        age: gen.range(1, 90),
        tags: [Seeded.token(gen, "tag")],
        child: KvFullChild.new(
          label: Seeded.token(gen, "label"),
          count: gen.range(1, 20),
        ),
        note: Seeded.token(gen, "note"),
      )
    end

    def kv_default_sample(gen)
      KvDefaultDoc.new(
        name: Seeded.token(gen, "name"),
        age: gen.range(1, 90),
        tags: [Seeded.token(gen, "tag")],
        child: KvDefaultChild.new(
          label: Seeded.token(gen, "label"),
          count: gen.range(1, 20),
        ),
        note: Seeded.token(gen, "note"),
      )
    end
  end

  # ---- edit lambdas ----

  module ShapeEdits
    module_function

    def plain(model, value)
      old = model.title
      model.title = value
      { attr: :title, old: old, new: value, paths: ["title"] }
    end

    def ordered(model, value)
      old = model.alpha
      model.alpha = value
      model.items = Array(model.items) + ["sota-appended-item"]
      { attr: :alpha, old: old, new: value, paths: %w[alpha items] }
    end

    def namespaced(model, value)
      old = model.title
      model.title = value
      { attr: :title, old: old, new: value, paths: ["title"] }
    end

    def dual(model, value)
      old = model.math.v
      model.math.v = value
      { attr: :math, old: old, new: value, paths: ["math.v"] }
    end

    def mixed(model, value)
      content = Array(model.content)
      old = content.first
      model.content = content.empty? ? [value] : [value] + content[1..]
      model.em = Array(model.em) + ["sota-appended-em"]
      { attr: :content, old: old, new: value, paths: %w[content em],
        aux: "sota-appended-em" }
    end

    def content(model, value)
      old = model.text
      model.text = value
      { attr: :text, old: old, new: value, paths: ["text"] }
    end

    def wildcard(model, value)
      old = model.label
      model.label = value
      { attr: :label, old: old, new: value, paths: ["label"] }
    end

    def when_doc(model, value)
      guidance = Array(model.guidance)
      if guidance.empty?
        model.guidance = [WhenComponent.new(text: value)]
        old = nil
      else
        old = guidance.first.text
        guidance.first.text = value
      end
      { attr: :guidance, old: old, new: value, paths: ["guidance"] }
    end

    def tolerance(model, value)
      old = model.name
      model.name = value
      { attr: :name, old: old, new: value, paths: ["name"] }
    end

    def raw(model, value)
      old = model.name
      model.name = value
      { attr: :name, old: old, new: value, paths: ["name"] }
    end

    def pi(model, value)
      old = model.name
      model.name = value
      { attr: :name, old: old, new: value, paths: ["name"] }
    end

    def states(model, value)
      old = model.omitted
      model.omitted = value
      { attr: :omitted, old: old, new: value, paths: ["omitted"] }
    end

    def deep(model, value)
      leaf = model.child.child.child.child
      old = leaf.text
      leaf.text = value
      { attr: :text, old: old, new: value, paths: ["child.child.child.child.text"] }
    end

    def xmi(model, value)
      old = model.model.name
      model.model.name = value
      { attr: :model_name, old: old, new: value, paths: ["model.name"] }
    end

    def sts(model, value)
      old = model.front.title
      model.front.title = value
      { attr: :title, old: old, new: value, paths: ["front.title"] }
    end

    def niso(model, value)
      old = model.front.title
      model.front.title = value
      { attr: :title, old: old, new: value, paths: ["front.title"] }
    end

    def unitsml(model, value)
      old = model.unit.name
      model.unit.name = value
      { attr: :name, old: old, new: value, paths: ["unit.name"] }
    end

    def mml(model, value)
      old = model.mrow.mi.first
      model.mrow.mi = [value]
      { attr: :mi, old: old, new: value, paths: ["mrow.mi"] }
    end

    def kv_full(model, value)
      old = model.name
      model.name = value
      { attr: :name, old: old, new: value, paths: ["name"] }
    end

    def kv_default(model, value)
      old = model.note
      model.note = value
      { attr: :note, old: old, new: value, paths: ["note"] }
    end
  end

  # ---- shape catalogue ----

  module Shapes
    module_function

    def xml_shapes
      @xml_shapes ||= [
        build_shape(
          :plain_unordered, PlainDoc, 2_026_121_801,
          ShapeBuilders.method(:plain_documents),
          ShapeBuilders.method(:plain_sample),
          ShapeEdits.method(:plain)
        ),
        build_shape(
          :ordered, OrderedDoc, 2_026_121_802,
          ShapeBuilders.method(:ordered_documents),
          ShapeBuilders.method(:ordered_sample),
          ShapeEdits.method(:ordered)
        ),
        build_shape(
          :namespaced, NamespacedDoc, 2_026_121_803,
          ShapeBuilders.method(:namespaced_documents),
          ShapeBuilders.method(:namespaced_sample),
          ShapeEdits.method(:namespaced)
        ),
        build_shape(
          :dual_namespace, DualDoc, 2_026_121_804,
          ShapeBuilders.method(:dual_documents),
          ShapeBuilders.method(:dual_sample),
          ShapeEdits.method(:dual),
          xml_options: { prefix: true, indent: 0 }
        ),
        build_shape(
          :mixed_content, MixedDoc, 2_026_121_805,
          ShapeBuilders.method(:mixed_documents),
          ShapeBuilders.method(:mixed_sample),
          ShapeEdits.method(:mixed)
        ),
        build_shape(
          :content, ContentDoc, 2_026_121_806,
          ShapeBuilders.method(:content_documents),
          ShapeBuilders.method(:content_sample),
          ShapeEdits.method(:content)
        ),
        build_shape(
          :wildcard, WildcardDoc, 2_026_121_807,
          ShapeBuilders.method(:wildcard_documents),
          ShapeBuilders.method(:wildcard_sample),
          ShapeEdits.method(:wildcard),
          wildcard_attribute: :others,
          sample_features: ->(model) do
            Array(model.others).empty? ? [:model_sample] : [:wildcard_capture]
          end
        ),
        build_shape(
          :when_attribute, WhenDoc, 2_026_121_808,
          ShapeBuilders.method(:when_documents),
          ShapeBuilders.method(:when_sample),
          ShapeEdits.method(:when_doc)
        ),
        build_shape(
          :singular_tolerance, ToleranceDoc, 2_026_121_809,
          ShapeBuilders.method(:tolerance_documents),
          ShapeBuilders.method(:tolerance_sample),
          ShapeEdits.method(:tolerance)
        ),
        build_shape(
          :raw_element, RawDoc, 2_026_121_810,
          ShapeBuilders.method(:raw_documents),
          ShapeBuilders.method(:raw_sample),
          ShapeEdits.method(:raw),
          raw_attributes: [:foreign]
        ),
        build_shape(
          :processing_instruction, PiDoc, 2_026_121_811,
          ShapeBuilders.method(:pi_documents),
          ShapeBuilders.method(:pi_sample),
          ShapeEdits.method(:pi)
        ),
        build_shape(
          :empty_states, StatesDoc, 2_026_121_812,
          ShapeBuilders.method(:states_documents),
          ShapeBuilders.method(:states_sample),
          ShapeEdits.method(:states),
          state_attributes: %i[blank nilled omitted]
        ),
        build_shape(
          :deep_nesting, DeepRoot, 2_026_121_813,
          ShapeBuilders.method(:deep_documents),
          ShapeBuilders.method(:deep_sample),
          ShapeEdits.method(:deep)
        ),
      ].freeze
    end

    def build_shape(name, model_class, seed, documents, sample, edit, **opts)
      options = { xml_options: { indent: 0 } }.merge(opts)
      Shape.new(
        name: name, kind: :xml, model_class: model_class, seed: seed,
        documents: documents, model_builder: sample, edit: edit,
        **options
      )
    end

    def corpus_shapes
      @corpus_shapes ||= [
        build_shape(
          :xmi, XmiRoot, 2_026_121_821,
          ShapeBuilders.method(:xmi_documents),
          ShapeBuilders.method(:xmi_sample),
          ShapeEdits.method(:xmi)
        ),
        build_shape(
          :sts, StsRoot, 2_026_121_822,
          ShapeBuilders.method(:sts_documents),
          ShapeBuilders.method(:sts_sample),
          ShapeEdits.method(:sts)
        ),
        build_shape(
          :niso, NisoRoot, 2_026_121_823,
          ShapeBuilders.method(:niso_documents),
          ShapeBuilders.method(:niso_sample),
          ShapeEdits.method(:niso)
        ),
        build_shape(
          :unitsml, UnitsmlRoot, 2_026_121_824,
          ShapeBuilders.method(:unitsml_documents),
          ShapeBuilders.method(:unitsml_sample),
          ShapeEdits.method(:unitsml)
        ),
        build_shape(
          :mml, MmlRoot, 2_026_121_825,
          ShapeBuilders.method(:mml_documents),
          ShapeBuilders.method(:mml_sample),
          ShapeEdits.method(:mml)
        ),
      ].freeze
    end

    def kv_shapes
      @kv_shapes ||= [
        Shape.new(
          name: :kv_full, kind: :kv, model_class: KvFullDoc,
          seed: 2_026_121_831,
          documents: ShapeBuilders.method(:kv_full_documents),
          model_builder: ShapeBuilders.method(:kv_full_sample),
          edit: ShapeEdits.method(:kv_full),
          state_attributes: []
        ),
        Shape.new(
          name: :kv_default, kind: :kv, model_class: KvDefaultDoc,
          seed: 2_026_121_832,
          documents: ShapeBuilders.method(:kv_default_documents),
          model_builder: ShapeBuilders.method(:kv_default_sample),
          edit: ShapeEdits.method(:kv_default)
        ),
      ].freeze
    end

    def all_xml
      xml_shapes + corpus_shapes
    end

    def all
      all_xml + kv_shapes
    end

    def find(name)
      all.find { |shape| shape.name == name.to_sym }
    end

    def corpus_names
      %i[xmi sts niso unitsml mml]
    end
  end

  # ---- opt-out declarations ----

  module Declarations
    module_function

    def registry
      @registry ||= build_registry
    end

    def fresh_registry
      build_registry
    end

    def build_registry
      registry = Registry.new
      Shapes.all_xml.each do |shape|
        register_xml_shape(registry, shape)
      end
      Shapes.kv_shapes.each do |shape|
        register_kv_shape(registry, shape)
      end
      registry
    end

    def register_xml_shape(registry, shape)
      features = shape.documents.flat_map(&:features).uniq
      features << :model_sample
      features.each do |feature|
        any_policies = xml_policies(shape, feature)
        any_policies.each do |law, clause|
          registry.opt_out!(
            shape: shape.name, law: law, feature: feature, clause: clause,
            rationale: CLAUSES.fetch(clause), engine: :any
          )
        end
        engine_policies(shape, feature).each do |engine, policies|
          policies.each do |law, clause|
            registry.opt_out!(
              shape: shape.name, law: law, feature: feature, clause: clause,
              rationale: CLAUSES.fetch(clause), engine: engine
            )
          end
        end
      end
    end

    def xml_policies(shape, feature)
      policies = {}
      case feature
      when :comment_outer
        policies[:get_put] = :comment_dropped
        policies[:complement_stability] = :comment_dropped
      when :comment_inside
        case shape.name
        when :ordered, :mixed_content, :wildcard
          nil
        when :content
          policies[:get_put] = :content_child_text_array
          policies[:complement_stability] = :content_child_text_array
        else
          policies[:get_put] = :comment_dropped
          policies[:complement_stability] = :comment_dropped
        end
      when :pi_outer
        policies[:get_put] = :processing_instruction_dropped
        policies[:complement_stability] = :processing_instruction_dropped
      when :pi_inside
        policies[:get_put] = :processing_instruction_dropped
        policies[:complement_stability] = :processing_instruction_dropped
      when :unknown_inside
        if shape.name == :wildcard
          nil
        elsif shape.name == :content
          policies.merge!(get_put: :content_child_text_array,
                          put_get: :content_child_text_array,
                          complement_stability: :content_child_text_array)
        else
          policies[:get_put] = :unmodeled_element_dropped
          policies[:complement_stability] = :unmodeled_element_dropped
        end
      when :mixed_text
        unless shape.name == :ordered
          policies[:get_put] = :mixed_text_dropped
          policies[:complement_stability] = :mixed_text_dropped
        end
      when :reordered
        policies[:get_put] = :element_order_normalized
      when :interleaved
        policies[:get_put] = :element_order_normalized
      when :empty_scalar
        policies[:get_put] = :empty_omitted
        policies[:put_get] = :empty_omitted
        unless shape.name == :plain_unordered
          policies[:edit_aware_put] = :empty_omitted
        end
      when :cdata
        if shape.name == :content
          policies[:get_put] = :cdata_unread
        elsif shape.name == :mixed_content
          policies[:edit_aware_put] =
            :mixed_absent_content_edit_unprojected
        end
      when :wildcard_capture
        policies.merge!(get_put: :wildcard_capture_only,
                        put_get: :wildcard_capture_only,
                        edit_aware_put: :wildcard_capture_only,
                        complement_stability: :wildcard_capture_only)
      when :when_unmatched
        policies[:get_put] = :when_attribute_unmatched_dropped
        policies[:complement_stability] = :when_attribute_unmatched_dropped
      when :states_omitted_nilled
        policies[:get_put] = :absent_materialized
        policies[:put_get] = :absent_materialized
      when :states_empty_plain
        policies[:get_put] = :empty_omitted
        policies[:put_get] = :empty_omitted
      when :states_nil_blank
        policies[:get_put] = :nil_omitted
        policies[:put_get] = :state_mark_normalized
      end
      policies
    end

    def engine_policies(shape, feature)
      policies = {}
      case [shape.name, feature]
      when %i[content comment_inside]
        %i[nokogiri ox rexml].each do |engine|
          policies[engine] = { put_get: :content_child_text_array }
        end
      when %i[wildcard comment_inside]
        policies[:leptris] = {
          get_put: :comment_dropped,
          complement_stability: :comment_dropped,
        }
        %i[nokogiri ox rexml].each do |engine|
          policies[engine] = {
            get_put: :wildcard_capture_only,
            put_get: :wildcard_capture_only,
            edit_aware_put: :wildcard_capture_only,
            complement_stability: :wildcard_capture_only,
          }
        end
      when %i[singular_tolerance singular_duplicate]
        policies[:leptris] = {
          get_put: :singular_overflow_first_wins,
          complement_stability: :singular_overflow_first_wins,
        }
      when %i[processing_instruction pi_top]
        policies[:ox] = {
          get_put: :processing_instruction_dropped,
          complement_stability: :processing_instruction_dropped,
        }
      when %i[processing_instruction model_sample]
        policies[:ox] = {
          put_get: :processing_instruction_unreadable,
          put_put: :processing_instruction_unreadable,
          edit_aware_put: :processing_instruction_unreadable,
        }
      end
      policies
    end

    def register_kv_shape(registry, shape)
      features = shape.documents.flat_map(&:features).uniq
      features.each do |feature|
        kv_policies(shape, feature).each do |law, clause|
          registry.opt_out!(
            shape: shape.name, law: law, feature: feature, clause: clause,
            rationale: CLAUSES.fetch(clause)
          )
        end
      end
    end

    def kv_policies(_shape, feature)
      policies = {}
      case feature
      when :omitted_keys
        policies[:get_put] = :absent_materialized
      when :unmodeled_key
        policies[:get_put] = :unmodeled_key_dropped
        policies[:complement_stability] = :unmodeled_key_dropped
      when :kv_null
        policies[:get_put] = :kv_null_omitted
      when :kv_empty
        policies.merge!(get_put: :kv_empty_omitted,
                        put_get: :kv_empty_omitted,
                        edit_aware_put: :kv_empty_omitted)
      end
      policies
    end
  end

  def self.shapes
    Shapes.all
  end
end
