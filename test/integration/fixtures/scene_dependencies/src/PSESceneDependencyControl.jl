module PSESceneDependencyControl

import PlantSimEngine as PSE
include("NestedCallControl.jl")
include("ProspectiveGrowth.jl")

function prepare_growth()
    simulation = PSE.Compilation.prepare(ProspectiveGrowth.make_growth().model; growth=true)
    # Resolve the controller once during preparation, before the executable entry point.
    controller = simulation.compiled.applications_by_id[:controller].spec.model::ProspectiveGrowth.GrowthController
    return (; simulation, controller)
end

const GROWTH = prepare_growth()

const SCENE = PSE._with_object_id_domain(PSE.CompositeModel(
    PSE.Object(:scene; scale=:Scene, kind=:scene),
    PSE.Object(:crown_1; scale=:Crown, kind=:crown, species=:merisier, parent=:scene),
    PSE.Object(:crown_2; scale=:Crown, kind=:crown, species=:merisier, parent=:scene),
    PSE.Object(1; scale=:Plant, species=:merisier, parent=:scene),
    PSE.Object((1, :Leaf, 1); scale=:Leaf, species=:merisier, parent=1),
))
const CROWNS = PSE.Many(PSE.SceneScope(); scale=:Crown, kind=:crown,
    id=(:crown_1, :crown_2), process=:crown_process)
const MATCHER = PSE._compile_selector_matcher(SCENE, CROWNS)
const RELATIVE = PSE.Many()
const RELATIVE_MATCHER = PSE._compile_selector_matcher(SCENE, RELATIVE)

Base.@noinline function both_crowns(model, selector, matcher, context)
    ids = PSE._dependency_object_ids(model, selector, matcher, context)
    return length(ids) == 2 && ids[1] == PSE.ObjectId(:crown_1) && ids[2] == PSE.ObjectId(:crown_2)
end

function growth_main(args, growth)
    birth_day, seed = if length(args) == 1
        (2, 3.5)
    elseif length(args) == 3
        (tryparse(Int, args[2]), tryparse(Float64, args[3]))
    else
        return Cint(5)
    end
    birth_day isa Int && birth_day > 0 && seed isa Float64 && isfinite(seed) || return Cint(5)
    return ProspectiveGrowth.check!(growth.simulation, growth.controller, birth_day, seed) ? Cint(0) : Cint(4)
end

function (@main)(args)
    if length(args) == 1 && only(args) == "mixed"
        ids = PSE.resolve_object_ids(SCENE, PSE.Many(species=:merisier))
        ordered = length(ids) == 4 && ids[1] === PSE.ObjectId(1) &&
            ids[2] === PSE.ObjectId(:crown_1) && ids[3] === PSE.ObjectId(:crown_2) &&
            ids[4] === PSE.ObjectId((1, :Leaf, 1))
        return ordered ? Cint(0) : Cint(6)
    end
    if !isempty(args) && first(args) == "growth"
        return growth_main(args, GROWTH)
    end
    if length(args) == 1 && only(args) == "nested"
        return NestedCallControl.check(NestedCallControl.TARGETS) ? Cint(0) : Cint(3)
    end
    context = isempty(args) ? PSE.ObjectId(:scene) : PSE.ObjectId(:crown_1)
    both_crowns(SCENE, CROWNS, MATCHER, context) || return Cint(1)
    ids = PSE._dependency_object_ids(SCENE, RELATIVE, RELATIVE_MATCHER, context)
    return length(ids) == 1 && ids[1] === context ? Cint(0) : Cint(2)
end

end
