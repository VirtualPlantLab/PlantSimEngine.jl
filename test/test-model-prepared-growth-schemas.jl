module PreparedExecutionSchemaGrowthTests

using Test

using PlantSimEngine
const PSE = PlantSimEngine

include("integration/fixtures/scene_dependencies/src/ProspectiveGrowth.jl")
using .ProspectiveGrowth: make_growth

function prepare_schema_growth(; environment=nothing, fail_initializer=false)
    setup = make_growth(; environment, fail_initializer)
    simulation = Compilation.prepare(setup.model; growth=true)
    owner = model_status(simulation.model, :owner)
    @test owner !== model_status(setup.model, :owner)
    @test current_step(simulation) == 0 && !owner.created
    @test isnothing(setup.model.binding_cache)
    group = only(g for g in simulation.execution_plan.groups if g.application.id === :leaf)
    controller = simulation.compiled.applications_by_id[:controller].spec.model
    return (; simulation, owner, controller.birth_day, controller.seed, LeafBatch=eltype(group.batches))
end

@testset "a declared Leaf application uses the canonical initializer and growth engine" begin
    for (steps,birth,seed,visits) in ((0,2,3.0,0),(1,2,3.0,0),(2,2,3.0,1),(4,2,3.0,3))
        state = prepare_schema_growth()
        state.birth_day[] = birth
        state.seed[] = seed
        leaf_group = only(group for group in state.simulation.execution_plan.groups
            if group.application.id === :leaf)
        @test isempty(leaf_group.batches)
        @test isempty(leaf_group.membership.object_ids)
        @test isconcretetype(state.LeafBatch)
        Target = eltype(fieldtype(state.LeafBatch, :targets))
        @test fieldtype(Target, :model) === ProspectiveGrowth.LeafState
        @test fieldtype(Target, :object_id) === ObjectId{Symbol}
        @test state.simulation.execution_plan.topology isa PSE.DynamicExecution
        continue!(state.simulation;steps)
        @test state.owner.ticks == steps
        @test state.owner.rate == 2.0steps
        @test state.owner.pulse_total == steps*(steps+1)
        @test state.owner.births == (steps >= birth ? 1 : 0)
        @test state.owner.created == (steps >= birth)
        if steps >= birth
            status = model_status(state.simulation.model,:leaf)
            @test status.visits == visits
            @test status.value == seed*visits
            @test state.owner.born_value == seed*visits
            current = only(group for group in state.simulation.execution_plan.groups
                if group.application.id === :leaf)
            @test current === leaf_group
            batch = only(current.batches)
            @test typeof(batch) === state.LeafBatch
            payload = only(batch.targets)
            @test payload.status_view.canonical_status === status
            @test PSE.refvalue(payload.status_view.status,:value) === PSE.refvalue(status,:value)
            @test only(batch.targets).call_context_cache.execution_stamp ===
                payload.status_view.execution_stamp
        end
    end
end


@testset "prepared growth reproduces independent states and histories" begin
    for (birth, seed) in ((1, 2.5), (3, 7.0))
        setup = make_growth()
        setup.birth_day[] = birth
        setup.seed[] = seed
        prepared = Compilation.prepare(setup.model; growth=true, outputs=:all, constants=(seed=setup.seed,))
        controller = prepared.compiled.applications_by_id[:controller].spec.model
        @test prepared.constants.seed === controller.seed
        @test prepared.constants.seed !== setup.seed
        @test !haskey(prepared.model.registry.objects, ObjectId(:leaf))
        @test !haskey(setup.model.registry.objects, ObjectId(:leaf))
        reference = run!(setup.model; steps=0, outputs=:all)
        for day in 1:4
            step!(prepared)
            step!(reference)
            @test final_state(prepared, :owner) == final_state(reference, :owner)
            if day >= birth
                @test final_state(prepared, :leaf) == final_state(reference, :leaf)
            end
            @test keys(outputs(prepared)) == keys(outputs(reference))
            @test all(collect(stream) == collect(outputs(reference)[key])
                for (key, stream) in outputs(prepared))
        end
        @test_throws ArgumentError Compilation.prepare(setup.model; growth=true)
    end
