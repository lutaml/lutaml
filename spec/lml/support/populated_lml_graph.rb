# frozen_string_literal: true

module PopulatedLmlGraph
  def self.attributes
    bounded = { min: "1", max: "2" }
    unbounded = { min: "0", max: "n" }
    declaration = { definition: "A declaration", stereotype: %w[domain public_api],
                    visibility: "protected" }
    constraint = declaration.merge(name: "Capacity", keyword: "invariant",
                                   body: "count > 0", type: "OCL", weight: "1", status: "active")
    operation = declaration.merge(
      name: "reserve", keyword: "query", id: "op1", return_type: "Boolean",
      parameter_type: "Integer", is_static: true, is_abstract: true,
      owned_parameter: [
        { name: "count", type: "Integer", direction: "inout", default: "" },
        { name: "result", type: "Boolean", direction: "out", default: nil },
      ]
    )
    association = declaration.merge(
      name: "storedAt", keyword: "aggregation", owner_end: "Item",
      owner_end_attribute_name: "items", owner_end_cardinality: bounded, owner_end_type: "class",
      member_end: "Stock", member_end_attribute_name: "stock", member_end_cardinality: unbounded,
      member_end_type: "dataType", static: "static", action: { verb: "stores", direction: "forward" }
    )
    nested_instance = {
      name: "detail",
      type: "Detail",
      isa: "BaseDetail",
      parent: "parent_ref",
      attributes: [{ name: "label", value: "inner" }],
      template: [{ name: "tpl", value: "x" }],
    }
    attribute = {
      name: "code", visibility: "private", type: "Code", id: "a1", contain: "true",
      static: "static", cardinality: bounded, literal: true, is_derived: true,
      is_static: true, is_read_only: true, stereotype: %w[identifier indexed],
      definition: "A stock code", association: "storedAt", default: "",
      value_set: ["A", "", "B"], pattern: "[A-Z]", xml_role: "attribute",
      properties: [{ name: "unit" }, { name: "format" }], value: [1, "1", false, nil],
      attributes: [{ name: "part", value: [] }], extended: true,
      instances: [nested_instance]
    }
    wire_mapping = { format: "yaml", wire: "full-code", to: "code" }
    derived_field = { name: "urn", type: "String" }
    string_format = { format: "pubid", artifact: "pubid/iso", root: "iso_identifier" }
    serialization_mapping = {
      format: "xml",
      target: "Item",
      element_name: "item",
      namespace_ref: "StockNs",
      mixed_content: true,
      rules: [
        { kind: "element", wire: "code", field: "code" },
        { kind: "value", field: "extra", mode: "as_attribute" },
      ],
    }
    data_type = declaration.merge(
      name: "Stock", keyword: "record", is_abstract: true, nested_classifier: %w[Bin Shelf],
      type: "record", attributes: [attribute], modifier: "abstract", constraints: [constraint],
      operations: [operation], data_types: [{ name: "Bin" }], associations: [association],
      wire_mappings: [wire_mapping], derived_fields: [derived_field],
      serialization_mappings: [serialization_mapping]
    )
    namespace = { name: "StockNs", uri: "urn:example:stock", prefix: "stock" }
    uml_class = declaration.merge(
      name: "Item", parent_class: "Base", comments: ["First", "", "Last"],
      is_abstract: true, nested_classifier: %w[Bin Stock], type: "entity",
      attributes: [attribute], modifier: "abstract", constraints: [constraint],
      operations: [operation], data_types: [data_type], associations: [association],
      xml_namespace: namespace, wire_mappings: [wire_mapping],
      string_formats: [string_format], derived_fields: [derived_field],
      serialization_mappings: [serialization_mapping]
    )
    enumeration = declaration.merge(
      name: "Grade", keyword: "enum", is_abstract: true, attributes: [attribute],
      modifier: "abstract", member_fields: [{ name: "code", type: "String" }],
      from_table_name: "grades", from_table_artifact: "inventory.csv", operations: [operation],
      values: [{ name: "good", id: "g", type: "String", definition: "Good quality" },
               { name: "poor", id: "p", type: "String", definition: "" }]
    )
    diagram = declaration.merge(name: "Inventory", keyword: "view", package_id: "p1",
                                package_name: "Storage", diagram_type: "class")
    top_instance = {
      name: "main_item",
      type: "Item",
      isa: "Base",
      parent: "root_item",
      attributes: [
        { name: "code", value: "A1" },
        { name: "target", value: { "reference" => "Catalog.main_item" } },
      ],
      instance: nested_instance,
      template: [{ name: "tpl_attr", value: "default" }],
    }
    instance_collection = {
      name: "Catalog",
      instances: [top_instance],
      imports: [{ format_type: "yaml", file: "catalog.yml", attributes: [{ name: "strict", value: true }] }],
      exports: [{ format_type: "json", attributes: [{ name: "pretty", value: true }] }],
      collections: [{ name: "featured", includes: ["main_item", ""], validations: ["count > 0", ""] }],
    }
    grammar = {
      name: "ini",
      source: "ini.parg",
      root: "main",
      rule: ["section -> Section", ""],
      put: ['sections "[{name}]\n"', ""],
    }
    {
      name: "Shop", lml_version: "1.0", title: "Inventory", caption: "", fontname: "Serif",
      comments: ["Inventory model", ""], classes: [uml_class, { name: "Base" }],
      data_types: [data_type], enums: [enumeration], namespaces: [namespace],
      packages: [declaration.merge(
        name: "Storage", keyword: "package", contents: %w[Item Stock], classes: [uml_class],
        enums: [enumeration], data_types: [data_type], packages: [{ name: "Local" }],
        diagrams: [diagram], default_string_formats: [string_format]
      )],
      model_versions: { "Shop" => "2.0", "Inventory View" => "" },
      primitives: [declaration.merge(
        name: "Code", keyword: "scalar", is_abstract: true, attributes: [attribute],
        operations: [operation], associations: [association]
      )],
      associations: [association], diagrams: [diagram],
      groups: [{ id: "outer", values: %w[Item Stock], groups: [
        { id: "inner", values: [""] }, { id: "empty", values: [], groups: [] }
      ] }],
      fidelity: { hideMembers: false, hideOtherClasses: true },
      requires: ["inventory.lml", ""], include_paths: ["storage.lml", ""],
      view_imports: [{ path: "stock.lml" }, { path: "" }],
      show_filter: { entity_names: %w[Item Stock] }, hide_filter: { entity_names: [""] },
      serialization_mappings: [serialization_mapping],
      instance: top_instance,
      instances: instance_collection,
      grammars: [grammar]
    }
  end
end
