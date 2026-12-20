import days from "./light-data.js";

const demo = document.querySelector(".pse-light-demo.crop");
const find = selector => demo.querySelector(selector);
const choices = [...demo.querySelectorAll(".choices")].map(group => [...group.querySelectorAll("button")]);
const [previous, next] = demo.querySelectorAll(".day button");
const slider = find(".day input");
const extinction = find("#light-k");
const parameter = find(".parameter");
let runLive;
const matrix = find(".matrix tbody");
const rowNames = ["Thermal time", "Leaf sum", "Observed LAI"];
const columnNames = ["Daily", "Hourly", "Patchy"];
const sum = values => values.reduce((a, b) => a + b, 0);
const format = value => value.toFixed(2);
const date = iso => new Date(iso).toLocaleDateString("en-GB", {
  day: "numeric", month: "short", year: "numeric", timeZone: "UTC"
});

function chart(incoming, absorbed) {
  const daily = absorbed.length === 1;
  const text = (x, y, value, anchor = "middle") =>
    `<text x="${x}" y="${y}" text-anchor="${anchor}" font-size="12">${value}</text>`;
  const bar = (x, y, w, h, color, title) =>
    `<rect x="${x}" y="${y}" width="${w}" height="${h}" rx="2" fill="var(--${color})"><title>${title}</title></rect>`;
  let svg = "";
  if (daily) {
    // Use a common axis for every day so changes in weather remain visible.
    const max = Math.max(...days.map(day => sum(day.incoming)));
    [sum(incoming), absorbed[0]].forEach((value, i) => {
      const y = i * 43 + 4;
      svg += text(2, y + 12, i ? "Absorbed" : "Incoming", "start");
      svg += text(306, y + 12, format(value), "end");
      svg += bar(2, y + 18, 302 * value / max, 13, i ? "absorbed" : "incoming", format(value));
    });
    svg += text(154, 108, "One daily total");
  } else {
    const max = Math.ceil(Math.max(...days.flatMap(day => day.incoming)));
    for (const n of [0, max / 2, max]) {
      const y = 90 - n * 80 / max;
      svg += text(18, y + 4, n, "end") + `<line x1="22" x2="309" y1="${y}" y2="${y}"/>`;
    }
    incoming.forEach((value, i) => {
      const x = 23 + i * 12;
      const title = `${i}h · ${format(absorbed[i])} of ${format(value)} mol m⁻²`;
      const height = value * 80 / max;
      const used = absorbed[i] * 80 / max;
      svg += bar(x, 90 - height, 9, height, "incoming", title);
      svg += bar(x, 90 - used, 9, used, "absorbed", title);
    });
    for (const h of [0, 6, 12, 18, 24]) {
      svg += text(21 + 12 * h, 108, h + "h", h === 0 ? "start" : h === 24 ? "end" : "middle");
    }
  }
  const label = `${daily ? "Daily totals" : "Hourly profile"}. Of ${format(sum(incoming))} mol of incoming photons per square metre today, the crop absorbs ${format(sum(absorbed))}.`;
  find(".profile").innerHTML = `<svg viewBox="0 0 310 114" role="img" aria-label="${label}">${svg}</svg>`;
  find(".unit").textContent = daily ? "mol m⁻² d⁻¹" : "mol m⁻² h⁻¹";
}

function explain(row, col, totals, absorbed) {
  const change = 100 * (1 - totals[2] / totals[1]);
  find("aside h3").textContent = [
    "When is one step enough?", "What does hourly detail add?", "Does the spatial pattern matter?"
  ][col];
  find("aside p").textContent = [
    "One calculation gives the same daily total as 24 hourly calculations here. At fixed LAI, Beer’s law absorbs the same fraction of each hour’s light.",
    "The daily total is unchanged because the uniform canopy absorbs a fixed fraction of incoming light.",
    `The two patches absorb ${change.toFixed(1)}% less light than a uniform canopy with the same mean LAI. Extra leaves in the dense patch cannot make up for the gaps in the sparse one.`
  ][col];
  if (col !== 0) {
    // The symmetric daylight profile peaks in the two hours either side of noon.
    find("aside p").textContent += ` Absorption peaks at ${format(Math.max(...absorbed))} mol m⁻² h⁻¹ from 11:00 to 13:00.`;
  }
  find("aside p + p").textContent = [
    "The canopy model predicts leaf area from temperature. Try a simulated field survey instead.",
    "Leaf areas are summed per plant. Once averaged, LAI no longer carries information about leaf positions.",
    "The latest sample replaces predicted LAI for seven days. You still need separate light measurements to assess the prediction."
  ][row];
  find("aside button").textContent = [
    "Show the hourly profile →", "Try two patches →", "Compare with a uniform canopy →"
  ][col];
}

