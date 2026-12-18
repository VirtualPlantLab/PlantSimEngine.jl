# Project the same plan, identity vector, policy and reference carrier as
# _materialize_input_route. No source value or trial consumer is constructed.
function _prospective_plan_input_families(simulation, plan)
    objects = simulation.model.registry.objects
    I = keytype(objects)
    objects.catalog isa ClosedObjectFamilyCatalog ||
        throw(ArgumentError("Input `$(plan.input)` on `$(plan.application_id)` requires a finite consumer ID family."))
    applications = simulation.compiled.applications_by_id
    application = applications[plan.application_id]
    if plan.origin === :inferred_same_object && application.id in simulation.compiled.scenario_plan.manual_application_ids
        return DataType[]
    end
    consumer_types = unique(last(pair) for pair in _prospective_model_id_pairs(application, I))
    selector = plan.selector
    references = fieldtypes(plan.reference_types)
    carriers = if selector isa Many
        (_many_input_carrier_type(plan.reference_types),)
    else
        Tuple(R for R in references if R !== Union{})
    end
    all(R -> R <: Ref && isconcretetype(R), references) ||
        isempty(carriers) || throw(ArgumentError(
            "Input `$(plan.input)` on `$(plan.application_id)` lacks exact source references."))
    routes = Set{Tuple{DataType,DataType}}()
    add_policy!(ids, choices) = begin
        policy = _model_selector_policy(selector, applications, ids, plan.source_var)
        for C in choices
            push!(routes, (typeof(policy), C))
        end
    end
    filtered = !isnothing(plan.application) || !isnothing(plan.process)
    if _input_route_from_status(plan.route)
        add_policy!((), carriers)
    else
        # A scalar Ref family belongs to its producer. If both axes vary,
        # do not manufacture pairings from their independent unions.
        if length(carriers) > 1 && !_selector_has_policy(selector)
            policies = unique(typeof(_model_selector_policy(selector, applications, (id,), plan.source_var))
                for id in plan.potential_source_application_ids)
            length(policies) <= 1 || throw(ArgumentError(
                "Input `$(plan.input)` on `$(application.id)` has competing source reference/policy pairs. Select a producer or declare its policy."))
        end
        for id in plan.potential_source_application_ids
            add_policy!((id,), carriers)
        end
        # An unfiltered selection can read canonical status without a writer.
        if !filtered && plan.origin !== :inferred_same_object
            add_policy!((), carriers)
        end
    end
    if selector isa OptionalOne
        add_policy!((), (Nothing,))
    elseif selector isa Many && filtered
        # The resolver retains all eligible producers for an empty named Many.
        candidates = _potential_input_source_applications(applications, plan.source_var,
            plan.process, plan.application)
        isempty(candidates) || add_policy!(candidates, carriers)
    end
    isempty(routes) && throw(ArgumentError(
        "No concrete source/policy for input `$(plan.input)` on `$(plan.application_id)` (slot $(plan.slot))."))
    return DataType[CompiledModelInputBinding{typeof(plan),P,C,T,Vector{I}}
        for T in consumer_types for (P, C) in routes]
end

function _prospective_input_families(simulation::Simulation)
    pairs = Tuple{Int,DataType}[]
    for binding in simulation.compiled.input_bindings
        if binding.carrier_hint === :temporal_stream && binding.selector isa Many &&
                isempty(binding.source_ids) && !(binding.carrier isa RefVector)
            throw(ArgumentError("Empty temporal Many input `$(binding.input)` on application " *
                "`$(binding.application_id)` requires a single concrete source element type."))
        end
        push!(pairs, (binding.slot, typeof(binding)))
    end
    for plan in simulation.compiled.scenario_plan.input_plans
        for B in _prospective_plan_input_families(simulation, plan)
            push!(pairs, (plan.slot, B))
        end
    end
    return unique!(pairs)
end