end

call_key(target) = (target.application.id, target.object_id.value)

@testset "prepared newborn views retain current and private environment owners" begin
    for environment in (nothing, (T=3f0,))
        state = prepare_schema_growth(; environment)
        state.birth_day[] = 100 # The test registers its real target explicitly.
        simulation = state.simulation
        step!(simulation) # Obtain a context invoked by the actual root kernel.
        controller = only(group for group in simulation.execution_plan.groups
            if group.application.id === :controller)
        context = only(only(controller.batches).targets).context
        cached = only(calls for calls in context.calls
            if PSE._compiled_call_name(calls.binding) === :initialize)
        current_owner = context.environment_bindings
        leaf_group = only(group for group in simulation.execution_plan.groups
            if group.application.id === :leaf)
        leaf = register_object!(simulation.model, Object(:leaf; scale=:Leaf,
            parent=:owner, status=Status(seed=2.5)))
        targets = PSE._targeted_new_object_call_targets(context, :initialize,
            [ObjectId(:leaf)], cached; initializer=true)
        target = only(targets)
        partial_owner = target.environment_bindings
        @test isconcretetype(eltype(targets))
        @test (@inferred PSE._with_call_target_entry(call_key, targets, target)) === (:leaf, :leaf)
        @test partial_owner !== current_owner
        @test typeof(partial_owner) === typeof(current_owner) ===
            fieldtype(typeof(cached), :environment_bindings)
        @test fieldtype(typeof(context), :environment_bindings) === typeof(current_owner)
        @test fieldtype(typeof(target.context_cache.default), :environment_bindings) ===
            typeof(partial_owner)
        TrialContext = PSE._cached_call_context_type(target.compiled, partial_owner,
            target.application, target.object_id, target.bound_inputs, target.output_targets,
            target.execution_target.call_bindings, target.temporal_streams, target.output_retention,
            target.constants, (T=9f0,))
        @test fieldtype(TrialContext, :environment_bindings) === typeof(partial_owner)
        @test context.environment_bindings === current_owner
        @test only(partial_owner.bindings).object_id == ObjectId(:leaf)
        canonical = model_status(simulation.model, leaf)
        @test target.canonical_status === canonical
        @test PSE.refvalue(target.status, :seed) === PSE.refvalue(canonical, :seed)
        @test canonical.visits == 0 && canonical.value == 0.0
        if isnothing(environment)
            # All other owners/fields belong to the real admitted newborn.
            # Only EB comes from another genuine scenario, outside its schema.
            foreign = prepare_schema_growth(; environment=(T=3f0,))
            foreign_owner = foreign.simulation.environment_bindings
            @test !(foreign_owner isa typeof(partial_owner))
            owners = (compiled=target.compiled, environment_bindings=foreign_owner,
                temporal_streams=target.temporal_streams,
                output_retention=target.output_retention, constants=target.constants,
                environment=target.environment)
            admission = PSE._call_cohort_admission(cached.batch_schema,
                PSE.OpenExecutionCohortSchema())
            @test_throws ArgumentError PSE._with_execution_target_type(
                (args...) -> error("foreign owner entered target factory"), admission,
                target.application, target.execution_target.status_view,
                target.object_id, target.model,
                PSE._runtime_model_output_groups(target.compiled, target.application, target.object_id),
                target.execution_target.call_bindings, target.environment_binding, owners)

            # A controller's retained context cannot initialize the new leaf.
            caches = PSE.lifecycle_delta(simulation.model).targeted_topology_runtime.call_context_caches
            key = (target.application.id, target.object_id)
            leaf_cache = caches[key]
            controller_cache = only(only(controller.batches).targets).call_context_cache
            caches[key] = controller_cache
            try
                @test_throws "A retained newborn context is outside its prepared schema" PSE._targeted_new_object_call_targets(
                    context, :initialize, [target.object_id], cached; initializer=true)
                @test caches[key] === controller_cache
            finally
                caches[key] = leaf_cache
            end
            @test canonical.visits == 0 && canonical.value == 0.0
            @test isempty(PSE.lifecycle_delta(simulation.model).initialized_targets)
        end
        @test isempty(leaf_group.batches)
        @test PSE.cohort_location(simulation.temporal_streams.cohorts,
            :leaf, ObjectId(:leaf)) === nothing

        @test run_initializer!(context, :initialize, leaf) === canonical
        @test canonical.visits == 1 && canonical.value == 2.5
        @test (:leaf, ObjectId(:leaf)) in PSE.lifecycle_delta(simulation.model).initialized_targets
        @test isempty(leaf_group.batches)
        @test_throws "already initialized" run_initializer!(context, :initialize, leaf)
        @test canonical.visits == 1
        continue!(simulation; steps=1)
        payload = only(only(leaf_group.batches).targets)
        @test canonical.visits == 2 && canonical.value == 5.0
        @test payload.status_view.canonical_status === canonical
        @test payload.call_context_cache !== target.context_cache
        @test payload.call_context_cache.execution_stamp === target.context_cache.execution_stamp
        @test target.environment_bindings === partial_owner
    end
