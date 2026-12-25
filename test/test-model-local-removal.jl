module LocalRemovalTests
using PlantSimEngine, Dates, Test
const PSE = PlantSimEngine

PSE.@process "removal_light" verbose=false
PSE.@process "removal_response" verbose=false
PSE.@process "removal_factor" verbose=false
struct Light <: AbstractRemoval_LightModel end
struct Response <: AbstractRemoval_ResponseModel end
struct Factor <: AbstractRemoval_FactorModel end
PSE.inputs_(::Union{Light,Factor}) = NamedTuple()
PSE.outputs_(::Light) = (exposure=0.,)
PSE.outputs_(::Factor) = (factor=0.,)
PSE.inputs_(::Response) = (exposure=Required(Float64),)
PSE.outputs_(::Response) = (total=0.,)

function PSE.run!(::Light, status, env, constants, ctx)
    status.exposure = 2.
    return nothing
end
function PSE.run!(::Factor, status, env, constants, ctx)
    status.factor = 3.
    return nothing
end
function PSE.run!(::Response, status, env, constants, ctx)
    factor = only(run_call!(ctx, :factor; publish=true)).status.factor
    status.total += status.exposure * factor
    return nothing
end

leaf(id) = Object(id; scale=:Leaf)
function scene()
    leaves = Many(scale=:Leaf)
    return CompositeModel(leaf(:a), leaf(:b), leaf(:c), leaf(:d);
        environment=(duration=Hour(1),), applications=(
            ModelSpec(Light(); name=:light, on=leaves),
            ModelSpec(Response(); name=:response, on=leaves,
                calls=(factor=One(within=Self(), application=:factor),)),
            ModelSpec(Factor(); name=:factor, on=leaves),
        ))
end

@testset "Local removals preserve input and hard-call storage" begin
    model = scene()
    sim = run!(model; outputs=:all)
    before = sim.compiled
    retained = (:response, ObjectId(:d))
    inputs = before.input_bindings_by_target[retained]
    calls = before.call_bindings_by_target[retained]
    reverse_index = before.observed_manual_call_binding_indices_by_callee_target
    store = sim.temporal_streams.cohorts
    owner(id) = (:response, ObjectId(id), :factor, :manual)
    survivor = PSE.cohort_location(store, :factor, ObjectId(:d); owner=owner(:d))
    removed = PSE.cohort_location(store, :factor, ObjectId(:a); owner=owner(:a))
    payload = PSE._execution_cohort_target(removed)

    remove_object!(model, :a)
    remove_object!(model, :c)
    # Compare both retirement paths on shallow copies of the real directories.
    # Neither may mutate a target retained by another view.
    delta = PSE.lifecycle_delta(model)
    direct = typeof(store)(copy(store.cohorts), copy(store.locations))
    reference = typeof(store)(copy(store.cohorts), copy(store.locations))
    @test PSE._try_retire_local_call_cohorts!(direct, model, before.scenario_plan,
        delta, sim.execution_plan.groups)
    continue!(sim)
    after = sim.compiled
    PSE._retire_orphaned_call_cohorts!(reference, after.call_bindings_by_target, delta.removed)
    @test direct.locations == reference.locations
    @test direct.cohorts == reference.cohorts
    @test direct.location_counts == reference.location_counts
    @test PSE._execution_cohort_target(removed) === payload
    @test PSE.cohort_location(store, :factor, ObjectId(:d); owner=owner(:d)) === survivor
    @test all(id -> iszero(PSE._owner_location_count(store, owner(id))), (:a, :c))
    @test after.input_bindings === before.input_bindings
    @test after.call_bindings === before.call_bindings
    @test after.input_bindings_by_target[retained] === inputs
    @test after.call_bindings_by_target[retained] === calls
    @test after.observed_manual_call_binding_indices_by_callee_target === reverse_index
    @test length(after.input_bindings) == length(after.call_bindings) == length(reverse_index) == 2
    for (i, id) in enumerate((:b, :d))
        @test after.input_bindings[i].consumer_id == ObjectId(id)
        @test after.call_bindings[i].consumer_id == ObjectId(id)
        @test reverse_index[(:factor, ObjectId(id))] == [i]
        @test final_state(sim, id).total == 12.
    end
    register_object!(model, leaf(:e))
    continue!(sim)
    @test reverse_index[(:factor, ObjectId(:e))] == [3]
    @test final_state(sim, :e).total == 6.
    remove_object!(model, :e)
    continue!(sim)
    @test !haskey(reverse_index, (:factor, ObjectId(:e)))
    @test final_state(sim, :d).total == 24.
end

@testset "An inactive call family requires exhaustive retirement" begin
    model = scene()
    sim = run!(model; outputs=:all)
    store = sim.temporal_streams.cohorts
    owner = (:response, ObjectId(:a), :factor, :manual)
    # The second family has no registered location and cannot be discovered
    # by a lookup of the currently active target.
    PSE.cohort_rows!(store, :factor, typeof((object_id=ObjectId(:a),))[]; owner)
    @test PSE._owner_location_count(store, owner) == 1
    before = copy(store.locations), copy(store.cohorts), copy(store.location_counts)
    remove_object!(model, :a)
    @test !PSE._try_retire_local_call_cohorts!(store, model, sim.compiled.scenario_plan,
        PSE.lifecycle_delta(model), sim.execution_plan.groups)
    @test before == (store.locations, store.cohorts, store.location_counts)
    continue!(sim)
    @test all(k -> PSE._execution_key_owner(k) != owner, keys(store.cohorts))
    @test iszero(PSE._owner_location_count(store, owner))
    @test final_state(sim, :d).total == 12.
end
end
