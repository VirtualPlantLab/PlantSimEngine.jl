// Use the browser mesh adapter for both engines. Only the inputs cross into Julia.
import { mkdir, readFile, writeFile } from "node:fs/promises";
import { join } from "node:path";
import { sceneData, snapshot } from "../../src/assets/light-cherry.mjs";

const directory = process.argv[2];
const data = JSON.parse(await readFile(new URL("../../src/assets/light-cherry.json", import.meta.url)));
const arrays = (_, value) => ArrayBuffer.isView(value) ? Array.from(value) : value;

await mkdir(directory);
for (const stage of [4, 6]) {
  for (const wood of [false, true]) {
    const scene = sceneData(snapshot(stage, wood, data), data.forcing);
    const name = (wood ? "wood" : "bare") + stage + ".json";
    await writeFile(join(directory, name), JSON.stringify(scene, arrays));
  }
}
