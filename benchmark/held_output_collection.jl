# Load with include("benchmark/held_output_collection.jl") in the project
# being measured, then call HeldOutputCollection.measure().
module HeldOutputCollection
using PlantSimEngine, Statistics

PlantSimEngine.@process "held_signal" verbose = false
struct Signal <: AbstractHeld_SignalModel end
PlantSimEngine.inputs_(::Signal) = NamedTuple()
PlantSimEngine.outputs_(::Signal) = (level=0.0,)
function PlantSimEngine.run!(::Signal, status, environment, constants, context)
    status.level = 10_000.0 * context.object_id.value + context.time
    return nothing
end

function scenario(steps, leaves)
    objects = [Object(i; scale=:Leaf, parent=0) for i in 1:leaves]
    model = CompositeModel(Object(0; scale=:Scene), objects...;
        applications=(ModelSpec(Signal(); name=:signal, on=Many(scale=:Leaf)),))
    outputs = OutputRequest(:Leaf, :level; name=:series, application=:signal)
    run!(model; steps, outputs)
end

collect_series(sim) = collect_outputs(sim, :series; sink=nothing)

function measure(steps, leaves; trials=12)
    sim = scenario(steps, leaves)
    ids = sort!(collect(1:leaves); by=string)
    rows = collect_series(sim)
    @assert length(rows) == steps * leaves
    for (i, row) in enumerate(rows)
        t, j = div(i - 1, leaves) + 1, mod1(i, leaves)
        @assert row.timestep == t && row.object_id == ids[j]
        @assert row.value == 10_000 * ids[j] + t
    end
    elapsed = [1e3 * (@elapsed collect_series(sim)) for _ in 1:trials]
    return (; steps, leaves, median_ms=median(elapsed), bytes=@allocated(collect_series(sim)), elapsed)
end

measure() = [measure(n, k) for (n, k) in ((1040, 1), (4160, 1), (8320, 1), (4160, 16))]
end
