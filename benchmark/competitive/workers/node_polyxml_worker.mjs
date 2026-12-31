// Node worker for the PolyXML competitor package.
//
// Invocation: node node_polyxml_worker.mjs JOB_JSON
// PolyXML exposes a schema-driven XML data-binding engine. The worker probes
// the installed package surface and records unsupported fixture shapes
// explicitly rather than guessing.

import { createRequire } from "node:module";
import { existsSync, readFileSync, mkdirSync, writeFileSync } from "node:fs";
import path from "node:path";
import { pathToFileURL } from "node:url";

function cpuMs() {
  const usage = process.cpuUsage();
  return (usage.user + usage.system) / 1000;
}

function writeResult(resultPath, value) {
  mkdirSync(path.dirname(resultPath), { recursive: true });
  writeFileSync(resultPath, `${JSON.stringify(value)}\n`, "utf8");
}

function gate(name, passed, expected, actual) {
  return { name, passed: Boolean(passed), expected, actual };
}

function failedCase(spec, error) {
  return {
    id: spec.id,
    status: "failed",
    errors: [`${error?.name || "Error"}: ${error?.message || error}`],
    metrics: {},
    facts: {},
    artifacts: {},
    gates: [],
    unsupported: [],
  };
}

async function loadPolyxml() {
  const nodeModules = process.env.BENCH_NODE_MODULES;
  const candidates = ["@polyxml/node", "polyxml"];
  if (nodeModules) {
    for (const name of candidates) {
      const dir = path.join(nodeModules, ...name.split("/"));
      const pkgPath = path.join(dir, "package.json");
      if (!existsSync(pkgPath)) continue;
      const pkg = JSON.parse(readFileSync(pkgPath, "utf8"));
      let rel = pkg.main || "index.js";
      const exp = pkg.exports;
      if (exp) {
        const root = exp["."] ?? exp;
        if (typeof root === "string") rel = root;
        else if (root) rel = root.import || root.default || root.require || root.node || rel;
      }
      const entry = path.join(dir, rel);
      if (!existsSync(entry)) continue;
      try {
        const mod = await import(pathToFileURL(entry).href);
        return { name, mod, version: pkg.version || null, entry };
      } catch (error) {
        return {
          name,
          mod: null,
          version: pkg.version || null,
          entry,
          loadError: error.message,
        };
      }
    }
  }
  for (const name of candidates) {
    try {
      const mod = await import(name);
      return { name, mod, version: null, entry: "bare" };
    } catch (error) {
      // try next candidate
    }
  }
  throw new Error("PolyXML package not found in BENCH_NODE_MODULES or module path");
}

function resolveApi(mod) {
  const m = mod?.default && Object.keys(mod).length <= 2 ? { ...mod, ...mod.default } : mod;
  return m;
}

function runSamples(warmup, samples, fn) {
  for (let i = 0; i < warmup; i += 1) fn();
  const rows = [];
  let last = null;
  for (let i = 0; i < samples; i += 1) {
    const cpu0 = cpuMs();
    const wall0 = performance.now();
    last = fn();
    const wall1 = performance.now();
    const cpu1 = cpuMs();
    rows.push({
      wall_ms: Number((wall1 - wall0).toFixed(3)),
      cpu_ms: Number((cpu1 - cpu0).toFixed(3)),
      allocs: null,
    });
  }
  return { rows, last };
}

async function startup(job) {
  const t0 = cpuMs();
  const loaded = await loadPolyxml();
  const loadMs = cpuMs() - t0;
  const api = loaded.mod ? resolveApi(loaded.mod) : {};
  writeResult(job.result_path, {
    worker: "node_polyxml",
    mode: "startup",
    load_cpu_ms: Number(loadMs.toFixed(3)),
    node_version: process.version,
    package: loaded.name,
    tool_version: loaded.version,
    load_error: loaded.loadError || null,
    exports: Object.keys(api || {}).sort(),
  });
}

