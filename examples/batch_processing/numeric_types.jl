module NumericBatchExample

using Dates, PlantSimEngine, Unitful
using MonteCarloMeasurements: AbstractParticles, Particles, StaticParticles
import KernelAbstractions as KA
const PSE = PlantSimEngine

PSE.@process "biomass_production" verbose=false

# A teaching model. T is the type of the efficiency, X the type of the light.
struct LightYield{T,X} <: AbstractBiomass_ProductionModel
    rue::T
end
LightYield(rue, light) = LightYield{typeof(rue),typeof(light)}(rue)

PSE.inputs_(::LightYield{T,X}) where {T,X} = (light=Required(X),)
# The result of g/mol times mol needs storage in g.
PSE.outputs_(m::LightYield{T,X}) where {T,X} = (growth=zero(m.rue * zero(X)),)

function PSE.run!(model::LightYield, status, environment, constants, context)
    status.growth = model.rue * status.light
    return nothing
end

function PSE.run_batch!(batch::PSE.ModelBatch{<:LightYield},
                        gpu::PSE.GPU{<:KA.Backend})
    return PSE.run_kernel_batch!(batch, gpu.backend)
end

# Limit the device method to the combinations checked below.
supported(rue, light) = false
supported(::Float32, ::Float32) = true
supported(::typeof(1f0u"g/mol"), ::typeof(1f0u"mol")) = true
supported(::StaticParticles{Float32,4}, ::StaticParticles{Float32,4}) = true
function PSE.batch_available(batch::PSE.ModelBatch{<:LightYield},
                             ::PSE.GPU{<:KA.Backend})
    return all(row -> supported(row.model.rue, row.status.light), batch)
end

function plants(rue, light_a, light_b)
    model = LightYield(rue, light_a)
    return CompositeModel(
        Object(:a; scale=:Plant, status=Status(light=light_a)),
        Object(:b; scale=:Plant, status=Status(light=light_b));
        applications=(ModelSpec(model; on=Many(scale=:Plant)),),
        environment=(duration=Day(1),),
    )
end

# Compare every draw. Comparing only the means can hide a permutation.
values_of(x) = x
values_of(x::AbstractParticles) = Vector(x)

function compare(rue, light_a, light_b; expect_gpu=true)
    scene() = plants(rue, light_a, light_b)
    results(sim) = map(id -> final_state(sim, id).growth, (:a, :b))
    reference = results(run!(scene()))
    sim = run!(scene(); executor=PSE.GPU(strict=expect_gpu), performance=true)
    actual = results(sim)
    batches = get(PSE.Advanced.runtime_performance(sim).counts, :scheduled_gpu_batches, 0)
    @assert batches == (expect_gpu ? 1 : 0)
    @assert typeof(actual) === typeof(reference)
    @assert values_of.(actual) == values_of.(reference)
    return (; batches, growth=values_of.(actual))
end

function check()
    plain = compare(1.5f0, 10f0, 6f0)
    quantities = compare(1.5f0u"g/mol", 10f0u"mol", 6f0u"mol")
    @assert quantities.growth == (15f0u"g", 9f0u"g")

    # Keep the same four paired draws in both representations and both plants.
    rue = Float32[1, 2, 1.5, 0.5]
    a = Float32[8, 9, 10, 11]
    b = Float32[4, 5, 6, 7]
    fixed = compare(StaticParticles(rue), StaticParticles(a), StaticParticles(b))
    dynamic = compare(Particles(rue), Particles(a), Particles(b); expect_gpu=false)
    @assert fixed.growth == dynamic.growth == (rue .* a, rue .* b)
    return (; plain, quantities, fixed, dynamic)
end

end

NumericBatchExample.check()
