module KernelModelTests
using PlantSimEngine, Dates, Test
import KernelAbstractions
const PSE = PlantSimEngine

@testset "GPU selection with optional drivers" begin
    @test first(PSE.available_devices()) == :CPU
    @test isnothing(PSE._unique_gpu(identity, (nothing, nothing)))
    @test PSE._unique_gpu(identity, (nothing, :example, nothing)) === :example
    @test_throws "Multiple GPU backends" PSE._unique_gpu(identity, (:first, :second))
    @test_throws ArgumentError PSE._resolve_batch_executor(PSE.GPU(:unknown))
    @test_throws ArgumentError PSE._resolve_batch_executor(PSE.Auto(backend=:unknown))
    @test_throws ArgumentError PSE._resolve_batch_executor(PSE.GPU(PSE.CPU()))
    @test_throws ArgumentError PSE._resolve_batch_executor(PSE.GPU(KernelAbstractions.CPU()))
    if PSE.available_devices() == (:CPU,)
        @test isnothing(PSE._resolve_batch_executor(PSE.GPU()).backend)
        @test isnothing(PSE._resolve_batch_executor(PSE.Auto()).backend)
        @test_throws "No GPU backend" PSE._resolve_batch_executor(PSE.GPU(strict=true))
    end
end

PSE.@process "kernel_balance" verbose=false
PSE.@process "kernel_response" verbose=false
PSE.@process "kernel_factor" verbose=false

struct Balance <: AbstractKernel_BalanceModel end
struct Response <: AbstractKernel_ResponseModel end
struct Factor <: AbstractKernel_FactorModel
    rate::Float32
end
struct Fixed <: AbstractKernel_FactorModel
    rate::Float32
end

const capture = Ref{Any}()
PSE.inputs_(::Union{Balance,Response,Factor,Fixed}) = NamedTuple()
PSE.outputs_(::Balance) = (value=0f0, count=0)
PSE.outputs_(::Union{Response,Factor,Fixed}) = (value=0f0,)

function PSE.run!(::Balance, status, env, constants, ctx)
    ctx isa PSE.RunContext && (capture[] = ctx)
    for i in 1:2
        run_call!(ctx, :response; sampled_environment=env, publish=false)
        status.count += 1
    end
    return nothing
end
function PSE.run!(::Response, status, env, constants, ctx)
    factor = call_model(ctx, :factor)
    run_call!(ctx, :factor; sampled_environment=env, publish=false)
    status.value += factor.rate
    return nothing
end
function PSE.run!(factor::Factor, status, env, constants, ctx)
    status.value += factor.rate * env.T
    return nothing
end
function PSE.run!(factor::Fixed, status, env, constants, ctx)
    status.value = factor.rate
    return nothing
end

function tree(law)
    response = PSE.KernelModel(Response(); factor=PSE.KernelModel(law))
    return PSE.KernelModel(Balance(); response)
end

@testset "Kernel models specialize the ordinary model methods" begin
    initial = (value=0f0, count=Int32(0))
    climate = (T=3f0,)
    names = Val((:count, :value))
    for (law, expected) in ((Factor(2f0), 16f0), (Fixed(2f0), 4f0))
        model = tree(law)
        @test isbits(model)
        output = @inferred PSE.kernel_step(model, initial, climate, nothing, names)
        @test output === (count=Int32(2), value=expected)
        @test PSE.kernel_step!([initial], model, initial, climate, nothing, names) === output
        @test_throws BoundsError PSE.kernel_step!(typeof(initial)[], model, initial, climate, nothing, names)
        @test initial === (value=0f0, count=Int32(0))
    end
    # Exercise the generic launch in CI using the KernelAbstractions CPU backend.
    rows = [(model=tree(Factor(k)), status=initial, environment=climate) for k in (1f0, 2f0, 3f0)]
    outputs = fill((count=Int32(0), value=0f0), length(rows))
    @test PSE.run_kernel!(outputs, rows, nothing, names; workgroupsize=2) === outputs
    @test getproperty.(outputs, :value) == [8f0, 16f0, 24f0]
    @test all(row -> row.status === initial, rows)
    @test_throws DimensionMismatch PSE.run_kernel!(outputs[1:2], rows, nothing, names)
    ctx = PSE.KernelContext(tree(Factor(2f0)).calls, initial, nothing)
    @test_throws ArgumentError run_call!(ctx, :response; sampled_environment=climate, publish=true)
