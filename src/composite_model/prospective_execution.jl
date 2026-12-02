# Host-side projection for an application with no individual target yet. The
# canonical constructors still build the first target from its real cells.
function _prospective_batch_error(application, reason)
    throw(ArgumentError("Cannot project the future execution batch for application `$(application.id)`: $reason."))
end

_prospective_ids(ids::ObjectId) = (ids,)
_prospective_ids(ids) = ids

function _prospective_effective_ids(application, M, I)
    ids = _prospective_ids(application.target_matcher.id)
    if !isnothing(ids)
        return [id for id in ids if typeof(id) === I && typeof(_application_model(application, id)) === M]
    end
    typeof(_application_default_model(application)) === M && return nothing
    variants = _application_model_overrides(application)
    return [id for (id, model) in variants if typeof(id) === I && typeof(model) === M]
end

# Overrides name stable object IDs. For a finite ID selection, only the variant
# on that ID contributes. Otherwise collect the default and override slots of
# this ID class; scope and topology still determine applicability at runtime.
function _prospective_status_variant_slots(owner, application, M, I, ids)
    owner_ids = _prospective_ids(owner.target_matcher.id)
    if !isnothing(owner_ids)
        ids = isnothing(ids) ? owner_ids : filter(in(owner_ids), ids)
    end
    slots = if !isnothing(ids)
        unique(_prepared_status_variant_slot(owner, id) for id in ids if typeof(id) === I)
    elseif isnothing(owner.object_slots)
        [1]
    else
        unique([1; Int[slot for (id, slot) in owner.object_slots if typeof(id) === I]])
    end
    if owner.slot == application.slot
        variants = _application_model_overrides(application)
        isnothing(variants) || filter!(slot -> typeof(variants.entries[slot].model) === M, slots)
    end
    return slots
end

# The fixed registry namespace spans all scales. Restrict its permissions to
# the requested scale before rejecting a field shared by unrelated organs.
# Keep every applicable route, raw class and override in the bound. A single
# remaining class proves a view slot without combining independent choices.
function _prospective_scale_references!(classes, recipe, name, application, M, I, ids)
    add!(entries, field=name) = foreach(entry -> first(entry) === field &&
        push!(classes, last(entry)), entries)
    for (owner, permission) in recipe.applications
        slots = _prospective_status_variant_slots(owner, application, M, I, ids)
        isempty(slots) && continue
        add!(permission.aliases)
        for slot in slots
            add!(permission.variants[slot].canonical)
        end
    end
    for (_, permission, source) in recipe.sources
        source.source_var === name || continue
        for variant in permission.variants
            add!(variant.source_inputs, source.input)
        end
    end
    for (_, permission, destination) in recipe.destinations
        name in destination.variable_names || continue
        for variant in permission.variants
            add!(variant.outputs)
        end
    end
    isnothing(recipe.declared_fields) || add!(recipe.declared_fields)
    for family in recipe.raw_families
        index = findfirst(isequal(name), family.names)
        isnothing(index) || push!(classes, family.reference_types[index])
    end
    return classes
end

function _prospective_manifest_references(application, manifest, name, M, I, ids)
    Canonical = manifest.status_type
    index = findfirst(isequal(name), _status_schema_names(Canonical))
    isnothing(index) && _prospective_batch_error(application, "port `$name` has no prepared status field")
    R = fieldtype(_status_schema_references(Canonical), index)
    isconcretetype(R) && R <: Ref && return (R,)
    scale = application.target_matcher.scale
    classes = Set{DataType}()
    if isnothing(scale)
        # An unrestricted selector also covers previously unseen scales. Their
        # fallback has all authored permissions, while named recipes carry
        # scale-specific declarations for initial data.
        _prospective_scale_references!(classes, manifest.all_routes, name, application, M, I, ids)
        for recipe in values(manifest.birth_recipes)
            _prospective_scale_references!(classes, recipe, name, application, M, I, ids)
        end
    else
        for label in (scale isa Tuple ? scale : (scale,))
            _prospective_scale_references!(classes, manifest.birth_recipes[label], name, application, M, I, ids)
        end
    end
    return Tuple(classes)
end

