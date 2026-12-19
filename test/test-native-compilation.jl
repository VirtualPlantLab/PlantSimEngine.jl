using PlantSimEngine
using Test

PlantSimEngine.@process "native_compilation_source" verbose = false
PlantSimEngine.@process "native_compilation_reader" verbose = false
PlantSimEngine.@process "native_compilation_controller" verbose = false

struct NativeCompilationSource <: AbstractNative_Compilation_SourceModel
    increment::Float32
end

struct NativeCompilationFailAfterWrite <: AbstractNative_Compilation_SourceModel end
struct NativeCompilationReader <: AbstractNative_Compilation_ReaderModel end
struct NativeCompilationController <: AbstractNative_Compilation_ControllerModel end
struct NativeCompilationBranch <: AbstractNative_Compilation_ReaderModel end
struct NativeCompilationSum <: AbstractNative_Compilation_ReaderModel end
struct NativeCompilationDistributed <: AbstractNative_Compilation_SourceModel end
struct NativeCompilationGrowth <: AbstractNative_Compilation_ControllerModel end
struct NativeCompilationWeather{Variable} <: AbstractNative_Compilation_SourceModel end
struct NativeCompilationRemappedWeather <: AbstractNative_Compilation_SourceModel end

PlantSimEngine.outputs_(::NativeCompilationSource) = (total=0.0f0,)
PlantSimEngine.outputs_(::NativeCompilationFailAfterWrite) = (visits=0,)
PlantSimEngine.inputs_(::NativeCompilationReader) = (incoming=Required(Float32),)
PlantSimEngine.outputs_(::NativeCompilationReader) = (observed=0.0f0,)
PlantSimEngine.outputs_(::NativeCompilationController) = (samples=Float32[],)
PlantSimEngine.outputs_(::NativeCompilationBranch) = (observed=0.0f0,)
PlantSimEngine.inputs_(::NativeCompilationSum) = (incoming=Default(Float32[]),)
PlantSimEngine.outputs_(::NativeCompilationSum) = (observed=0.0f0,)
PlantSimEngine.outputs_(::NativeCompilationDistributed) = (total=Distributed(Default(0.0f0)),)
PlantSimEngine.outputs_(::NativeCompilationGrowth) = (total=0.0f0,)
PlantSimEngine.outputs_(::NativeCompilationWeather{V}) where {V} = NamedTuple{(V,)}((0.0f0,))
PlantSimEngine.outputs_(::NativeCompilationRemappedWeather) = (remapped=0.0f0,)
PlantSimEngine.environment_inputs_(::NativeCompilationRemappedWeather) = (signal=0.0f0,)

function PlantSimEngine.run!(model::NativeCompilationSource, status, environment, constants, ::RunContext)
    status.total += model.increment
    return nothing
end

function PlantSimEngine.run!(::NativeCompilationFailAfterWrite, status, environment, constants, ::RunContext)
    status.visits += 1
    status.visits == 2 && error("kernel interrupted after its second write")
    return nothing
end

function PlantSimEngine.run!(::NativeCompilationReader, status, environment, constants, context::RunContext)
    status.observed = constants.scale * status.incoming + Float32(context.time)
    return nothing
end

function PlantSimEngine.run!(::NativeCompilationController, status, environment, constants, context::RunContext)
    branch = only(call_targets(context, :branch))
    if context.time == 2
        run_call!(context, :branch; publish=true)
    else
        run_call!(branch; environment=(signal=Float32(context.time),), publish=true)
    end
    push!(status.samples, branch.status.observed)
    return nothing
end

function PlantSimEngine.run!(::NativeCompilationBranch, status, environment, constants, context::RunContext)
    status.observed = 0.0f0
    for leaf in call_targets(context, :leaves)
        run_call!(leaf; publish=true)
        status.observed += leaf.status.remapped
    end
    return nothing
end

function PlantSimEngine.run!(::NativeCompilationDistributed, status, environment, constants, context::RunContext)
    totals = output_targets(context, (:total,)).columns.total
    for i in eachindex(totals)
        totals[i] = Float32(i * context.time)
    end
    return nothing
end

function PlantSimEngine.run!(::NativeCompilationSum, status, environment, constants, context::RunContext)
    status.observed = sum(bound_input(context, :incoming))
    return nothing
end

