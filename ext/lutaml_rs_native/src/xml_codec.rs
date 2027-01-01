//! Neutral XML tree codecs for the XML plan lane.
//!
//! XML bytes are parsed and serialized through moxml-rs (`moxml`), the
//! crate's XML engine; this module only converts between moxml's element
//! rows and the neutral XML tree representation the
//! `lutaml_rs::executor` XML plan executor consumes and produces.

use std::sync::Arc;

use lutaml_rs::executor::xml::{XmlDocument, XmlElement, XmlName, XmlNode};
use lutaml_rs::executor::ExecutionError;
use lutaml_rs::value::{ObjectMap, Value as Neutral};
use lutaml_rs::xml::moxml_binding::moxml;
use lutaml_rs::xml::moxml_binding::to_xml;
use moxml::document::{
    Attribute as MoxmlAttribute, ContentRow, ContentSpec, Document, ElementRow, ElementSpec,
    NamespaceDecl, ParserPolicy, QName,
};

/// Maximum element nesting the neutral tree codec accepts. Deeper documents
/// fall back to the Ruby lane rather than growing the bridge's stacks.
pub(crate) const MAX_XML_DEPTH: usize = 20_000;

/// Parse an XML document into the neutral XML tree representation the plan
/// executor's `XmlDocument::from_value` consumes.
///
/// Parsing is moxml-rs (`Document::parse_with` with the safe default policy);
/// this function only converts the parsed rows into neutral values. Comments,
/// processing instructions, CDATA sections and text runs are preserved in
/// document order.
pub(crate) fn parse_xml_to_neutral(input: &str) -> Result<Neutral, ExecutionError> {
    let policy = ParserPolicy {
        max_depth: MAX_XML_DEPTH,
        ..ParserPolicy::default()
    };
    let document = Document::parse_with(input.as_bytes(), &policy).map_err(|error| {
        ExecutionError::InvalidInput {
            detail: format!("invalid XML: {error}"),
        }
    })?;
    let rows = document.element_rows();
    if rows.is_empty() {
        return Err(ExecutionError::InvalidInput {
            detail: "invalid XML: document has no root element".into(),
        });
    }
    neutral_from_rows(&rows)
}

struct PendingElement {
    ordinal: usize,
    content_index: usize,
    map: ObjectMap,
    content: Vec<Neutral>,
}

fn neutral_from_rows(rows: &[ElementRow]) -> Result<Neutral, ExecutionError> {
    let root = rows
        .get(0)
        .ok_or_else(|| ExecutionError::InvalidInput {
            detail: "invalid XML: document has no root element".into(),
        })?;
    let mut stack = vec![PendingElement {
        ordinal: 0,
        content_index: 0,
        map: element_header(root),
        content: Vec::new(),
    }];
    loop {
        let Some(top) = stack.last_mut() else {
            return Err(ExecutionError::InvalidInput {
                detail: "invalid XML: element stack underflow".into(),
            });
        };
        let row = &rows[top.ordinal];
        if top.content_index >= row.content.len() {
            let finished = stack.pop().expect("stack checked non-empty");
            let element = finish_element(finished);
            match stack.last_mut() {
                Some(parent) => {
                    parent.content.push(element);
                    parent.content_index += 1;
                }
                None => return Ok(element),
            }
            continue;
        }
        let item = &row.content[top.content_index];
        match item {
            ContentRow::Element(child) => {
                let child_row = rows.get(*child).ok_or_else(|| ExecutionError::InvalidInput {
                    detail: "invalid XML: content refers to a missing element".into(),
                })?;
                stack.push(PendingElement {
                    ordinal: *child,
                    content_index: 0,
                    map: element_header(child_row),
                    content: Vec::new(),
                });
            }
            ContentRow::Text(text) => {
                top.content.push(Neutral::String(text.clone()));
                top.content_index += 1;
            }
            ContentRow::CData(text) => {
                top.content
                    .push(Neutral::object([("cdata", Neutral::String(text.clone()))]));
                top.content_index += 1;
            }
            ContentRow::Comment(text) => {
                top.content
                    .push(Neutral::object([("comment", Neutral::String(text.clone()))]));
                top.content_index += 1;
            }
            ContentRow::ProcessingInstruction { target, data } => {
                top.content.push(Neutral::object([
                    ("target", Neutral::String(target.clone())),
                    ("data", Neutral::String(data.clone())),
                ]));
                top.content_index += 1;
            }
            ContentRow::EntityReference(name) => {
                top.content
                    .push(Neutral::String(format!("&{name};")));
                top.content_index += 1;
            }
        }
    }
}

