module PSELeafGrowth

using PlantSimEngine
import MultiScaleTreeGraph as MTG
const PSE = PlantSimEngine

@process "leaf_emergence" verbose=false
@process "leaf_expansion" verbose=false
@process "width_observation" verbose=false

mutable struct Bud
    emergence_day::Int
    initial_width_mm::Float64
    opened::Bool
end

struct Emergence <: AbstractLeaf_EmergenceModel end
struct Expansion <: AbstractLeaf_ExpansionModel
    increment_mm::Float64
end
struct ObserveWidth <: AbstractWidth_ObservationModel end

const WIDTH = VariableContract(unit=:millimetre, basis=:organ, temporal=:instantaneous,
    aggregation=:state, extent=:intensive)
PSE.inputs_(::Emergence) = (bud=Required(Bud),)
PSE.outputs_(::Emergence) = (plant_day=0,)
PSE.inputs_(::Expansion) = (plant_day=Required(Int), born_on=Required(Int))
PSE.outputs_(::Expansion) = (width_mm=0.0,)
PSE.variable_contracts_(::Expansion) = (width_mm=WIDTH,)
PSE.inputs_(::ObserveWidth) = (width_mm=Required(Float64),)
PSE.outputs_(::ObserveWidth) = (observed_mm=0.0,)
PSE.variable_contracts_(::ObserveWidth) = (width_mm=WIDTH, observed_mm=WIDTH)

function PSE.run!(::Emergence, status, environment, constants, context)
    status.plant_day += 1
    bud = status.bud
    if !bud.opened && status.plant_day >= bud.emergence_day
        add_organ!(source_node(context), context, :/, :Leaf, 2;
            initial_status=(born_on=status.plant_day, width_mm=bud.initial_width_mm))
        bud.opened = true
    end
    return nothing
end

function PSE.run!(model::Expansion, status, environment, constants, context)
    if status.plant_day > status.born_on
        status.width_mm += model.increment_mm
    end
    run_call!(context, :observe; publish=true)
    return nothing
end

function PSE.run!(::ObserveWidth, status, environment, constants, context)
    status.observed_mm = status.width_mm
    return nothing
end

function make_model()
    root = MTG.Node(1, MTG.NodeMTG(:/, :Plant, 1, 1), NamedTuple())
    plant_status(node) = MTG.symbol(node) === :Plant ? Status(bud=Bud(2, 1.5, false)) : nothing
    return CompositeModel(root; status=plant_status, applications=(
        ModelSpec(Emergence(); name=:emergence, on=One(scale=:Plant)),
        ModelSpec(Expansion(0.5); name=:expansion, on=Many(scale=:Leaf),
            inputs=(plant_day=One(Ancestor(scale=:Plant); scale=:Plant,
                application=:emergence, var=:plant_day),),
            calls=(observe=One(Self(); application=:observation),)),
        ModelSpec(ObserveWidth(); name=:observation, on=Many(scale=:Leaf),
            inputs=(width_mm=One(Self(); var=:width_mm, from_status=true),)),
    ))
end

const simulation = Compilation.prepare(make_model(); growth=true, outputs=:all)

function (@main)(args)
    length(args) == 2 || throw(ArgumentError("usage: leaf-growth EMERGENCE_DAY INITIAL_WIDTH_MM"))
    day, width = parse(Int, args[1]), parse(Float64, args[2])
    1 <= day <= typemax(Int) - 2 && isfinite(width) && width > 0 ||
        throw(ArgumentError("Supply a positive day and a finite positive width in mm."))
    bud = model_status(simulation, 1).bud::Bud
    bud.emergence_day = day
    bud.initial_width_mm = width
    continue!(simulation; steps=day + 2)
    leaf = ObjectId(2)
    measured = outputs(simulation)[(:observation, leaf, :observed_mm)]
    expanded = outputs(simulation)[(:expansion, leaf, :width_mm)]
    for (index, (time, observed)) in enumerate(measured)
        println(Core.stdout, time, ',', last(expanded[index]), ',', observed)
    end
    return 0
end

end
