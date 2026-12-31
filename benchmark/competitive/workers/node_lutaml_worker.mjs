// Node worker for the LutaML TypeScript/Node package.
//
// Invocation: node node_lutaml_worker.mjs JOB_JSON
// The job JSON selects mode "startup" or "run"; the worker writes result JSON
// to job["result_path"].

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

async function loadPackage(name) {
  const nodeModules = process.env.BENCH_NODE_MODULES;
  if (nodeModules) {
    const dir = path.join(nodeModules, ...name.split("/"));
    const pkgPath = path.join(dir, "package.json");
    if (existsSync(pkgPath)) {
      const pkg = JSON.parse(readFileSync(pkgPath, "utf8"));
      let rel = null;
      const exp = pkg.exports;
      if (exp) {
        const root = exp["."] ?? exp;
        if (typeof root === "string") rel = root;
        else if (root) rel = root.import || root.default || root.require || root.node;
      }
      if (!rel) rel = pkg.module || pkg.main || "index.js";
      const entry = path.join(dir, rel);
      if (existsSync(entry)) {
        const mod = await import(pathToFileURL(entry).href);
        return { mod, version: pkg.version || null, entry };
      }
    }
    try {
      const req = createRequire(path.join(nodeModules, "noop.js"));
      const mod = req(name);
      const pkg = JSON.parse(readFileSync(path.join(dir, "package.json"), "utf8"));
      return { mod, version: pkg.version || null, entry: "require" };
    } catch (error) {
      throw new Error(`cannot load ${name} from ${nodeModules}: ${error.message}`);
    }
  }
  const mod = await import(name);
  return { mod, version: null, entry: "bare" };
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
  const loaded = await loadPackage("lutaml");
  const loadMs = cpuMs() - t0;
  writeResult(job.result_path, {
    worker: "node_lutaml",
    mode: "startup",
    load_cpu_ms: Number(loadMs.toFixed(3)),
    node_version: process.version,
    tool_version: loaded.version,
    exports: Object.keys(loaded.mod).sort(),
  });
}

function tamperBundle(bundle) {
  const copy = JSON.parse(JSON.stringify(bundle));
  if (Array.isArray(copy.roots)) {
    copy.roots.push("Tampered::Missing@default");
  } else {
    copy.tampered = true;
  }
  return copy;
}

async function runCase(spec, scratchDir, loaded) {
  const mod = loaded.mod;
  const samples = Number(spec.samples ?? 3);
  const warmup = Number(spec.warmup ?? 1);

  if (spec.kind === "validate_bundle") {
    const validateBundle = mod.validateBundle;
    if (typeof validateBundle !== "function") {
      return {
        id: spec.id,
        status: "unsupported",
        skip_reason: "installed lutaml package does not export validateBundle",
        metrics: {},
        facts: {},
        artifacts: {},
        gates: [],
        unsupported: [
          {
            feature: "LTS LML bundle validation",
            status: "unsupported",
            reason: `available exports: ${Object.keys(mod).sort().join(", ")}`,
          },
        ],
      };
    }
    const bundleText = readFileSync(spec.bundle_path, "utf8");
    const bundle = JSON.parse(bundleText);
    const { rows, last: validated } = runSamples(warmup, samples, () =>
      validateBundle(bundle)
    );
    const gates = [gate("bundle-valid", Boolean(validated), true, Boolean(validated))];
    let tamperedRejected = false;
    let tamperedDetail = "";
    try {
      validateBundle(tamperBundle(bundle));
      tamperedRejected = false;
      tamperedDetail = "tampered bundle accepted";
    } catch (error) {
      tamperedRejected = true;
      tamperedDetail = `${error.reason || error.name}: ${error.message}`;
    }
    gates.push(gate("tampered-bundle-rejected", tamperedRejected, true, tamperedDetail));

    let emitRows = [];
    let emitFiles = {};
    let emitError = null;
    if (typeof mod.emitModels === "function") {
      try {
        const emitted = runSamples(warmup, samples, () => mod.emitModels(validated));
        emitRows = emitted.rows;
        emitFiles = emitted.last || {};
      } catch (error) {
        emitError = `${error?.reason || error?.name || "Error"}: ${error?.message || error}`;
      }
    }
    gates.push(
      gate(
        "emit-models-available",
        typeof mod.emitModels === "function" && !emitError,
        true,
        emitError || (typeof mod.emitModels === "function")
      )
    );
    const emittedText = Object.values(emitFiles)
      .filter((value) => typeof value === "string")
      .join("\n");
    if (typeof mod.emitModels === "function" && !emitError) {
      gates.push(
        gate(
          "emit-models-publication",
          emittedText.includes("Publication"),
          "Publication model",
          emittedText.length
        )
      );
    }
    return {
      id: spec.id,
      status: "ok",
      metrics: {
        samples: rows,
        emit_samples: emitRows,
        peak_rss_kb: Math.round(process.memoryUsage().rss / 1024),
      },
      facts: {},
      artifacts: {},
      gates,
      unsupported: [],
    };
  }

  if (spec.kind === "instance_validation_probe") {
    return {
      id: spec.id,
      status: "unsupported",
      skip_reason:
        "The published lutaml TypeScript package validates LML bundles and emits model sources/codec generators; there is no in-package instance validate/parse entry point to benchmark against a parsed instance.",
      metrics: {},
      facts: {},
      artifacts: {},
      gates: [],
      unsupported: [
        {
          feature: "instance validation entry point in TypeScript",
          status: "unsupported",
          reason: `available exports: ${Object.keys(mod).sort().join(", ")}`,
        },
      ],
    };
  }

  throw new Error(`unknown node lutaml kind ${spec.kind}`);
}

async function main() {
  const jobText = readFileSync(process.argv[2], "utf8");
  const job = JSON.parse(jobText);
  if (job.mode === "startup") {
    await startup(job);
    return;
  }
  const loaded = await loadPackage("lutaml");
  const cases = [];
  for (const spec of job.cases || []) {
    try {
      cases.push(await runCase(spec, job.scratch_dir, loaded));
    } catch (error) {
      cases.push(failedCase(spec, error));
    }
  }
  writeResult(job.result_path, {
    worker: "node_lutaml",
    tool_version: loaded.version,
    cases,
  });
}

main().catch((error) => {
  console.error(error?.stack || String(error));
  process.exitCode = 1;
});