function runCase(spec, scratchDir, loaded) {
  const api = resolveApi(loaded.mod);
  if (!api || typeof api.deserialize !== "function") {
    return {
      id: spec.id,
      status: "unsupported",
      skip_reason: loaded.loadError || "installed PolyXML package does not expose deserialize",
      metrics: {},
      facts: {},
      artifacts: {},
      gates: [],
      unsupported: [
        {
          feature: "PolyXML XML data binding",
          status: "unsupported",
          reason: loaded.loadError || `available exports: ${Object.keys(api || {}).sort().join(", ")}`,
        },
      ],
    };
  }
  const samples = Number(spec.samples ?? 3);
  const warmup = Number(spec.warmup ?? 1);

  if (spec.kind === "polyxml_complex_probe") {
    return {
      id: spec.id,
      status: "unsupported",
      skip_reason:
        "PolyXML's schema-driven binding exposes scalar/nested/list fields; it does not model " +
        "mixed content, comments, processing instructions, or prefix-preserving residue.",
      metrics: {},
      facts: {},
      artifacts: {},
      gates: [],
      unsupported: [
        {
          feature: "PolyXML on mixed-content and standards-style fixtures",
          status: "unsupported",
          reason:
            "The features, NISO STS-like, OSCAL-like, and UBL-like fixtures carry mixed content, " +
            "comments, processing instructions, and residue namespaces that PolyXML's schema " +
            "does not represent; only the flat polyxml-book.xml record is executed.",
          evidence: "fixtures: features.xml, niso-sts-like.xml, oscal-catalog-like.xml, ubl-invoice-like.xml",
        },
      ],
    };
  }

  if (spec.kind === "polyxml_roundtrip") {
    const xml = readFileSync(spec.xml_path, "utf8");
    const schema = spec.schema;
    const { rows, last } = runSamples(warmup, samples, () => api.deserialize(xml, schema));
    const facts = {};
    for (const field of schema.fields || []) {
      const value = last ? last[field.name] : undefined;
      facts[field.name] = value === undefined || value === null ? null : String(value);
    }
    let outputPath = null;
    const gates = [gate("deserialize-succeeded", last != null, true, last != null)];
    if (typeof api.serialize === "function") {
      const serialized = runSamples(warmup, samples, () =>
        api.serialize(schema.name, last, schema)
      );
      const outText = Buffer.isBuffer(serialized.last)
        ? serialized.last.toString("utf8")
        : typeof serialized.last === "string"
          ? serialized.last
          : serialized.last?.xml ?? "";
      if (outText) {
        const safe = String(spec.id).replace(/[^A-Za-z0-9_.-]+/g, "_");
        outputPath = path.join(scratchDir, `${safe}.out.xml`);
        writeFileSync(outputPath, outText, "utf8");
      }
      gates.push(gate("serialize-available", true, true, true));
      return {
        id: spec.id,
        status: "ok",
        metrics: {
          samples: rows,
          serialize_samples: serialized.rows,
          peak_rss_kb: Math.round(process.memoryUsage().rss / 1024),
          output_bytes: outText ? Buffer.byteLength(outText) : null,
        },
        facts,
        artifacts: outputPath ? { output_path: outputPath } : {},
        gates,
        unsupported: [],
      };
    }
    gates.push(gate("serialize-available", false, true, "PolyXML exports no serialize()"));
    return {
      id: spec.id,
      status: "ok",
      metrics: {
        samples: rows,
        peak_rss_kb: Math.round(process.memoryUsage().rss / 1024),
      },
      facts,
      artifacts: {},
      gates,
      unsupported: [
        {
          feature: "PolyXML XML serialization",
          status: "unsupported",
          reason: `available exports: ${Object.keys(api).sort().join(", ")}`,
        },
      ],
    };
  }

  throw new Error(`unknown polyxml kind ${spec.kind}`);
}

async function main() {
  const job = JSON.parse(readFileSync(process.argv[2], "utf8"));
  if (job.mode === "startup") {
    await startup(job);
    return;
  }
  const loaded = await loadPolyxml();
  const cases = [];
  for (const spec of job.cases || []) {
    try {
      cases.push(runCase(spec, job.scratch_dir, loaded));
    } catch (error) {
      cases.push(failedCase(spec, error));
    }
  }
  writeResult(job.result_path, {
    worker: "node_polyxml",
    package: loaded.name,
    tool_version: loaded.version,
    exports: loaded.mod ? Object.keys(resolveApi(loaded.mod)).sort() : [],
    cases,
  });
}

main().catch((error) => {
  console.error(error?.stack || String(error));
  process.exitCode = 1;
});
