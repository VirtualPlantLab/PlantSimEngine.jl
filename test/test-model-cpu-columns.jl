module CPUColumnTests

using Dates, PlantSimEngine, Test
const PSE = PlantSimEngine

PSE.@process "column_gain" verbose=false
PSE.@process "column_controller" verbose=false

struct Gain{Mode} <: AbstractColumn_GainModel
    rate::Float32
end
PSE.inputs_(::Gain) = (x=Default(1f0),)
PSE.environment_inputs_(::Gain) = (T=0f0,)
PSE.outputs_(::Gain) = (y=0f0,)
PSE.cpu_batch(::Type{Gain{:both}}) = PSE.CPUBatch(columns=(:x, :y), context=false)
PSE.cpu_batch(::Type{Gain{:columns}}) = PSE.CPUBatch(columns=(:x, :y))
PSE.cpu_batch(::Type{Gain{:rows}}) = PSE.CPUBatch(context=false)

# Observe the path without retaining a status or a leased context.
const calls = Tuple{Float32,Bool,Symbol,Float64}[]
function PSE.run!(model::Gain, status, env, constants, context)
    id, time = isnothing(context) ? (:none, 0.0) : (object_id(context).value, context.time)
    push!(calls, (model.rate, !(status isa Status), id, time))
    status.y = model.rate * status.x + env.T
    return nothing
end

function scheduled(mode)
    template = CompositeModelTemplate((
        ModelSpec(Gain{mode}(2f0); name=:gain, on=Many(scale=:Leaf)),
    ))
    return CompositeModel(template; name=:plant, root=Object(:plant; scale=:Plant),
        objects=(Object(:a; scale=:Leaf, parent=:plant, status=Status(x=3f0)),
                 Object(:b; scale=:Leaf, parent=:plant, status=Status(x=4f0))),
        object_overrides=(Override(object=:b, application=:gain, model=Gain{mode}(5f0)),),
        environment=[(duration=Hour(1), T=t) for t in (1f0, 2f0)])
end

@testset "CPU columns and context elision are independent" begin
    for (mode, executor, growth, columns, context) in (
        (:both,    PSE.CPU(), false, true,  false),
        (:columns, PSE.CPU(), false, true,  true),
        (:rows,    PSE.CPU(), false, false, false),
        (:both,    nothing,   false, false, true),
        (:both,    PSE.CPU(), true,  false, true),
    )
        empty!(calls)
        sim = PSE.Compilation.prepare(scheduled(mode); outputs=:all, executor, growth)
        a = model_status(sim.model, :a)
        y = PSE.refvalue(a, :y)
        step!(sim)
        @test y[] === 7f0
        plan = first(sim.execution_plan.batches).context_state.cpu_plan
        columns && @test !isnothing(plan)
        a.x = 9f0
        step!(sim)
        @test y[] === 20f0
        @test outputs(sim)[(:plant__gain, ObjectId(:a), :y)] == [(1., 7f0), (2., 20f0)]
        @test outputs(sim)[(:plant__gain, ObjectId(:b), :y)] == [(1., 21f0), (2., 22f0)]
        @test calls == [(rate, columns, context ? id : :none, context ? t : 0.)
            for t in (1., 2.) for (rate, id) in ((2f0, :a), (5f0, :b))]
        columns && @test first(sim.execution_plan.batches).context_state.cpu_plan === plan
    end
end

@testset "CPU cache keeps a concrete plan for compiled loops" begin
    sim = PSE.Compilation.prepare(scheduled(:both); outputs=:none, growth=false, executor=PSE.CPU())
    batch = first(sim.execution_plan.batches)
    policy = PSE.cpu_batch(Gain{:both})
    for manual in (Val(false), Val(true))
        plan = @inferred Nothing PSE._cpu_plan!(policy, batch, manual)
        @test plan !== nothing
        @test (plan.stamps !== nothing) == (manual isa Val{true})
        @test PSE._cpu_plan!(policy, batch, manual) === plan
        @test eltype(plan.columns.y) === Base.RefValue{Float32}
    end
    missing_column = PSE.CPUBatch(columns=(:absent,))
    @test isnothing(PSE._cpu_plan!(missing_column, batch, Val(false)))
    @test isnothing(PSE._cpu_plan!(missing_column, batch, Val(false)))
end

@testset "CPU declarations require at least one optimization and unique symbol names" begin
    @test_throws ArgumentError PSE.CPUBatch()
    @test_throws ArgumentError PSE.CPUBatch(columns=(:x, :x))
    @test_throws ArgumentError PSE.CPUBatch(columns=(:x, "y"))
end

const custom_calls = Ref(0)
PSE.cpu_batch(::Type{Gain{:custom}}) = PSE.CPUBatch(columns=(:x, :y), context=false)
function PSE.run_batch!(batch::PSE.ModelBatch{Gain{:custom}}, ::PSE.CPU)
    custom_calls[] += 1
    for row in batch
        PSE.run!(row.model, row.status, row.environment, row.constants, row.context)
    end
    return nothing
end

@testset "Explicit CPU methods have priority" begin
    empty!(calls)
    sim = PSE.Compilation.prepare(scheduled(:custom); executor=PSE.CPU(), growth=false)
    step!(sim)
    @test custom_calls[] == 1
    @test calls == [(2f0, false, :a, 1.), (5f0, false, :b, 1.)]
    @test isnothing(first(sim.execution_plan.batches).context_state.cpu_plan)
end

struct Controller <: AbstractColumn_ControllerModel
    sample::Bool