function _prospective_manifest_reference(application, manifest, name, M, I, ids)
    classes = _prospective_manifest_references(application, manifest, name, M, I, ids)
    length(classes) == 1 && return only(classes)
    _prospective_batch_error(application, "port `$name` admits $classes without an exact joint reference family")
end

_prospective_stream_type(retention, application_id, variable, T) =
    _model_dependency_only_output(retention, application_id, variable) ?
    TemporalDependencyBuffer{T} : Vector{Tuple{Float64,T}}

function _prospective_output_types(simulation, application, publication, references)
    types = DataType[]
    for name in publication.variables
        name in _model_output_names(application) || continue
        R = references[name]
        T = eltype(R)
        isconcretetype(T) || _prospective_batch_error(application,
            "retained output `$name` has open sample type $T")
        stream = _prospective_stream_type(simulation.output_retention, application.id, name, T)
        push!(types, RuntimeOutputStream{name,stream,R})
    end
    return Tuple{types...}
end

function _prospective_environment_types(simulation, application, I)
    plan = simulation.environment_bindings.application_plans_by_id[application.id]
    Context = EnvironmentContext{I}
    # A user can specialize the binding hook even on the global backend. Only
    # the standard hook proves a Nothing handle without evaluating it.
    signature = Tuple{typeof(plan.backend),Object,Context,typeof(_environment_config_payload(plan.config))}
    which(bind_environment, signature) === which(bind_environment, Tuple{Any,Object,Any,Any}) ||
        _prospective_batch_error(application, "environment backend $(typeof(plan.backend)) has a custom binding handle")
    Binding = CompiledEnvironmentBinding{typeof(plan),Nothing,Context}
    Provider = if !(plan.backend isa GlobalConstant)
        UnspecifiedModelEnvironment
    elseif plan.uses_raw_global_source
        RawGlobalModelEnvironment{typeof(plan.prepared_source)}
    else
        CachedGlobalModelEnvironment{Binding}
    end
    return Binding, Provider
end

function _prospective_model_id_pairs(application, domain)
    pairs = Tuple{DataType,DataType}[]
    ids = application.target_matcher.id
    if !isnothing(ids)
        for id in (ids isa Tuple ? ids : (ids,))
            id isa domain || continue
            push!(pairs, (typeof(_application_model(application, id)), typeof(id)))
        end
    else
        overrides = _application_model_overrides(application)
        for I in Base.uniontypes(domain)
            isconcretetype(I) && I <: ObjectId || _prospective_batch_error(application,
                "the registry admits an open object ID type $I")
            push!(pairs, (typeof(_application_default_model(application)), I))
            isnothing(overrides) && continue
            for (id, slot) in overrides.object_slots
                id isa I || continue
                push!(pairs, (typeof(overrides.entries[slot].model), I))
            end
        end
    end
    isempty(pairs) && _prospective_batch_error(application, "the selector admits no ID from $domain")
    return unique!(pairs)
end

# Other applicable applications may bind the same canonical field. An
# explicit alias fixes its reference only if those routes agree as well.
function _prospective_live_reference!(references, simulation, application, plan, R)
    Canonical = _prepared_status_manifest(simulation.model).status_type
    index = findfirst(isequal(plan.input), _status_schema_names(Canonical))
    if !isnothing(index) && fieldtype(_status_schema_references(Canonical), index) === R
        references[plan.input] = R
        return
    end
    for other in simulation.compiled.scenario_plan.input_plans
        other.slot == plan.slot && continue
        other.input === plan.input || continue
        other.breaks_same_step_cycle && continue
        owner = simulation.compiled.applications_by_id[other.application_id]
        _selector_labels_may_overlap(applies_to(application.spec), applies_to(owner.spec)) || continue
        witness = _prepared_status_input_reference(other)
        witness <: R || _prospective_batch_error(application,
            "other application `$(owner.id)` may bind `$(plan.input)` to $witness instead of $R")
    end
    references[plan.input] = R
end