end

@testset "a failed prepared initializer reserves before its only kernel" begin
    state = prepare_schema_growth(; fail_initializer=true)
    state.birth_day[] = 100
    simulation = state.simulation
    step!(simulation)
    controller = only(group for group in simulation.execution_plan.groups
        if group.application.id === :controller)
    context = only(only(controller.batches).targets).context
    leaf = register_object!(simulation.model, Object(:leaf; scale=:Leaf,
        parent=:owner, status=Status(seed=3.0)))
    @test_throws "failed after mutation" run_initializer!(context, :initialize, leaf)
    canonical = model_status(simulation.model, leaf)
    @test canonical.visits == 1 && canonical.value == 3.0
    delta = PSE.lifecycle_delta(simulation.model)
    key = (:leaf, ObjectId(:leaf))
    @test key in delta.initialized_targets
    @test !delta.targeted_topology_runtime.call_context_caches[key].in_use
    @test_throws "already initialized" run_initializer!(context, :initialize, leaf)
    @test canonical.visits == 1 && canonical.value == 3.0
    @test PSE.cohort_location(simulation.temporal_streams.cohorts, :leaf, ObjectId(:leaf)) === nothing
end

end

module ProspectiveLaggedBirthChecks

using PlantSimEngine, Test
const PSE = PlantSimEngine

PSE.@process "prospective_lagged_birth_source" verbose=false
PSE.@process "prospective_lagged_birth_reader" verbose=false

struct Source <: AbstractProspective_Lagged_Birth_SourceModel end
PSE.outputs_(::Source) = (signal=0.0,)
function PSE.run!(::Source, status, environment, constants, context)
    status.signal += 10.0
    return nothing
end

struct Reader <: AbstractProspective_Lagged_Birth_ReaderModel end
PSE.inputs_(::Reader) = (prior=Default(0.0),)
PSE.outputs_(::Reader) = (seen=0.0,)
function PSE.run!(::Reader, status, environment, constants, context)
    status.seen = status.prior
    return nothing
end

function scene()
    return CompositeModel(Object(:plant; scale=:Plant); applications=(
        ModelSpec(Source(); name=:source, on=One(id=:plant)),
        ModelSpec(Reader(); name=:reader, on=Many(scale=:Leaf), inputs=(
            PreviousTimeStep(:prior) => One(SceneScope(); id=:plant, application=:source, var=:signal))),
    ))
end

