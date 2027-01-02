#!/usr/bin/env python3
"""Python competitor workers for the competitive benchmark harness.

Supported tools: pydantic, msgspec, linkml, xsdata, datamodel_codegen.
Invocation: python python_competitors_worker.py JOB_JSON
"""

from __future__ import annotations

from typing import Annotated, Literal, Optional

import importlib.util
import json
import os
import resource
import shutil
import subprocess
import sys
import time
from pathlib import Path
from typing import Any


def cpu_time() -> float:
    return time.process_time()


def children_cpu_time() -> float:
    usage = resource.getrusage(resource.RUSAGE_CHILDREN)
    return usage.ru_utime + usage.ru_stime


def peak_rss_kb() -> int | None:
    try:
        usage = resource.getrusage(resource.RUSAGE_SELF).ru_maxrss
    except Exception:
        return None
    if sys.platform == "darwin":
        return int(usage / 1024)
    return int(usage)


def run_samples(warmup: int, samples: int, func):
    for _ in range(warmup):
        func()
    rows = []
    last = None
    for _ in range(samples):
        cpu0 = cpu_time()
        wall0 = time.perf_counter()
        last = func()
        wall1 = time.perf_counter()
        cpu1 = cpu_time()
        rows.append(
            {
                "wall_ms": round((wall1 - wall0) * 1000.0, 3),
                "cpu_ms": round((cpu1 - cpu0) * 1000.0, 3),
                "allocs": None,
            }
        )
    return rows, last


def run_cli(cmd: list[str], cwd: str | None = None, timeout: int = 240):
    cpu0 = children_cpu_time()
    wall0 = time.perf_counter()
    env = os.environ.copy()
    bin_dir = str(Path(sys.executable).parent)
    if bin_dir not in env.get("PATH", "").split(os.pathsep):
        env["PATH"] = bin_dir + os.pathsep + env.get("PATH", "")
    try:
        proc = subprocess.run(
            cmd,
            cwd=cwd,
            capture_output=True,
            text=True,
            timeout=timeout,
            check=False,
            env=env,
        )
    except subprocess.TimeoutExpired as exc:
        return {
            "ok": False,
            "timed_out": True,
            "exitstatus": None,
            "stdout": exc.stdout or "",
            "stderr": f"timed out after {timeout}s",
            "cpu_ms": round((children_cpu_time() - cpu0) * 1000.0, 3),
            "wall_ms": round((time.perf_counter() - wall0) * 1000.0, 3),
        }
    return {
        "ok": proc.returncode == 0,
        "timed_out": False,
        "exitstatus": proc.returncode,
        "stdout": proc.stdout,
        "stderr": proc.stderr,
        "cpu_ms": round((children_cpu_time() - cpu0) * 1000.0, 3),
        "wall_ms": round((time.perf_counter() - wall0) * 1000.0, 3),
    }


def write_result(path: str, value: dict) -> None:
    target = Path(path)
    target.parent.mkdir(parents=True, exist_ok=True)
    target.write_text(json.dumps(value) + "\n", encoding="utf-8")


def gate(name: str, passed: bool, expected, actual) -> dict:
    return {"name": name, "passed": bool(passed), "expected": expected, "actual": actual}


def safe_id(spec: dict) -> str:
    return "".join(ch if ch.isalnum() or ch in "-_." else "_" for ch in spec.get("id", "case"))


def failed_case(spec: dict, error: Exception) -> dict:
    return {
        "id": spec.get("id"),
        "status": "failed",
        "errors": [f"{type(error).__name__}: {error}"],
        "metrics": {},
        "facts": {},
        "artifacts": {},
        "gates": [],
        "unsupported": [],
    }


def str_value(value) -> str | None:
    if value is None:
        return None
    return str(value)


