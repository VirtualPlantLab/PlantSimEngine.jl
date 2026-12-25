using Dates
using PlantSimEngine
const PSE = PlantSimEngine

# Toy gross assimilation rates in μmol CO₂ m⁻² s⁻¹. The log records which
# implementation actually ran and how many leaves it processed.
PSE.@process "light_response" verbose = false
struct CappedResponse{L} <: AbstractLight_ResponseModel
    capacity::Float32
    log::L
end
struct LinearResponse <: AbstractLight_ResponseModel
    log::Vector{Tuple{Symbol,Int}}
end

PSE.inputs_(::AbstractLight_ResponseModel) = (aPPFD=Required(Float32),)
PSE.outputs_(::AbstractLight_ResponseModel) = (assimilation=0f0,)
surface_rate(unit) = VariableContract(; unit, basis=:surface_area, temporal=:second,
    aggregation=:rate, extent=:intensive)
PSE.variable_contracts_(::AbstractLight_ResponseModel) = (
    aPPFD=surface_rate(:micromol_photon), assimilation=surface_rate(:micromol_co2),
)

capped_rate(light, capacity) = min(light / 16f0, capacity)

function PSE.run!(model::CappedResponse, status, env, constants, context)
    status.assimilation = capped_rate(status.aPPFD, model.capacity)
    isnothing(model.log) || push!(model.log, (:scalar, 1))
    return nothing
end

function PSE.run_batch!(batch::PSE.ModelBatch{<:CappedResponse}, ::PSE.CPU)
    for row in batch
        row.status.assimilation = capped_rate(row.status.aPPFD, row.model.capacity)
    end
    push!(batch[1].model.log, (:cpu, length(batch)))
    return nothing
end

# The shade tree only supplies the ordinary scalar implementation.
function PSE.run!(model::LinearResponse, status, env, constants, context)
    status.assimilation = status.aPPFD / 32f0
    push!(model.log, (:shade, 1))
    return nothing
end

# Every leaf consumes the result through the same downstream application.
PSE.@process "leaf_uptake" verbose = false
struct LeafUptake <: AbstractLeaf_UptakeModel
    log::Vector{Tuple{Symbol,Int}}
end
PSE.inputs_(::LeafUptake) = (assimilation=Required(Float32), area=Required(Float32))
PSE.outputs_(::LeafUptake) = (uptake=0f0,)
PSE.variable_contracts_(::LeafUptake) = (
    assimilation=surface_rate(:micromol_co2),
    area=VariableContract(unit=:square_metre, basis=:organ, temporal=:instantaneous,
        aggregation=:state, extent=:extensive),
    uptake=VariableContract(unit=:micromol_co2, basis=:organ, temporal=:second,
        aggregation=:rate, extent=:extensive),
)

function PSE.run!(::LeafUptake, status, env, constants, context)
    status.uptake = status.assimilation * status.area
    return nothing
end

function plant_template(species, response)
    spec = ModelSpec(response; name=:response, on=Many(scale=:Leaf))
    return CompositeModelTemplate((spec,); species)
end

function plant(name, template, leaves; overrides=NamedTuple())
    objects = map(leaves) do (id, light)
        Object(id; scale=:Leaf, parent=name, status=Status(aPPFD=light, area=0.125f0))
    end
    return ObjectInstance(name, template; root=Object(name; scale=:Plant, parent=:scene),
        objects, overrides)
end

# This one application spans both species. It can still run on the CPU
# when the response model runs on the GPU.
function PSE.run_batch!(batch::PSE.ModelBatch{LeafUptake}, ::PSE.CPU)
    for row in batch
        PSE.run!(row.model, row.status, row.environment, row.constants, row.context)
    end
    push!(first(batch).model.log, (:uptake_cpu, length(batch)))
    return nothing
end

function scene(log)
    cacao = plant_template(:cacao, CappedResponse(16f0, log))
    shade = plant_template(:shade, LinearResponse(log))
    a = plant(:cacao_a, cacao, ((:a1, 64f0), (:a2, 384f0)))
    b = plant(:cacao_b, cacao, ((:b1, 64f0), (:b2, 384f0));
        overrides=(response=CappedResponse(8f0, log),))
    tree = plant(:tree, shade, ((:s1, 512f0),))
    return CompositeModel(Object(:scene; scale=:Scene), a, b, tree;
        applications=(ModelSpec(LeafUptake(log); on=Many(scale=:Leaf)),),
        environment=(duration=Hour(1),))
end

function simulate(; kwargs...)
    log = Tuple{Symbol,Int}[]
    sim = PSE.run!(scene(log); steps=1, outputs=:all, kwargs...)
    uptake = map(id -> final_state(sim, id).uptake, (:a1, :a2, :b1, :b2, :s1))
    @assert uptake == (0.5f0, 2f0, 0.5f0, 1f0, 2f0)
    @assert count(==((:shade, 1)), log) == 1
    return (; uptake, log)
end