function PlantSimEngine.run!(::NativeCompilationGrowth, status, environment, constants, context::RunContext)
    register_object!(runtime_model(context), Object(:new_organ; parent=:sample))
    return nothing
end

function PlantSimEngine.run!(::NativeCompilationWeather{V}, status, environment, constants, ::RunContext) where {V}
    status[V] += isnothing(environment) ? -1.0f0 : environment.signal
    return nothing
end

function PlantSimEngine.run!(::NativeCompilationRemappedWeather, status, environment, constants, ::RunContext)
    status.remapped += environment.signal
    return nothing
end

function native_compilation_scene(; every=nothing, previous=false, environment=nothing)
    object = Object(:sample; status=Status(total=2.0f0, incoming=0.0f0))
    source = One(within=Self(), application=:source, var=:total)
    inputs = (previous ? PreviousTimeStep(:incoming) : :incoming) => source
    return CompositeModel(
        object;
        applications=(
            ModelSpec(NativeCompilationReader(); name=:reader, on=One(id=:sample), inputs=(inputs,)),
            ModelSpec(NativeCompilationSource(2.0f0); name=:source, on=One(id=:sample), every),
        ),
        environment,
    )
end

function native_compilation_rejection(f)
    exception = try
        f()
        nothing
    catch err
        err
    end
    @test exception isa ArgumentError
    return exception isa ArgumentError ? lowercase(sprint(showerror, exception)) : ""
end

@testset "Prepared native program matches ordinary PSE" begin
    constants = (scale=3.0f0,)
    authored = native_compilation_scene()
    authored_status = model_status(authored, :sample)
    before = NamedTuple(authored_status)
    split = Compilation.prepare(authored; constants)
    continuous = Compilation.prepare(authored; constants)
    @test split isa Simulation
    plan = split.execution_plan
    @test plan.topology isa PlantSimEngine.FixedExecution
    @test plan.groups isa Tuple
    @test plan.batches isa Tuple
    @test plan.groups_by_application_slot isa Tuple
    @test all(group -> group.batches isa Tuple, plan.groups)
    @test plan.cohorts === split.temporal_streams.cohorts
    expected = run!(native_compilation_scene(); steps=5, constants)

    @test current_step(split) == current_step(continuous) == 0
    @test final_state(split) == final_state(continuous)
    @test final_state(split).total === 2.0f0
    @test model_status(authored, :sample) === authored_status
    @test NamedTuple(authored_status) == before
    @test isnothing(Advanced.compiled_bindings(authored))

    step!(split)
    @test current_step(split) == 1
    @test final_state(split).total === 4.0f0
    @test final_state(split).observed === 13.0f0
    @test current_step(continuous) == 0
    @test final_state(continuous).total === 2.0f0

    continue!(split; steps=4)
    continue!(continuous; steps=5)
    @test current_step(split) == current_step(continuous) == current_step(expected) == 5
    @test plan.schedule.last_step == current_step(split)
    @test continuous.execution_plan.schedule.last_step == current_step(continuous)
    @test final_state(split) == final_state(continuous) == final_state(expected)
    @test final_state(split).observed === 41.0f0
    @test NamedTuple(model_status(authored, :sample)) == before
end

@testset "Prepared native state shares canonical cells with a fixed schema" begin
    constants = (scale=3.0f0,)
    program = Compilation.prepare(native_compilation_scene(); constants)
    official = model_status(program.model, :sample)
    view = program.execution_plan.topology.status
    initial = @inferred final_state(program)

    @test keys(view) == keys(official)
    @test all(name -> PlantSimEngine.refvalue(view, name) ===
        PlantSimEngine.refvalue(official, name), keys(official))
    @test PlantSimEngine.refvalue(official, :incoming) ===
          PlantSimEngine.refvalue(official, :total)
    @test initial isa NamedTuple
    @test initial == NamedTuple(official)

    official.total = 7.0f0
    @test final_state(program).total === 7.0f0
    @test initial.total === 2.0f0

    expected_model = native_compilation_scene()
    model_status(expected_model, :sample).total = 7.0f0
    expected = run!(expected_model; steps=2, constants)
    continue!(program; steps=2)

    @test current_step(program) == current_step(expected) == 2
    @test (@inferred final_state(program)) == final_state(expected) == NamedTuple(official)
    @test final_state(program).observed === 35.0f0
    @test model_status(program.model, :sample) === official
