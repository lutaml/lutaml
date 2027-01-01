# Competitive benchmark results

Generated: 2026-12-31T15:58:45Z
Commit: `fbf09d91b10cddc1cb0716c4fec2c2f72575bb6c` (lens-2103-bench)
Host: Apple M1 Max (10 logical CPUs), Darwin 23.1.0 Darwin Kernel Version 23.1.0: Mon Oct  9 21:27:24 PDT 2023; root:xnu-10002.41.9~6/RELEASE_ARM64_T6000
Load average: 266.29 269.18 258.25 (1m 5m 15m, recorded at start)
Ruby: 4.0.7 (arm64-darwin23, YJIT=false)
LutaML library version: 0.12.74

## Method

* Harness command: `bundle exec ruby benchmark/competitive/run.rb --output-dir benchmark/competitive/results --samples 1 --warmup 1 --timeout 1200 --strict`
* Samples per measured operation: 1 (warmup 1); per-sample values are kept in the raw JSON.
* Timings are measured inside the worker process (CPU time and wall time); startup rows are fresh processes measured by the parent.
* Correctness and fidelity gates are evaluated independently by the harness from the fixture manifest expectations; failed gates are listed in full below.
* Unavailable tools are skipped and listed with their probe result; no competitor numbers are estimated or inferred.

## Tool availability

| Tool / lane | Runtime | Status | Version | Probe or reason |
| --- | --- | --- | --- | --- |
| LutaML Ruby | ruby | available | 0.12.74 | repository lib/lutaml/model/version.rb |
| LutaML Ruby (leptris adapter) | ruby | available | 1.10.32.0 | Gem::Specification lutaml/0.12.74 + leptris/1.10.32.0 |
| LutaML Ruby (Nokogiri adapter) | ruby | available | 1.20.0 | Gem::Specification nokogiri/1.20.0 |
| LutaML Python (Rust bindings) | python | available | 0.1.4 | importlib.util.find_spec("lutaml") |
| Pydantic | python | available | 2.13.5 | importlib.util.find_spec("pydantic") |
| msgspec | python | available | 0.22.0 | importlib.util.find_spec("msgspec") |
| LinkML | python | available | 1.12.2 | importlib.util.find_spec("linkml") |
| xsdata | python | available | 26.10 | importlib.util.find_spec("xsdata") |
| datamodel-code-generator | python | available | 0.92.0 | importlib.util.find_spec("datamodel_code_generator") |
| LutaML TypeScript | node | available | 0.1.2 | package.json lookup in /Users/mulgogi/src/wt/lens-2103-bench/benchmark/competitive/.competitors/node_modules |
| PolyXML | node | available | 0.44.0 | package.json lookup for @polyxml/node or polyxml |
| LutaML Rust (lutaml-rs =0.1.8) | rust | available | 0.1.8 | cargo/rustc: cargo 1.98.0 (797e8a9bc 2026-08-05) (Homebrew), rustc 1.98.0 (88d9e12ae 2026-08-18) (Homebrew) |
| Fern (Fern-style API SDK generator) | node | not_applicable | - | Fern generates API SDKs from API definitions; it does not consume LML or XSD model schemas, so it has no comparable data-binding workload. |

## XML round-trip fidelity and performance

Parse, serialize, and parse-serialize round-trips over mixed-content and standards-style XML fixtures, including residue and exact-value fidelity gates. Mutate cases edit a mapped field and re-check residue.

Summary: 29 cases, 28 ok, 0 failed, 1 unsupported, 0 skipped; gates: 404 passed, 0 failed.