def lml_facts_dict(data: dict) -> dict:
    authors = data.get("authors") or []
    identifiers = data.get("identifiers") or []
    first_author = authors[0] if authors else {}
    first_identifier = identifiers[0] if identifiers else {}
    price = data.get("price")
    return {
        "id": data.get("id"),
        "title": data.get("title"),
        "status": str_value(data.get("status")),
        "issued": str_value(data.get("issued")),
        "price": str(price) if price is not None else None,
        "peer_reviewed": bool(data.get("peer_reviewed")),
        "author_count": len(authors),
        "first_author_name": first_author.get("name"),
        "first_author_orcid": first_author.get("orcid"),
        "identifier_count": len(identifiers),
        "first_identifier_scheme": first_identifier.get("scheme"),
        "first_identifier_value": first_identifier.get("value"),
    }


# ------------------------------------------------------------------- pydantic


def pydantic_models():
    import datetime
    from typing import Literal, Optional

    from pydantic import BaseModel, ConfigDict, Field

    class Author(BaseModel):
        model_config = ConfigDict(extra="forbid")
        name: str
        orcid: Optional[str] = None

    class Identifier(BaseModel):
        model_config = ConfigDict(extra="forbid")
        scheme: Literal["doi", "isbn", "urn"]
        value: str

    class Publication(BaseModel):
        model_config = ConfigDict(extra="forbid")
        id: str
        title: str
        status: Literal["draft", "review", "final"]
        issued: datetime.date
        price: float
        peer_reviewed: bool
        authors: list[Author] = Field(min_length=1)
        identifiers: list[Identifier] = Field(default_factory=list)

    return Publication


def pydantic_case(spec: dict, scratch_dir: str) -> dict:
    Publication = pydantic_models()
    kind = spec["kind"]
    samples = int(spec.get("samples", 3))
    warmup = int(spec.get("warmup", 1))
    valid_text = Path(spec["valid_path"]).read_text(encoding="utf-8")

    if kind == "json_parse_validate":
        rows, parsed = run_samples(
            warmup, samples, lambda: Publication.model_validate_json(valid_text)
        )
        facts = lml_facts_dict(parsed.model_dump(mode="json"))
        gates = [gate("valid-accepted", True, True, True)]
        outcomes = {}
        for name, path in (spec.get("invalid_paths") or {}).items():
            text = Path(path).read_text(encoding="utf-8")
            try:
                obj = Publication.model_validate_json(text)
                outcomes[name] = {
                    "rejected": False,
                    "detail": f"accepted: {lml_facts_dict(obj.model_dump(mode='json'))}",
                }
            except Exception as exc:  # noqa: BLE001
                outcomes[name] = {
                    "rejected": True,
                    "detail": f"rejected: {type(exc).__name__}: {str(exc).splitlines()[0]}",
                }
            gates.append(
                gate(
                    f"invalid-{name}-rejected",
                    outcomes[name]["rejected"],
                    True,
                    outcomes[name]["detail"],
                )
            )
        return {
            "id": spec["id"],
            "status": "ok",
            "metrics": {"samples": rows, "peak_rss_kb": peak_rss_kb()},
            "facts": facts,
            "artifacts": {},
            "gates": gates,
            "unsupported": [],
            "validation_outcomes": outcomes,
        }

    if kind == "json_roundtrip":
        parsed = Publication.model_validate_json(valid_text)
        rows, text = run_samples(warmup, samples, parsed.model_dump_json)
        out_path = Path(scratch_dir) / f"{safe_id(spec)}.out.json"
        out_path.write_text(text, encoding="utf-8")
        facts = lml_facts_dict(parsed.model_dump(mode="json"))
        reparsed = Publication.model_validate_json(text)
        gates = [
            gate(
                "json-roundtrip-stable",
                lml_facts_dict(reparsed.model_dump(mode="json")) == facts,
                facts,
                lml_facts_dict(reparsed.model_dump(mode="json")),
            )
        ]
        return {
            "id": spec["id"],
            "status": "ok",
            "metrics": {
                "samples": rows,
                "peak_rss_kb": peak_rss_kb(),
                "output_bytes": len(text.encode("utf-8")),
            },
            "facts": facts,
            "artifacts": {"output_path": str(out_path)},
            "gates": gates,
            "unsupported": [],
        }

    raise ValueError(f"unknown pydantic kind {kind!r}")


