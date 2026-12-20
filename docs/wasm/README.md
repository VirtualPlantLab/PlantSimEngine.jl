# Rebuild the interactive light demo

The site serves the reviewed files in `docs/src/assets`. The weather inputs,
leaf masses, surveys and Julia reference trajectories live in `light-data.js`.
The browser runs the leaf area and interception models in `light.wasm` through
`light-run.js`. Ordinary documentation builds copy these files unchanged.

Run `node docs/wasm/check.mjs` from the repository root with Node 24.10.0.
This checks the file hashes in `bundle.json`, compares the browser results with
all 21 Julia reference days at *k* = 0.60 and checks physical bounds and daily
energy conservation for the uniform canopy across 81 settings of *k*.

## Review a candidate

Run **Rebuild interactive demo** manually in GitHub Actions. The workflow
uploads a candidate for review. It has read access to the repository.

For a local rebuild, open Julia 1.12.1 with `docs/wasm` as the active project.

```julia
using Pkg
Pkg.instantiate()
project = dirname(Base.active_project())
include(joinpath(project, "rebuild.jl"))
candidate = rebuild_demo(joinpath(mktempdir(), "candidate"))
run(`node $(joinpath(project, "check.mjs")) $candidate`)
```

The pinned PlantSimEngine revision supplies the models, the weather file,
both Julia example files and the browser adapter. To test a different revision,
change the full commit in `Project.toml` and regenerate `Manifest.toml` with
the same Julia version. Keep both files together.

Inspect `report.json` for the tested module, numerical error and files that
differ from the reviewed bundle. Binaryen can emit different bytes for
equivalent models. Review the inputs and trajectories as well as the hashes.
To adopt a candidate, submit the three browser files under `docs/src/assets`,
the two Julia examples under `docs/src`, and the matching environment and
`bundle.json` under `docs/wasm` together in a pull request.
