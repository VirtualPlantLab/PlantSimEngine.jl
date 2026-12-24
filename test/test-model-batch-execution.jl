module ModelBatchExecutionTests

using Dates, PlantSimEngine, Test
const PSE = PlantSimEngine

PSE.@process "batch_leaf_growth" verbose=false
PSE.@process "batch_plant_total" verbose=false

const Trace = Vector{Tuple{Symbol,Vector{Union{Symbol,Int}}}}

mutable struct WeatherRow
    T::Float64
end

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
    if !isnothing(batch.owner)
        if first(batch).environment isa WeatherRow
            @test batch.rows isa Vector
        else
            @test batch.rows isa PSE._SharedBatchRows
        end
        @test eltype(batch) === typeof(first(batch))
        @test last(batch).status === batch[end].status
        @test_throws BoundsError batch[length(batch) + 1]
    end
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
    any(row -> iszero(row.model.rate), batch) && return PSE.BatchUnavailable()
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

@testset "Prepared batches use private state and refresh forcing each step" begin
    reference = run!(mixed_scene(Trace()); steps=2, outputs=:all)
    log = Trace()
    scene = mixed_scene(log)
    fixed = PSE.Compilation.prepare(scene; outputs=:all, executor=PSE.CPU())
    scalar = PSE.Compilation.prepare(scene; outputs=:all)
    step!(fixed)
    @test current_step(scalar) == 0
    @test final_state(fixed, :a).total == 5.0
    step!(fixed)
    continue!(scalar; steps=2)
    for sim in (fixed, scalar)
        @test isequal(collect_outputs(sim; sink=nothing), collect_outputs(reference; sink=nothing))
    end
    @test isempty(log)
    @test isnothing(PSE.Advanced.compiled_bindings(scene))
    @test_throws ArgumentError PSE.Compilation.prepare(scene; executor=PSE.GPU(:unknown_driver))
end

# The GPU kernel can pool across applications, but its CPU counterpart
# deliberately only supports one application at a time.
PSE.batch_key(m::Growth, ::PSE.GPU) = m.rate > 5 ? :fast : :standard

function pooled_scene(trace; rate=4f0, separate=false)
    template = CompositeModelTemplate((
        ModelSpec(Growth(oftype(rate, 2), trace); name=:growth, on=Many(scale=:Leaf)),
    ))
    a = ObjectInstance(:a, template; root=Object(:a; scale=:Plant, parent=:scene),
        objects=(Object(:a1; scale=:Leaf, parent=:a), Object(:a2; scale=:Leaf, parent=:a)),
        object_overrides=(Override(object=:a2, application=:growth,
            model=Growth(oftype(rate, separate ? 7 : 3), trace)),))
    b = ObjectInstance(:b, template; root=Object(:b; scale=:Plant, parent=:scene),
        objects=(Object(:b1; scale=:Leaf, parent=:b),),
        overrides=(growth=Growth(rate, trace),))
    return CompositeModel(Object(:scene; scale=:Scene), a, b;
        applications=(ModelSpec(PlantTotal(); name=:total, on=One(scale=:Scene),
            inputs=(increments=Many(scale=:Leaf, within=Subtree(), var=:growth),)),),
        environment=[(duration=Hour(1), T=t) for t in (1f0, 2f0)])
end

@testset "Share a kernel across independent instances without merging outputs" begin
    reference = run!(pooled_scene(Trace()); steps=2, outputs=:all)
    for executor in (PSE.GPU(), PSE.Auto(min_batch_size=3))
        trace = Trace()
        sim = run!(pooled_scene(trace); steps=2, outputs=:all, executor, performance=true)
        @test trace == fill((:gpu, [:a1, :a2, :b1]), 2)
        @test PSE.Advanced.runtime_performance(sim).counts[:scheduled_gpu_batches] == 2
        @test final_state(sim, :scene).total == 27
        @test isequal(collect_outputs(sim; sink=nothing), collect_outputs(reference; sink=nothing))
    end
    for (executor, rate, separate, backend) in (
        (PSE.GPU(), 6f0, false, :gpu),  # different application keys
        (PSE.GPU(), 4f0, true, :gpu),   # one override has a different key
        (PSE.CPU(), 4f0, false, :cpu),  # only the GPU method opts in
        (PSE.Auto(min_batch_size=4), 4f0, false, :cpu),
        (PSE.GPU(), 4.0, false, :cpu),  # device method declines Float64
        (PSE.GPU(), 0f0, false, :cpu),  # last row declines during preparation
    )
        trace = Trace()
        sim = run!(pooled_scene(trace; rate, separate); steps=2, outputs=:all, executor)
        @test trace == repeat([(backend, [:a1, :a2]), (backend, [:b1])], 2)
        baseline = run!(pooled_scene(Trace(); rate, separate); steps=2, outputs=:all)
        @test isequal(collect_outputs(sim; sink=nothing), collect_outputs(baseline; sink=nothing))
    end
