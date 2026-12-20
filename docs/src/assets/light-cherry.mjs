// Geometry exported from AMAPSim. See light-credits.txt for sources and licences.
// Each organ stores its base, tip, two transverse axes and two diameters in cm.
// The leaf records precede the wood. Each leaf is its own light receiver.
export function floats(base64) {
  return new Float32Array(Uint8Array.from(atob(base64), c => c.charCodeAt(0)).buffer);
}

export function snapshot(stage, withWood, data) {
  const { count, organs } = data.stages[stage];
  const records = floats(organs);
  const wood = records.length / 14 - count;
  const length = key => count * data.blade[key].length + (withWood ? wood * data.stem[key].length : 0);
  const vertices = new Float64Array(length("points"));
  const faces = new Int32Array(length("faces"));
  const nodes = new Int32Array(faces.length / 3);
  const areas = new Float64Array(count + Number(withWood));
  let vertex = 0, face = 0;

  // Match PlantGeom template and vertex precision before computing areas in metres.
  function append(template, start, end) {
    const points = Float32Array.from(template.points, p => p / 10000);
    for (let id = start; id < end; id++) {
      const row = 14 * id;
      const offset = vertex / 3;
      for (let j = 0; j < points.length; j += 3) {
        const x = points[j], y = points[j + 1], z = points[j + 2];
        const width = records[row + 12] + x * (records[row + 13] - records[row + 12]);
        for (let k = row; k < row + 3; k++) {
          const along = records[k + 3] - records[k];
          const pos = records[k] + x * along + width * (y * records[k + 6] + z * records[k + 9]);
          vertices[vertex++] = Math.fround(pos / 100);
        }
      }
      // ArchimedLight expects one-based indices. Wood shares one extra receiver.
      const receiver = Math.min(id, count);
      for (const index of template.faces) faces[face++] = offset + index + 1;
      for (let j = face - template.faces.length; j < face; j += 3) {
        nodes[j / 3] = receiver + 1;
        areas[receiver] += triangleArea(vertices, faces, j);
      }
    }
  }
  append(data.blade, 0, count);
  if (withWood) append(data.stem, count, count + wood);
  const leaves = Array.from({ length: count }, (_, i) => i + 1);
  const ground_area = 4;
  const lai = areas.subarray(0, count).reduce((a, b) => a + b, 0) / ground_area;
  return { vertices, faces, nodes, areas, leaves, ground_area, lai, records };
}

function triangleArea(p, faces, j) {
  const a = 3 * (faces[j] - 1), b = 3 * (faces[j + 1] - 1), c = 3 * (faces[j + 2] - 1);
  const u = p[b] - p[a], v = p[b + 1] - p[a + 1], w = p[b + 2] - p[a + 2];
  const x = p[c] - p[a], y = p[c + 1] - p[a + 1], z = p[c + 2] - p[a + 2];
  return 0.5 * Math.hypot(v * z - w * y, w * x - u * z, u * y - v * x);
}

export function beerResults(models, data, stage, k) {
  const tree = data.stages[stage];
  const incoming = data.incoming.reduce((a, b) => a + b, 0);
  const areas = [models ? models.thermal_lai(575) : data.thermal, tree.lai, 0.70];
  // Without WebAssembly the slider stays at k = 0.60, the middle three totals.
  if (!models) return areas.map((lai, i) => {
    const daily = tree.beer[3 + i];
    return { lai, daily, hourly: data.incoming.map(x => daily * x / incoming) };
  });
  const flux = incoming / 24;
  return areas.map(lai => ({
    lai,
    daily: models.absorbed(lai, flux, k, 86400),
    hourly: data.incoming.map(value => models.absorbed(lai, value, k, 3600)),
  }));
}

// ArchimedLight uses seven plot boxes, one for each supported pixel size.
// The non-periodic projection derives its own frame from the vertices.
export function sceneData(mesh, forcing) {
  const { vertices, faces, nodes, areas, leaves, ground_area } = mesh;
  const { directions, weather, latitude, doy, scattering } = forcing;
  const side = Math.sqrt(ground_area);
  const boxes = [0.005, 0.0075, 0.01, 0.015, 0.02, 0.03, 0.04].map(res => {
    const n = Math.floor(side / res), pixel = side / n;
    return [-side / 2, -side / 2, Math.fround(pixel), Math.fround(pixel), pixel * pixel, n, n];
  });
  const params = [...boxes[2], latitude, doy, ...boxes.flat(), ...Array(areas.length).fill(scattering),
    ...Array(areas.length * 2).fill(0)]; // No transmission and no ground receivers.
  return { vertices, faces, nodes, areas, leaves, ground_area, directions, weather, params };
}

export const hourToMol = 4.57 * 3600 / 1e6;

export async function createArchimed(bytes, forcing) {
  const module = await WebAssembly.compile(bytes, { builtins: ["js-string"] });
  if (WebAssembly.Module.imports(module).length) throw Error("Unexpected ArchimedLight dependency");
  const k = (await WebAssembly.instantiate(module)).exports;

  function transfer(values, allocate, set) {
    const buffer = allocate(values.length);
    for (let i = 0; i < values.length; i++) set(buffer, i, values[i]);
    return buffer;
  }
  const f64 = a => transfer(a, k.new_f64, k.set_f64);
  const i32 = a => transfer(a, k.new_i32, k.set_i32);

  function prepare(mesh, periodic = true) {
    const d = sceneData(mesh, forcing);
    const state = k.make_data(f64(d.vertices), i32(d.faces), i32(d.nodes), f64(d.areas),
      f64(d.directions), f64(d.weather), f64(d.params));
    // 10 mm pixels, 16 diffuse directions, optional periodicity, no multiple scattering.
    k.configure(state, 2, 16, Number(periodic), 0);
    function solve(hour) {
      const raw = k.solve(state, hour);
      const par = Array.from(d.areas, (_, i) => k.get_par(raw, i));
      if (!par.every(v => Number.isFinite(v) && v >= 0)) throw Error("Invalid PAR");
      const absorbed = par.map(value => value * (1 - forcing.scattering));
      const watts = d.leaves.reduce((s, id) => s + absorbed[id - 1] * d.areas[id - 1], 0);
      const absorbed_per_ground = watts / d.ground_area;
      return { hour, par, absorbed, absorbed_per_ground, mol_m2_hour: absorbed_per_ground * hourToMol };
    }
    function day() {
      const cases = Array.from({ length: 24 }, (_, i) => solve(i + 0.5));
      return { cases, mol_m2_day: cases.reduce((total, c) => total + c.mol_m2_hour, 0) };
    }
    return { solve, day };
  }
  return { prepare };
}
