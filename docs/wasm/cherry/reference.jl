module CherryReference

import ArchimedLight as AL
const GB = AL.GeometryBasics
const PG = AL.PlantGeom
const MTG = AL.MultiScaleTreeGraph

# Adapted from ArchimedLight docs/live_wheat/verify_kernel.jl (MIT).
# Leaves have one receiver each. All wood, when present, shares the last
# receiver and casts shadows without contributing to the leaf PAR total.
function fixture(path)
    raw = AL.JSON.parse(read(path, String))
    vertices = collect(Float64, raw["vertices"])
    triangles = collect(Int, raw["faces"])
    ids = collect(Int, raw["nodes"])
    areas = collect(Float64, raw["areas"])
    leaves = collect(Int, raw["leaves"])
    ground = Float64(raw["ground_area"])
    weather = collect(Float64, raw["weather"])
    params = collect(Float64, raw["params"])
    n = length(areas)
    @assert ground == 4.0 && length(weather) == 72
    @assert length(params) == 58 + 3n
    @assert all(==(0.15), params[59:58+n]) && all(iszero, params[59+n:end])
    @assert Set(ids) == Set(1:n) && leaves == collect(1:length(leaves))
    @assert n - length(leaves) in (0, 1)

    points = [GB.Point{3,Float64}(vertices[i:i+2]...) for i in 1:3:length(vertices)]
    faces = [GB.TriangleFace{Int}(triangles[i:i+2]...) for i in 1:3:length(triangles)]
    root = MTG.Node(n + 1, MTG.MutableNodeMTG(:/, :Scene, 0, 0), Dict{Symbol,Any}())
    nodes = Dict{Int,PG.SceneNodeData{Float64}}()
    group = AL.GroupModel("cherry")
    group.types["opaque"] = AL.translucent(; par=0.15, nir=0.0, transparency=0.0)
    for i in 1:n
        nodes[i] = PG.SceneNodeData(areas[i], (0.0, 0.0, 0.0), i)
        MTG.Node(i, root, MTG.MutableNodeMTG(:+, :Receiver, i, 1),
            Dict{Symbol,Any}(:group => "cherry", :type => "opaque"))
    end
    models = AL.LightModels([group])
    date = AL.Dates.Date(2025, 1, 1) + AL.Dates.Day(Int(params[9]) - 1)
    return (; path, root, points, faces, ids, areas, leaves, ground, nodes, models,
        date, latitude=params[8], sw=weather[1:3:end], par=weather[2:3:end], direct=weather[3:3:end])
end

function solve(sim, d, hour)
    forcing = AL.interpolate_radiation(d.sw, d.par, d.direct, hour;
        latitude=d.latitude, longitude=3.878, date=d.date, utc_offset_hours=0.0,
        first_timestamp=0.0, interval_hours=1.0, radiation_timestamp=:end)
    row = (; date=d.date, step_duration=3600.0, forcing...)
    budget = AL.run_light(sim, row).budget
    par = [budget.incident_flux.total.par[i] for i in eachindex(d.areas)]
    absorbed = [budget.absorbed_flux.total.par[i] for i in eachindex(d.areas)]
    absorbed_per_ground = sum(budget.absorbed_energy.total.par[i] for i in d.leaves) / (3600 * d.ground)
    @assert all(isfinite, par) && all(isfinite, absorbed)
    @assert isapprox(absorbed_per_ground, sum(absorbed[i] * d.areas[i] for i in d.leaves) / d.ground; atol=1e-7)
    return (; hour, par, absorbed, absorbed_per_ground, incoming=forcing.RI_PAR_f,
        direct_fraction=forcing.direct_fraction, elevation=forcing.sun_elevation)
end

function reference(path, toric)
    d = fixture(path)
    bounds = toric ? (-1.0, -1.0, 1.0, 1.0) :
        (minimum(p[1] for p in d.points), minimum(p[2] for p in d.points),
         maximum(p[1] for p in d.points), maximum(p[2] for p in d.points))
    scene = PG.SceneGeometry(d.root, GB.Mesh(d.points, d.faces), d.ids, d.nodes, d.path, bounds)
    options = AL.LightOptions(; pixel_size=0.01, turtle_sectors=16, toricity=toric,
        scattering=false, cache_radiation=true, nir_interception=false, nir_scattering=false,
        radiation_input_semantics=:sunlit_intensity, store_node_metadata=false)
    sim = AL.LightSimulation(scene, d.models; options)
    # Noon is a separate probe. Integrate only the 24 hourly midpoints.
    cases = [solve(sim, d, h) for h in [12.0; collect(0.5:1.0:23.5)]]
    daily_mol_m2 = 3600 * 4.57e-6 * sum(c.absorbed_per_ground for c in view(cases, 2:length(cases)))
    return (; julia=string(VERSION), version=string(pkgversion(AL)), toric, date=string(d.date),
        pixel_size=options.pixel_size, sectors=options.turtle_sectors, ground_area=d.ground,
        receivers=length(d.areas), triangles=length(d.ids), daily_mol_m2, cases)
end

function generate(scenes, directory)
    mkdir(directory)
    for stage in (4, 6), wood in (false, true), toric in (false, true)
        input = (wood ? "wood" : "bare") * string(stage) * ".json"
        name = toric ? (wood ? "periodic" : "periodicBare") : (wood ? "native" : "bare")
        result = reference(joinpath(scenes, input), toric)
        write(joinpath(directory, name * string(stage) * ".json"), AL.JSON.json(result))
    end
end

end