function _prospective_lagged_source(simulation, application, plan, T)
    sources = plan.potential_source_application_ids
    isempty(sources) && return Nothing
    by_id = simulation.compiled.applications_by_id
    mandatory = !isnothing(plan.application) || !isnothing(plan.process)
    if plan.matcher.scope isa Self
        # The source of a Self input shares all of the consumer's labels.
        # A local producer on exactly its target selector always applies there.
        sources = filter(sources) do id
            owner = by_id[id]
            plan.source_var in _model_distributed_output_names(owner) ||
                _selector_labels_may_overlap(applies_to(owner.spec), applies_to(application.spec))
        end
        isempty(sources) && return Nothing
        mandatory |= any(sources) do id
            owner = by_id[id]
            plan.source_var in _model_canonical_output_names(owner) &&
                owner.target_matcher == application.target_matcher
        end
    end
    mandatory || _prospective_batch_error(application,
        "lagged input `$(plan.input)` can read either raw status or a producer")
    retention = simulation.output_retention
    streams = unique(retention.retain_all || (id,plan.source_var) in retention.requested_outputs ?
        Vector{Tuple{Float64,T}} : TemporalDependencyBuffer{T} for id in sources)
    length(streams) == 1 || _prospective_batch_error(application,
        "lagged input `$(plan.input)` admits producers with different stream storage")
    return only(streams)
end

function _prospective_input_parts!(references, temporals, runtime_inputs, bound_names, bound_types,
    simulation, application, plan, I)
    selected = filter(B -> fieldtype(B, :consumer_id) === I, _prospective_plan_input_families(simulation, plan))
    isempty(selected) && _prospective_batch_error(application, "input `$(plan.input)` has no binding family for $I")
    sources = plan.potential_source_application_ids
    _has_stream_only_input_source(sources, plan.source_var, simulation.compiled.applications_by_id) &&
        _prospective_batch_error(application, "input `$(plan.input)` can read a stream-only producer")
    if all(B -> fieldtype(B, :policy) <: HoldLast, selected) && isnothing(plan.window)
        if plan.selector isa Many
            length(selected) == 1 || _prospective_batch_error(application,
                "Many input `$(plan.input)` admits different source ID or carrier types")
            B = only(selected)
            Carrier = fieldtype(B, :carrier)
            IDs = fieldtype(B, :source_ids)
            _prospective_live_reference!(references, simulation, application, plan, Base.RefValue{Carrier})
            push!(bound_names, plan.input)
            push!(bound_types, BoundMany{eltype(Carrier),BoundManyObjectIds{eltype(IDs),IDs},Carrier})
        elseif plan.selector isa One && plan.origin !== :inferred_same_object
            R = get(references, plan.input, nothing)
            if isnothing(R) && length(selected) == 1
                R = fieldtype(only(selected), :carrier)
            end
            R isa Type && R <: Ref && _prospective_live_reference!(references, simulation, application, plan, R)
        end
        return
    end
    plan.selector isa One && plan.origin !== :inferred_same_object && isnothing(plan.window) &&
        length(selected) == 1 && fieldtype(only(selected), :policy) <: PreviousTimeStep ||
        _prospective_batch_error(application, "input `$(plan.input)` needs an exact scalar PreviousTimeStep binding")
    B = only(selected)
    R = fieldtype(B, :carrier)
    isconcretetype(R) && R <: Base.RefValue || _prospective_batch_error(application,
        "lagged input `$(plan.input)` has an open source reference $R")
    T = eltype(R)
    T === Nothing && _prospective_batch_error(application,
        "lagged input `$(plan.input)` reads nothing and needs the consumer's initial value")
    (isbitstype(T) || T === Symbol) || _prospective_batch_error(application,
        "lagged input `$(plan.input)` has no exact private snapshot type for $T")
    plan.input in _model_output_names(application) &&
        _prospective_batch_error(application, "lagged input `$(plan.input)` overlaps a local output")
    TI = CompiledTemporalInput{B,Vector{Union{Nothing,Symbol}},T,Base.RefValue{T}}
    SourceStream = _prospective_lagged_source(simulation, application, plan, T)
    references[plan.input] = Base.RefValue{T}
    push!(temporals, TI)
    push!(runtime_inputs, RuntimeTemporalInput{TI,SourceStream})
end