const cells = rowNames.map((name, row) => {
  const tr = matrix.insertRow();
  const header = document.createElement("th");
  header.scope = "row";
  header.textContent = name;
  tr.append(header);
  return columnNames.map((_, col) => {
    const button = document.createElement("button");
    tr.insertCell().append(button);
    button.onclick = () => select(row, col);
    return button;
  });
});

let selectedRow = 0;
let selectedColumn = 2;
function select(row, col) {
  selectedRow = row;
  selectedColumn = col;
  const index = slider.valueAsNumber;
  const day = days[index];
  const { incoming, thermal, sample_day } = day;
  const { areas, results } = runLive ? runLive(day, extinction.valueAsNumber) : day;
  find(".parameter output").value = format(extinction.valueAsNumber);
  find(".parameter button").disabled = extinction.value === extinction.defaultValue;
  const { lai, sparse, dense, daily, hourly, patchy } = results[row];
  const totals = results.map(r => [r.daily, sum(r.hourly), sum(r.patchy)]);
  const value = totals[row][col];

  previous.disabled = index === 0;
  next.disabled = index === days.length - 1;
  find(".date output").value = date(days[index].date);
  slider.setAttribute("aria-valuetext", date(days[index].date));
  choices.forEach((group, i) => group.forEach((button, j) => {
    button.setAttribute("aria-pressed", j === [row, col][i]);
  }));
  cells.forEach((line, i) => line.forEach((button, j) => {
    button.textContent = format(totals[i][j]);
    button.setAttribute("aria-label", `${rowNames[i]}, ${columnNames[j]}, ${button.textContent} mol per square metre per day`);
    button.setAttribute("aria-pressed", i === row && j === col);
    button.classList.toggle("related", i === row || j === col);
  }));
  find(".metric b").textContent = format(value);
  find(".result-top span").textContent = (value / sum(incoming) * 100).toFixed(1) + "% of incoming";
  find(".flow span").textContent = [
    `Thermal time ${format(thermal)} °C d`,
    `${areas.map(format).join(" + ")} m² of leaves on 1 m² of ground`,
    `Sample from ${date(sample_day)}`
  ][row];
  find(".flow b").textContent = "Leaf area index (LAI) " + format(lai);
  find(".flow span:last-child").textContent = [
    "One daily calculation", "Same LAI for 24 hours",
    `Two patches with LAI ${format(sparse)} and ${format(dense)}`
  ][col];
  const absorbed = [[daily], hourly, patchy][col];
  chart(incoming, absorbed);
  explain(row, col, totals[row], absorbed);
}

choices[0].forEach((button, row) => button.onclick = () => select(row, selectedColumn));
choices[1].forEach((button, col) => button.onclick = () => select(selectedRow, col));
find("aside button").onclick = () => select(selectedRow, selectedColumn === 1 ? 2 : 1);
slider.max = days.length - 1;
slider.oninput = () => select(selectedRow, selectedColumn);
previous.onclick = () => { slider.stepDown(); slider.oninput(); };
next.onclick = () => { slider.stepUp(); slider.oninput(); };
extinction.oninput = () => select(selectedRow, selectedColumn);
find(".parameter button").onclick = () => {
  extinction.value = extinction.defaultValue;
  extinction.oninput();
};
extinction.value = extinction.defaultValue;
select(selectedRow, selectedColumn);
demo.hidden = false;

// Show the Julia reference immediately, including when Wasm is unavailable.
async function enableLiveModels() {
  const { simulate, matchesReference } = await import("./light-run.js");
  const response = await fetch(new URL("./light.wasm", import.meta.url));
  if (!response.ok) throw new Error(`WebAssembly download failed (${response.status})`);
  const { instance } = await WebAssembly.instantiate(await response.arrayBuffer());
  if (!days.every(day => matchesReference(instance.exports, day))) {
    throw new Error("The browser models differ from the Julia reference.");
  }
  runLive = (day, k) => simulate(instance.exports, day, k);
  select(selectedRow, selectedColumn);
  parameter.hidden = false;
  find(".mode").textContent = "You’re running PlantSimEngine models in your browser with WebAssembly.";
}

enableLiveModels().catch(error => {
  runLive = undefined;
  console.warn("Using the reference light simulations.", error);
});