end

@testset "Fixed environment rows use ordinary PSE bindings" begin
    function weather_scene(global_environment)
        on = One(id=:sample)
        return CompositeModel(Object(:sample); environment=global_environment, applications=(
            ModelSpec(NativeCompilationWeather{:local_read}(); name=:local_read, on,
                environment=Environment(backend=(signal=5.0f0,))),
            ModelSpec(NativeCompilationWeather{:default_read}(); name=:default_read, on),
            ModelSpec(NativeCompilationRemappedWeather(); name=:mapped, on,
                environment=Environment(backend=(air=2.0f0,), sources=(signal=:air,))),
        ))
    end

    for (environment, default_value) in ((nothing, -3.0f0), ((signal=7.0f0,), 21.0f0))
        compiled = Compilation.prepare(weather_scene(environment))
        step!(compiled)
        continue!(compiled; steps=2)
        ordinary = run!(weather_scene(environment); steps=3)
        @test final_state(compiled) == final_state(ordinary)
        @test final_state(compiled).local_read === 15.0f0
        @test final_state(compiled).remapped === 6.0f0
        @test final_state(compiled).default_read === default_value
    end
end

function native_fixed_parity(model; constants=Constants(), outputs=:all)
    fixed = Compilation.prepare(model; growth=false, constants, outputs)
    @test fixed isa Simulation
    @test fixed.execution_plan.topology isa PlantSimEngine.FixedExecution
    @test current_step(fixed) == 0
    @test isnothing(Advanced.compiled_bindings(model))

    ordinary = run!(model; steps=3, constants, outputs)
    step!(fixed)
    continue!(fixed; steps=2)
    @test current_step(fixed) == current_step(ordinary) == 3
    @test isequal(final_state(fixed, Many()), final_state(ordinary, Many()))
    history = PlantSimEngine.outputs(fixed)
    reference = PlantSimEngine.outputs(ordinary)
    @test keys(history) == keys(reference)
    for (key, stream) in history
        @test isequal(collect(stream), collect(reference[key]))
    end
    return fixed
end

@testset "Fixed nested calls inherit trial weather and restore the default" begin
    model = CompositeModel(
        Object(:tree),
        Object(:branch; parent=:tree),
        Object(:a; scale=:Leaf, parent=:branch),
        Object(:b; scale=:Leaf, parent=:branch);
        applications=(
            ModelSpec(NativeCompilationController(); name=:controller, on=One(id=:tree),
                calls=(branch=One(within=Subtree(), id=:branch, application=:branch),)),
            ModelSpec(NativeCompilationBranch(); name=:branch, on=One(id=:branch),
                calls=(leaves=Many(within=Subtree(), scale=:Leaf, application=:leaves),)),
            ModelSpec(NativeCompilationRemappedWeather(); name=:leaves, on=Many(scale=:Leaf)),
        ),
        environment=(signal=10.0f0,),
    )
    fixed = native_fixed_parity(model)
    # Both leaves accumulate 1 (trial), 10 (default), then 3 (new trial).
    @test final_state(fixed, :tree).samples == Float32[2, 22, 28]
    @test final_state(fixed, :branch).observed === 28.0f0
    for id in (:a, :b)
        @test outputs(fixed)[(:leaves, ObjectId(id), :remapped)] ==
              [(1.0, 1.0f0), (2.0, 11.0f0), (3.0, 14.0f0)]
    end
end

@testset "Fixed distributed outputs feed a live Many input" begin
    leaves = Many(scale=:Leaf, within=Subtree())
    model = CompositeModel(
        Object(:tree), Object(:a; scale=:Leaf, parent=:tree), Object(:b; scale=:Leaf, parent=:tree);
        applications=(
            ModelSpec(NativeCompilationDistributed(); name=:writer, on=One(id=:tree),
                outputs_to=(OutputTo(leaves),)),
            ModelSpec(NativeCompilationSum(); name=:reader, on=One(id=:tree),
                inputs=(incoming=Many(scale=:Leaf, within=Subtree(), application=:writer, var=:total),)),
        ),
    )
    request = OutputRequest(One(id=:tree), :observed; name=:sum, application=:reader)
    fixed = native_fixed_parity(model; outputs=request)
    @test final_state(fixed, :tree).observed === 9.0f0
    @test [row.value for row in collect_outputs(fixed, :sum; sink=nothing)] == Float32[3, 6, 9]
