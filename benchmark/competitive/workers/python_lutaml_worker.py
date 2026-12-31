#!/usr/bin/env python3
"""LutaML Python (Rust bindings) worker for the competitive benchmark harness.

Invocation: python python_lutaml_worker.py JOB_JSON
The job JSON selects mode "startup" or "run"; the worker writes result JSON to
job["result_path"].
"""

from __future__ import annotations

import json
import os
import resource
import sys
import time
from pathlib import Path


def cpu_time() -> float:
    return time.process_time()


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


def write_result(path: str, value: dict) -> None:
    target = Path(path)
    target.parent.mkdir(parents=True, exist_ok=True)
    target.write_text(json.dumps(value) + "\n", encoding="utf-8")


def gate(name: str, passed: bool, expected, actual) -> dict:
    return {"name": name, "passed": bool(passed), "expected": expected, "actual": actual}


def normalize(value):
    if isinstance(value, (list, tuple)):
        return [normalize(item) for item in value]
    if isinstance(value, bool) or value is None:
        return value
    if isinstance(value, float):
        return str(value)
    return str(value) if not isinstance(value, str) else value


def lml_facts(obj) -> dict:
    if obj is None:
        return {}
    authors = getattr(obj, "authors", None) or []
    identifiers = getattr(obj, "identifiers", None) or []
    first_author = authors[0] if authors else None
    first_identifier = identifiers[0] if identifiers else None
    price = getattr(obj, "price", None)
    return {
        "id": getattr(obj, "id", None),
        "title": getattr(obj, "title", None),
        "status": normalize(getattr(obj, "status", None)),
        "issued": normalize(getattr(obj, "issued", None)),
        "price": normalize(price),
        "peer_reviewed": bool(getattr(obj, "peer_reviewed", None)),
        "author_count": len(authors),
        "first_author_name": getattr(first_author, "name", None),
        "first_author_orcid": getattr(first_author, "orcid", None),
        "first_author_orcid_present": getattr(first_author, "orcid", None) is not None,
        "identifier_count": len(identifiers),
        "first_identifier_scheme": getattr(first_identifier, "scheme", None),
        "first_identifier_value": getattr(first_identifier, "value", None),
    }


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


def startup(job: dict) -> None:
    t0 = cpu_time()
    import lutaml  # noqa: F401

    load_ms = (cpu_time() - t0) * 1000.0
    write_result(
        job["result_path"],
        {
            "worker": "python_lutaml",
            "mode": "startup",
            "load_cpu_ms": round(load_ms, 3),
            "python_version": sys.version.split()[0],
        },
    )


