# frozen_string_literal: true

# Model declarations for the competitive benchmark XML fixtures.
#
# The models intentionally map only the fields needed to compare parsing,
# emission, and residue preservation. Anything not mapped is left to the
# Complement, so round-trip gates measure real fidelity rather than a model
# that already mirrors every byte of the fixture.

require "bigdecimal"
require "lutaml/model"

module CompetitiveBench
  module XmlModels
    class FeaturesNamespace < Lutaml::Xml::W3c::XmlNamespace
      uri "urn:lutaml:bench:features"
      element_form_default :qualified
    end

    class NisoStsNamespace < Lutaml::Xml::W3c::XmlNamespace
      uri "urn:lutaml:bench:niso-sts"
      element_form_default :qualified
    end

    class OscalNamespace < Lutaml::Xml::W3c::XmlNamespace
      uri "http://csrc.nist.gov/ns/oscal/1.0"
      element_form_default :qualified
    end

    class UblInvoiceNamespace < Lutaml::Xml::W3c::XmlNamespace
      uri "urn:oasis:names:specification:ubl:schema:xsd:Invoice-2"
      element_form_default :qualified
    end

    class UblCacNamespace < Lutaml::Xml::W3c::XmlNamespace
      uri "urn:oasis:names:specification:ubl:schema:xsd:CommonAggregateComponents-2"
      prefix_default "cac"
      element_form_default :qualified
    end

    class UblCbcNamespace < Lutaml::Xml::W3c::XmlNamespace
      uri "urn:oasis:names:specification:ubl:schema:xsd:CommonBasicComponents-2"
      prefix_default "cbc"
      element_form_default :qualified
    end

    # --- features.xml -----------------------------------------------------

    class FeatureTitle < Lutaml::Model::Serializable
      attribute :content, :string, collection: true
      attribute :em, :string, collection: true

      xml do
        element "title"
        namespace FeaturesNamespace
        mixed_content
        map_content to: :content
        map_element "em", to: :em
      end
    end

    class FeatureRef < Lutaml::Model::Serializable
      attribute :href, :string
      attribute :text, :string

      xml do
        element "ref"
        namespace FeaturesNamespace
        map_attribute "href", to: :href
        map_content to: :text
      end
    end

    class FeatureParagraph < Lutaml::Model::Serializable
      attribute :id, :string
      attribute :content, :string, collection: true
      attribute :em, :string, collection: true
      attribute :ref, FeatureRef, collection: true

      xml do
        element "p"
        namespace FeaturesNamespace
        mixed_content
        map_attribute "id", to: :id
        map_content to: :content
        map_element "em", to: :em
        map_element "ref", to: :ref
      end
    end

    class FeatureCode < Lutaml::Model::Serializable
      attribute :lang, :string
      attribute :content, :string

      xml do
        element "code"
        namespace FeaturesNamespace
        map_attribute "lang", to: :lang
        map_content to: :content, cdata: true
      end
    end

    class FeatureBody < Lutaml::Model::Serializable
      attribute :paragraphs, FeatureParagraph, collection: true
      attribute :code, FeatureCode

      xml do
        element "body"
        namespace FeaturesNamespace
        map_element "p", to: :paragraphs
        map_element "code", to: :code
      end
    end

    class FeatureAmount < Lutaml::Model::Serializable
      attribute :currency, :string
      attribute :value, :decimal

      xml do
        element "amount"
        namespace FeaturesNamespace
        map_attribute "currency", to: :currency
        map_content to: :value
      end
    end

    class FeatureUnitPrice < Lutaml::Model::Serializable
      attribute :value, :decimal

      xml do
        element "unit-price"
        namespace FeaturesNamespace
        map_content to: :value
      end
    end

    class FeatureDocument < Lutaml::Model::Serializable
      attribute :id, :string
      attribute :title, FeatureTitle
      attribute :body, FeatureBody
      attribute :amount, FeatureAmount
      attribute :unit_price, FeatureUnitPrice

      xml do
        element "feature-doc"
        namespace FeaturesNamespace
        map_attribute "id", to: :id
        map_element "title", to: :title
        map_element "body", to: :body
        map_element "amount", to: :amount
        map_element "unit-price", to: :unit_price
      end
    end

    # --- niso-sts-like.xml ------------------------------------------------

    class NisoContrib < Lutaml::Model::Serializable
      attribute :id, :string
      attribute :surname, :string
      attribute :given_names, :string

      xml do
        element "contrib"
        namespace NisoStsNamespace
        map_attribute "id", to: :id
        map_element "surname", to: :surname
        map_element "given-names", to: :given_names
      end
    end

    class NisoTitleGroup < Lutaml::Model::Serializable
      attribute :article_title, :string

      xml do
        element "title-group"
        namespace NisoStsNamespace
        map_element "article-title", to: :article_title
      end
    end

    class NisoAbstract < Lutaml::Model::Serializable
      attribute :paragraphs, :string, collection: true

      xml do
        element "abstract"
        namespace NisoStsNamespace
        map_element "p", to: :paragraphs
      end
    end

    class NisoArticleMeta < Lutaml::Model::Serializable
      attribute :article_id, :string
      attribute :title_group, NisoTitleGroup
      attribute :contributors, NisoContrib, collection: true
      attribute :abstract, NisoAbstract

      xml do
        element "article-meta"
        namespace NisoStsNamespace
        map_element "article-id", to: :article_id
        map_element "title-group", to: :title_group
        map_element "contrib", to: :contributors
        map_element "abstract", to: :abstract
      end
    end

    class NisoFront < Lutaml::Model::Serializable
      attribute :article_meta, NisoArticleMeta

      xml do
        element "front"
        namespace NisoStsNamespace
        map_element "article-meta", to: :article_meta
      end
    end

    class NisoSection < Lutaml::Model::Serializable
      attribute :id, :string
      attribute :title, :string
      attribute :paragraphs, :string, collection: true

      xml do
        element "sec"
        namespace NisoStsNamespace
        map_attribute "id", to: :id
        map_element "title", to: :title
        map_element "p", to: :paragraphs
      end
    end

    class NisoBody < Lutaml::Model::Serializable
      attribute :sections, NisoSection, collection: true

      xml do
        element "body"
        namespace NisoStsNamespace
        map_element "sec", to: :sections
      end
    end

    class NisoRef < Lutaml::Model::Serializable
      attribute :id, :string
      attribute :citation, :string

      xml do
        element "ref"
        namespace NisoStsNamespace
        map_attribute "id", to: :id
        map_element "mixed-citation", to: :citation
      end
    end

    class NisoRefList < Lutaml::Model::Serializable
      attribute :refs, NisoRef, collection: true

      xml do
        element "ref-list"
        namespace NisoStsNamespace
        map_element "ref", to: :refs
      end
    end

    class NisoBack < Lutaml::Model::Serializable
      attribute :ref_list, NisoRefList

      xml do
        element "back"
        namespace NisoStsNamespace
        map_element "ref-list", to: :ref_list
      end
    end

    class NisoArticle < Lutaml::Model::Serializable
      attribute :article_type, :string
      attribute :front, NisoFront
      attribute :body, NisoBody
      attribute :back, NisoBack

      xml do
        element "article"
        namespace NisoStsNamespace
        map_attribute "article-type", to: :article_type
        map_element "front", to: :front
        map_element "body", to: :body
        map_element "back", to: :back
      end
    end

    # --- oscal-catalog-like.xml -------------------------------------------

    class OscalMetadata < Lutaml::Model::Serializable
      attribute :title, :string
      attribute :last_modified, :string
      attribute :version, :string
      attribute :oscal_version, :string

      xml do
        element "metadata"
        namespace OscalNamespace
        map_element "title", to: :title
        map_element "last-modified", to: :last_modified
        map_element "version", to: :version
        map_element "oscal-version", to: :oscal_version
      end
    end

    class OscalPart < Lutaml::Model::Serializable
      attribute :id, :string
      attribute :name, :string
      attribute :prose, :string

      xml do
        element "part"
        namespace OscalNamespace
        map_attribute "id", to: :id
        map_attribute "name", to: :name
        map_element "p", to: :prose
      end
    end

    class OscalParam < Lutaml::Model::Serializable
      attribute :id, :string
      attribute :label, :string

      xml do
        element "param"
        namespace OscalNamespace
        map_attribute "id", to: :id
        map_element "label", to: :label
      end
    end

    class OscalControl < Lutaml::Model::Serializable
      attribute :id, :string
      attribute :title, :string
      attribute :params, OscalParam, collection: true
      attribute :parts, OscalPart, collection: true

      xml do
        element "control"
        namespace OscalNamespace
        map_attribute "id", to: :id
        map_element "title", to: :title
        map_element "param", to: :params
        map_element "part", to: :parts
      end
    end

    class OscalGroup < Lutaml::Model::Serializable
      attribute :id, :string
      attribute :title, :string
      attribute :controls, OscalControl, collection: true

      xml do
        element "group"
        namespace OscalNamespace
        map_attribute "id", to: :id
        map_element "title", to: :title
        map_element "control", to: :controls
      end
    end

    class OscalCatalog < Lutaml::Model::Serializable
      attribute :uuid, :string
      attribute :metadata, OscalMetadata
      attribute :groups, OscalGroup, collection: true

      xml do
        element "catalog"
        namespace OscalNamespace
        map_attribute "uuid", to: :uuid
        map_element "metadata", to: :metadata
        map_element "group", to: :groups
      end
    end

    # --- ubl-invoice-like.xml ---------------------------------------------

    # Scalar types whose XML namespace is the UBL CommonBasicComponents
    # namespace. LutaML resolves an element's namespace from the attribute's
    # type when the mapping does not declare its own model namespace.
    class UblCbcString < Lutaml::Model::Type::String
      xml { namespace UblCbcNamespace }
    end

    class UblCbcDate < Lutaml::Model::Type::Date
      xml { namespace UblCbcNamespace }
    end

    class UblQuantity < Lutaml::Model::Serializable
      attribute :unit_code, :string
      attribute :value, :decimal

      xml do
        element "InvoicedQuantity"
        namespace UblCbcNamespace
        map_attribute "unitCode", to: :unit_code
        map_content to: :value
      end
    end

    class UblLineAmount < Lutaml::Model::Serializable
      attribute :currency_id, :string
      attribute :value, :decimal

      xml do
        element "LineExtensionAmount"
        namespace UblCbcNamespace
        map_attribute "currencyID", to: :currency_id
        map_content to: :value
      end
    end

    class UblPriceAmount < Lutaml::Model::Serializable
      attribute :currency_id, :string
      attribute :value, :decimal

      xml do
        element "PriceAmount"
        namespace UblCbcNamespace
        map_attribute "currencyID", to: :currency_id
        map_content to: :value
      end
    end

    class UblItem < Lutaml::Model::Serializable
      attribute :name, UblCbcString

      xml do
        element "Item"
        namespace UblCacNamespace
        map_element "Name", to: :name
      end
    end

    class UblPrice < Lutaml::Model::Serializable
      attribute :price_amount, UblPriceAmount

      xml do
        element "Price"
        namespace UblCacNamespace
        map_element "PriceAmount", to: :price_amount
      end
    end

    class UblInvoiceLine < Lutaml::Model::Serializable
      attribute :id, UblCbcString
      attribute :quantity, UblQuantity
      attribute :line_amount, UblLineAmount
      attribute :item, UblItem
      attribute :price, UblPrice

      xml do
        element "InvoiceLine"
        namespace UblCacNamespace
        map_element "ID", to: :id
        map_element "InvoicedQuantity", to: :quantity
        map_element "LineExtensionAmount", to: :line_amount
        map_element "Item", to: :item
        map_element "Price", to: :price
      end
    end

    class UblInvoice < Lutaml::Model::Serializable
      attribute :id, UblCbcString
      attribute :issue_date, UblCbcDate
      attribute :currency_code, UblCbcString
      attribute :lines, UblInvoiceLine, collection: true

      xml do
        element "Invoice"
        namespace UblInvoiceNamespace
        map_element "ID", to: :id
        map_element "IssueDate", to: :issue_date
        map_element "DocumentCurrencyCode", to: :currency_code
        map_element "InvoiceLine", to: :lines
      end
    end

    MODELS = {
      "features" => FeatureDocument,
      "niso_sts" => NisoArticle,
      "oscal_catalog" => OscalCatalog,
      "ubl_invoice" => UblInvoice,
    }.freeze
  end
end