| Workload | Lane / tool | Op | n | CPU median ms | CPU min ms | Wall median ms | Allocs | Peak RSS MiB | MB/s | Gates | Status |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| features | LutaML Ruby (leptris adapter) | parse | 1 | 3.094 | 3.094 | 46.723 | 2073 | 54.9 | 0.338 | 12/12 | ok |
| features | LutaML Ruby (Nokogiri adapter) | parse | 1 | 2.231 | 2.231 | 2.233 | 1249 | 57.6 | 0.469 | 12/12 | ok |
| features | LutaML Ruby (leptris adapter) | serialize | 1 | 3.568 | 3.568 | 25.999 | 1526 | 61.5 | 0.283 | 22/22 | ok |
| features | LutaML Ruby (Nokogiri adapter) | serialize | 1 | 2.002 | 2.002 | 2.005 | 1509 | 61.7 | 0.503 | 22/22 | ok |
| features | LutaML Ruby (leptris adapter) | roundtrip | 1 | 4.996 | 4.996 | 4.998 | 3553 | 61.7 | 0.210 | 22/22 | ok |
| features | LutaML Ruby (Nokogiri adapter) | roundtrip | 1 | 3.746 | 3.746 | 3.756 | 2760 | 61.7 | 0.279 | 22/22 | ok |
| features | LutaML Ruby (leptris adapter) | mutate | 1 | 5.236 | 5.236 | 5.671 | 3553 | 61.7 | 0.200 | 21/21 | ok |
| features | LutaML Ruby (Nokogiri adapter) | mutate | 1 | 4.106 | 4.106 | 4.108 | 2760 | 61.7 | 0.255 | 21/21 | ok |
| niso_sts | LutaML Ruby (leptris adapter) | parse | 1 | 25.455 | 25.455 | 68.635 | 27095 | 63.3 | 2.390 | 8/8 | ok |
| niso_sts | LutaML Ruby (Nokogiri adapter) | parse | 1 | 24.391 | 24.391 | 96.409 | 19426 | 63.9 | 2.495 | 8/8 | ok |
| niso_sts | LutaML Ruby (leptris adapter) | serialize | 1 | 15.901 | 15.901 | 68.917 | 21758 | 64.6 | 3.875 | 14/14 | ok |
| niso_sts | LutaML Ruby (Nokogiri adapter) | serialize | 1 | 13.401 | 13.401 | 27.961 | 21742 | 65.2 | 4.598 | 14/14 | ok |
| niso_sts | LutaML Ruby (leptris adapter) | roundtrip | 1 | 36.797 | 36.797 | 143.959 | 48854 | 65.7 | 1.654 | 14/14 | ok |
| niso_sts | LutaML Ruby (Nokogiri adapter) | roundtrip | 1 | 42.172 | 42.172 | 153.037 | 41169 | 66.4 | 1.443 | 14/14 | ok |
| oscal_catalog | LutaML Ruby (leptris adapter) | parse | 1 | 101.624 | 101.624 | 459.020 | 91378 | 72.0 | 0.814 | 9/9 | ok |
| oscal_catalog | LutaML Ruby (Nokogiri adapter) | parse | 1 | 112.965 | 112.965 | 546.913 | 67474 | 72.5 | 0.732 | 9/9 | ok |
| oscal_catalog | LutaML Ruby (leptris adapter) | serialize | 1 | 50.636 | 50.636 | 164.008 | 76194 | 73.8 | 1.769 | 15/15 | ok |
| oscal_catalog | LutaML Ruby (Nokogiri adapter) | serialize | 1 | 50.859 | 50.859 | 206.906 | 76178 | 75.5 | 1.761 | 15/15 | ok |
| oscal_catalog | LutaML Ruby (leptris adapter) | roundtrip | 1 | 165.785 | 165.785 | 743.821 | 167573 | 79.8 | 0.499 | 15/15 | ok |
| oscal_catalog | LutaML Ruby (Nokogiri adapter) | roundtrip | 1 | 151.354 | 151.354 | 648.118 | 143653 | 79.5 | 0.546 | 15/15 | ok |
| ubl_invoice | LutaML Ruby (leptris adapter) | parse | 1 | 186.394 | 186.394 | 892.120 | 176594 | 85.9 | 0.514 | 9/9 | ok |
| ubl_invoice | LutaML Ruby (Nokogiri adapter) | parse | 1 | 182.735 | 182.735 | 964.775 | 132030 | 85.8 | 0.525 | 9/9 | ok |
| ubl_invoice | LutaML Ruby (leptris adapter) | serialize | 1 | 95.461 | 95.461 | 574.452 | 134611 | 87.1 | 1.277 | 16/16 | ok |
| ubl_invoice | LutaML Ruby (Nokogiri adapter) | serialize | 1 | 103.216 | 103.216 | 549.447 | 134595 | 88.4 | 1.181 | 16/16 | ok |
| ubl_invoice | LutaML Ruby (leptris adapter) | roundtrip | 1 | 274.244 | 274.244 | 1350.257 | 311206 | 104.1 | 0.350 | 16/16 | ok |
| ubl_invoice | LutaML Ruby (Nokogiri adapter) | roundtrip | 1 | 305.201 | 305.201 | 1692.761 | 266626 | 103.0 | 0.314 | 16/16 | ok |
| publication_lml_xml | LutaML Python (Rust bindings) | xml_roundtrip | 1 | 0.367 | 0.367 | 0.363 | - | 20.7 | - | 13/13 | ok |
| polyxml_book | PolyXML | roundtrip | 1 | 0.809 | 0.809 | 0.072 | - | 47.6 | 0.108 | 5/5 | ok |
| complex_fixtures | PolyXML | unsupported_probe | - | - | - | - | - | - | - | - | unsupported: PolyXML's schema-driven binding exposes scalar/nested/list fields; it does not model mixed content, comments, processing instructions, or... |

