// Run with Node 24 after building the docs. An optional path tests a fresh build.
import assert from "node:assert/strict";
import { readFile } from "node:fs/promises";
import { simulate } from "../src/assets/light-run.js";
import days from "../build/light-data.js";

const path = process.argv[2] ?? new URL("../src/assets/light.wasm", import.meta.url);
const { instance } = await WebAssembly.instantiate(await readFile(path));
const models = instance.exports;
const sum = values => values.reduce((a, b) => a + b, 0);

function compare(actual, expected, label) {
  if (typeof expected === "number") {
    assert.ok(Math.abs(actual - expected) < 1e-10, `${label}: ${actual} vs ${expected}`);
    return;
  }
  assert.deepEqual(Object.keys(actual).sort(), Object.keys(expected).sort(), label);
  for (const key of Object.keys(expected)) compare(actual[key], expected[key], `${label}.${key}`);
}

assert.equal(days.length, 21);
for (const day of days) {
  compare(simulate(models, day, 0.6), { areas: day.areas, results: day.results }, day.date);
  const previous = [0, 0, 0];
  for (let i = 20; i <= 100; ++i) {
    const { results } = simulate(models, day, i / 100);
    results.forEach(({ daily, hourly, patchy }, row) => {
      compare(sum(hourly), daily, day.date);
      assert.ok(sum(patchy) > 0 && sum(patchy) < daily && daily <= sum(day.incoming));
      assert.ok(daily > previous[row]);
      previous[row] = daily;
    });
  }
}
console.log("WebAssembly matches all 21 reference days. All 81 extinction coefficients passed.");
