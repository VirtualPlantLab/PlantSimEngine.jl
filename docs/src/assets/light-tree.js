import { snapshot, floats, hourToMol, beerResults } from "./light-cherry.mjs";

const demo = document.querySelector(".cherry");
const find = selector => demo.querySelector(selector);
const canvas = find("canvas");
const hour = find("#cherry-hour");
const wood = find("#cherry-wood"), toric = find("#cherry-toric"), k = find("#cherry-k");
const labels = ["Thermal time", "AMAPSim", "Observed LAI"];
const methods = ["Daily Beer", "Hourly Beer", "ArchimedLight"];
const format = value => value.toFixed(2);
const sum = values => values.reduce((a, b) => a + b, 0);
const cache = new Map();
let stage = 6, row = 1, col = 2, angle = -0.68;
let data, mesh, dose, models, worker;
const mode = () => toric.checked ? (wood.checked ? "periodic" : "periodicBare") :
  (wood.checked ? "native" : "bare");
const key = () => stage + mode();

const cells = labels.map((label, i) => {
  const tr = find("tbody").insertRow();
  const header = document.createElement("th");
  header.scope = "row";
  header.textContent = label;
  tr.append(header);
  return methods.map((method, j) => {
    const button = document.createElement("button");
    tr.insertCell().append(button);
    if (j === 2 && i !== 1) {
      button.disabled = true;
      button.textContent = "—";
      button.setAttribute("aria-label", label + " has no leaf geometry");
    } else {
      button.onclick = () => { row = i; col = j; render(); };
    }
    return button;
  });
});

function showProfile(values, light) {
  const daily = col === 0;
  find(".cherry-hour").hidden = daily;
  const chart = find(".cherry-chart"), flux = find(".cherry-flux");
  if (daily) {
    chart.textContent = "One daily estimate for a uniform canopy";
    flux.textContent = "With constant LAI and k, the hourly estimates add up to the same total.";
    return;
  }
  const index = hour.valueAsNumber, three = col === 2;
  const max = three ? 80 : Math.ceil(Math.max(...values) / 50) * 50;
  const bars = values.slice(4, 20).map((value, i) => {
    const low = three ? light.lower[i + 4] : 0;
    return `<span class="${i + 4 === index ? "active" : ""}">
      <i style="height:${100 * (value - low) / max}%"></i><i style="height:${100 * low / max}%"></i>
    </span>`;
  });
  chart.innerHTML = `<small>Leaf absorption · 0–${max} W/m² of ground</small>
    <div class="cherry-bars" aria-hidden="true">${bars.join("")}</div>
    <div class="cherry-axis"><span>4 h</span><span>8 h</span><span>12 h</span><span>16 h</span><span>20 h</span></div>`;
  const time = String(index).padStart(2, "0") + ":30";
  find(".cherry-hour output").value = time;
  hour.setAttribute("aria-valuetext", time + " UTC");
  const reading = (label, value) => `<div>${label}<b>${value.toFixed(1)} W/m²</b></div>`;
  const low = light.lower[index];
  flux.innerHTML = reading("Leaves", values[index]) +
    (three ? `<div class="layers"><span>Upper ${(values[index] - low).toFixed(1)}</span>
      <span>Lower ${low.toFixed(1)}</span></div>` : "") +
    reading("Horizontal PAR", data.incoming[index]) + reading("Direct normal PAR", data.direct[index]);
}

function render() {
  const tree = data.stages[stage];
  const live = cache.get(key());
  const light = live || tree[mode()];
  const incoming = sum(data.incoming);
  // Fixed k = 0.60 reference when WebAssembly is unavailable.
  const beer = models ? beerResults(models, data, stage, k.valueAsNumber) :
    tree.beer.slice(3, 6).map(daily => ({ daily, hourly: data.incoming.map(x => daily * x / incoming) }));
  const totals = beer.map(b => [b.daily, sum(b.hourly)]);
  totals[1].push(light.total);
  cells.forEach((line, i) => line.forEach((button, j) => {
    if (button.disabled) return;
    button.textContent = format(totals[i][j]);
    button.setAttribute("aria-label", `${labels[i]}, ${methods[j]}, ${button.textContent} mol per square metre per day`);
    button.setAttribute("aria-pressed", i === row && j === col);
    button.classList.toggle("related", i === row || j === col);
  }));
  find(".cherry-choice").textContent = labels[row] + " × " + methods[col];
  find(".metric b").textContent = format(totals[row][col]);
  find(".parameter output").value = format(k.valueAsNumber);
  k.disabled = !models || col === 2;
  showProfile(col === 2 ? light.flux : beer[row].hourly.map(x => x / hourToMol), light);
  const state = live ? "ArchimedLight in WebAssembly" :
    worker ? "Julia reference while 3D light runs" : "Julia reference for 3D light";
  find(".mode").textContent = live && models ?
    "PlantSimEngine and ArchimedLight run in your browser with WebAssembly." :
    state + (models ? " · PlantSimEngine in WebAssembly" : " · Beer reference at k = 0.60");
}

function updateScene() {
  const tree = data.stages[stage];
  const live = cache.get(key());
  dose = live ? live.dose : floats(tree[mode()].dose);
  if (!cache.has(key()) && worker) {
    cache.set(key(), null);
    worker.postMessage({ stage, wood: wood.checked, toric: toric.checked, key: key(), data });
  }
  render();
  redraw();
}

