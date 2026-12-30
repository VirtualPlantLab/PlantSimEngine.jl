// Projecting a large mesh can take time on a phone. Keep rotation and the
// Julia reference interactive while the browser evaluates the selected tree.
import { createArchimed, snapshot, hourToMol } from "./light-cherry.mjs";

let engine;
self.onmessage = async ({ data: { stage, wood, toric, key, data } }) => {
  try {
    engine ??= fetch(new URL("./light-archimed.wasm", import.meta.url))
      .then(response => response.arrayBuffer())
      .then(bytes => createArchimed(bytes, data.forcing));
    const tree = data.stages[stage];
    const mesh = snapshot(stage, wood, data);
    const day = (await engine).prepare(mesh, toric).day();
    const lower = day.cases.map(c =>
      tree.bottom.reduce((w, id) => w + c.absorbed[id - 1] * mesh.areas[id - 1], 0) / mesh.ground_area
    );
    const dose = mesh.leaves.map(id => day.cases.reduce((v, c) => v + c.absorbed[id - 1], 0) * hourToMol);
    const flux = day.cases.map(c => c.absorbed_per_ground);
    self.postMessage({ key, total: day.mol_m2_day, flux, lower, dose });
  } catch (error) {
    self.postMessage({ key, error: error.message });
  }
};