# -------------------------------------------------------------------- msgspec


def msgspec_models():
    import msgspec

    # With postponed (string) annotations, msgspec resolves field types from
    # the class module globals, so make the module visible there.
    globals()["msgspec"] = msgspec

    class Author(msgspec.Struct, forbid_unknown_fields=True):
        name: str
        orcid: Optional[str] = None

    globals()["Author"] = Author

    class Identifier(msgspec.Struct, forbid_unknown_fields=True):
        scheme: Literal["doi", "isbn", "urn"]
        value: str

    globals()["Identifier"] = Identifier

    class Publication(msgspec.Struct, forbid_unknown_fields=True):
        id: str
        title: str
        status: Literal["draft", "review", "final"]
        issued: str
        price: float
        peer_reviewed: bool
        authors: Annotated[list[Author], msgspec.Meta(min_length=1)]
        identifiers: list[Identifier] = msgspec.field(default_factory=list)

    return Publication


def msgspec_case(spec: dict, scratch_dir: str) -> dict:
    import msgspec

    Publication = msgspec_models()
    kind = spec["kind"]
    samples = int(spec.get("samples", 3))
    warmup = int(spec.get("warmup", 1))
    valid_text = Path(spec["valid_path"]).read_text(encoding="utf-8")
    decoder = msgspec.json.Decoder(Publication)

    if kind == "json_parse_validate":
        rows, parsed = run_samples(warmup, samples, lambda: decoder.decode(valid_text))
        facts = lml_facts_dict(msgspec.to_builtins(parsed))
        gates = [gate("valid-accepted", True, True, True)]
        outcomes = {}
        for name, path in (spec.get("invalid_paths") or {}).items():
            text = Path(path).read_text(encoding="utf-8")
            try:
                obj = decoder.decode(text)
                outcomes[name] = {
                    "rejected": False,
                    "detail": f"accepted: {lml_facts_dict(msgspec.to_builtins(obj))}",
                }
            except Exception as exc:  # noqa: BLE001
                outcomes[name] = {
                    "rejected": True,
                    "detail": f"rejected: {type(exc).__name__}: {str(exc).splitlines()[0]}",
                }
            gates.append(
                gate(
                    f"invalid-{name}-rejected",
                    outcomes[name]["rejected"],
                    True,
                    outcomes[name]["detail"],
                )
            )
        return {
            "id": spec["id"],
            "status": "ok",
            "metrics": {"samples": rows, "peak_rss_kb": peak_rss_kb()},
            "facts": facts,
            "artifacts": {},
            "gates": gates,
            "unsupported": [],
            "validation_outcomes": outcomes,
        }

    if kind == "json_roundtrip":
        parsed = decoder.decode(valid_text)
        rows, encoded = run_samples(warmup, samples, lambda: msgspec.json.encode(parsed))
        text = encoded.decode("utf-8") if isinstance(encoded, (bytes, bytearray)) else str(encoded)
        out_path = Path(scratch_dir) / f"{safe_id(spec)}.out.json"
        out_path.write_text(text, encoding="utf-8")
        facts = lml_facts_dict(msgspec.to_builtins(parsed))
        reparsed = decoder.decode(text)
        gates = [
            gate(
                "json-roundtrip-stable",
                lml_facts_dict(msgspec.to_builtins(reparsed)) == facts,
                facts,
                lml_facts_dict(msgspec.to_builtins(reparsed)),
            )
        ]
        return {
            "id": spec["id"],
            "status": "ok",
            "metrics": {
                "samples": rows,
                "peak_rss_kb": peak_rss_kb(),
                "output_bytes": len(text.encode("utf-8")),
            },
            "facts": facts,
            "artifacts": {"output_path": str(out_path)},
            "gates": gates,
            "unsupported": [],
        }

    raise ValueError(f"unknown msgspec kind {kind!r}")