function _prospective_batch_type(simulation, application, M, I, plans, calls, scalar_reference=nothing)
    manifest = _prepared_status_manifest(simulation.model)
    Canonical = manifest.status_type
    ports = _application_ports(application)
    names = _status_view_hot_names(ports.inputs, ports.outputs)
    references = Dict{Symbol,DataType}()
    isnothing(scalar_reference) || (references[first(scalar_reference)] = last(scalar_reference))
    temporals, runtime_inputs = DataType[], DataType[]
    bound_names, bound_types = Symbol[], DataType[]
    for plan in plans
        _prospective_input_parts!(references, temporals, runtime_inputs, bound_names, bound_types,
            simulation, application, plan, I)
    end
    ids = _prospective_effective_ids(application, M, I)
    for name in names
        haskey(references, name) && continue
        references[name] = _prospective_manifest_reference(application, manifest, name, M, I, ids)
    end
    Hot = _projected_status_type(Canonical, names, Tuple{(references[name] for name in names)...})
    Empty = typeof(NamedTuple())
    Bound = NamedTuple{Tuple(bound_names),Tuple{bound_types...}}
    Bindings, Calls = _prospective_target_call_types(simulation, application, I, calls)
    View = CompiledModelStatusView{Hot,Canonical,Tuple{temporals...},Empty,Bound}
    Context = RunContext{typeof(simulation.compiled),typeof(application),Calls,Bound,Empty,
        typeof(simulation.temporal_streams),typeof(simulation.output_retention),typeof(simulation.constants),
        NoEnvironmentOverride,I,typeof(simulation.environment_bindings)}
    Binding, Provider = _prospective_environment_types(simulation, application, I)
    publication = _compiled_output_publication(simulation.output_retention, application)
    outputs = _prospective_output_types(simulation, application, publication, references)
    Target = CompiledExecutionTarget{M,View,Tuple{runtime_inputs...},Bound,Empty,outputs,Bindings,Binding,Context,I}
    Store = typeof(simulation.temporal_streams.cohorts)
    Rows = ExecutionCohortRows{Target,I,_execution_store_owner_type(Store),Store}
    return CompiledExecutionBatch{typeof(application),Rows,Provider,typeof(publication)}
end

function _prospective_execution_batch_types(simulation, application, calls=NamedTuple(), requested_pairs=nothing)
    pairs = _prospective_model_id_pairs(application, keytype(simulation.model.registry.objects))
    if isnothing(requested_pairs)
        isempty(application.target_ids) || _prospective_batch_error(application,
            "select the missing model/ID pairs when the application already has targets")
    else
        all(in(pairs), requested_pairs) || _prospective_batch_error(application,
            "a requested model/ID pair does not match the application")
        pairs = requested_pairs
    end
    isempty(_model_distributed_output_names(application)) || _prospective_batch_error(application,
        "distributed outputs require destination reference and identity families")
    any(name -> _has_stream_only_output(application, name), _model_output_names(application)) &&
        _prospective_batch_error(application, "a stream-only local output needs a private reference family")
    compiled = simulation.compiled
    plans = _application_plans(compiled.scenario_plan.input_plans_by_application, application.id)
    if application.id in compiled.scenario_plan.manual_application_ids
        plans = filter(plan -> plan.origin !== :inferred_same_object, plans)
    end
    batches = DataType[]
    for (M, I) in pairs
        change = _prospective_scalar_reference_change(simulation, application, M, I, plans, ())
        if isnothing(change)
            push!(batches, _prospective_batch_type(simulation, application, M, I, plans, calls))
        else
            append!(batches, _prospective_scalar_reference_batches(simulation, application, M, I, plans, calls, change))
        end
    end
    return unique!(batches)
end