end

PSE.@process "batch_signal" verbose=false
struct Signal <: AbstractBatch_SignalModel
    sizes::Vector{Int}
end
PSE.inputs_(::Signal) = (input=Default(1.),)
PSE.outputs_(::Signal) = (output=0.,)
PSE.batch_key(::Signal, ::PSE.CPU) = :signal

function PSE.run!(::Signal, status, env, constants, context)
    status.output = status.input + 1
    return nothing
end
function PSE.run_batch!(batch::PSE.ModelBatch{Signal}, ::PSE.CPU)
    push!(first(batch).model.sizes, length(batch))
    for row in batch
        PSE.run!(row.model, row.status, row.environment, row.constants, row.context)
    end
    return nothing
end

@testset "A shared key respects ordering and live status reads" begin
    for (bindings, expected_sizes, result) in (
        (NamedTuple(), [2], 2.),
        ((input=One(id=:a, within=SceneScope(), application=:producer, var=:output),), [1, 1], 3.),
        ((input=One(id=:a, within=SceneScope(), from_status=true, var=:output),), [1, 1], 3.),
    )
        sizes = Int[]
        scene = CompositeModel(Object(:a; scale=:Leaf), Object(:b; scale=:Leaf);
            applications=(
                ModelSpec(Signal(sizes); name=:producer, on=One(id=:a)),
                ModelSpec(Signal(sizes); name=:consumer, on=One(id=:b), inputs=bindings),
            ), environment=(duration=Hour(1),))
        sim = run!(scene; executor=PSE.CPU())
        @test sizes == expected_sizes
        @test final_state(sim, :b).output == result
    end
end

# A backend-specific method lets CPU-only CI check both dispatch and the
# identity of the selected device, even when two applications share a launch.
struct TestBackend
    sizes::Vector{Int}
end
PSE.batch_key(::Signal, ::PSE.GPU{TestBackend}) = :device_signal
function PSE.run_batch!(batch::PSE.ModelBatch{Signal}, executor::PSE.GPU{TestBackend})
    push!(executor.backend.sizes, length(batch))
    for row in batch
        PSE.run!(row.model, row.status, row.environment, row.constants, row.context)
    end
    return nothing
end

@testset "The chosen GPU backend reaches individual and pooled batches" begin
    backend = TestBackend(Int[])
    for executor in (PSE.GPU(backend), PSE.Auto(; min_batch_size=2, backend))
        empty!(backend.sizes)
        cpu = Int[]
        scene = CompositeModel(Object(:a; scale=:Leaf), Object(:b; scale=:Leaf);
            applications=(
                ModelSpec(Signal(cpu); name=:producer, on=One(id=:a)),
                ModelSpec(Signal(cpu); name=:consumer, on=One(id=:b)),
            ), environment=(duration=Hour(1),))
        prepared = PSE.Compilation.prepare(scene; executor)
        sim = run!(scene; executor)
        @test backend.sizes == [2]
        @test isempty(cpu)
        @test final_state(sim, :b).output == 2.
        empty!(backend.sizes)
        step!(prepared)
        @test backend.sizes == [2]
        @test final_state(prepared, :b).output == 2.
    end
end

struct ManualOnce <: AbstractBatch_Plant_TotalModel end
PSE.inputs_(::ManualOnce) = NamedTuple()
PSE.outputs_(::ManualOnce) = (steps=0,)
function PSE.run!(::ManualOnce, status, env, constants, context)
    iszero(status.steps) && run_call!(context, :leaves; publish=true)
    status.steps += 1
    return nothing
end

