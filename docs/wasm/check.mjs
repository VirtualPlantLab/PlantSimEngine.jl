// No Julia or documentation build is needed for the checked-in bundle.
import assert from "node:assert/strict";
import { createHash } from "node:crypto";
import { readFile, realpath, writeFile } from "node:fs/promises";
import { join, resolve } from "node:path";
import { beerResults } from "../src/assets/light-cherry.mjs";

const root = import.meta.dirname;
const shipped = resolve(root, "../src/assets");
const candidate = process.argv[2] && await realpath(process.argv[2]);
assert.ok(candidate !== root && candidate !== shipped, "Choose a separate candidate directory");
const assets = candidate || shipped;
const data = JSON.parse(await readFile(join(shipped, "light-cherry.json")));
const bytes = await readFile(join(assets, "light.wasm"));
const { module, instance } = await WebAssembly.instantiate(bytes);
assert.deepEqual(WebAssembly.Module.imports(module), []);
const models = instance.exports;
assert.deepEqual(Object.keys(models).sort(), ["absorbed", "thermal_lai"]);
const sum = values => values.reduce((a, b) => a + b, 0);

let count = 0;
let maxError = 0;
function compare(actual, expected, label) {
  if (typeof expected === "number") {
    const error = Math.abs(actual - expected);
    assert.ok(error < 1e-10, `${label}: ${actual} vs ${expected}`);
    maxError = Math.max(maxError, error);
    count++;
    return;
  }
  assert.deepEqual(Object.keys(actual).sort(), Object.keys(expected).sort(), label);
  for (const key of Object.keys(expected)) compare(actual[key], expected[key], `${label}.${key}`);
}

// At fixed leaf area, changing the time step must conserve the daily total.
const incident = sum(data.incoming) * 3600 * 4.57e-6;
const reference = candidate && JSON.parse(await readFile(join(candidate, "reference.json")));
let row = 0;
for (const stage of [4, 6]) {
  const previous = [0, 0, 0];
  for (let i = 20; i <= 100; ++i) {
    const k = i / 100;
    beerResults(models, data, stage, k).forEach(({ lai, daily, hourly }, j) => {
      assert.ok(Math.abs(sum(hourly) - daily) < 1e-10);
      assert.ok(previous[j] < daily && daily <= incident);
      previous[j] = daily;
      if (reference && [20, 60, 100].includes(i)) {
        compare({ stage, k, lai, daily, hourly }, reference[row++], `stage ${stage}, k=${k}, row ${j}`);
      }
    });
  }
}
if (reference) assert.equal(row, reference.length);

// Binaryen can produce different bytes for equivalent modules. Check the
// identity of the reviewed files on deployment and numerical parity on rebuild.
const sha256 = {};
for (const [dir, names] of [
  [assets, ["light.wasm"]],
  [candidate || resolve(root, "../src"), ["light_models.jl"]],
  [candidate || root, ["Project.toml", "Manifest.toml"]],
]) {
  for (const name of names) {
    sha256[name] = createHash("sha256").update(await readFile(join(dir, name))).digest("hex");
  }
}
const reviewed = JSON.parse(await readFile(join(root, "bundle.json"), "utf8"));
const report = {
  target: candidate ? "candidate" : "reviewed",
  module: "light.wasm", sha256: sha256["light.wasm"], bytes: bytes.length,
  stages: 2, extinctionSettings: 81, ...(candidate && { referenceValues: count, maxError }),
};
if (candidate) {
  const versions = JSON.parse(await readFile(join(candidate, "versions.json"), "utf8"));
  const bundle = { ...versions, node: process.versions.node, sha256 };
  report.changed = Object.keys(sha256).filter(name => reviewed.sha256[name] !== sha256[name]);
  for (const [name, data] of Object.entries({ bundle, report })) {
    await writeFile(join(candidate, name + ".json"), JSON.stringify(data, null, 2) + "\n");
  }
} else {
  assert.deepEqual(sha256, reviewed.sha256, "The reviewed demo files changed");
}
console.log("Light demo passed", report);
