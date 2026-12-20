module LightBuild

using DataFrames, Dates, Pkg, PlantMeteo, PlantSimEngine, PlantSimEngine.Examples, TOML
import JSON

# The simulation, weather file and browser entry points all come from the
# same pinned revision, even when the documentation checkout has moved on.
const ROOT = pkgdir(PlantSimEngine)
include(joinpath(ROOT, "docs", "src", "light_demo.jl"))
include("compile.jl")

function reference()
    # Convert the bundled daily radiation totals from MJ m⁻² to mean W m⁻².
    weather = read_weather(
        joinpath(ROOT, "examples", "meteo_day.csv"),
        :Ri_SW_f => (x -> x .* 1e6 ./ 86_400) => :Ri_SW_f,
        :Ri_PAR_f => (x -> x .* 1e6 ./ 86_400) => :Ri_PAR_f,
        :Ri_NIR_f => (x -> x .* 1e6 ./ 86_400) => :Ri_NIR_f;
        duration=Day,
    )
    canopy = CompositeModel(ToyDegreeDaysCumulModel(), ToyLAIModel(), Beer(0.6); environment=weather)
    sim = run!(canopy; steps=length(weather), outputs=:all)
    rows = collect_outputs(sim; sink=DataFrame)
    series(name) = rows[rows.variable .== name, :value]
    absorbed = series(:aPPFD) .* Dates.value.(Second.(weather[:duration])) ./ 1e6
    LightDemo.write_data(weather, series(:TT_cu), series(:LAI), absorbed)
end

"""Build a candidate in a new directory. Check it with `node docs/wasm/check.mjs DIRECTORY`."""
function rebuild_demo(directory)
    manifest = TOML.parsefile(joinpath(@__DIR__, "Manifest.toml"))
    string(VERSION) == manifest["julia_version"] || error("Use Julia $(manifest["julia_version"])")
    pinned = only(manifest["deps"]["PlantSimEngine"])
    info = Pkg.dependencies()[Base.PkgId(PlantSimEngine).uuid]
    info.git_revision == pinned["repo-rev"] && info.tree_hash == pinned["git-tree-sha1"] &&
        realpath(info.source) == realpath(ROOT) || error("Load the pinned docs/wasm environment")

    mkdir(directory)
    for file in ("Project.toml", "Manifest.toml")
        cp(joinpath(@__DIR__, file), joinpath(directory, file))
    end
    sources = joinpath(ROOT, "docs", "src")
    for file in ("light_models.jl", "light_demo.jl")
        cp(joinpath(sources, file), joinpath(directory, file))
    end
    cp(joinpath(sources, "assets", "light-run.js"), joinpath(directory, "light-run.js"))
    cd(directory) do
        reference()
        compile_light("light.wasm")
        versions = (julia=string(VERSION), plant_sim_engine=info.git_revision,
            wasm_target=string(pkgversion(WasmTarget)),
            binaryen=only(manifest["deps"]["Binaryen_jll"])["version"])
        write("versions.json", JSON.json(versions), "\n")
    end
    return abspath(directory)
end

end

using .LightBuild: rebuild_demo