def run_case(spec: dict, scratch_dir: str) -> dict:
    import lutaml

    kind = spec["kind"]
    if kind == "capability_probe":
        probe = {
            "has_from_xsd": hasattr(lutaml, "from_xsd"),
            "exports": sorted(name for name in dir(lutaml) if not name.startswith("_")),
        }
        return {
            "id": spec["id"],
            "status": "unsupported",
            "skip_reason": "The Python lutaml bindings expose LML validation/compilation and "
                           "instance codecs but no XSD schema importer or generator.",
            "metrics": {},
            "facts": {},
            "artifacts": {},
            "gates": [],
            "unsupported": [
                {
                    "feature": "XSD schema import/generation in LutaML Python",
                    "status": "unsupported",
                    "reason": "lutaml Python has no from_xsd/schema generation API; XSD import is Ruby-only.",
                    "evidence": f"has_from_xsd={probe['has_from_xsd']}",
                }
            ],
        }
    lml_path = spec.get("lml_path")
    lml_source = Path(lml_path).read_text(encoding="utf-8") if lml_path else ""
    samples = int(spec.get("samples", 3))
    warmup = int(spec.get("warmup", 1))

    if kind == "lml_generate":
        rows, model = run_samples(
            warmup, samples, lambda: lutaml.compile(lml_source)
        )
        model = model or lutaml.compile(lml_source)
        classes = list(model.classes.keys()) if hasattr(model, "classes") else list(model.class_names)
        gates = [
            gate(
                "classes-present",
                all(name in classes for name in ["Publication", "Author", "Identifier"]),
                ["Publication", "Author", "Identifier"],
                sorted(classes),
            )
        ]
        return {
            "id": spec["id"],
            "status": "ok",
            "metrics": {
                "samples": rows,
                "peak_rss_kb": peak_rss_kb(),
                "class_count": len(classes),
            },
            "facts": {},
            "artifacts": {},
            "gates": gates,
            "unsupported": [],
        }

    model = lutaml.compile(lml_source)
    Publication = model.Publication

    if kind == "json_parse_validate":
        valid_text = Path(spec["valid_path"]).read_text(encoding="utf-8")
        parsed = None

        def parse_valid():
            nonlocal parsed
            obj = Publication.from_json(valid_text)
            obj.validate()
            parsed = obj
            return obj

        rows, _ = run_samples(warmup, samples, parse_valid)
        facts = lml_facts(parsed)
        gates = [gate("valid-accepted", True, True, True)]
        outcomes = {}
        for name, path in (spec.get("invalid_paths") or {}).items():
            text = Path(path).read_text(encoding="utf-8")
            try:
                obj = Publication.from_json(text)
                obj.validate()
                outcomes[name] = {"rejected": False, "detail": f"accepted facts={lml_facts(obj)}"}
            except Exception as exc:  # noqa: BLE001
                outcomes[name] = {
                    "rejected": True,
                    "detail": f"rejected: {type(exc).__name__}: {exc}",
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
        valid_text = Path(spec["valid_path"]).read_text(encoding="utf-8")
        parsed = Publication.from_json(valid_text)
        rows, out_text = run_samples(warmup, samples, parsed.to_json)
        out_path = Path(scratch_dir) / f"{safe_id(spec)}.out.json"
        out_path.write_text(out_text, encoding="utf-8")
        reparsed = Publication.from_json(out_text)
        facts = lml_facts(parsed)
        gates = [
            gate("json-roundtrip-stable", lml_facts(reparsed) == facts, facts, lml_facts(reparsed))
        ]
        return {
            "id": spec["id"],
            "status": "ok",
            "metrics": {
                "samples": rows,
                "peak_rss_kb": peak_rss_kb(),
                "output_bytes": len(out_text.encode("utf-8")),
            },
            "facts": facts,
            "artifacts": {"output_path": str(out_path)},
            "gates": gates,
            "unsupported": [],
        }

    if kind == "xml_roundtrip":
        xml_text = Path(spec["xml_path"]).read_text(encoding="utf-8")
        parsed = None

        def parse_and_emit():
            nonlocal parsed
            obj = Publication.from_xml(xml_text)
            parsed = obj
            return obj.to_xml()

        rows, out_text = run_samples(warmup, samples, parse_and_emit)
        out_path = Path(scratch_dir) / f"{safe_id(spec)}.out.xml"
        out_path.write_text(out_text, encoding="utf-8")
        gates = [gate("xml-output-produced", bool(out_text), True, len(out_text))]
        return {
            "id": spec["id"],
            "status": "ok",
            "metrics": {
                "samples": rows,
                "peak_rss_kb": peak_rss_kb(),
                "output_bytes": len(out_text.encode("utf-8")),
            },
            "facts": lml_facts(parsed),
            "artifacts": {"output_path": str(out_path)},
            "gates": gates,
            "unsupported": [],
        }

    raise ValueError(f"unknown kind {kind!r}")


def main() -> None:
    job = json.loads(Path(sys.argv[1]).read_text(encoding="utf-8"))
    if job.get("mode") == "startup":
        startup(job)
        return
    cases = []
    scratch_dir = job["scratch_dir"]
    for spec in job.get("cases", []):
        try:
            cases.append(run_case(spec, scratch_dir))
        except Exception as exc:  # noqa: BLE001
            cases.append(failed_case(spec, exc))
    import lutaml

    version = None
    try:
        from importlib.metadata import version as pkg_version

        version = pkg_version("lutaml")
    except Exception:  # noqa: BLE001
        pass
    write_result(
        job["result_path"],
        {
            "worker": "python_lutaml",
            "tool_version": version,
            "capabilities": getattr(lutaml, "capabilities", lambda: [])(),
            "cases": cases,
        },
    )


if __name__ == "__main__":
    main()