## Multi-language model generation and validation

One LML publication model compiled, generated, validated, and round-tripped across LutaML Ruby/Python/TypeScript/Rust lanes and Pydantic, msgspec, LinkML, and datamodel-code-generator.

Summary: 30 cases, 29 ok, 0 failed, 1 unsupported, 0 skipped; gates: 214 passed, 0 failed.

### Startup (fresh process)

| Lane / tool | Process wall ms | Import CPU ms | Peak RSS MiB | Status |
| --- | --- | --- | --- | --- |
| LutaML Ruby (LML) | 8175.712 | 1268.784 | - | ok |
| LutaML Python (Rust bindings) | 1496.777 | 9.192 | - | ok |
| LutaML Rust (lutaml-rs) | 29.496 | 0.000 | - | ok |
| LutaML TypeScript | 816.685 | 50.979 | - | ok |
| Pydantic | 1371.262 | 27.427 | - | ok |
| msgspec | 1467.286 | 19.183 | - | ok |
| LinkML | 16159.329 | 901.745 | - | ok |
| xsdata | 599.625 | 56.813 | - | ok |
| datamodel-code-generator | 938.583 | 17.100 | - | ok |

### Model generation and validation

| Workload | Lane / tool | Op | n | CPU median ms | Wall median ms | Allocs | Peak RSS MiB | Gates | Status |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| publication_lml | LutaML Ruby (LML) | compile | 1 | 10.599 | 146.740 | 24228 | 79.0 | 1/1 | ok |
| publication_lml | LutaML Ruby (LML) | generate | 1 | 8.646 | 65.053 | 20740 | 79.9 | 3/3 | ok |
| publication_lml | LutaML Ruby (LML) | parse_validate | 1 | 0.629 | 0.651 | 461 | 80.6 | 14/14 | ok |
| publication_lml | LutaML Ruby (LML) | generate_bundle | 1 | 5.363 | 6.219 | 11667 | 82.2 | 1/1 | ok |
| publication_lml | LutaML Python (Rust bindings) | generate | 1 | 0.904 | 1.161 | - | 19.9 | 1/1 | ok |
| publication_lml | LutaML Python (Rust bindings) | parse_validate | 1 | 0.395 | 0.421 | - | 21.4 | 16/16 | ok |
| publication_lml | LutaML Python (Rust bindings) | json_roundtrip | 1 | 0.221 | 0.572 | - | 21.4 | 13/13 | ok |
| publication_lml | LutaML Python (Rust bindings) | roundtrip | 1 | 0.322 | 0.433 | - | 21.7 | 13/13 | ok |
| publication_lml | LutaML Rust (lutaml-rs) | compile | 1 | 0.138 | 0.136 | 1476 | 3.2 | 1/1 | ok |
| publication_lml | LutaML Rust (lutaml-rs) | parse_validate | 1 | 0.166 | 0.177 | 3063 | 4.3 | 16/16 | ok |
| publication_lml | LutaML Rust (lutaml-rs) | json_roundtrip | 1 | 0.075 | 0.101 | 1517 | 4.4 | 13/13 | ok |
| publication_lml | LutaML Rust (lutaml-rs) | roundtrip | 1 | 0.243 | 0.245 | 5207 | 4.6 | 13/13 | ok |
| publication_lml | LutaML TypeScript | validate_bundle | 1 | 4.508 | 3.054 | - | 62.9 | 4/4 | ok |
| publication_lml | LutaML TypeScript | parse_validate | - | - | - | - | - | - | unsupported: The published lutaml TypeScript package validates LML bundles and emits model sources/codec generators; there is no in-package instance v... |
| publication_lml | Pydantic | parse_validate | 1 | 0.023 | 0.020 | - | 32.4 | 16/16 | ok |
| publication_lml | Pydantic | json_roundtrip | 1 | 0.007 | 0.006 | - | 32.5 | 13/13 | ok |
| publication_lml | msgspec | parse_validate | 1 | 0.024 | 199.498 | - | 22.1 | 16/16 | ok |
| publication_lml | msgspec | json_roundtrip | 1 | 0.005 | 0.001 | - | 22.2 | 13/13 | ok |
| publication_lml | LinkML | parse_validate | 1 | 8.539 | 137.764 | - | 110.1 | 16/16 | ok |
| publication_lml | LinkML | generate:generate_pydantic | 1 | 971.320 | 18398.269 | - | 110.4 | 3/3 | ok |
| publication_lml | datamodel-code-generator | parse_validate | 1 | 0.018 | 0.015 | - | 32.8 | 19/19 | ok |

