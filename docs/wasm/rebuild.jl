module LightBuild

using DataFrames, Dates, Pkg, PlantMeteo, PlantSimEngine, PlantSimEngine.Examples, TOML
import JSON

include("compile.jl")

function absorbed(lai, fluxes, duration, k)
    environment = [(Ri_PAR_f=flux, duration=duration) for flux in fluxes]
    model = CompositeModel(Beer(k); status=(LAI=lai,), environment)
    rows = collect_outputs(run!(model; steps=length(fluxes), outputs=:all); sink=DataFrame)
    return rows[rows.variable .== :aPPFD, :value] .* (Dates.value(Second(duration)) / 1e6)
end

# Exercise the full Julia models on the same day as the two browser scenes.
function reference()
    data = JSON.parsefile(joinpath(@__DIR__, "..", "src", "assets", "light-cherry.json"))
    flux = Float64.(data["incoming"])
    @assert length(flux) == 24
    canopy = CompositeModel(ToyLAIModel(); status=(TT_cu=575.0,))
    thermal = final_state(run!(canopy; steps=1, outputs=:none)).LAI
    return [begin
        daily = only(absorbed(lai, (sum(flux) / 24,), Day(1), k))
        hourly = absorbed(lai, flux, Hour(1), k)
        (; stage, k, lai, daily, hourly)
    end for stage in (4, 6) for k in (0.2, 0.6, 1.0)
        for lai in (thermal, data["stages"][string(stage)]["lai"], 0.70)]
end

"""Build a candidate in a new directory. Check it with `node docs/wasm/check.mjs DIRECTORY`."""
function rebuild_demo(directory)
    manifest = TOML.parsefile(joinpath(@__DIR__, "Manifest.toml"))
    string(VERSION) == manifest["julia_version"] || error("Use Julia $(manifest["julia_version"])")
    pinned = only(manifest["deps"]["PlantSimEngine"])
    info = Pkg.dependencies()[Base.PkgId(PlantSimEngine).uuid]
    info.git_revision == pinned["repo-rev"] && info.tree_hash == pinned["git-tree-sha1"] &&
        realpath(info.source) == realpath(pkgdir(PlantSimEngine)) || error("Load the pinned docs/wasm environment")

    mkdir(directory)
    for file in ("Project.toml", "Manifest.toml")
        cp(joinpath(@__DIR__, file), joinpath(directory, file))
    end
    cp(joinpath(@__DIR__, "..", "src", "light_models.jl"), joinpath(directory, "light_models.jl"))
    cd(directory) do
        write("reference.json", JSON.json(reference()), "\n")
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
