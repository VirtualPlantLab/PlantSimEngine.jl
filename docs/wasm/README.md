# Rebuild the interactive light demo

The [wild cherry experiment](cherry/README.md) combines two AMAPSim
architectures, a day of weather and two WebAssembly modules. PlantSimEngine
estimates leaf area from thermal time and applies Beer’s law. ArchimedLight
calculates absorption in 3D. Ordinary documentation builds serve the reviewed
files in `docs/src/assets` without compiling either module.

## Check the published files

Run these commands from the repository root with Node 24.10.0.

```sh
shasum -a 256 -c docs/wasm/cherry/SHA256SUMS
node docs/wasm/check.mjs
node docs/wasm/check-cherry.mjs
```

The first two checks verify the reviewed files and test energy conservation
for 81 values of Beer’s extinction coefficient at both growth stages. The
last check compares all eight 3D scenes and the daily and hourly Beer
calculations with the frozen Julia results in `light-cherry.json`.

## Review a candidate

Run **Rebuild interactive demo** manually in GitHub Actions. The workflow
uploads separate PlantSimEngine and ArchimedLight candidates for review.
It has read access to the repository.

To rebuild the PlantSimEngine module locally, open Julia 1.12.1 with
`docs/wasm` as the active project.

```julia
using Pkg
Pkg.instantiate()
project = dirname(Base.active_project())
include(joinpath(project, "rebuild.jl"))
candidate = rebuild_demo(joinpath(mktempdir(), "candidate"))
run(`node $(joinpath(project, "check.mjs")) $candidate`)
assets = joinpath(project, "..", "src", "assets")
run(`node $(joinpath(project, "check-cherry.mjs")) $(joinpath(assets, "light-archimed.wasm")) "" $(joinpath(candidate, "light.wasm"))`)
```

The pinned PlantSimEngine revision supplies the process models.
[`light_models.jl`](../src/light_models.jl) defines the two browser entry
points. To test a different revision, change the full commit in `Project.toml`
and regenerate `Manifest.toml` with the same Julia version.

Inspect `report.json` for differences from a fresh Julia simulation
(`reference.json`) and changes to the reviewed files. The workflow also saves
the comparison with the frozen scenes in `cherry-report.json`. Binaryen can
emit different bytes for equivalent models. Review the numbers and the hashes
before submitting `light.wasm`, its entry points, the matching environment and
`bundle.json` together in a pull request.