@testset "a newborn PreviousTimeStep reader activates its producer's history" begin
    source_key = (:source, ObjectId(:plant), :signal)
    reader_key = (:reader, ObjectId(:leaf), :seen)
    for mode in (:none, :all)
        ordinary = run!(scene(); steps=0, outputs=mode)
        prepared = Compilation.prepare(scene(); growth=true, outputs=mode)
        for sim in (ordinary, prepared)
            @test !haskey(outputs(sim), reader_key)
            if mode === :none
                @test !haskey(outputs(sim), source_key)
            else
                @test isempty(outputs(sim)[source_key])
            end
            step!(sim)
            @test final_state(sim, :plant).signal == 10.0
            if mode === :none
                @test !haskey(outputs(sim), source_key)
            else
                @test outputs(sim)[source_key] == [(1.0, 10.0)]
            end
            register_object!(sim.model, Object(:leaf; parent=:plant, scale=:Leaf))
        end
        for day in 2:3
            for sim in (ordinary, prepared)
                step!(sim)
                @test final_state(sim, :plant).signal == 10.0 * day
                @test final_state(sim, :leaf).seen == 10.0 * (day - 1)
                stream = outputs(sim)[source_key]
                start = mode === :none ? 2 : 1
                @test collect(stream) == [(Float64(t), 10.0 * t) for t in start:day]
                if mode === :none
                    @test stream isa PSE.TemporalDependencyBuffer{Float64}
                    @test !haskey(outputs(sim), reader_key)
                else
                    @test outputs(sim)[reader_key] == [(Float64(t), 10.0 * (t - 1)) for t in 2:day]
                end
            end
            @test final_state(ordinary, :leaf) == final_state(prepared, :leaf)
            @test keys(outputs(ordinary)) == keys(outputs(prepared))
            @test all(collect(outputs(ordinary)[k]) == collect(outputs(prepared)[k]) for k in keys(outputs(ordinary)))
        end
    end
end

end # module

module ProspectiveMixedIdentityChecks

using PlantSimEngine, Test
const PSE = PlantSimEngine

PSE.@process "prospective_mixed_identity_counter" verbose=false
struct Counter <: AbstractProspective_Mixed_Identity_CounterModel end
PSE.outputs_(::Counter) = (visits=0,)
function PSE.run!(::Counter, status, environment, constants, context)
    status.visits += 1
    return nothing
end

function scene()
    return CompositeModel(Object(1; scale=:Plant), Object(:leaf; scale=:Leaf, parent=1);
        applications=(ModelSpec(Counter(); name=:leaves, on=Many(scale=:Leaf)),))
end

@testset "a present application admits a future leaf with another registered ID type" begin
    ordinary = run!(scene(); steps=0, outputs=:all)
    prepared = Compilation.prepare(scene(); growth=true, outputs=:all)
    @test Set(object_ids(prepared.model)) == Set((ObjectId(1), ObjectId(:leaf)))
    group = only(prepared.execution_plan.groups)
    @test collect(group.membership.object_ids) == [ObjectId(:leaf)]
    admitted = Set(fieldtype(eltype(fieldtype(B, :targets)), :object_id)
        for B in Base.uniontypes(eltype(group.batches)))
    @test admitted == Set((typeof(ObjectId(:leaf)), typeof(ObjectId(2))))

    for sim in (ordinary, prepared)
        step!(sim)
        register_object!(sim.model, Object(2; scale=:Leaf, parent=1))
        step!(sim)
        @test final_state(sim, :leaf).visits == 2
        @test final_state(sim, 2).visits == 1
        @test collect(outputs(sim)[(:leaves, ObjectId(:leaf), :visits)]) == [(1.0, 1), (2.0, 2)]
        @test collect(outputs(sim)[(:leaves, ObjectId(2), :visits)]) == [(2.0, 1)]
    end
    @test keys(outputs(prepared)) == keys(outputs(ordinary))
    @test isequal(collect_outputs(prepared; sink=nothing), collect_outputs(ordinary; sink=nothing))
end