end

@testset "Host trials preserve the identity of nested hard calls" begin
    scene = CompositeModel(Object(:leaf; scale=:Leaf); applications=(
        ModelSpec(Balance(); name=:balance, on=One(scale=:Leaf),
            calls=(response=One(within=Self(), application=:response),)),
        ModelSpec(Response(); name=:response, on=One(scale=:Leaf),
            calls=(factor=One(within=Self(), application=:factor),)),
        ModelSpec(Factor(2f0); name=:factor, on=One(scale=:Leaf)),
    ), environment=(T=3f0, duration=Hour(1)))
    sim = run!(scene; outputs=:all)
    ctx = capture[]
    @test final_state(sim, :leaf).value == 16f0
    @test isnothing(PSE.local_trial(ctx, :missing))
    response = PSE.local_trial(ctx, :response)
    @test response.model isa Response
    factor = PSE.local_trial(response, :factor)
    @test factor.model === Factor(2f0)
    @test factor.status.value == 16f0
    pending = evaluate_call!(ctx, :response; sampled_environment=(T=1f0,))
    PSE.record_trial!(factor)
    @test_throws ArgumentError accept_call!(pending)

    # A barrier can replace the compiled runtime while retaining the leaf.
    register_object!(scene, Object(:branch; scale=:Branch))
    continue!(sim)
    current = PSE.local_trial(capture[], :response)
    @test !isnothing(current)
    @test PSE.local_trial(current, :factor).model === Factor(2f0)
end

const trial_ids = UInt[]
const workspace_ids = UInt[]
const row_updates = Vector{Int}[]
const allocations = Ref(0)

function PSE.run_batch!(batch::PSE.ModelBatch{Balance}, ::PSE.CPU)
    if isempty(trial_ids)
        @test isnothing(PSE.local_trials(batch, (:response, :missing)))
    end
    trials = PSE.local_trials(batch, (:response, :factor))
    @test length(trials) == length(batch)
    # Keep only an identity token. The engine owns all trial handles.
    push!(trial_ids, objectid(trials))

    # Stand in for a per-leaf buffer. Only new rows need their ID filled in.
    update = function (previous, sources)
        push!(row_updates, collect(sources))
        return [iszero(src) ? batch[i].object_id : previous[src] for (i, src) in enumerate(sources)]
    end
    ids = PSE.batch_workspace!(batch, :leaf_ids; update) do
        allocations[] += 1
        map(row -> row.object_id, batch)
    end
    @test ids == map(row -> row.object_id, batch)
    push!(workspace_ids, objectid(ids))

    results = map(batch, trials) do row, path
        response, factor = path
        @test response.model isa Response
        @test response.status.value == factor.status.value == row.status.value
        initial = (value=factor.status.value, count=row.status.count)
        PSE.kernel_step(tree(factor.model), initial, row.environment, row.constants,
            Val((:count, :value)))
    end
    # The fused execution invalidates both ordinary call owners exactly once.
    stamps = map(batch) do row
        response = only(call_targets(row.context, :response))
        factor = only(call_targets(response.context_cache.default, :factor))
        (response.context_cache.execution_stamp, factor.context_cache.execution_stamp)
    end
    before = map(pair -> getindex.(pair), stamps)
    PSE.record_trials!(trials)
    for (pair, previous) in zip(stamps, before)
        @test getindex.(pair) == previous .+ 1
    end
    for (row, result) in zip(batch, results)
        row.status.value = result.value
        row.status.count = result.count
    end
    return nothing
end

function balance_scene(objects...)
    return CompositeModel(objects...;
        applications=(
            ModelSpec(Balance(); name=:balance, on=Many(scale=:Leaf),
                calls=(response=One(within=Self(), application=:response),)),
            ModelSpec(Response(); name=:response, on=Many(scale=:Leaf),
                calls=(factor=One(within=Self(), application=:factor),)),
            ModelSpec(Factor(2f0); name=:factor, on=Many(scale=:Leaf)),
        ), environment=(T=3f0, duration=Hour(1)))