fn element_header(row: &ElementRow) -> ObjectMap {
    let mut map = ObjectMap::new();
    map.insert("name", Neutral::String(row.name.local.clone()));
    if let Some(prefix) = row.name.prefix.as_deref() {
        if !prefix.is_empty() {
            map.insert("prefix", Neutral::String(prefix.to_owned()));
        }
    }
    if let Some(namespace) = row.name.namespace.as_deref() {
        if !namespace.is_empty() {
            map.insert("namespace", Neutral::String(namespace.to_owned()));
        }
    }
    if !row.namespaces.is_empty() {
        let mut decls = ObjectMap::new();
        for decl in &row.namespaces {
            decls.insert(
                decl.prefix.clone().unwrap_or_default(),
                Neutral::String(decl.uri.clone()),
            );
        }
        map.insert("namespaces", Neutral::Object(decls));
    }
    if !row.attributes.is_empty() {
        let attributes = row
            .attributes
            .iter()
            .map(|attribute| {
                let mut entry = ObjectMap::new();
                entry.insert("name", Neutral::String(attribute.name.local.clone()));
                if let Some(prefix) = attribute.name.prefix.as_deref() {
                    if !prefix.is_empty() {
                        entry.insert("prefix", Neutral::String(prefix.to_owned()));
                    }
                }
                if let Some(namespace) = attribute.name.namespace.as_deref() {
                    if !namespace.is_empty() {
                        entry.insert("namespace", Neutral::String(namespace.to_owned()));
                    }
                }
                entry.insert("value", Neutral::String(attribute.value.clone()));
                Neutral::Object(entry)
            })
            .collect();
        map.insert("attributes", Neutral::Array(attributes));
    }
    map
}

fn finish_element(finished: PendingElement) -> Neutral {
    let mut map = finished.map;
    if !finished.content.is_empty() {
        map.insert("content", Neutral::Array(finished.content));
    }
    Neutral::Object(map)
}

/// Render a neutral XML tree document (the executor's emission output) to
/// XML text with the Ruby default writer's formatting: two-space
/// element-only indentation and the short form for empty elements.
pub(crate) fn neutral_xml_to_text(value: &Neutral) -> Result<String, ExecutionError> {
    let document = XmlDocument::from_value(value)?;
    let spec = element_spec(&document.root);
    to_xml("xml", spec).map_err(|error| ExecutionError::InvalidInput {
        detail: format!("XML serialization failed: {error}"),
    })
}

fn qname(name: &XmlName) -> QName {
    let prefix = name
        .prefix
        .as_deref()
        .filter(|prefix| !prefix.is_empty())
        .map(str::to_owned);
    let namespace = name.namespace.as_deref().map(Arc::<str>::from);
    QName {
        prefix,
        local: name.local.clone(),
        namespace,
    }
}

fn element_spec(element: &XmlElement) -> ElementSpec {
    let mut spec = ElementSpec::new(qname(&element.name));
    for decl in &element.namespaces {
        spec.namespaces.push(NamespaceDecl {
            prefix: decl.prefix.clone(),
            uri: decl.uri.clone(),
        });
    }
    for attribute in &element.attributes {
        spec.attributes.push(MoxmlAttribute::new(
            qname(&attribute.name),
            &attribute.value,
        ));
    }
    for node in &element.content {
        spec.content.push(match node {
            XmlNode::Element(child) => ContentSpec::Element(element_spec(child)),
            XmlNode::Text(text) => ContentSpec::Text(text.clone()),
            XmlNode::CData(text) => ContentSpec::CData(text.clone()),
            XmlNode::Comment(text) => ContentSpec::Comment(text.clone()),
            XmlNode::ProcessingInstruction { target, data } => {
                ContentSpec::ProcessingInstruction {
                    target: target.clone(),
                    data: data.clone(),
                }
            }
        });
    }
    spec
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn parses_and_preserves_document_sigils() {
        let text = r#"<root id="7"><!-- c --><name><![CDATA[<x & y>]]></name><?pi d?><child>t</child></root>"#;
        let neutral = parse_xml_to_neutral(text).expect("parses");
        let document = XmlDocument::from_value(&neutral).expect("neutral tree");
        assert_eq!(document.root.name.local, "root");
        assert_eq!(document.root.attributes[0].value, "7");
        assert!(matches!(&document.root.content[0], XmlNode::Comment(c) if c == " c "));
        assert!(matches!(
            &document.root.content[1],
            XmlNode::Element(child) if matches!(&child.content[0], XmlNode::CData(c) if c == "<x & y>")
        ));
        assert!(matches!(
            &document.root.content[2],
            XmlNode::ProcessingInstruction { target, data } if target == "pi" && data == "d"
        ));
        let rendered = neutral_xml_to_text(&neutral).expect("renders");
        assert!(rendered.contains("<name><![CDATA[<x & y>]]></name>"));
        assert!(rendered.contains("<!-- c -->"));
        assert!(rendered.contains("<?pi d?>"));
    }

    #[test]
    fn renders_ruby_default_writer_formatting() {
        let neutral = parse_xml_to_neutral(
            r#"<record id="1"><title>old</title><tag>a</tag><empty/></record>"#,
        )
        .expect("parses");
        let rendered = neutral_xml_to_text(&neutral).expect("renders");
        assert_eq!(
            rendered,
            "<record id=\"1\">\n  <title>old</title>\n  <tag>a</tag>\n  <empty/>\n</record>"
        );
    }

    #[test]
    fn rejects_malformed_xml() {
        assert!(parse_xml_to_neutral("<root><name></root>").is_err());
    }
}