@testset "a literal application selector admits an ID class absent at step zero" begin
    with_selector(on) = CompositeModel(Object(:plant; scale=:Plant);
        applications=(ModelSpec(Counter(); name=:leaves, on=on),))
    for ids in (2, (2, 3))
        make_model() = with_selector(Many(scale=:Leaf, id=ids))
        prepared = Compilation.prepare(make_model(); growth=true, outputs=:all)
        ordinary = run!(make_model(); steps=0, outputs=:all)
        @test keytype(prepared.model.registry.objects) === Union{ObjectId{Symbol},ObjectId{Int}}
        @test collect(object_ids(prepared.model)) == [ObjectId(:plant)]
        @test isempty(only(prepared.execution_plan.groups).batches)
        for sim in (ordinary, prepared)
            register_object!(sim.model, Object(2; scale=:Leaf, parent=:plant))
            register_object!(sim.model, Object(4; scale=:Leaf, parent=:plant))
            step!(sim)
            @test final_state(sim, 2).visits == 1
            @test outputs(sim)[(:leaves, ObjectId(2), :visits)] == [(1.0, 1)]
            @test !haskey(outputs(sim), (:leaves, ObjectId(4), :visits))
        end
        @test isequal(collect_outputs(prepared; sink=nothing), collect_outputs(ordinary; sink=nothing))
    end
    # Declaring the ID type does not provide the mandatory One target.
    @test_throws "exactly one" Compilation.prepare(
        with_selector(One(scale=:Leaf, id=2)); growth=true)
end

@testset "future ID value types add identities without creating target objects" begin
    organ_id = Tuple{Symbol,Symbol,Int}
    domain = Union{ObjectId{Symbol},ObjectId{Int},ObjectId{organ_id}}
    make_model() = CompositeModel(Object(:scene; scale=:Scene), Object(1; parent=:scene, scale=:Plant);
        applications=(ModelSpec(Counter(); name=:leaves, on=Many(scale=:Leaf)),))
    authored = make_model()
    prepared = Compilation.prepare(authored; growth=true, object_id_types=(organ_id,), outputs=:all)
    ordinary = run!(make_model(); steps=0, outputs=:all)
    @test keytype(prepared.model.registry.objects) === domain
    @test Set(object_ids(prepared.model)) == Set(ObjectId.((:scene, 1)))
    @test isempty(object_ids(prepared.model; scale=:Leaf))
    first_leaf, second_leaf = ObjectId((:palm,:Leaf,1)), ObjectId((:palm,:Leaf,2))
    @test typeof(first_leaf) === typeof(second_leaf) === ObjectId{organ_id}
    for sim in (ordinary, prepared)
        register_object!(sim.model, Object(first_leaf; parent=1, scale=:Leaf))
        step!(sim)
        register_object!(sim.model, Object(second_leaf; parent=1, scale=:Leaf))
        step!(sim)
        @test Set(object_ids(sim.model; scale=:Leaf)) == Set((first_leaf, second_leaf))
        @test final_state(sim, first_leaf).visits == 2
        @test final_state(sim, second_leaf).visits == 1
        @test outputs(sim)[(:leaves, first_leaf, :visits)] == [(1.0,1), (2.0,2)]
        @test outputs(sim)[(:leaves, second_leaf, :visits)] == [(2.0,1)]
    end
    @test isequal(collect_outputs(prepared; sink=nothing), collect_outputs(ordinary; sink=nothing))
    @test isempty(object_ids(authored; scale=:Leaf))
    unhinted = Compilation.prepare(make_model(); growth=true)
    @test_throws ArgumentError register_object!(unhinted.model,
        Object(first_leaf; parent=1, scale=:Leaf))
    @test isempty(object_ids(unhinted.model; scale=:Leaf))

    literals = CompositeModel(Object(:scene; scale=:Scene);
        applications=(ModelSpec(Counter(); name=:counter, on=Many(id=1)),))
    with_literal = Compilation.prepare(literals; growth=true, object_id_types=(organ_id,organ_id))
    @test keytype(with_literal.model.registry.objects) === domain
    @test length(object_ids(with_literal.model)) == 1
    sealed = PSE._with_object_id_domain(make_model(), Union{ObjectId{Symbol},ObjectId{Int},ObjectId{UInt8}})
    expanded = Compilation.prepare(sealed; growth=true, object_id_types=(organ_id,))
    @test keytype(expanded.model.registry.objects) === Union{domain,ObjectId{UInt8}}
    strings = Compilation.prepare(make_model(); growth=true, object_id_types=(String,))
    @test keytype(strings.model.registry.objects) === Union{ObjectId{Symbol},ObjectId{Int}}
    @test_throws "requires growth=true" Compilation.prepare(make_model(); object_id_types=(organ_id,))
    for invalid in (Int, (1,), (Integer,), (Union{Int,Symbol},), (ObjectId{Int},))
        @test_throws ArgumentError Compilation.prepare(make_model(); growth=true, object_id_types=invalid)
    end
