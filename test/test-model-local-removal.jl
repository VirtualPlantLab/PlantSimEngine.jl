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

    remove_object!(model, :a)
    remove_object!(model, :c)
    continue!(sim)
    after = sim.compiled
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
end