# --------------------------------------------------------------------- linkml


def linkml_errors(report) -> list[str]:
    messages = []
    for result in getattr(report, "results", []) or []:
        severity = str(getattr(result, "severity", ""))
        if "ERROR" in severity.upper():
            messages.append(str(getattr(result, "message", result)))
    return messages


def linkml_case(spec: dict, scratch_dir: str) -> dict:
    from linkml.validator import validate

    kind = spec["kind"]
    samples = int(spec.get("samples", 3))
    warmup = int(spec.get("warmup", 1))
    schema_path = spec["schema_path"]
    target_class = spec.get("target_class", "Publication")

    if kind == "json_parse_validate":
        valid = json.loads(Path(spec["valid_path"]).read_text(encoding="utf-8"))

        def validate_payload(payload):
            report = validate(payload, schema_path, target_class=target_class)
            return linkml_errors(report)

        rows, errors = run_samples(warmup, samples, lambda: validate_payload(valid))
        facts = lml_facts_dict(valid)
        gates = [gate("valid-accepted", not errors, [], errors)]
        outcomes = {}
        for name, path in (spec.get("invalid_paths") or {}).items():
            payload = json.loads(Path(path).read_text(encoding="utf-8"))
            invalid_errors = validate_payload(payload)
            rejected = bool(invalid_errors)
            outcomes[name] = {
                "rejected": rejected,
                "detail": "; ".join(invalid_errors)[:500] if rejected else "accepted",
            }
            gates.append(
                gate(
                    f"invalid-{name}-rejected",
                    rejected,
                    True,
                    outcomes[name]["detail"],
                )
            )
        return {
            "id": spec["id"],
            "status": "ok",
            "metrics": {"samples": rows, "peak_rss_kb": peak_rss_kb()},
            "facts": facts,
            "artifacts": {},
            "gates": gates,
            "unsupported": [],
            "validation_outcomes": outcomes,
        }

    if kind == "generate_model":
        generator = shutil.which("gen-pydantic")
        if not generator:
            candidate = Path(sys.executable).parent / "gen-pydantic"
            generator = str(candidate) if candidate.exists() else None
        if not generator:
            return {
                "id": spec["id"],
                "status": "skipped",
                "skip_reason": "gen-pydantic executable not found next to Python or on PATH",
                "metrics": {},
                "facts": {},
                "artifacts": {},
                "gates": [],
                "unsupported": [],
            }
        out_path = Path(spec.get("output_path") or (Path(scratch_dir) / f"{safe_id(spec)}.py"))
        cli = run_cli([generator, schema_path], cwd=scratch_dir)
        if cli["ok"]:
            out_path.write_text(cli["stdout"], encoding="utf-8")
        source = out_path.read_text(encoding="utf-8") if out_path.exists() else ""
        syntax_ok = False
        try:
            compile(source, str(out_path), "exec")
            syntax_ok = True
        except SyntaxError:
            syntax_ok = False
        gates = [
            gate("generation-cli-ok", cli["ok"], True, cli["exitstatus"]),
            gate("expected-class-emitted", "class Publication" in source, True,
                 "class Publication" in source),
            gate("generated-source-compiles", syntax_ok, True, syntax_ok),
        ]
        return {
            "id": spec["id"],
            "status": "ok" if cli["ok"] else "failed",
            "errors": [] if cli["ok"] else [cli["stderr"][-1000:]],
            "metrics": {
                "phases": {
                    "generate_pydantic": {
                        "wall_ms": cli["wall_ms"],
                        "cpu_ms": cli["cpu_ms"],
                    }
                },
                "peak_rss_kb": peak_rss_kb(),
                "output_bytes": len(source.encode("utf-8")),
            },
            "facts": {},
            "artifacts": {"output_path": str(out_path)} if out_path.exists() else {},
            "gates": gates,
            "unsupported": [],
        }

    raise ValueError(f"unknown linkml kind {kind!r}")