end
PSE.outputs_(::Controller) = (visits=0,)
function PSE.run!(m::Controller, status, env, constants, context)
    status.visits += 1
    if !m.sample
        run_call!(context, :leaves; publish=true)
    elseif status.visits == 1
        pending = evaluate_call!(context, :leaves; sampled_environment=(T=10f0,))
        run_call!(context, :leaves; sampled_environment=(T=20f0,), publish=false)
        @test_throws ArgumentError accept_call!(pending)
    else
        run_call!(context, :leaves; sampled_environment=(T=30f0,), publish=true)
    end
    return nothing
end

function manual(mode)
    scene = CompositeModel(Object(:plant; scale=:Plant),
        Object(:a; scale=:Leaf, parent=:plant, status=Status(x=3f0)),
        Object(:b; scale=:Leaf, parent=:plant, status=Status(x=4f0));
        applications=(
            ModelSpec(Controller(mode === :both); name=:controller, on=One(id=:plant),
                calls=(leaves=Many(Subtree(); scale=:Leaf, application=:gain),)),
            ModelSpec(Gain{mode}(2f0); name=:gain, on=Many(scale=:Leaf)),
        ), environment=(duration=Hour(1), T=0f0))
    request = OutputRequest(Many(scale=:Leaf), :y; name=:rates, application=:gain,
        policy=HoldLast(), clock=Hour(1))
    return PSE.Compilation.prepare(scene; outputs=request, executor=PSE.CPU())
end

@testset "Manual CPU columns keep the global sample and context clock" begin
    sim = manual(:columns)
    empty!(calls)
    step!(sim)
    step!(sim)
    @test calls == [(2f0, true, id, t) for t in (1., 2.) for id in (:a, :b)]
    @test outputs(sim)[(:gain, ObjectId(:a), :y)] == [(1., 6f0), (2., 6f0)]
    @test sim.output_retention.accepted_call_times[:gain] == 2.
end

@testset "Manual CPU batches invalidate pending trials and publish only accepted steps" begin
    sim = manual(:both)
    empty!(calls)
    step!(sim)
    @test calls == [(2f0, false, :a, 1.), (2f0, false, :b, 1.),
                    (2f0, true, :none, 0.), (2f0, true, :none, 0.)]
    @test final_state(sim, :a).y === 26f0
    @test sim.output_retention.accepted_call_times[:gain] == -Inf
    @test isempty(outputs(sim)[(:gain, ObjectId(:a), :y)])
    empty!(calls)
    step!(sim)
    @test calls == fill((2f0, true, :none, 0.), 2)
    @test sim.output_retention.accepted_call_times[:gain] == 2.
    @test outputs(sim)[(:gain, ObjectId(:a), :y)] == [(2., 36f0)]
    @test outputs(sim)[(:gain, ObjectId(:b), :y)] == [(2., 38f0)]
end

const EA = PSE.EnvironmentAPI
struct LocalWeather <: EA.AbstractEnvironmentBackend end
EA.base_step_seconds(::LocalWeather) = 3600.
EA.get_nsteps(::LocalWeather) = 2
EA.environment_variables(::LocalWeather) = Set((:T,))
EA.bind_environment(::LocalWeather, o::Object, ctx, config) = geometry(o).temperature
EA.sample(::LocalWeather, handle, variable::Symbol, time) = handle
EA.sample_environment(::LocalWeather, handle, time, ::EA.PreparedEnvironmentInputs) = (T=handle,)

@testset "Column opt-in preserves spatial samples" begin
    scene = CompositeModel(
        Object(:a; scale=:Leaf, geometry=(temperature=11f0,)),
        Object(:b; scale=:Leaf, geometry=(temperature=17f0,));
        applications=(ModelSpec(Gain{:both}(2f0); name=:gain, on=Many(scale=:Leaf),
            environment=Environment(provider=:local_weather)),),
        environment=LocalWeather())
    empty!(calls)
    sim = PSE.Compilation.prepare(scene; growth=false, executor=PSE.CPU(), outputs=:all)
    step!(sim)
    @test calls == [(2f0, false, :a, 1.), (2f0, false, :b, 1.)]
    @test final_state(sim, :a).y == 13f0
    @test final_state(sim, :b).y == 19f0
end

struct VisitCounter <: AbstractColumn_ControllerModel end
PSE.outputs_(::VisitCounter) = (visits=0f0,)
function PSE.run!(::VisitCounter, status, env, constants, context)
    status.visits += 1f0
    return nothing
end

@testset "Private temporal input cells are still materialized" begin
    source = One(Self(); application=:source, var=:visits, policy=PreviousTimeStep(:x))
    scene = CompositeModel(Object(:a; scale=:Leaf, status=Status(x=0f0));
        applications=(
            ModelSpec(VisitCounter(); name=:source, on=One(scale=:Leaf)),
            ModelSpec(Gain{:both}(2f0); name=:gain, on=Many(scale=:Leaf),
                inputs=(PreviousTimeStep(:x) => source,)),
        ), environment=(duration=Hour(1), T=1f0))
    empty!(calls)
    sim = PSE.Compilation.prepare(scene; growth=false, executor=PSE.CPU(), outputs=:all)
    step!(sim)
    step!(sim)
    @test calls == [(2f0, false, :a, 1.), (2f0, false, :a, 2.)]
    @test outputs(sim)[(:gain, ObjectId(:a), :y)] == [(1., 1f0), (2., 3f0)]
end

end