## Standards import and generation

XSD to LML import and regeneration, unsupported-construct accounting, JSON Schema generation and validation, and NIST Metaschema datatype validation on LutaML; xsdata and datamodel-code-generator where executable.

Summary: 13 cases, 9 ok, 0 failed, 4 unsupported, 0 skipped; gates: 78 passed, 1 failed.

| Workload | Lane / tool | Phase | n | CPU median ms | Wall median ms | Allocs | Peak RSS MiB | Gates | Status |
| --- | --- | --- | --- | --- | --- | --- | --- | --- | --- |
| publication.xsd | LutaML Ruby (LML) | import | 1 | 12.151 | 20.397 | 7795 | 115.6 | 13/13 | ok |
| publication.xsd | LutaML Ruby (LML) | compile | 1 | 14.628 | 713.455 | 23641 | 115.6 | 13/13 | ok |
| publication.xsd | LutaML Ruby (LML) | generate_xsd | 1 | 0.882 | 0.888 | 563 | 115.6 | 13/13 | ok |
| publication.xsd | LutaML Ruby (LML) | parse_instance | 1 | 75.385 | 3150.633 | 80639 | 115.6 | 13/13 | ok |
| publication.xsd | LutaML Ruby (LML) | serialize_instance | 1 | 185.237 | 7327.631 | 233560 | 115.6 | 13/13 | ok |
| roundtrip.xsd | LutaML Ruby (LML) | import | 1 | 11.857 | 949.788 | 5698 | 116.5 | 11/11 | ok |
| roundtrip.xsd | LutaML Ruby (LML) | compile | 1 | 7.629 | 472.458 | 13185 | 116.5 | 11/11 | ok |
| roundtrip.xsd | LutaML Ruby (LML) | generate_xsd | 1 | 1.165 | 1.164 | 732 | 116.5 | 11/11 | ok |
| roundtrip.xsd | LutaML Ruby (LML) | parse_instance | 1 | 0.764 | 0.763 | 312 | 116.5 | 11/11 | ok |
| roundtrip.xsd | LutaML Ruby (LML) | serialize_instance | 1 | 1.373 | 1.374 | 634 | 116.5 | 11/11 | ok |
| publication-extensions.xsd | LutaML Ruby (LML) | xsd_unsupported | - | - | - | - | 115.5 | 11/11 | ok |
| publication-decimal.xsd | LutaML Ruby (LML) | xsd_decimal_limitation | - | - | - | - | 115.7 | 0/1 | unsupported: Lutaml::Lml::XsdImporter maps xs:decimal to Float, so values beyond binary64 precision lose digits. |
| publication.lml schema | LutaML Ruby (LML) | generate | 1 | 13.759 | 194.557 | 25686 | 114.6 | 3/3 | ok |
| publication.schema.json | LutaML Ruby (LML) | generate | 1 | 0.428 | 0.429 | 545 | 115.1 | 7/7 | ok |
| metaschema_datatypes | LutaML Ruby (LML) | validate | 1 | 29.675 | 403.728 | 8708 | 116.2 | 11/11 | ok |
| json_schema_import | LutaML Ruby (LML) | import | - | - | - | - | - | - | unsupported: JSON Schema and RELAX NG to LML importers are not available; only XSD to LML is implemented. |
| publication.xsd | xsdata | generate | 1 | 311.972 | 8039.911 | - | 31.7 | 16/16 | ok |
| publication.xsd | xsdata | parse | 1 | 17.584 | 1122.907 | - | 31.7 | 16/16 | ok |
| publication.xsd | xsdata | serialize | 1 | 17.804 | 963.034 | - | 31.7 | 16/16 | ok |
| publication-decimal.xsd | xsdata | generate | 1 | 260.026 | 6547.270 | - | 31.7 | 3/3 | ok |
| publication-decimal.xsd | xsdata | parse | 1 | 0.154 | 0.150 | - | 31.7 | 3/3 | ok |
| publication-decimal.xsd | xsdata | serialize | 1 | 0.310 | 0.309 | - | 31.7 | 3/3 | ok |
| publication.xsd | datamodel-code-generator | generate | 1 | 489.725 | 9452.284 | - | 19.9 | 3/3 | ok |
| publication.xsd | LutaML Python (Rust bindings) | xsd_import | - | - | - | - | - | - | unsupported: The Python lutaml bindings expose LML validation/compilation and instance codecs but no XSD schema importer or generator. |
| publication.xsd | LutaML Rust (lutaml-rs) | xsd_import | - | - | - | - | - | - | unsupported: lutaml-rs exposes the LML/portable runtime and codecs; it has no XSD schema importer or generator. |