end

struct Reporter <: AbstractProspective_Mixed_Identity_CounterModel end
PSE.outputs_(::Reporter) = (signal=Distributed(Default(0.0)),)

@testset "an unsupported future output reports the application before growth" begin
    app = ModelSpec(Reporter(); name=:leaf_report, on=Many(scale=:Leaf),
        outputs_to=(OutputTo(One(id=:plant)),))
    model = CompositeModel(Object(:plant; scale=:Plant); applications=(app,))
    @test_throws "application `leaf_report`: distributed outputs" Compilation.prepare(model; growth=true)
    @test isnothing(model.binding_cache)
    @test collect(object_ids(model)) == [ObjectId(:plant)]
end

end # module

module ProspectiveOptionalViewChecks

using PlantSimEngine, Test
const PSE = PlantSimEngine
PSE.@process "prospective_optional_source" verbose=false
PSE.@process "prospective_optional_reader" verbose=false

struct LeafSignal <: AbstractProspective_Optional_SourceModel end
PSE.outputs_(::LeafSignal) = (signal=7.0,)
PSE.run!(::LeafSignal, status, environment, constants, context) = nothing

struct Reader <: AbstractProspective_Optional_ReaderModel end
PSE.inputs_(::Reader) = (reading=Default(1.0f0),)
PSE.outputs_(::Reader) = (seen=0.0,)
function PSE.run!(::Reader, status, environment, constants, context)
    status.seen = Float64(status.reading)
    return nothing
end

function scene()
    return CompositeModel(Object(:plant; scale=:Plant); applications=(
        ModelSpec(LeafSignal(); name=:source, on=Many(scale=:Leaf)),
        ModelSpec(Reader(); name=:reader, on=One(id=:plant), inputs=(
            reading=OptionalOne(SceneScope(); scale=:Leaf, application=:source, var=:signal),)),
    ))
end

@testset "a live optional input adopts the future source reference" begin
    ordinary = run!(scene(); steps=0, outputs=:all)
    prepared = Compilation.prepare(scene(); growth=true, outputs=:all)
    group = only(g for g in prepared.execution_plan.groups if g.application.id === :reader)
    Hot(V) = fieldtype(fieldtype(fieldtype(V, :status), :vars), :hot)
    admitted = Set(fieldtype(Hot(fieldtype(eltype(fieldtype(B, :targets)), :status_view)), :reading)
        for B in Base.uniontypes(eltype(group.batches)))
    @test admitted == Set((Base.RefValue{Float32}, Base.RefValue{Float64}))
    for sim in (ordinary, prepared)
        step!(sim)
        @test final_state(sim, :plant).reading === 1.0f0
        register_object!(sim.model, Object(:leaf; scale=:Leaf, parent=:plant))
        step!(sim)
        @test final_state(sim, :plant).reading === 7.0
        @test PSE.refvalue(model_status(sim.model, :plant), :reading) ===
            PSE.refvalue(model_status(sim.model, :leaf), :signal)
        @test collect(outputs(sim)[(:reader, ObjectId(:plant), :seen)]) == [(1.0,1.0), (2.0,7.0)]
    end
    @test final_state(ordinary, :plant) == final_state(prepared, :plant)
end

struct PairReader <: AbstractProspective_Optional_ReaderModel end
PSE.inputs_(::PairReader) = (a=Default(1.0f0), b=Default(2.0f0))
PSE.outputs_(::PairReader) = (seen=0.0,)
PSE.run!(::PairReader, status, environment, constants, context) = nothing

@testset "independent optional reference changes need joint evidence" begin
    leaf(id) = OptionalOne(SceneScope(); id, application=:source, var=:signal)
    model = CompositeModel(Object(:plant; scale=:Plant); applications=(
        ModelSpec(LeafSignal(); name=:source, on=Many(scale=:Leaf)),
        ModelSpec(PairReader(); name=:reader, on=One(id=:plant),
            inputs=(a=leaf(:first), b=leaf(:second))),
    ))
    @test_throws "without a joint view witness" Compilation.prepare(model; growth=true)
    @test collect(object_ids(model)) == [ObjectId(:plant)]