@testset "Strict GPU allows scalar models, rejects fallback and checks each advance" begin
    backend = TestBackend(Int[])
    executor = PSE.GPU(; backend, strict=true)
    trace = Trace()
    sim = run!(pooled_scene(trace); executor, steps=2)
    @test trace == fill((:gpu, [:a1, :a2, :b1]), 2)
    @test final_state(sim, :scene).total == 27

    # Declined by batch_available and by run_batch! during preparation.
    for scene in (mixed_scene(Trace()), pooled_scene(Trace(); rate=0f0))
        @test_throws "declined a batch" run!(scene; executor)
    end

    # Only the manual call has a device method, and it runs once. Strict mode
    # must work without the optional performance counters.
    scene = CompositeModel(Object(:plant; scale=:Plant),
        Object(:leaf; scale=:Leaf, parent=:plant);
        applications=(
            ModelSpec(ManualOnce(); name=:controller, on=One(scale=:Plant),
                calls=(leaves=Many(scale=:Leaf, within=Subtree(), application=:signal),)),
            ModelSpec(Signal(Int[]); name=:signal, on=Many(scale=:Leaf)),
        ), environment=(duration=Hour(1),))
    manual = run!(scene; executor, steps=0)
    step!(manual)
    @test backend.sizes == [1]
    @test final_state(manual, :leaf).output == 2.
    @test_throws "No GPU batch ran" step!(manual)
end

function growing_scene(trace; rate=2.0f0)
    return CompositeModel(Object(:first; scale=:Leaf);
        applications=(ModelSpec(Growth(rate, trace); name=:growth, on=Many(scale=:Leaf)),),
        environment=(duration=Hour(1), T=1.0f0))
end

@testset "Prepared executors track accepted batches per simulation" begin
    executor = PSE.GPU(TestBackend(Int[]); strict=true)
    for growth in (false, true)
        scene = growing_scene(Trace())
        sim = PSE.Compilation.prepare(scene; executor, growth)
        step!(sim)
        @test final_state(sim, :first).growth == 2.0f0
        @test only(sim.model.applications).model.trace == [(:gpu, [:first])]
        if growth
            register_object!(sim.model, Object(:second; scale=:Leaf))
            step!(sim)
            @test final_state(sim, :first).growth == 4.0f0
            @test final_state(sim, :second).growth == 2.0f0
            @test last(only(sim.model.applications).model.trace) == (:gpu, [:first, :second])
        end
    end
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

struct BufferedGrowth <: AbstractBatch_Leaf_GrowthModel
    allocations::Vector{Int}
    layout::Base.RefValue{Symbol}
end
PSE.outputs_(::BufferedGrowth) = (growth=0.0,)
function PSE.run!(::BufferedGrowth, status, env, constants, context)
    status.growth += 1
    return nothing
end
function PSE.run_batch!(batch::PSE.ModelBatch{BufferedGrowth}, ::PSE.CPU)
    m = first(batch).model
    storage = PSE.batch_workspace!(batch, (:cpu, m.layout[])) do
        push!(m.allocations, length(batch))
        Vector{Float64}(undef, length(batch))
    end
    @test length(storage) == length(batch)
    for (i, row) in enumerate(batch)
        storage[i] = row.status.growth + 1
    end
    for (i, row) in enumerate(batch)
        row.status.growth = storage[i]
    end
    return nothing
end

@testset "Scratch space belongs to one scheduled batch in one simulation" begin
    m = BufferedGrowth(Int[], Ref(:a))
    scene() = CompositeModel(Object(:first; scale=:Leaf);
        applications=(ModelSpec(m; name=:growth, on=Many(scale=:Leaf)),),
        environment=(duration=Hour(1),))
    original = scene()
    a = run!(original; executor=PSE.CPU(), steps=3)
    b = run!(scene(); executor=PSE.CPU(), steps=2)
    continue!(a)
    @test m.allocations == [1, 1]
    @test final_state(a, :first).growth == 4
    @test final_state(b, :first).growth == 2
    m.layout[] = :b
    continue!(a; steps=2)
    @test m.allocations == [1, 1, 1]
    register_object!(original, Object(:second; scale=:Leaf))
    continue!(a; steps=2)
    @test m.allocations == [1, 1, 1, 2]
    @test final_state(a, :first).growth == 8
    @test final_state(a, :second).growth == 2

    # A refresh can replace an object without changing the array dimensions.
    remove_object!(original, :first)
    register_object!(original, Object(:third; scale=:Leaf))
    continue!(a; steps=2)
    @test m.allocations == [1, 1, 1, 2, 2]
    @test final_state(a, :second).growth == 4
    @test final_state(a, :third).growth == 2