# A live scalar input can install a different reference for the same model
# and ID types. Project one changing slot, or require actual joint views.
function _prospective_scalar_reference_change(simulation, application, M, I, plans, views)
    compiled = simulation.compiled
    changes = Pair{Symbol,Set{DataType}}[]
    for plan in plans
        optional = plan.selector isa OptionalOne
        if optional
            isempty(views) && continue
        elseif !(plan.selector isa One && plan.origin !== :inferred_same_object &&
                 fieldcount(plan.reference_types) > 1)
            continue
        end
        bindings = filter(B -> fieldtype(B, :consumer_id) === I, _prospective_plan_input_families(simulation, plan))
        present = filter(B -> fieldtype(B, :carrier) !== Nothing, bindings)
        isempty(present) && continue
        if !isnothing(plan.window) || any(B -> !(fieldtype(B, :policy) <: HoldLast), present) ||
                _has_stream_only_input_source(plan.potential_source_application_ids, plan.source_var,
                    compiled.applications_by_id)
            optional && _prospective_batch_error(application,
                "OptionalOne input `$(plan.input)` has distinct local and temporal view shapes")
            continue
        end
        sources = Set{DataType}(fieldtype(B, :carrier) for B in present)
        observed = Set{DataType}(fieldtype(_prospective_hot_fields(V), plan.input) for V in views)
        candidates = if optional
            possible = union(observed, sources)
            manifest = _prepared_status_manifest(simulation.model)
            ids = _prospective_effective_ids(application, M, I)
            allowed = _prospective_manifest_references(application, manifest, plan.input, M, I, ids)
            all(in(possible), allowed) || _prospective_batch_error(application,
                "OptionalOne input `$(plan.input)` also admits an unwitnessed local reference in $allowed")
            possible
        else
            all(in(sources), observed) || _prospective_batch_error(application,
                "One input `$(plan.input)` has an observed reference outside its declared source family")
            sources
        end
        length(candidates) > 1 && push!(changes, plan.input => candidates)
    end
    isempty(changes) && return nothing
    _prospective_joint_scalar_views_cover(views, changes) && return nothing
    if length(changes) > 1
        names = join(("`$name`" for (name, _) in changes), ", ")
        _prospective_batch_error(application,
            "scalar inputs $names can change their reference classes without a joint view witness")
    end
    change = only(changes)
    first(change) in _model_output_names(application) && _prospective_batch_error(application,
        "scalar input `$(first(change))` also owns an output whose reference can change")
    return change
end

function _prospective_joint_scalar_views_cover(views, changes)
    count = length(Set(Tuple(fieldtype(_prospective_hot_fields(V), name) for (name, _) in changes) for V in views))
    for (_, classes) in changes
        count, remainder = divrem(count, length(classes))
        iszero(remainder) || return false
    end
    return count == 1
end

function _prospective_scalar_reference_batches(simulation, application, M, I, plans, calls, change)
    name, classes = change
    isempty(_model_distributed_output_names(application)) &&
        !any(n -> _has_stream_only_output(application, n), _model_output_names(application)) ||
        _prospective_batch_error(application, "scalar input `$name` requires a joint private or distributed output family")
    return [_prospective_batch_type(simulation, application, M, I, plans, calls, name => R) for R in classes]
end

function _prospective_scalar_batches(simulation, application, batches, calls)
    compiled = simulation.compiled
    plans = _application_plans(compiled.scenario_plan.input_plans_by_application, application.id)
    if application.id in compiled.scenario_plan.manual_application_ids
        plans = filter(plan -> plan.origin !== :inferred_same_object, plans)
    end
    any(plan -> plan.selector isa OptionalOne ||
        (plan.selector isa One && plan.origin !== :inferred_same_object && fieldcount(plan.reference_types) > 1), plans) || return batches
    result = Set{DataType}(batches)
    targets = unique(eltype(fieldtype(B, :targets)) for B in batches)
    for (M, I) in _prospective_model_id_pairs(application, keytype(simulation.model.registry.objects))
        views = unique(fieldtype(T, :status_view) for T in targets
            if fieldtype(T, :model) === M && fieldtype(T, :object_id) === I)
        isempty(views) && continue
        change = _prospective_scalar_reference_change(simulation, application, M, I, plans, views)
        isnothing(change) && continue
        projected = _prospective_scalar_reference_batches(simulation, application, M, I, plans, calls, change)
        complete = Set(fieldtype(eltype(fieldtype(B, :targets)), :status_view) for B in projected)
        all(in(complete), views) || _prospective_batch_error(application,
            "scalar input `$(first(change))` does not explain the complete observed status views")
        union!(result, projected)
    end
    return result
end

_prospective_hot_fields(V) = fieldtype(fieldtype(fieldtype(V, :status), :vars), :hot)