function setStage(n) {
  stage = n;
  // Only draw the bark centre lines. The worker uses complete wood triangles.
  mesh = snapshot(stage, false, data);
  for (const button of demo.querySelectorAll("[data-stage]")) {
    button.setAttribute("aria-pressed", Number(button.dataset.stage) === stage);
  }
  find(".tree-count").textContent = `${mesh.leaves.length} leaves · ${format(mesh.lai * mesh.ground_area)} m²`;
  find(".tree-lai").textContent = "LAI " + mesh.lai.toFixed(3);
  canvas.setAttribute("aria-label", `Wild cherry at stage ${stage} with ${mesh.leaves.length} leaves`);
  updateScene();
}

function useReference(error) {
  worker?.terminate();
  worker = null;
  console.warn("Showing the Julia light reference.", error);
  render();
}

function receive({ data: result }) {
  const ref = data.stages[result.key[0]][result.key.slice(1)];
  const close = (a, b) => Math.abs(a - b) < 1e-7;
  if (result.error || !close(result.total, ref.total) ||
      !ref.flux.every((v, i) => close(v, result.flux[i]) && close(ref.lower[i], result.lower[i]))) {
    useReference(result.error || "Unexpected 3D light result");
    return;
  }
  cache.set(result.key, result);
  if (result.key === key()) updateScene();
}

async function start() {
  const response = await fetch(new URL("./light-cherry.json", import.meta.url));
  data = await response.json();
  wood.checked = toric.checked = true;
  hour.value = hour.defaultValue;
  k.value = k.defaultValue;
  setStage(6);
  for (const button of demo.querySelectorAll("[data-stage]")) {
    button.onclick = () => setStage(Number(button.dataset.stage));
  }
  wood.onchange = toric.onchange = updateScene;
  k.oninput = hour.oninput = render;
  try {
    worker = new Worker(new URL("./light-worker.js", import.meta.url), { type: "module" });
    worker.onmessage = receive;
    worker.onerror = useReference;
    updateScene();
  } catch (error) { useReference(error); }
  try {
    const response = await fetch(new URL("./light.wasm", import.meta.url));
    const { instance } = await WebAssembly.instantiate(await response.arrayBuffer());
    const ref = data.stages[stage].beer;
    if (!beerResults(instance.exports, data, stage, 0.6).every((v, i) => Math.abs(v.daily - ref[i + 3]) < 1e-10)) {
      throw Error("Unexpected Beer result");
    }
    models = instance.exports;
    render();
  } catch (error) { console.warn("Showing the Beer reference.", error); }
}

let frame, last;
function redraw() {
  if (!frame) frame = requestAnimationFrame(() => { frame = null; draw(); });
}

function draw() {
  if (!mesh) return;
  const w = canvas.clientWidth, h = canvas.clientHeight, ratio = Math.min(2, window.devicePixelRatio || 1);
  canvas.width = Math.round(w * ratio);
  canvas.height = Math.round(h * ratio);
  const ctx = canvas.getContext("2d");
  ctx.scale(ratio, ratio);
  const s = Math.sin(angle), a = Math.cos(angle), zoom = Math.min((h - 12) / 1.69, w / 1.26);
  function point(x, y, z) {
    const d = s * x + a * y;
    return [w / 2 + zoom * (a * x - s * y), h / 2 - zoom * (.974 * z - .225 * d - .62), .974 * d + .225 * z];
  }
  const { vertices, faces, nodes, records } = mesh;
  const points = [null], parts = [];
  for (let i = 0; i < vertices.length; i += 3) points.push(point(vertices[i], vertices[i + 1], vertices[i + 2]));
  const woodPoint = i => point(records[i] / 100, records[i + 1] / 100, records[i + 2] / 100);
  for (let i = mesh.leaves.length * 14; i < records.length; i += 14) {
    const p = woodPoint(i), q = woodPoint(i + 3);
    parts.push({ p, q, width: Math.max(.6, zoom * records[i + 12] / 100), depth: (p[2] + q[2]) / 2 });
  }
  const colors = Array.from(dose, v => {
    const t = Math.min(1, v / 30);
    return `hsl(${157 - t * 88} 55% ${22 + t * 35}%)`;
  });
  for (let i = 0; i < faces.length; i += 3) {
    const p = points[faces[i]], q = points[faces[i + 1]], r = points[faces[i + 2]];
    parts.push({ p, q, r, depth: (p[2] + q[2] + r[2]) / 3, color: colors[nodes[i / 3] - 1] });
  }
  ctx.lineCap = ctx.lineJoin = "round";
  for (const { p, q, r, color, width } of parts.sort((u, v) => u.depth - v.depth)) {
    ctx.beginPath();
    ctx.moveTo(p[0], p[1]);
    ctx.lineTo(q[0], q[1]);
    if (r) {
      ctx.lineTo(r[0], r[1]);
      ctx.closePath();
      ctx.fillStyle = ctx.strokeStyle = color;
      ctx.fill();
      ctx.lineWidth = .55;
    } else {
      ctx.lineWidth = width;
      ctx.strokeStyle = "#836041";
    }
    ctx.stroke();
  }
  ctx.fillStyle = getComputedStyle(demo).color;
  ctx.fillText("25 cm", 7, h - 14);
  ctx.fillRect(7, h - 10, zoom * .25, 1.3);
}

canvas.onpointerdown = e => { last = e.clientX; canvas.setPointerCapture(e.pointerId); };
canvas.onpointermove = e => {
  if (last == null) return;
  angle += (e.clientX - last) * .024;
  last = e.clientX;
  redraw();
};
canvas.onlostpointercapture = () => { last = null; };
new ResizeObserver(redraw).observe(canvas);
start().catch(error => {
  console.warn("Cherry data unavailable.", error);
  find(".cherry-controls").hidden = true;
  find(".cherry-layout").hidden = true;
  find(".mode").textContent = "The tree data could not be loaded. Reload the page to try again.";
});