end

@testset "Scheduled local trials reuse links and follow live objects" begin
    scene = balance_scene(Object(:a; scale=:Leaf), Object(:b; scale=:Leaf))
    sim = run!(scene; executor=PSE.CPU(), outputs=:all)
    model_status(scene, :a).value = 100f0
    continue!(sim)
    @test length(trial_ids) == 2
    @test trial_ids[1] == trial_ids[2]
    @test workspace_ids[1] == workspace_ids[2]
    @test isempty(row_updates)
    @test final_state(sim, :a).value == 116f0
    @test final_state(sim, :b).value == 32f0

    remove_object!(scene, :a)
    register_object!(scene, Object(:c; scale=:Leaf))
    continue!(sim; steps=2)
    @test length(trial_ids) == 4
    @test trial_ids[3] == trial_ids[4]
    @test workspace_ids[3] == workspace_ids[4]
    @test row_updates == [[2, 0]]
    @test final_state(sim, :b).value == 64f0
    @test final_state(sim, :c).value == 32f0
    @test last.(outputs(sim)[(:balance, ObjectId(:a), :value)]) == Float32[16, 116]
    @test last.(outputs(sim)[(:balance, ObjectId(:c), :value)]) == Float32[16, 32]

    register_object!(scene, Object(:branch; scale=:Branch))
    continue!(sim)
    @test trial_ids[5] == trial_ids[4]
    @test workspace_ids[5] == workspace_ids[4]
    @test row_updates == [[2, 0]]

    register_object!(scene, Object(:bb; scale=:Leaf))
    continue!(sim)
    @test row_updates == [[2, 0], [1, 0, 2]]
    @test final_state(sim, :bb).value == 16f0

    # Two barriers without a kernel invocation must map back to [b, bb, c].
    remove_object!(scene, :bb)
    continue!(sim; steps=0)
    register_object!(scene, Object(:d; scale=:Leaf))
    continue!(sim; steps=0)
    @test length(row_updates) == 2
    continue!(sim)
    @test row_updates == [[2, 0], [1, 0, 2], [1, 3, 0]]
    @test final_state(sim, :b).value == 112f0
    @test final_state(sim, :c).value == 80f0
    @test final_state(sim, :d).value == 16f0
    @test last.(outputs(sim)[(:balance, ObjectId(:bb), :value)]) == Float32[16]

    remove_object!(scene, :c)
    continue!(sim)
    @test row_updates[end] == [1, 3]
    @test final_state(sim, :b).value == 128f0
    @test final_state(sim, :d).value == 32f0

    # A targeted rebind can affect a survivor without any membership edit.
    mark_environment_binding_dirty!(scene, :d)
    continue!(sim)
    @test row_updates[end] == [1, 0]
    @test allocations[] == 1
    # Without a trusted delta both caches start afresh.
    mark_environment_binding_dirty!(scene)
    continue!(sim)
    @test allocations[] == 2
    @test length(row_updates) == 5
    @test final_state(sim, :b).value == 160f0
    @test final_state(sim, :d).value == 64f0
end

@testset "MTG organs enter and leave an existing batch" begin
    MTG = PSE.MultiScaleTreeGraph
    root = MTG.Node(MTG.NodeMTG("/", :Scene, 1, 0))
    plant = MTG.Node(root, MTG.NodeMTG("+", :Plant, 1, 1))
    first_leaf = MTG.Node(plant, MTG.NodeMTG("+", :Leaf, 1, 2))
    sim = run!(balance_scene(root); executor=PSE.CPU(), outputs=:all)
    first_id = object_id(sim, first_leaf)
    initial = allocations[]
    newborn = add_organ!(plant, sim, :+, :Leaf, 2; index=2)
    second_id = object_id(sim, newborn)
    continue!(sim)
    @test row_updates[end] == [1, 0]
    @test final_state(sim, first_id).value == 32f0
    @test final_state(sim, second_id).value == 16f0

    remove_object!(sim.model, first_id)
    continue!(sim)
    @test allocations[] == initial
    @test row_updates[end] == [2]
    @test final_state(sim, second_id).value == 32f0
    @test last.(outputs(sim)[(:balance, first_id, :value)]) == Float32[16, 32]
end

end