end

struct ParentReader{Pair} <: AbstractProspective_Optional_ReaderModel end
PSE.inputs_(::ParentReader{false}) = (reading=Required(Real),)
PSE.inputs_(::ParentReader{true}) = (reading=Required(Real), extra=Required(Real))
PSE.outputs_(::ParentReader) = PSE.outputs_(Reader())
function PSE.run!(::ParentReader{Pair}, status, environment, constants, context) where {Pair}
    PSE.run!(Reader(), status, environment, constants, context)
    Pair && (status.seen += status.extra)
    return nothing
end

parent_reader_leaf(i) = Object(10+i; scale=:Leaf, parent=i, status=Status(seen=0.0))
function parent_reader_scene(pair, plants, leaves)
    port(var) = One(Ancestor(scale=:Plant); scale=:Plant, var, from_status=true)
    inputs = pair ? (reading=port(:signal), extra=port(:other)) : (reading=port(:signal),)
    parents = (Object(i; scale=:Plant, status=Status(signal=a, other=b)) for (i, (a, b)) in enumerate(plants))
    return CompositeModel(parents..., (parent_reader_leaf(i) for i in leaves)...;
        applications=(ModelSpec(ParentReader{pair}(); name=:reader, on=Many(scale=:Leaf), inputs),))
end

@testset "One keeps the real parent reference when a new leaf selects another class" begin
    plants = ((1.0, 10.0), (2.0f0, 20.0f0))
    for leaves in ((), (1,))
        ordinary = run!(parent_reader_scene(false, plants, leaves); steps=0, outputs=:all)
        prepared = Compilation.prepare(parent_reader_scene(false, plants, leaves); growth=true, outputs=:all)
        views = Base.uniontypes(eltype(prepared.compiled.status_view_schema[:reader]))
        @test Set(fieldtype(PSE._prospective_hot_fields(V), :reading) for V in views) ==
            Set((Base.RefValue{Float32}, Base.RefValue{Float64}))
        for sim in (ordinary, prepared)
            @test current_step(sim) == 0 && !(ObjectId(12) in object_ids(sim.model))
            step!(sim)
            register_object!(sim.model, parent_reader_leaf(2))
            step!(sim)
            for i in (leaves..., 2)
                @test PSE.refvalue(model_status(sim.model, 10+i), :reading) ===
                    PSE.refvalue(model_status(sim.model, i), :signal)
                expected = i == 1 ? [(1.0, 1.0), (2.0, 1.0)] : [(2.0, 2.0)]
                @test collect(outputs(sim)[(:reader, ObjectId(10+i), :seen)]) == expected
            end
        end
    end
end

@testset "two One ports need joint witnesses for both cross combinations" begin
    plants = ((1.0, 10.0), (2.0f0, 20.0f0), (3.0, 30.0f0), (4.0f0, 40.0))
    model = parent_reader_scene(true, plants, 1:2)
    @test_throws "without a joint view witness" Compilation.prepare(model; growth=true, outputs=:all)
    @test isnothing(model.binding_cache)
    # Both marginal classes are present at J0. The remaining parents realize
    # the two missing combinations as soon as they acquire leaves.
    sim = run!(model; steps=1, outputs=:all)
    for i in 3:4
        register_object!(sim.model, parent_reader_leaf(i))
    end
    step!(sim)
    for i in 3:4
        parent, leaf = model_status(sim.model, i), model_status(sim.model, 10+i)
        @test PSE.refvalue(leaf, :reading) === PSE.refvalue(parent, :signal)
        @test PSE.refvalue(leaf, :extra) === PSE.refvalue(parent, :other)
        @test collect(outputs(sim)[(:reader, ObjectId(10+i), :seen)]) == [(2.0, 11.0 * i)]
    end
    witnessed = Compilation.prepare(parent_reader_scene(true, plants, 1:4); growth=true, outputs=:all)
    views = Base.uniontypes(eltype(witnessed.compiled.status_view_schema[:reader]))
    @test Set((fieldtype(PSE._prospective_hot_fields(V), :reading), fieldtype(PSE._prospective_hot_fields(V), :extra))
        for V in views) == Set((Base.RefValue{typeof(a)}, Base.RefValue{typeof(b)}) for (a, b) in plants)
