module ProspectiveGrowth

using PlantSimEngine
const PSE = PlantSimEngine

@process "closure_pulse" verbose=false
@process "closure_controller" verbose=false
@process "closure_leaf" verbose=false

struct Pulse <: AbstractClosure_PulseModel end
struct GrowthController <: AbstractClosure_ControllerModel
    birth_day::Base.RefValue{Int}
    seed::Base.RefValue{Float64}
end
struct LeafState <: AbstractClosure_LeafModel
    fail_after_mutation::Bool
end

PSE.inputs_(::Pulse) = NamedTuple()
PSE.outputs_(::Pulse) = (rate=0.0,)
PSE.inputs_(::GrowthController) = (rate=Default(0.0),)
PSE.outputs_(::GrowthController) = (
    ticks=0, pulse_total=0.0, created=false, births=0, born_value=0.0,
)
PSE.inputs_(::LeafState) = (seed=Required(Float64),)
PSE.outputs_(::LeafState) = (value=0.0, visits=0)

function PSE.run!(::Pulse, status, environment, constants, context)
    status.rate += 2.0
    return nothing
end

function PSE.run!(model::GrowthController, status, environment, constants, context)
    run_call!(context, :pulse; publish=true)
    status.ticks += 1
    status.pulse_total += status.rate
    if !status.created && status.ticks >= model.birth_day[]
        leaf = register_object!(runtime_model(context), Object(:leaf;
            scale=:Leaf, parent=:owner, status=Status(seed=model.seed[])))
        run_initializer!(context, :initialize, leaf)
        status.created = true
        status.births += 1
    end
    if status.created
        status.born_value = model_status(runtime_model(context), :leaf).value
    end
    return nothing
end

function PSE.run!(model::LeafState, status, environment, constants, context)
    status.value += status.seed
    status.visits += 1
    model.fail_after_mutation && error("leaf initialization failed after mutation")
    return nothing
end

function make_growth(; environment=nothing, fail_initializer=false)
    birth_day = Ref(2)
    seed = Ref(3.0)
    model = CompositeModel(Object(:owner; scale=:Scene,
            status=Status(rate=0.0, ticks=0, pulse_total=0.0,
                created=false, births=0, born_value=0.0));
        applications=(
            ModelSpec(GrowthController(birth_day, seed);
                name=:controller, on=One(id=:owner),
                inputs=(rate=One(within=Self(), application=:pulse, var=:rate),),
                calls=(
                    pulse=One(within=Self(), application=:pulse),
                    initialize=Initializer(One(within=Subtree(), scale=:Leaf, application=:leaf)),
                )),
            ModelSpec(LeafState(fail_initializer); name=:leaf, on=Many(scale=:Leaf)),
            ModelSpec(Pulse(); name=:pulse, on=One(id=:owner)),
        ), environment,
    )
    return (; model, birth_day, seed)
end

function controller_matches(simulation, day, visits, value)
    owner = model_status(simulation, :owner)
    expected_births = Int(visits > 0)
    return current_step(simulation) == day && owner.ticks == day &&
        owner.rate == 2.0 * day && owner.pulse_total == Float64(day) * (day + 1) &&
        owner.births == expected_births && owner.created == (expected_births == 1) &&
        owner.born_value == value
end

function check!(simulation, controller::GrowthController, birth_day::Int, seed::Float64)
    current_step(simulation) == 0 || return false
    controller.birth_day[] = birth_day
    controller.seed[] = seed
    continue!(simulation; steps=birth_day - 1)
    haskey(simulation.model.registry.objects, ObjectId(:leaf)) && return false
    controller_matches(simulation, birth_day - 1, 0, 0.0) || return false

    step!(simulation)
    leaf = model_status(simulation, :leaf)
    leaf.visits == 1 && leaf.value == seed || return false
    controller_matches(simulation, birth_day, 1, seed) || return false

    step!(simulation)
    return leaf.visits == 2 && leaf.value == 2seed &&
        controller_matches(simulation, birth_day + 1, 2, 2seed)
end

end
