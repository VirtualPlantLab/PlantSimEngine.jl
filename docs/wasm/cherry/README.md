# Check the cherry light simulation

Run these checks from the PlantSimEngine repository root with Node 24.10.0.
They use the reviewed files without installing Julia or fetching another model.

```sh
shasum -a 256 -c docs/wasm/cherry/SHA256SUMS
node docs/wasm/check-cherry.mjs
```

The demo loads two exported AMAPSim architectures, stages 4 and 6 of the
same cherry tree at seed 1. Both see the same weather in Montpellier on
15 May 2025 UTC. The [asset credits](../../src/assets/light-credits.txt)
identify the geometry, weather and licences. The growth engine stays offline.
The browser builds the triangles and runs ArchimedLight on them.

The default scene repeats a 2 × 2 m cell with opaque wood. In the isolated
scene the same 4 m² only normalise the tree's absorption. The model uses
10 mm pixels, 16 diffuse sky directions and direct sunlight, with no multiple
scattering. Only leaves contribute to the LAI and the reported PAR.

## Review a rebuild

Run **Rebuild interactive demo** manually in GitHub Actions. Its two jobs
test each candidate alongside the other reviewed module. The cherry job
checks all eight combinations of stage, wood and periodicity. The Julia
reference calls `ArchimedLight.run_light` on the same triangles as the
browser. This checks the light calculation independently of the WebAssembly
kernel. It does not validate the underlying growth model.

Inspect `report.json`, the eight trajectories in `native/` and the candidate
hashes. Each trajectory has an extra noon check and 24 hourly midpoints.
The daily total integrates the midpoints with 4.57 µmol of photons per joule
of PAR. The numerical tolerance is 10⁻⁷ for receiver fluxes in W/m² and
daily totals in mol/m². The workflow uploads candidates for review and
leaves the deployed files unchanged.

## Reproduce the ArchimedLight job locally

Use temporary checkouts and Julia 1.13.1. The
[upstream build receipt](https://github.com/VEZY/ArchimedLight.jl/blob/e013a0b2feddbedb48c5149a53542839af72aad7/docs/live_wheat/artifact_receipt.json)
records the compiler source, WasmTarget 0.5.3 and the SHA-256 of the original
manifest. `Manifest-light.toml` matches that hash. `Manifest-v1.13.toml`
pins the separate native reference environment.

```sh
work=$(mktemp -d)
cp -R docs/wasm/cherry "$work/native"
git clone --filter=blob:none --no-checkout https://github.com/VEZY/ArchimedLight.jl.git "$work/compiler"
git -C "$work/compiler" checkout --detach 5c05b18fbc4433d23ca388a742e50eb7840050c1
git clone --filter=blob:none --no-checkout https://github.com/VEZY/ArchimedLight.jl.git "$work/native/ArchimedLight"
git -C "$work/native/ArchimedLight" checkout --detach e013a0b2feddbedb48c5149a53542839af72aad7
cp docs/wasm/cherry/Manifest-light.toml "$work/compiler/docs/live_wheat/Manifest.toml"
node docs/wasm/cherry/prepare.mjs "$work/scenes"
echo "$work"
```

Open the compiler project at `$work/compiler/docs/live_wheat` in Julia.
The compiler writes into its own temporary checkout.

```julia
import Pkg
project = dirname(Base.active_project())
@assert Pkg.is_manifest_current(project)
Pkg.instantiate()
work = normpath(joinpath(project, "..", "..", ".."))
include(joinpath(work, "native", "compile.jl"))
cp(browser_module_path, joinpath(work, "light-archimed.wasm"))
```

Use a fresh Julia process with `$work/native` as its project.

```julia
import Pkg
project = dirname(Base.active_project())
@assert Pkg.is_manifest_current(project)
Pkg.instantiate()
include(joinpath(project, "reference.jl"))
work = dirname(project)
CherryReference.generate(joinpath(work, "scenes"), joinpath(work, "results"))
```

Return to the original shell to compare both implementations and the
reviewed browser data.

```sh
node docs/wasm/check-cherry.mjs "$work/light-archimed.wasm" "$work/results"
```