## Correctness and fidelity gate failures

| Suite | Workload | Lane / tool | Gate | Expected | Actual |
| --- | --- | --- | --- | --- | --- |
| standards | publication-decimal.xsd | LutaML Ruby (LML) | xsd-decimal-exact | 12345678901234567890.5 | 1.2345678901234567e+19 |

## Unsupported cases and refusals

| Scope | Feature | Status | Reason | Evidence |
| --- | --- | --- | --- | --- |
| lane Fern (Fern-style API SDK generator) | Fern (Fern-style API SDK generator) | not_applicable | Fern generates API SDKs from API definitions; it does not consume LML or XSD model schemas, so it has no comparable data-binding workload. | excluded by scope |
| xml/complex_fixtures (PolyXML) | PolyXML on mixed-content and standards-style fixtures | unsupported | The features, NISO STS-like, OSCAL-like, and UBL-like fixtures carry mixed content, comments, processing instructions, and residue namespaces that PolyXML's schema does not repr... | fixtures: features.xml, niso-sts-like.xml, oscal-catalog-like.xml, ubl-invoice-like.xml |
| multilang/publication_lml (LutaML Ruby (LML)) | LML Ruby compiled validation of type constraint | unsupported | LML-compiled Ruby classes use lenient scalar casts and do not attach declared pattern or cardinality-bound constraints; the input is accepted. | accepted; facts={"id" => "pub-2026-002", "title" => "Invalid price type", "status" => "final", "issued" => "2026-12-31", "price" => "0.0"... |
| multilang/publication_lml (LutaML Ruby (LML)) | LML Ruby compiled validation of enum constraint | unsupported | LML-compiled Ruby classes use lenient scalar casts and do not attach declared pattern or cardinality-bound constraints; the input is accepted. | accepted; facts={"id" => "pub-2026-003", "title" => "Invalid status value", "status" => "published", "issued" => "2026-12-31", "price" =>... |
| multilang/publication_lml (LutaML Ruby (LML)) | LML Ruby compiled validation of cardinality constraint | unsupported | LML-compiled Ruby classes use lenient scalar casts and do not attach declared pattern or cardinality-bound constraints; the input is accepted. | accepted; facts={"id" => "pub-2026-004", "title" => "Invalid empty author collection", "status" => "draft", "issued" => "2026-12-31", "pr... |
| multilang/publication_lml (LutaML Ruby (LML)) | Lml.export_bundle over LML-compiled optional attributes | unsupported | LML-compiled optional attributes carry an explicit nil default, which the portable exporter refuses; bundle export falls back to the equivalent Ruby-declared model. | non_serializable_default: cannot export #<Module:0x000000013619e880>::Publication to LML: non_serializable_default (attribute price: defa... |
| multilang/publication_lml (LutaML TypeScript) | instance validation entry point in TypeScript | unsupported | available exports: ABSENT, ERROR_CODES, LML_BUNDLE_VERSION, LML_DOCUMENT_VERSION, LmlError, MANIFEST_VERSION, MAX_DECIMAL_DIGITS, PACKAGE_NAME, REPLAY_CORPUS_VERSION, RawFloat, ... | - |
| standards/publication.xsd (LutaML Ruby (LML)) | XSD regeneration for named complex types and nested model collections | unsupported | XsdSchema.generate emits an inline placeholder <xs:element name="item"> for a collection of a model without an explicit type_name; LML imported from named-type XSD does not carr... | regenerated XSD differs from source; item placeholders=1 |
| standards/publication.xsd (LutaML Ruby (LML)) | XSD import namespace qualification (elementFormDefault) | unsupported | Lutaml::Lml.from_xsd does not carry elementFormDefault="qualified" into the compiled LML namespace; emitted child elements are written with xmlns="" and land in no namespace. | generated instance tree differs from source; child elements with xmlns="": 2000 |
| standards/publication-extensions.xsd (LutaML Ruby (LML)) | XSD simpleContent | skipped_by_importer | Construct has no LML representation; the importer records and skips it. | source occurrences=1, regenerated occurrences=0 |
| standards/publication-extensions.xsd (LutaML Ruby (LML)) | XSD complexContent | skipped_by_importer | Construct has no LML representation; the importer records and skips it. | source occurrences=1, regenerated occurrences=0 |
| standards/publication-extensions.xsd (LutaML Ruby (LML)) | XSD any | skipped_by_importer | Construct has no LML representation; the importer records and skips it. | source occurrences=1, regenerated occurrences=0 |
| standards/publication-extensions.xsd (LutaML Ruby (LML)) | XSD anyAttribute | skipped_by_importer | Construct has no LML representation; the importer records and skips it. | source occurrences=1, regenerated occurrences=0 |
| standards/publication-extensions.xsd (LutaML Ruby (LML)) | XSD group | skipped_by_importer | Construct has no LML representation; the importer records and skips it. | source occurrences=2, regenerated occurrences=0 |
| standards/publication-extensions.xsd (LutaML Ruby (LML)) | XSD key | skipped_by_importer | Construct has no LML representation; the importer records and skips it. | source occurrences=1, regenerated occurrences=0 |
| standards/publication-extensions.xsd (LutaML Ruby (LML)) | XSD pattern | skipped_by_importer | Construct has no LML representation; the importer records and skips it. | source occurrences=1, regenerated occurrences=0 |
| standards/publication-extensions.xsd (LutaML Ruby (LML)) | XSD enumeration | skipped_by_importer | Construct has no LML representation; the importer records and skips it. | source occurrences=2, regenerated occurrences=0 |
| standards/publication-decimal.xsd (LutaML Ruby (LML)) | xs:decimal exact value on XSD import | unsupported | Lutaml::Lml::XsdImporter maps xs:decimal to Float, so values beyond binary64 precision lose digits. | xs:decimal imported as Float; parsed value "1.2345678901234567e+19" for 12345678901234567890.5 |
| standards/publication.lml schema (LutaML Ruby (LML)) | LML schema generation of enum constraint | unsupported | CompiledModel#to_json_schema emits property types but does not emit LML pattern/cardinality constraints, so this invalid input satisfies the generated schema. | invalid-enum accepted by generated schema |
| standards/publication.lml schema (LutaML Ruby (LML)) | LML schema generation of cardinality constraint | unsupported | CompiledModel#to_json_schema emits property types but does not emit LML pattern/cardinality constraints, so this invalid input satisfies the generated schema. | invalid-cardinality accepted by generated schema |
| standards/metaschema_datatypes (LutaML Ruby (LML)) | Metaschema definition/module import | unsupported | LutaML models NIST Metaschema simple datatypes but has no Metaschema module/definition importer. | Lutaml::Lml.respond_to?(:from_metaschema)=false |
| standards/metaschema_datatypes (LutaML Ruby (LML)) | Metaschema model.validate enforcement for Lutaml::Model::Type::IpV4Address | unsupported | The type answers valid? false, but it does not attach its pattern/bound as a type facet, so Serializable#validate accepts the invalid value. | Type.valid?("999.1.1.1")=false, model.validate errors=0 |
| standards/metaschema_datatypes (LutaML Ruby (LML)) | Metaschema model.validate enforcement for Lutaml::Model::Type::YearMonthDuration | unsupported | The type answers valid? false, but it does not attach its pattern/bound as a type facet, so Serializable#validate accepts the invalid value. | Type.valid?("P1DT2H")=false, model.validate errors=0 |
| standards/json_schema_import (LutaML Ruby (LML)) | JSON Schema to LML import | unsupported | The LML importer surface covers XSD only; JSON Schema importer is not implemented. | {"Lutaml::Lml.respond_to?(:from_json_schema)" => false, "Lutaml::Lml.respond_to?(:from_relaxng)" => false} |
| standards/publication.xsd (LutaML Python (Rust bindings)) | XSD schema import/generation in LutaML Python | unsupported | lutaml Python has no from_xsd/schema generation API; XSD import is Ruby-only. | has_from_xsd=False |
| standards/publication.xsd (LutaML Rust (lutaml-rs)) | XSD schema import/generation in LutaML Rust | unsupported | lutaml-rs 0.1.8 has no XSD schema compiler; schema import/generation is Ruby-only. | lutaml_rs::lml modules cover documents, parsing, runtime, codecs, transfer; no XSD module |

## Raw data and rerun

* Raw JSON: `benchmark/competitive/results/latest.json`
* Generated Markdown: `benchmark/competitive/results/latest.md`
* Rerun from a clean checkout:

```sh
bundle install
bundle exec ruby benchmark/competitive/run.rb --output-dir benchmark/competitive/results
```

See `benchmark/competitive/README.adoc` for competitor setup and flags.