# --------------------------------------------------------------------- xsdata


def xsdata_case(spec: dict, scratch_dir: str) -> dict:
    from xsdata.formats.dataclass.parsers import XmlParser
    from xsdata.formats.dataclass.serializers import XmlSerializer

    kind = spec["kind"]
    samples = int(spec.get("samples", 3))
    warmup = int(spec.get("warmup", 1))
    xsd_path = spec["xsd_path"]
    instance_path = spec["instance_path"]
    package = spec.get("package", "generated")
    workdir = Path(scratch_dir) / f"{safe_id(spec)}-xsdata"
    workdir.mkdir(parents=True, exist_ok=True)
    cli_bin = shutil.which("xsdata") or str(Path(sys.executable).parent / "xsdata")
    gen = run_cli([cli_bin, "generate", xsd_path, "--package", package], cwd=str(workdir))
    if not gen["ok"]:
        return {
            "id": spec["id"],
            "status": "failed",
            "errors": [f"xsdata generate failed: {gen['stderr'] or gen['stdout']}"],
            "metrics": {"phases": {"generate": gen}, "peak_rss_kb": peak_rss_kb()},
            "facts": {},
            "artifacts": {},
            "gates": [],
            "unsupported": [],
        }

    sys.path.insert(0, str(workdir))
    module = importlib.import_module(f"{package}.publication")
    root_cls = None
    for name in dir(module):
        candidate = getattr(module, name)
        if isinstance(candidate, type) and hasattr(candidate, "Meta"):
            meta = candidate.Meta
            if getattr(meta, "name", None) == "catalog":
                root_cls = candidate
                break
    if root_cls is None:
        root_cls = getattr(module, "Catalog", None) or getattr(module, "CatalogType", None)
    if root_cls is None:
        raise RuntimeError(f"could not find root class in {package}.publication")

    parser = XmlParser()
    rows_parse, obj = run_samples(
        warmup, samples, lambda: parser.parse(instance_path, root_cls)
    )
    rows_serialize, output = run_samples(
        warmup, samples, lambda: XmlSerializer().render(obj)
    )
    if kind == "xsdata_roundtrip":
        out_path = Path(scratch_dir) / f"{safe_id(spec)}.out.xml"
        out_path.write_text(output, encoding="utf-8")
    elif kind == "xsdata_decimal":
        out_path = None
    else:
        raise ValueError(f"unknown xsdata kind {kind!r}")

    publications = getattr(obj, "publication", None) or []
    first = publications[0] if publications else None
    authors = getattr(first, "author", None) or [] if first else []
    identifiers = getattr(first, "identifier", None) or [] if first else []
    price = getattr(first, "price", None) if first else None
    facts = {
        "catalog_version": getattr(obj, "version", None),
        "publication_count": len(publications),
        "first_id": getattr(first, "id", None),
        "first_title": getattr(first, "title", None),
        "first_status": getattr(first, "status", None),
        "first_issued": str(getattr(first, "issued", "")) if first else None,
        "first_price": str(price) if price is not None else None,
        "first_author_count": len(authors),
        "first_author_name": getattr(authors[0], "name", None) if authors else None,
        "first_identifier_count": len(identifiers),
        "first_identifier_value": (
            getattr(identifiers[0], "value", None) if identifiers else None
        ),
    }
    gates = [
        gate("xsdata-generation-ok", True, True, gen["exitstatus"]),
        gate("root-class-found", True, root_cls.__name__, root_cls.__name__),
    ]
    return {
        "id": spec["id"],
        "status": "ok",
        "metrics": {
            "phases": {
                "generate": {
                    "wall_ms": gen["wall_ms"],
                    "cpu_ms": gen["cpu_ms"],
                },
                "parse": summarize_rows(rows_parse),
                "serialize": summarize_rows(rows_serialize),
            },
            "samples": rows_parse,
            "serialize_samples": rows_serialize,
            "peak_rss_kb": peak_rss_kb(),
            "output_bytes": len(output.encode("utf-8")),
        },
        "facts": facts,
        "artifacts": {"output_path": str(out_path)} if out_path else {},
        "gates": gates,
        "unsupported": [],
    }