end

end # module

module ProspectiveMixedRetentionChecks

using PlantSimEngine, Test
using ..ProspectiveLaggedBirthChecks: AbstractProspective_Lagged_Birth_SourceModel, Reader
const PSE = PlantSimEngine

struct Writer <: AbstractProspective_Lagged_Birth_SourceModel end
PSE.outputs_(::Writer) = (signal=0.0, flux=Distributed(Default(0.0)))
function PSE.run!(::Writer, status, environment, constants, context)
    status.signal += 10.0
    targets = output_targets(context, (:flux,))
    for (i, id) in enumerate(object_ids(targets))
        targets.columns.flux[i] = status.signal + (id == ObjectId(:east) ? 1 : 2)
    end
    return nothing
end

function scene()
    return CompositeModel(Object(:plant; scale=:Plant),
        Object(:east; parent=:plant, scale=:Sink), Object(:west; parent=:plant, scale=:Sink);
        applications=(
            ModelSpec(Writer(); name=:source, on=One(id=:plant),
                outputs_to=(OutputTo(Many(SceneScope(); scale=:Sink)),)),
            ModelSpec(Reader(); name=:reader, on=Many(scale=:Leaf), inputs=(
                PreviousTimeStep(:prior) => One(SceneScope(); id=:plant, application=:source, var=:signal))),
        ))
end

function payload(sim, app)
    group = only(g for g in sim.execution_plan.groups if g.application.id === app)
    return only(only(group.batches).targets)
end

@testset "a late local dependency preserves requested distributed streams" begin
    request = OutputRequest(Many(scale=:Sink), :flux; name=:flux_at_sinks, application=:source)
    ordinary = run!(scene(); steps=0, outputs=request)
    prepared = Compilation.prepare(scene(); growth=true, outputs=request)
    signal_key = (:source, ObjectId(:plant), :signal)
    for day in 1:3
        for sim in (ordinary, prepared)
            day == 2 && register_object!(sim.model, Object(:leaf; parent=:plant, scale=:Leaf))
            step!(sim)
            writer = payload(sim, :source)
            destination = only(x for x in writer.output_bindings if x isa PSE.RuntimeDistributedOutputStream)
            @test Set(destination.binding.destination_ids) == Set((ObjectId(:east), ObjectId(:west)))
            for (i, id) in enumerate(destination.binding.destination_ids)
                key = (:source, id, :flux)
                offset = id == ObjectId(:east) ? 1.0 : 2.0
                @test collect(outputs(sim)[key]) == [(Float64(t), 10.0 * t + offset) for t in 1:day]
                @test destination.streams[i] === outputs(sim)[key]
                @test parent(destination.references)[i] === PSE.refvalue(model_status(sim.model, id), :flux)
            end
            @test final_state(sim, :plant).signal == 10.0 * day
            if day == 1
                @test !haskey(outputs(sim), signal_key)
            else
                @test final_state(sim, :leaf).seen == 10.0 * (day - 1)
                local_output = only(x for x in writer.output_bindings if x isa PSE.RuntimeOutputStream)
                @test local_output.reference === PSE.refvalue(model_status(sim.model, :plant), :signal)
                @test local_output.stream === outputs(sim)[signal_key]
                @test only(payload(sim, :reader).input_bindings).source_streams === local_output.stream
                @test collect(local_output.stream) == [(Float64(t), 10.0 * t) for t in 2:day]
            end
        end
        @test keys(outputs(prepared)) == keys(outputs(ordinary))
        @test all(collect(stream) == collect(outputs(ordinary)[k]) for (k, stream) in outputs(prepared))
    end
end

end # module