end

@testset "Fixed schedules, temporal inputs and stream-only outputs" begin
    constants = (scale=3.0f0,)
    native_fixed_parity(native_compilation_scene(; every=2); constants)
    native_fixed_parity(native_compilation_scene(; previous=true); constants)
    stream_scene = CompositeModel(
        Object(:sample);
        applications=(ModelSpec(NativeCompilationSource(2.0f0); name=:stream_writer,
            on=One(id=:sample), output_routing=(total=:stream_only,)),),
    )
    stream = native_fixed_parity(stream_scene)
    @test length(outputs(stream)[(:stream_writer, ObjectId(:sample), :total)]) == 3

    no_leaves = CompositeModel(
        Object(:sample);
        applications=(ModelSpec(NativeCompilationSource(2.0f0); name=:source, on=Many(scale=:Leaf)),),
    )
    empty_scene = Compilation.prepare(no_leaves; outputs=:all)
    continue!(empty_scene; steps=3)
    ordinary = run!(no_leaves; steps=3, outputs=:all)
    @test current_step(empty_scene) == current_step(ordinary) == 3
    @test isempty(outputs(empty_scene)) && isempty(outputs(ordinary))
end

@testset "Fixed scenes accept weather that changes over time" begin
    rows = [(signal=Float32(i), duration=1.0) for i in 1:3]
    for local_source in (false, true)
        model = CompositeModel(
            Object(:sample);
            applications=(ModelSpec(NativeCompilationRemappedWeather(); name=:reader,
                on=One(id=:sample), environment=local_source ? Environment(backend=rows) : nothing),),
            environment=local_source ? nothing : rows,
        )
        fixed = native_fixed_parity(model)
        @test final_state(fixed).remapped === 6.0f0
    end
end

@testset "Fixed preparation requires a fresh scene" begin
    live_scene = native_compilation_scene()
    run!(live_scene; steps=0, constants=(scale=3.0f0,))
    @test_throws ArgumentError Compilation.prepare(live_scene)
end

@testset "Ordinary and prepared simulations stop after a kernel error" begin
    model = CompositeModel(Object(:sample); applications=(
        ModelSpec(NativeCompilationFailAfterWrite(); on=One(id=:sample)),))
    prepared = Compilation.prepare(model)
    ordinary = run!(model; steps=0)
    for simulation in (ordinary, prepared)
        @test_throws ErrorException("kernel interrupted after its second write") continue!(simulation; steps=3)
        @test current_step(simulation) == 1
        @test final_state(simulation).visits == 2

        @test occursin("failed", native_compilation_rejection(() -> step!(simulation)))
        @test occursin("failed", native_compilation_rejection(() -> continue!(simulation; steps=0)))
        @test current_step(simulation) == 1
        @test final_state(simulation).visits == 2
    end
end

@testset "A prepared program rejects topology changes" begin
    authored = CompositeModel(
        Object(:sample);
        applications=(ModelSpec(NativeCompilationGrowth(); name=:growth, on=One(id=:sample)),),
    )
    program = Compilation.prepare(authored)
    error = native_compilation_rejection(() -> step!(program))
    @test occursin("topology", error)
    @test current_step(program) == 0
    @test length(model_objects(authored)) == 1

    changed = Compilation.prepare(native_compilation_scene(); constants=(scale=3.0f0,))
    register_object!(changed.model, Object(:other))
    @test_throws ArgumentError final_state(changed)
    @test_throws ArgumentError step!(changed)
    @test current_step(changed) == 0
end

@testset "JuliaC is an optional build tool" begin
    if VERSION < v"1.13" || isnothing(Base.get_extension(PlantSimEngine, :PlantSimEngineJuliaCExt))
        mktempdir() do project
            write(joinpath(project, "Project.toml"), """
                name = "NativeCompilationFixture"
                uuid = "f98a294d-d7c1-4a84-b142-2f224810a587"
                version = "0.1.0"
                """)
            destination = joinpath(project, "bundle")
            error = native_compilation_rejection() do
                Compilation.compile(project; destination)
            end
            @test occursin(VERSION < v"1.13" ? "1.13" : "juliac", error)
            @test !ispath(destination)
        end
    end
end