def summarize_rows(rows: list[dict]) -> dict:
    cpu = sorted(r["cpu_ms"] for r in rows)
    wall = sorted(r["wall_ms"] for r in rows)
    mid = len(cpu) // 2
    median_cpu = cpu[mid] if len(cpu) % 2 else (cpu[mid - 1] + cpu[mid]) / 2
    median_wall = wall[mid] if len(wall) % 2 else (wall[mid - 1] + wall[mid]) / 2
    return {
        "samples": rows,
        "median_cpu_ms": median_cpu,
        "min_cpu_ms": min(cpu),
        "median_wall_ms": median_wall,
    }


# ----------------------------------------------------------- datamodel-codegen


def datamodel_case(spec: dict, scratch_dir: str) -> dict:
    kind = spec["kind"]
    samples = int(spec.get("samples", 3))
    warmup = int(spec.get("warmup", 1))
    schema_path = spec["schema_path"]
    schema_kind = spec.get("schema_kind", "json_schema")
    cli_bin = shutil.which("datamodel-codegen") or str(
        Path(sys.executable).parent / "datamodel-codegen"
    )
    out_path = Path(scratch_dir) / f"{safe_id(spec)}.model.py"
    cmd = [cli_bin, "--input", schema_path, "--output", str(out_path),
           "--input-file-type",
           "jsonschema" if schema_kind == "json_schema" else "xmlschema"]
    gen = run_cli(cmd, cwd=scratch_dir)
    if not gen["ok"]:
        return {
            "id": spec["id"],
            "status": "failed",
            "errors": [f"datamodel-codegen failed: {gen['stderr'] or gen['stdout']}"],
            "metrics": {"phases": {"generate": gen}, "peak_rss_kb": peak_rss_kb()},
            "facts": {},
            "artifacts": {},
            "gates": [],
            "unsupported": [],
        }
    source = out_path.read_text(encoding="utf-8") if out_path.exists() else ""
    gates = [
        gate("generation-cli-ok", True, True, gen["exitstatus"]),
        gate("output-nonempty", bool(source.strip()), True, len(source.encode("utf-8"))),
    ]

    if kind == "generate_model":
        syntax_ok = True
        try:
            compile(source, str(out_path), "exec")
        except SyntaxError:
            syntax_ok = False
        gates.append(gate("generated-source-compiles", syntax_ok, True, syntax_ok))
        return {
            "id": spec["id"],
            "status": "ok",
            "metrics": {
                "phases": {
                    "generate": {
                        "wall_ms": gen["wall_ms"],
                        "cpu_ms": gen["cpu_ms"],
                    }
                },
                "peak_rss_kb": peak_rss_kb(),
                "output_bytes": len(source.encode("utf-8")),
            },
            "facts": {},
            "artifacts": {"output_path": str(out_path)},
            "gates": gates,
            "unsupported": [],
        }

    if kind == "validate_from_schema":
        module_name = f"dmc_{safe_id(spec).replace('-', '_')}"
        module_spec = importlib.util.spec_from_file_location(module_name, out_path)
        module = importlib.util.module_from_spec(module_spec)
        sys.modules[module_name] = module
        module_spec.loader.exec_module(module)
        model_cls = getattr(module, spec.get("model_class", "Publication"), None)
        if model_cls is None:
            classes = [
                value
                for value in vars(module).values()
                if isinstance(value, type)
                and getattr(value, "__module__", None) == module.__name__
                and hasattr(value, "model_validate_json")
            ]
            preferred = next(
                (
                    cls
                    for cls in classes
                    if "Publication" in cls.__name__
                    and "Author" not in cls.__name__
                    and "Identifier" not in cls.__name__
                ),
                None,
            )
            model_cls = preferred or (classes[0] if classes else None)
        if model_cls is None:
            raise RuntimeError("no pydantic model class found in generated module")
        gates.append(gate("generated-model-class", True, spec.get("model_class", "Publication"),
                          model_cls.__name__))
        valid_text = Path(spec["valid_path"]).read_text(encoding="utf-8")
        rows, parsed = run_samples(
            warmup, samples, lambda: model_cls.model_validate_json(valid_text)
        )
        dumped = parsed.model_dump(mode="json") if hasattr(parsed, "model_dump") else parsed
        facts = lml_facts_dict(dumped)
        gates.append(gate("valid-accepted", True, True, True))
        outcomes = {}
        for name, path in (spec.get("invalid_paths") or {}).items():
            text = Path(path).read_text(encoding="utf-8")
            try:
                obj = model_cls.model_validate_json(text)
                outcomes[name] = {
                    "rejected": False,
                    "detail": f"accepted: {lml_facts_dict(obj.model_dump(mode='json'))}",
                }
            except Exception as exc:  # noqa: BLE001
                outcomes[name] = {
                    "rejected": True,
                    "detail": f"rejected: {type(exc).__name__}: {str(exc).splitlines()[0]}",
                }
            gates.append(gate(f"invalid-{name}-rejected", outcomes[name]["rejected"],
                              True, outcomes[name]["detail"]))
        return {
            "id": spec["id"],
            "status": "ok",
            "metrics": {
                "phases": {
                    "generate": {
                        "wall_ms": gen["wall_ms"],
                        "cpu_ms": gen["cpu_ms"],
                    },
                    "validate": summarize_rows(rows),
                },
                "samples": rows,
                "peak_rss_kb": peak_rss_kb(),
            },
            "facts": facts,
            "artifacts": {"output_path": str(out_path)},
            "gates": gates,
            "unsupported": [],
            "validation_outcomes": outcomes,
        }

    raise ValueError(f"unknown datamodel kind {kind!r}")