end

const EA = PSE.EnvironmentAPI
struct LocalWeather <: EA.AbstractEnvironmentBackend
    scratch::WeatherRow
end
EA.base_step_seconds(::LocalWeather) = 3600.
EA.get_nsteps(::LocalWeather) = 2
EA.environment_variables(::LocalWeather) = Set((:T,))
EA.bind_environment(::LocalWeather, o::Object, ctx, config) = geometry(o).temperature
EA.sample(::LocalWeather, handle, variable::Symbol, time) = handle
function EA.sample_environment(backend::LocalWeather, handle, time, ::EA.PreparedEnvironmentInputs)
    backend.scratch.T = handle
    return backend.scratch
end

@testset "Structural coverage keeps the prepared ID domain after removal" begin
    # A removed object may be absent from the current application index.
    I = Union{ObjectId{Int},ObjectId{Symbol}}
    index = Dict{I,Nothing}()
    delta = PSE.LifecycleDelta()
    @test PSE._structural_delta_covers_environment(index, delta)
    push!(delta.structural_dirty_ids, ObjectId(1), ObjectId(:leaf))
    push!(delta.environment_dirty_ids, ObjectId(:leaf))
    @test PSE._structural_delta_covers_environment(index, delta)
    push!(delta.environment_dirty_ids, ObjectId(2))
    @test !PSE._structural_delta_covers_environment(index, delta)
    push!(delta.structural_dirty_ids, ObjectId(2))
    @test PSE._structural_delta_covers_environment(index, delta)
end

@testset "Spatial samples survive reuse of the sampler's scratch row" begin
    log = Trace()
    scene = CompositeModel(
        Object(2; scale=:Leaf, geometry=(temperature=11.0,)),
        Object(9; scale=:Leaf, geometry=(temperature=17.0,));
        applications=(ModelSpec(Growth(2., log); on=Many(scale=:Leaf),
            environment=Environment(provider=:local_weather)),),
        environment=LocalWeather(WeatherRow(0.0)))
    sim = run!(scene; executor=PSE.CPU(), steps=1)
    @test final_state(sim, 2).growth == 22.0
    @test final_state(sim, 9).growth == 34.0
    @test log == [(:cpu, [2, 9])]

    # A structural edit must not mask a pending change to a surviving leaf.
    move_object!(scene, 2, (temperature=19.0,))
    register_object!(scene, Object(10; scale=:Branch))
    continue!(sim)
    @test final_state(sim, 2).growth == 60.0
    @test final_state(sim, 9).growth == 68.0
end

@testset "A fixed Many call keeps distinct spatial samples" begin
    scene = CompositeModel(
        Object(:plant; scale=:Plant, geometry=(temperature=0.0,)),
        Object(2; scale=:Leaf, parent=:plant, geometry=(temperature=11.0,)),
        Object(9; scale=:Leaf, parent=:plant, geometry=(temperature=17.0,));
        applications=(
            ModelSpec(ManualOnce(); name=:controller, on=One(scale=:Plant),
                calls=(leaves=Many(scale=:Leaf, within=Subtree(), application=:growth),)),
            ModelSpec(Growth(2., Trace()); name=:growth, on=Many(scale=:Leaf),
                environment=Environment(provider=:local_weather)),
        ), environment=LocalWeather(WeatherRow(0.0)))
    sim = PSE.Compilation.prepare(scene; executor=PSE.CPU())
    step!(sim)
    @test final_state(sim, 2).growth == 22.0
    @test final_state(sim, 9).growth == 34.0
    @test only(s.model for s in sim.model.applications if s.name === :growth).trace == [(:cpu, [2, 9])]
end

@testset "A failed batch is never replayed on another backend" begin
    trace = Trace()
    scene = growing_scene(trace; rate=-1.0f0)
    @test_throws "failed after writing growth" run!(scene; executor=PSE.GPU())
    @test trace == [(:gpu, [:first])]
    @test model_status(scene, :first).growth == -1.0f0
end

end # module
