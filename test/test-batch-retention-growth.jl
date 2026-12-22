module BatchRetentionGrowthTests

using PlantSimEngine, Test
const PSE = PlantSimEngine

PSE.@process "batch_retention_growth" verbose=false
PSE.@process "batch_retention_reader" verbose=false

struct Growth <: AbstractBatch_Retention_GrowthModel
    allocations::Vector{Int}
end
PSE.outputs_(::Growth) = (biomass=0.0,)
function PSE.run!(::Growth, status, env, constants, context)
    status.biomass += 1
    return nothing
end
function PSE.run_batch!(batch::PSE.ModelBatch{Growth}, ::PSE.CPU)
    scratch = PSE.batch_workspace!(batch, :biomass) do
        push!(first(batch).model.allocations, length(batch))
        Vector{Float64}(undef, length(batch))
    end
    for (i, row) in enumerate(batch)
        scratch[i] = row.status.biomass + 1
        row.status.biomass = scratch[i]
    end
    return nothing
end

struct Reader <: AbstractBatch_Retention_ReaderModel end
PSE.inputs_(::Reader) = (prior=Default(0.0),)
PSE.outputs_(::Reader) = (seen=0.0,)
function PSE.run!(::Reader, status, env, constants, context)
    status.seen = status.prior
    return nothing
end

@testset "First temporal dependency of a newborn scale preserves unrelated batches" begin
    leaf = Growth(Int[])
    female = Growth(Int[])
    scene = CompositeModel(Object(:leaf; scale=:Leaf); applications=(
        ModelSpec(leaf; name=:leaf_growth, on=Many(scale=:Leaf)),
        ModelSpec(female; name=:female_growth, on=Many(scale=:Female)),
        ModelSpec(Reader(); name=:female_reader, on=Many(scale=:Female),
            inputs=(PreviousTimeStep(:prior) => One(within=Self(),
                application=:female_growth, var=:biomass),)),
        ModelSpec(Growth(Int[]); name=:male_growth, on=Many(scale=:Male)),
        ModelSpec(Reader(); name=:male_reader, on=Many(scale=:Male),
            inputs=(PreviousTimeStep(:prior) => One(within=Self(),
                application=:male_growth, var=:biomass),)),
        ModelSpec(Reader(); name=:monitor, on=Many(scale=:Monitor),
            inputs=(PreviousTimeStep(:prior) => One(SceneScope(); id=:leaf,
                application=:leaf_growth, var=:biomass),)),
    ))
    sim = run!(scene; steps=2, executor=PSE.CPU(), outputs=:none, performance=true)
    @test isempty(sim.output_retention.temporal_dependencies)
    @test leaf.allocations == [1]

    register_object!(scene, Object(:f; scale=:Female))
    continue!(sim; steps=2)
    @test (:female_growth, :biomass) in sim.output_retention.temporal_dependencies
    @test final_state(sim, :f).seen == 1
    history = sim.temporal_streams[(:female_growth, ObjectId(:f), :biomass)]
    @test last(history) == (4.0, 2.0)
    @test leaf.allocations == [1]

    register_object!(scene, Object(:m; scale=:Male))
    continue!(sim; steps=2)
    @test final_state(sim, :m).seen == 1
    @test final_state(sim, :f).seen == 3
    @test sim.temporal_streams[(:female_growth, ObjectId(:f), :biomass)] === history
    @test last(history) == (6.0, 4.0)
    @test leaf.allocations == female.allocations == [1]
    @test PSE.Advanced.runtime_performance(sim).counts[:output_retention_compiles] == 2

    # A new reader of an existing producer needs a fresh output binding
    # even when the producer itself was absent from the structural delta.
    register_object!(scene, Object(:monitor; scale=:Monitor))
    continue!(sim; steps=2)
    @test final_state(sim, :monitor).seen == 7
    @test last(sim.temporal_streams[(:leaf_growth, ObjectId(:leaf), :biomass)]) == (8.0, 8.0)
    @test leaf.allocations == [1, 1]
end

end