# ----------------------------------------------------------------------- main


def startup(job: dict) -> None:
    tool = job["tool"]
    t0 = cpu_time()
    if tool == "pydantic":
        import pydantic  # noqa: F401
    elif tool == "msgspec":
        import msgspec  # noqa: F401
    elif tool == "linkml":
        from linkml.validator import validate  # noqa: F401
    elif tool == "xsdata":
        from xsdata.formats.dataclass.parsers import XmlParser  # noqa: F401
    elif tool == "datamodel_codegen":
        import datamodel_code_generator  # noqa: F401
    else:
        raise ValueError(f"unknown tool {tool!r}")
    load_ms = (cpu_time() - t0) * 1000.0
    write_result(
        job["result_path"],
        {
            "worker": "python_competitors",
            "mode": "startup",
            "tool": tool,
            "load_cpu_ms": round(load_ms, 3),
            "python_version": sys.version.split()[0],
        },
    )


def run_case(tool: str, spec: dict, scratch_dir: str) -> dict:
    if tool == "pydantic":
        return pydantic_case(spec, scratch_dir)
    if tool == "msgspec":
        return msgspec_case(spec, scratch_dir)
    if tool == "linkml":
        return linkml_case(spec, scratch_dir)
    if tool == "xsdata":
        return xsdata_case(spec, scratch_dir)
    if tool == "datamodel_codegen":
        return datamodel_case(spec, scratch_dir)
    raise ValueError(f"unknown tool {tool!r}")


def main() -> None:
    job = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
    if job.get("mode") == "startup":
        startup(job)
        return
    tool = job["tool"]
    cases = []
    for spec in job.get("cases", []):
        try:
            cases.append(run_case(tool, spec, job["scratch_dir"]))
        except Exception as exc:  # noqa: BLE001
            cases.append(failed_case(spec, exc))
    write_result(
        job["result_path"],
        {"worker": "python_competitors", "tool": tool, "cases": cases},
    )


if __name__ == "__main__":
    main()
