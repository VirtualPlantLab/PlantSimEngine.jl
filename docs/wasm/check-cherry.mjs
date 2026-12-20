// Check the shipped model or a rebuilt module with optional Julia trajectories.
import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import { join } from "node:path";
import { beerResults, createArchimed, snapshot } from "../src/assets/light-cherry.mjs";

const assets = new URL("../src/assets/", import.meta.url);
const [candidate, references, pse] = process.argv.slice(2);
const data = JSON.parse(await readFile(new URL("light-cherry.json", assets)));
const bytes = await readFile(candidate ?? new URL("light-archimed.wasm", assets));
const light = await createArchimed(bytes, data.forcing);
const { instance } = await WebAssembly.instantiate(await readFile(pse ?? new URL("light.wasm", assets)));
const tolerance = 1e-7;
const results = [];

function compare(actual, value, label, limit = tolerance) {
  const error = Math.abs(actual - value);
  assert.ok(Number.isFinite(value) && error <= limit, `${label}: ${actual} vs ${value}`);
  return error;
}

// For fixed LAI and k, Beer absorbs the same fraction of incoming light each hour.
const sunlight = data.incoming.reduce((a, b) => a + b, 0);
const beer = { days: 0, hours: 0, maxError: 0 };
for (const stage of [4, 6]) {
  const tree = data.stages[stage];
  const areas = [data.thermal, tree.lai, 0.7];
  const settings = [0.2, 0.6, 1];
  assert.equal(tree.beer.length, areas.length * settings.length);
  const rows = settings.flatMap(k => beerResults(instance.exports, data, stage, k));
  assert.equal(rows.length, tree.beer.length);
  const fallback = beerResults(null, data, stage, 0.6);
  assert.deepEqual(fallback.map(r => r.lai), areas);
  fallback.forEach(({ daily, hourly }, i) => {
    const live = rows[areas.length + i];
    compare(daily, live.daily, "fallback daily", 1e-10);
    hourly.forEach((value, h) => compare(value, live.hourly[h], "fallback hourly", 1e-10));
  });
  rows.forEach(({ lai, daily, hourly }, i) => {
    const label = `Beer stage ${stage} row ${i}`;
    compare(lai, areas[i % areas.length], label + " LAI", 1e-10);
    const reference = tree.beer[i];
    const error = compare(daily, reference, label + " daily", 1e-10);
    beer.maxError = Math.max(beer.maxError, error);
    beer.days++;
    assert.equal(hourly.length, 24);
    hourly.forEach((value, h) => {
      const expected = reference * data.incoming[h] / sunlight;
      beer.maxError = Math.max(beer.maxError, compare(value, expected, `${label} hour ${h}`, 1e-10));
      beer.hours++;
    });
  });

  // Noon is a separate probe. Only the 24 hourly midpoints contribute to the day.
  assert.equal(tree.bottom.length, Math.floor(tree.count / 2));
  assert.equal(new Set(tree.bottom).size, tree.bottom.length);
  for (const [mode, wood, toric] of [
    ["bare", false, false], ["native", true, false],
    ["periodicBare", false, true], ["periodic", true, true],
  ]) {
    const label = `${mode}${stage}`;
    const expected = tree[mode];
    const mesh = snapshot(stage, wood, data);
    const scene = light.prepare(mesh, toric);
    const day = scene.day();
    const noon = scene.solve(12);
    let maxError = 0;
    function check(actual, value, field) {
      maxError = Math.max(maxError, compare(actual, value, `${label} ${field}`));
    }

    assert.equal(mesh.ground_area, 4);
    assert.equal(mesh.leaves.length, tree.count);
    assert.equal(mesh.areas.length, tree.count + Number(wood));
    check(mesh.lai, tree.lai, "LAI");
    check(noon.absorbed_per_ground, expected.noon, "noon");
    check(day.mol_m2_day, expected.total, "daily PAR");
    assert.equal(day.cases.length, 24);
    day.cases.forEach((c, i) => {
      assert.equal(c.hour, i + 0.5);
      check(c.absorbed_per_ground, expected.flux[i], `PAR at ${c.hour}`);
      const lower = tree.bottom.reduce((w, id) => w + c.absorbed[id - 1] * mesh.areas[id - 1], 0);
      check(lower / mesh.ground_area, expected.lower[i], `lower canopy at ${c.hour}`);
    });
    const dose = Buffer.from(expected.dose, "base64");
    assert.equal(dose.length, 4 * tree.count);
    for (let i = 0; i < tree.count; i++) {
      const joules = day.cases.reduce((v, c) => v + c.absorbed[i], 0) * 3600;
      check(Math.fround(joules * 4.57e-6), dose.readFloatLE(i * 4), `leaf ${i + 1} dose`);
    }

    if (references) {
      const ref = JSON.parse(await readFile(join(references, label + ".json")));
      assert.equal(ref.toric ?? false, toric);
      assert.equal(ref.ground_area, mesh.ground_area);
      assert.equal(ref.triangles, mesh.nodes.length);
      assert.equal(ref.receivers, mesh.areas.length);
      assert.equal(ref.sectors, 16);
      assert.equal(ref.pixel_size, 0.01);
      check(day.mol_m2_day, ref.daily_mol_m2, "Julia daily PAR");
      assert.equal(ref.cases.length, 25);
      [noon, ...day.cases].forEach((actual, i) => {
        const native = ref.cases[i];
        assert.equal(actual.hour, native.hour);
        if (i > 0) {
          const sine = Math.sin(native.elevation * Math.PI / 180);
          const direct = sine > 0 ? native.incoming * native.direct_fraction / sine : 0;
          check(data.incoming[i - 1], native.incoming, `horizontal PAR at ${native.hour}`);
          check(data.direct[i - 1], direct, `direct normal PAR at ${native.hour}`);
        }
        check(actual.absorbed_per_ground, native.absorbed_per_ground, `Julia PAR at ${native.hour}`);
        for (const key of ["par", "absorbed"]) {
          assert.equal(actual[key].length, ref.receivers);
          assert.equal(native[key].length, ref.receivers);
          for (let j = 0; j < ref.receivers; j++) {
            check(actual[key][j], native[key][j], `Julia ${key} at ${native.hour}, receiver ${j + 1}`);
          }
        }
      });
    }
    results.push({ stage, wood, toric, dailyPAR: day.mol_m2_day, maxError });
  }
}
console.log(JSON.stringify({ beer, tolerance, juliaTrajectories: Boolean(references), results }, null, 2));
