module BatchCallTests
using PlantSimEngine, Dates, Test
const PSE = PlantSimEngine

PSE.@process "batch_controller" verbose=false
PSE.@process "batch_response" verbose=false
PSE.@process "batch_coefficient" verbose=false

struct Controller <: AbstractBatch_ControllerModel
    capture::Ref{Any}
end
PSE.inputs_(::Controller) = NamedTuple()
PSE.outputs_(::Controller) = (visits=0,)
function PSE.run!(m::Controller, status, env, constants, context)
    m.capture[] = context
    status.visits += 1
    return nothing
end

struct Coefficient <: AbstractBatch_CoefficientModel
    k::Float64
end
PSE.inputs_(::Coefficient) = NamedTuple()
PSE.outputs_(::Coefficient) = (factor=0.0,)
function PSE.run!(m::Coefficient, status, env, constants, context)
    status.factor = m.k
    return nothing
end

struct Response <: AbstractBatch_ResponseModel
    sizes::Vector{Int}
end
PSE.inputs_(::Response) = NamedTuple()
PSE.environment_inputs_(::Response) = (T=0.0,)
PSE.outputs_(::Response) = (rate=0.0, calls=0)

function PSE.run!(m::Response, status, env, constants, context)
    factor = only(run_call!(context, :factor; publish=true)).status.factor
    status.rate = env.T * factor
    status.calls += 1
    return nothing
end

function PSE.run_batch!(batch::PSE.ModelBatch{Response}, ::PSE.CPU)
    if first(batch).context.temporal_streams isa PSE.FixedRuntimeStorage &&
       first(batch).context.environment isa PSE.NoEnvironmentOverride
        @test batch.rows isa PSE._SharedBatchRows
    end
    push!(first(batch).model.sizes, length(batch))
    for row in batch
        PSE.run!(row.model, row.status, row.environment, row.constants, row.context)
    end
    return nothing
end

# One template instance is eligible. The other must use its scalar kernel.
PSE.batch_available(batch::PSE.ModelBatch{Response}, ::PSE.CPU) =
    all(r -> call_model(r.context, :factor).k == 2.0, batch)

function fixture(fixed)
    sizes = Int[]
    capture = Ref{Any}()
    template = CompositeModelTemplate((
        ModelSpec(Response(sizes); name=:response, on=Many(scale=:Leaf),
            calls=(factor=One(within=Self(), application=:coefficient),)),
        ModelSpec(Coefficient(2.0); name=:coefficient, on=Many(scale=:Leaf)),
    ))
    plant(name, ids, k) = ObjectInstance(name, template;
        root=Object(name; scale=:Plant, parent=:scene),
        objects=map(id -> Object(id; scale=:Leaf, parent=name), ids),
        overrides=(coefficient=Coefficient(k),))
    controller = ModelSpec(Controller(capture); name=:controller, on=One(scale=:Scene),
        calls=(leaves=Many(scale=:Leaf, within=SceneScope(), process=:batch_response),
               first_leaf=One(id=:a1, within=SceneScope(), application=:a__response)))
    scene = CompositeModel(Object(:scene; scale=:Scene), plant(:a, (:a1, :a2), 2.0),
        plant(:b, (:b1,), 4.0); applications=(controller,), environment=(T=10., duration=Hour(1)))
    if fixed
        sim = PSE.Compilation.prepare(scene; outputs=:all, executor=PSE.CPU())
        step!(sim)
        @test !isassigned(capture) && isempty(sizes)
        ctx = only(spec.model for spec in sim.model.applications if spec.name === :controller).capture[]
        return sim, ctx, call_model(ctx, :first_leaf).sizes
    end
    sim = run!(scene; outputs=:all, executor=PSE.CPU())
    return sim, capture[], sizes
end

@testset "Scene calls keep template scope and publish only accepted evaluations (fixed=$fixed)" for fixed in (false, true)
    sim, ctx, sizes = fixture(fixed)
    history(app, id, var) = outputs(sim)[(app, ObjectId(id), var)]
    @test isempty(sizes)
    @test isnothing(PSE.local_trial(ctx, :leaves))      # Many
    @test isnothing(PSE.local_trial(ctx, :first_leaf))  # Other object
    run_call!(ctx, :first_leaf)
    @test isempty(sizes)
    run_call!(ctx, :leaves; publish=false)
    @test sizes == [2]
    @test final_state(sim, :a2).rate == 20.0
    @test isempty(history(:a__coefficient, :a2, :factor))
    stale = evaluate_call!(ctx, :leaves; sampled_environment=(T=3.0,))
    accepted = evaluate_call!(ctx, :leaves; sampled_environment=(T=5.0,))
    @test_throws ArgumentError accept_call!(stale)
    @test isempty(history(:a__response, :a2, :rate))
    @test isempty(history(:b__coefficient, :b1, :factor))
    accept_call!(accepted)
    @test sizes == [2, 2, 2]
    @test history(:a__response, :a1, :rate) == [(1.0, 10.0)]
    @test history(:a__response, :a2, :rate) == [(1.0, 10.0)]
    @test history(:b__response, :b1, :rate) == [(1.0, 20.0)]
    @test history(:b__coefficient, :b1, :factor) == [(1.0, 4.0)]
    @test final_state(sim, :a2).calls == 3
    @test_throws ArgumentError accept_call!(accepted)
    run_call!(ctx, :leaves; environment=(T=7., duration=Hour(1)))
    @test final_state(sim, :a2).rate == 14.0
    run_call!(ctx, :leaves)
    @test final_state(sim, :a2).rate == 20.0
    @test length(history(:a__response, :a2, :rate)) == 1
end
end
