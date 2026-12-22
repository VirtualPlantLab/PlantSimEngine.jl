module ModelBatchExecutionTests

using Dates, PlantSimEngine, Test
const PSE = PlantSimEngine

PSE.@process "batch_leaf_growth" verbose=false
PSE.@process "batch_plant_total" verbose=false

const Trace = Vector{Tuple{Symbol,Vector{Union{Symbol,Int}}}}

struct Growth{T} <: AbstractBatch_Leaf_GrowthModel
    rate::T
    trace::Trace
end
PSE.environment_inputs_(m::Growth) = (T=zero(m.rate),)
PSE.outputs_(m::Growth) = (growth=zero(m.rate),)

function PSE.run!(m::Growth, status, env, constants, context)
    push!(m.trace, (:scalar, [object_id(context).value]))
    status.growth += m.rate * env.T
    return nothing
end

function grow!(batch, backend)
    push!(batch[1].model.trace, (backend, [row.object_id.value for row in batch]))
    for row in batch
        @test row.object_id == object_id(row.context)
        row.status.growth += row.model.rate * row.environment.T
    end
    return nothing
end
PSE.run_batch!(batch::PSE.ModelBatch{<:Growth}, ::PSE.CPU) = grow!(batch, :cpu)

# Exercise device selection on every CI worker with a Float32-only stand-in.
PSE.batch_available(::PSE.ModelBatch{Growth{T}}, ::PSE.GPU) where {T} = T === Float32
function PSE.run_batch!(batch::PSE.ModelBatch{<:Growth}, ::PSE.GPU)
    grow!(batch, :gpu)
    batch[1].model.rate < 0 && error("failed after writing growth")
    return nothing
end

# This downstream model deliberately implements only the ordinary scalar API.
struct PlantTotal <: AbstractBatch_Plant_TotalModel end
PSE.inputs_(::PlantTotal) = (increments=Default([0.0]),)
PSE.outputs_(::PlantTotal) = (total=0.0,)
function PSE.run!(::PlantTotal, status, env, constants, context)
    status.total = sum(status.increments)
    return nothing
end

function mixed_scene(trace)
    template = CompositeModelTemplate((
        ModelSpec(Growth(2.0, trace); name=:growth, on=Many(scale=:Leaf)),
        ModelSpec(PlantTotal(); name=:sum, on=One(scale=:Plant),
            inputs=(increments=Many(scale=:Leaf, within=Subtree(),
                application=:growth, var=:growth),)),
    ))
    a = ObjectInstance(:a, template; root=Object(:a; scale=:Plant, parent=:scene),
        objects=(Object(:a1; scale=:Leaf, parent=:a), Object(:a2; scale=:Leaf, parent=:a)),
        object_overrides=(Override(object=:a2, application=:growth, model=Growth(3.0, trace)),))
    b = ObjectInstance(:b, template; root=Object(:b; scale=:Plant, parent=:scene),
        objects=(Object(:b1; scale=:Leaf, parent=:b),),
        overrides=(growth=Growth(4.0, trace),))
    return CompositeModel(Object(:scene; scale=:Scene), a, b;
        environment=[(duration=Hour(1), T=t) for t in (1.0, 2.0)])
end

@testset "Batch execution preserves instance, object and output identities" begin
    scalar = Trace()
    reference = run!(mixed_scene(scalar); steps=2, outputs=:all)
    @test length(scalar) == 6
    @test all(call -> first(call) == :scalar, scalar)

    for executor in (PSE.CPU(), PSE.GPU())
        # These Float64 leaves decline the GPU even when explicitly requested.
        trace = Trace()
        sim = run!(mixed_scene(trace); steps=2, outputs=:all, executor, performance=true)
        @test PSE.Advanced.runtime_performance(sim).counts[:scheduled_cpu_batches] == 4
        @test length(trace) == 4
        @test count(==((:cpu, [:a1, :a2])), trace) == 2
        @test count(==((:cpu, [:b1])), trace) == 2
        @test final_state(sim, :a).total == 15.0
        @test final_state(sim, :b).total == 12.0
        @test isequal(collect_outputs(sim; sink=nothing), collect_outputs(reference; sink=nothing))
    end
end

function growing_scene(trace; rate=2.0f0)
    return CompositeModel(Object(:first; scale=:Leaf);
        applications=(ModelSpec(Growth(rate, trace); name=:growth, on=Many(scale=:Leaf)),),
        environment=(duration=Hour(1), T=1.0f0))
end

@testset "Auto uses the current batch size after lifecycle changes" begin
    @test_throws ArgumentError PSE.Auto(min_batch_size=0)
    trace = Trace()
    scene = growing_scene(trace)
    sim = run!(scene; executor=PSE.Auto(min_batch_size=2), outputs=:all)
    register_object!(scene, Object(:second; scale=:Leaf))
    continue!(sim)
    remove_object!(scene, :first)
    continue!(sim)
    @test trace == [(:cpu, [:first]), (:gpu, [:first, :second]), (:cpu, [:second])]
    @test last.(outputs(sim)[(:growth, ObjectId(:first), :growth)]) == Float32[2, 4]
    @test last.(outputs(sim)[(:growth, ObjectId(:second), :growth)]) == Float32[2, 4]
end

const EA = PSE.EnvironmentAPI
mutable struct WeatherRow
    T::Float64
end
struct LocalWeather <: EA.AbstractEnvironmentBackend
    scratch::WeatherRow
end
EA.base_step_seconds(::LocalWeather) = 3600.
EA.get_nsteps(::LocalWeather) = 1
EA.environment_variables(::LocalWeather) = Set((:T,))
EA.bind_environment(::LocalWeather, o::Object, ctx, config) = geometry(o).temperature
EA.sample(::LocalWeather, handle, variable::Symbol, time) = handle
function EA.sample_environment(backend::LocalWeather, handle, time, ::EA.PreparedEnvironmentInputs)
    backend.scratch.T = handle
    return backend.scratch
end

@testset "Spatial samples survive reuse of the sampler's scratch row" begin
    log = Trace()
    scene = CompositeModel(
        Object(2; scale=:Leaf, geometry=(temperature=11.0,)),
        Object(9; scale=:Leaf, geometry=(temperature=17.0,));
        applications=(ModelSpec(Growth(2., log); on=Many(scale=:Leaf),
            environment=Environment(provider=:local_weather)),),
        environment=LocalWeather(WeatherRow(0.0)))
    sim = run!(scene; executor=PSE.CPU())
    @test final_state(sim, 2).growth == 22.0
    @test final_state(sim, 9).growth == 34.0
    @test log == [(:cpu, [2, 9])]
end

@testset "A failed batch is never replayed on another backend" begin
    trace = Trace()
    scene = growing_scene(trace; rate=-1.0f0)
    @test_throws "failed after writing growth" run!(scene; executor=PSE.GPU())
    @test trace == [(:gpu, [:first])]
    @test model_status(scene, :first).growth == -1.0f0
end

end # module
