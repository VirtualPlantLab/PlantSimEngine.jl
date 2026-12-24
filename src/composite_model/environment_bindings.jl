function _environment_config_payload(config)
    config isa EnvironmentConfig && return config.config
    return config
end

function _environment_backend_from_config(model::CompositeModel, config)
    payload = _environment_config_payload(config)
    isnothing(payload) && return environment_backend(_execution_environment(model))
    payload isa NamedTuple && haskey(payload, :backend) && return environment_backend(payload.backend)
    payload isa AbstractEnvironmentBackend && return payload
    return environment_backend(_execution_environment(model))
end

function _object_environment_context(application_id::Symbol, application_process::Symbol,
    object::Object, object_id::ObjectId,
)
    scale = isnothing(object.scale) ? :Default : object.scale
    return EnvironmentContext(application_id, object_id, scale, application_process)
end

"""
    bind_environment(backend, object, context, config=nothing)

Compile and return an opaque backend-specific handle for one model target.
`context` contains immutable application/object metadata and `config` is the
payload declared with `Environment(...)`. Spatial backends should resolve the
object's geometry here and store the resulting cell, voxel, layer, provider, or
commit sink in a concrete handle. Runtime sampling and commits receive that
handle directly.
"""
bind_environment(backend, object::Object, context, config=nothing) = nothing

function _environment_binding_object(model::CompositeModel, object::Object)
    if !isnothing(geometry(object))
        object_id = _index_object_id(model.registry.objects, object.id)
        return object, object_id, :self
    end
    ancestor_id = object.parent
    while !isnothing(ancestor_id)
        ancestor_id = _index_object_id(model.registry.objects, ancestor_id)
        ancestor = _model_object(model, ancestor_id)
        if !isnothing(geometry(ancestor))
            proxy = Object(
                object.id;
                scale=object.scale,
                kind=object.kind,
                species=object.species,
                name=object.name,
                parent=object.parent,
                children=object.children,
                geometry=geometry(ancestor),
                status=object.status,
                applications=object.applications,
            )
            return proxy, ancestor_id, :ancestor
        end
        ancestor_id = ancestor.parent
    end
    return object, nothing, :global
end

function _model_environment_entity(object::Object)
    return (
        id=object.id.value,
        object=object,
        scale=object.scale,
        kind=object.kind,
        species=object.species,
        name=object.name,
        parent=isnothing(object.parent) ? nothing : object.parent.value,
        geometry=geometry(object),
        position=position(object),
        bounds=bounds(object),
    )
end

function _model_environment_entities(model::CompositeModel, object_ids=nothing)
    objects = if isnothing(object_ids)
        model_objects(model)
    else
        (
            _model_object(model, object_id)
            for object_id in object_ids
            if haskey(model.registry.objects, object_id)
        )
    end
    # Backend index metadata may mix identity and geometry value types.
    entities = NamedTuple[]
    for object in objects
        push!(entities, _model_environment_entity(object))
    end
    return entities
end

function _model_environment_backends(model::CompositeModel,
    applications::CompiledMetadataTable{T},
) where {T}
    slots = Int[]
    seen = Set{UInt}()
    # Preserve actual discovery values, independently of the later plan pass.
    # The entry count is already encoded in the fixed application metadata.
    backends = ntuple(Val(fieldcount(T))) do slot
        _with_metadata_entry(applications, slot) do application
            backend = _environment_backend_from_config(model, environment_config(application.spec))
            if !isnothing(backend)
                id = objectid(backend)
                if !(id in seen)
                    push!(seen, id)
                    push!(slots, slot)
                end
            end
            return backend
        end
    end
    return CompiledMetadataTable(NamedTuple{fieldnames(T)}(backends)), slots
end

function _update_model_environment_indices!(
    with_backend,
    model::CompositeModel,
    entries,
    dirty_object_ids,
)
    filter!(entries) do entry
        with_backend(entry) do backend
            !(backend isa GlobalConstant)
        end
    end
    isempty(entries) && return nothing
    entities = _model_environment_entities(model, dirty_object_ids)
    removed_object_ids = isnothing(dirty_object_ids) ?
                         ObjectId[] :
                         ObjectId[
        object_id for object_id in dirty_object_ids
        if !haskey(model.registry.objects, object_id)
    ]
    for entry in entries
        with_backend(entry) do backend
            update_index!(backend, entities, removed_object_ids)
        end
    end
    return nothing
end

function _update_model_environment_indices!(model::CompositeModel, backends, dirty_object_ids=nothing)
    return _update_model_environment_indices!(model, backends, dirty_object_ids) do consume, backend
        consume(backend)
    end
end

function _update_model_environment_indices!(
    model::CompositeModel,
    compiled::CompiledCompositeModel,
    dirty_object_ids=nothing,
)
    backends, slots = _model_environment_backends(model, compiled.applications_by_id)
    return _update_model_environment_indices!(model, slots, dirty_object_ids) do consume, slot
        _with_metadata_entry(consume, backends, slot)
    end
end

function _update_model_environment_indices_for_objects!(
    model::CompositeModel,
    compiled::CompiledCompositeModel,
    cached::CompiledEnvironmentBindings,
    dirty_object_ids,
)
    application_ids = Set{Symbol}()
    for dirty_id in dirty_object_ids
        object_id = _index_object_id(cached.targets_by_object, dirty_id)
        slots = _application_membership_slots(compiled, object_id)
        union!(application_ids, _application_membership_names(slots))
        for target in get(cached.targets_by_object, object_id, ())
            push!(application_ids, target[1])
        end
    end
    plans = CompiledEnvironmentApplicationPlan[]
    seen = Set{UInt}()
    for application_id in application_ids
        plan = cached.application_plans_by_id[application_id]
        Base.@inline _with_environment_plan(cached.environment_schema, plan) do admitted_plan
            backend = admitted_plan.backend
            isnothing(backend) && return nothing
            id = objectid(backend)
            id in seen && return nothing
            push!(seen, id)
            push!(plans, admitted_plan)
        end
    end
    # Plans are immutable snapshots. Index callbacks may replace the owner's
    # dictionary entries, so consume these selected plans without rereading it.
    return _update_model_environment_indices!(model, plans, dirty_object_ids) do consume, plan
        Base.@inline _with_environment_plan(cached.environment_schema, plan) do admitted_plan
            consume(admitted_plan.backend)
        end
    end
end

function _environment_variable_names(vars)
    return Tuple(Symbol(var) for var in keys(vars))
end

function _environment_source_variable_names(sampling_rules)
    return map(rule -> Symbol(last(rule)), Tuple(sampling_rules))
end

# Construct only after any closed-schema admission of these argument types.
@inline function _global_environment_sample_schema(
    ::Type{R}, ::Val{Kind}, window::W, transforms::T,
) where {R,Kind,W,T}
    return GlobalEnvironmentSampleSchema{R,Kind,W,T}(window, transforms)
end

# Select prepared metadata without constructing a schema or a plan. The caller
# admits its raw fields before invoking the shared schema/plan constructors.
function _prepare_environment_application_plan(
    backend, source, sampler, uses_raw::Bool, prepare_runtime::Bool, application,
    schema, config, required_inputs, produced_outputs, sampling_rules,
)
    if isnothing(sampler)
        if !uses_raw
            return Base.@inline _new_environment_application_plan(schema,
                application.id, backend, config, required_inputs, produced_outputs,
                sampling_rules, sampler, source, uses_raw, Any,
                Val(:projected), nothing, nothing)
        end
    else
        transforms = _environment_transforms_for_model(application.spec)
        window = _runtime_environment_window(environment_window(application.spec))
        if !(float(application.clock.dt) <= 1.0 && isnothing(transforms) &&
             (isnothing(window) || window isa PlantMeteo.RollingWindow))
            window = _environment_sampling_window(application.clock, application.spec)
            return Base.@inline _new_environment_application_plan(schema,
                application.id, backend, config, required_inputs, produced_outputs,
                sampling_rules, sampler, source, uses_raw, Any,
                Val(:window), window, transforms)
        end
    end
    if prepare_runtime && backend isa GlobalConstant
        return Base.@inline _new_environment_application_plan(schema,
            application.id, backend, config, required_inputs, produced_outputs,
            sampling_rules, sampler, source, uses_raw,
            _global_environment_raw_sample_type(source), Val(:raw), nothing, nothing)
    end
    return Base.@inline _new_environment_application_plan(schema,
        application.id, backend, config, required_inputs, produced_outputs,
        sampling_rules, sampler, source, uses_raw, Any, Val(:raw), nothing, nothing)
end

# Open preparation derives the rule family from current routing values. Frozen
# preparation reaches the same assembly with a previously admitted plan type.
_compiled_environment_sampling_rules(::Val{nothing}, rules::Tuple) =
    map(rule -> CompiledEnvironmentSamplingRule(first(rule), last(rule)), rules)

@generated function _compiled_environment_sampling_rules(::Val{P}, rules::Tuple) where {P}
    CR = fieldtype(P, :compiled_sampling_rules)
    return Expr(:tuple, [:( $(Rule)() ) for Rule in fieldtypes(CR)]...)
end

function _construct_environment_application_plan(
    schema, witness::Val{P}, application_id, backend, config, required_inputs,
    produced_outputs, sampling_rules, sampler, prepared_source, uses_raw,
    row_type::Type{R}, kind::Val{Kind}, window, transforms,
) where {P,R,Kind}
    source_inputs = _environment_source_variable_names(sampling_rules)
    compiled_rules = _compiled_environment_sampling_rules(witness, sampling_rules)
    sample_schema = _global_environment_sample_schema(row_type, kind, window, transforms)
    plan = CompiledEnvironmentApplicationPlan(application_id, backend, config,
        required_inputs, source_inputs, produced_outputs, sampling_rules,
        compiled_rules, sampler, prepared_source, uses_raw, sample_schema)
    if P === nothing
        return _with_environment_plan(identity, schema, plan)
    end
    typeof(plan) === P || throw(ArgumentError("Environment-plan fields changed after admission."))
    return plan::P
end

function _new_environment_application_plan(
    schema::Union{EnvironmentBindingSchema{Nothing,Nothing},EnvironmentBindingSchema{Vector{DataType},Vector{DataType}}},
    application_id, backend, config, required_inputs, produced_outputs,
    sampling_rules, sampler, prepared_source, uses_raw, row_type, kind, window, transforms,
)
    return _construct_environment_application_plan(schema, Val(nothing),
        application_id, backend, config, required_inputs, produced_outputs,
        sampling_rules, sampler, prepared_source, uses_raw, row_type, kind, window, transforms)
end

# Admit actual fields and routing before constructing any parameterized rule,
# sample schema or plan. A widened old record is not a new-constructor family.
@generated function _new_environment_application_plan(
    schema::EnvironmentBindingSchema{PT,BT}, application_id::Symbol,
    backend, config, required_inputs, produced_outputs, sampling_rules,
    sampler, prepared_source, uses_raw::Bool, row_type, kind, window, transforms,
) where {PT<:NamedTuple,BT<:NamedTuple}
    branches = Expr[]
    names = (:backend, :config, :required_inputs, :produced_outputs,
        :sampling_rules, :sampler, :prepared_source)
    for Witness in fieldtypes(PT)
        Witness <: Val || error("Environment-plan metadata must contain type witnesses only.")
        P = only(Witness.parameters)
        P isa DataType && isconcretetype(P) && P <: CompiledEnvironmentApplicationPlan ||
            error("Environment-plan metadata needs actual concrete normalized plan types.")
        fields = [fieldtype(P, name) for name in names]
        SI, CR, GS = (fieldtype(P, name) for name in
            (:source_inputs, :compiled_sampling_rules, :sample_schema))
        all(isconcretetype, (fields..., SI, CR, GS)) || continue
        CR <: Tuple && GS <: GlobalEnvironmentSampleSchema || continue
        N = fieldcount(CR)
        fieldtype(P, :required_inputs) === NTuple{N,Symbol} || continue
        SI === NTuple{N,Symbol} || continue
        Rules = fieldtype(P, :sampling_rules)
        Rules <: Tuple && fieldcount(Rules) == N || continue
        tags = fieldtypes(CR)
        all(T -> T <: CompiledEnvironmentSamplingRule &&
            length(T.parameters) == 2 && all(x -> x isa Symbol, T.parameters), tags) || continue
        R, Kind, W, T = GS.parameters
        all(isconcretetype, (W, T)) || continue
        checks = Expr[:($(name) isa $(Type)) for (name, Type) in zip(names, fields)]
        append!(checks, [:(row_type === $R), :(kind isa Val{$(QuoteNode(Kind))}),
            :(window isa $W), :(transforms isa $T)])
        for (index, Tag) in enumerate(tags)
            target, source = Tag.parameters
            push!(checks, :(getfield(sampling_rules::$Rules, $index) ==
                $(QuoteNode(target => source))))
        end
        values = [:( $(name)::$(Type) ) for (name, Type) in zip(names, fields)]
        condition = foldl((a,b) -> :($a && $b), checks)
        b, c, ri, po, rules, s, ps = values
        push!(branches, quote
            if $condition
                return _construct_environment_application_plan(schema, Val{$P}(),
                    application_id, $b, $c, $ri, $po, $rules, $s, $ps,
                    uses_raw, $R, Val{$(QuoteNode(Kind))}(), window::$W, transforms::$T)
            end
        end)
    end
    return quote
        $(branches...)
        throw(ArgumentError(string("The normalized environment plan for application `",
            application_id, "` is outside its prepared family schema. Prepare a new compilation schema for this configuration.")))
    end
end

function _compile_environment_application_plans(
    model::CompositeModel,
    applications,
    applications_by_id;
    previous_plans_by_id=nothing,
    prepare_runtime::Bool=true,
    environment_schema=EnvironmentBindingSchema(),
)
    plans = CompiledEnvironmentApplicationPlan[]
    plans_by_id = Dict{Symbol,CompiledEnvironmentApplicationPlan}()
    plans_by_source = IdDict{Any,CompiledEnvironmentApplicationPlan}()
    if !isnothing(previous_plans_by_id)
        for plan in values(previous_plans_by_id)
            plan.backend isa GlobalConstant || continue
            source = environment_source(plan.backend)
            plans_by_source[source] = plan
        end
    end
    for candidate in applications
        _with_metadata_entry(applications_by_id, candidate.id) do application
            config = environment_config(application.spec)
            backend = _environment_backend_from_config(model, config)
            bindings, environment_sources = _environment_sampling_configuration(application.spec)
            required_inputs = _model_environment_input_names(application)
            sampling_rules = Tuple(_environment_sampling_rules(bindings, environment_sources, required_inputs))
            produced_outputs = _model_environment_output_names(application)
            uses_raw_global_source = backend isa GlobalConstant &&
                isempty(keys(bindings)) && isempty(keys(environment_sources))
            plan = if prepare_runtime && backend isa GlobalConstant
                source = environment_source(backend)
                cached_plan = get(plans_by_source, source, nothing)
                if isnothing(cached_plan)
                    sampler = _prepare_environment_sampler(source)
                    prepared_source = _prepare_global_environment(source)
                    prepared_plan = _prepare_environment_application_plan(
                        backend, prepared_source,
                        sampler, uses_raw_global_source && isnothing(sampler), prepare_runtime,
                        application, environment_schema, config, required_inputs,
                        produced_outputs, sampling_rules)
                    plans_by_source[source] = prepared_plan
                    prepared_plan
                else
                    Base.@inline _with_environment_plan(environment_schema, cached_plan) do admitted_plan
                        _prepare_environment_application_plan(
                            backend, admitted_plan.prepared_source,
                            admitted_plan.sampler, uses_raw_global_source && isnothing(admitted_plan.sampler),
                            prepare_runtime, application, environment_schema, config,
                            required_inputs, produced_outputs, sampling_rules)
                    end
                end
            else
                _prepare_environment_application_plan(
                    backend, nothing, nothing,
                    uses_raw_global_source, prepare_runtime, application,
                    environment_schema, config, required_inputs, produced_outputs, sampling_rules)
            end
            push!(plans, plan)
            haskey(plans_by_id, application.id) && error(
                "Environment application-plan compilation produced duplicate application id `$(application.id)`.",
            )
            plans_by_id[application.id] = plan
        end
    end
    return plans, plans_by_id
end

_environment_schema(::Nothing) = EnvironmentBindingSchema()
_environment_schema(owner::CompiledEnvironmentBindings) = owner.environment_schema
_collecting_environment_binding_schema() = EnvironmentBindingSchema(DataType[], DataType[])

_is_open_environment_schema(::EnvironmentBindingSchema{Nothing,Nothing}) = true
_is_open_environment_schema(::EnvironmentBindingSchema) = false
_is_collecting_environment_schema(::EnvironmentBindingSchema{Vector{DataType},Vector{DataType}}) = true
_is_collecting_environment_schema(::EnvironmentBindingSchema) = false

function _remember_environment_type!(types::Vector{DataType}, T::DataType)
    T in types || push!(types, T)
    return nothing
end

function _merge_environment_binding_schema!(
    destination::EnvironmentBindingSchema{Vector{DataType},Vector{DataType}},
    source::EnvironmentBindingSchema{Vector{DataType},Vector{DataType}},
)
    foreach(T -> _remember_environment_type!(destination.plans, T), source.plans)
    foreach(T -> _remember_environment_type!(destination.bindings, T), source.bindings)
    return destination
end

# Promoting an execution owner/type from collection would reintroduce the
# owner -> schema -> target/context -> owner cycle in a fresh prepared world.
function _environment_schema_contains_execution_type(T, seen=IdDict{Any,Nothing}())
    haskey(seen, T) && return false
    seen[T] = nothing
    if T isa Union
        return any(part -> _environment_schema_contains_execution_type(part, seen), Base.uniontypes(T))
    elseif T isa UnionAll
        return _environment_schema_contains_execution_type(Base.unwrap_unionall(T), seen)
    elseif T isa Tuple
        return any(part -> _environment_schema_contains_execution_type(part, seen), T)
    elseif !(T isa DataType)
        return false
    end
    for name in (:CompiledEnvironmentBindings, :CompiledExecutionTarget, :RunContext, :CallTargets, :Simulation)
        isdefined(@__MODULE__, name) || continue
        T <: getfield(@__MODULE__, name) && return true
    end
    return any(part -> _environment_schema_contains_execution_type(part, seen), T.parameters)
end

function _freeze_environment_binding_schema(
    collected::EnvironmentBindingSchema{Vector{DataType},Vector{DataType}},
)
    all(P -> isconcretetype(P) && P <: CompiledEnvironmentApplicationPlan, collected.plans) ||
        throw(ArgumentError("Environment-plan evidence needs real concrete normalized plan types."))
    all(B -> isconcretetype(B) && B <: CompiledEnvironmentBinding, collected.bindings) ||
        throw(ArgumentError("Environment-binding evidence needs real concrete binding types."))
    any(_environment_schema_contains_execution_type, vcat(collected.plans, collected.bindings)) &&
        throw(ArgumentError("Environment evidence embeds execution-owner/target/context types; a fresh closed owner is not proven for that handle family."))
    names(prefix, types) = ntuple(index -> Symbol(prefix, index), length(types))
    plans = NamedTuple{names(:environment_plan_, collected.plans)}(Tuple(Val(P) for P in collected.plans))
    bindings = NamedTuple{names(:environment_binding_, collected.bindings)}(Tuple(Val(B) for B in collected.bindings))
    return EnvironmentBindingSchema(plans, bindings)
end

_with_environment_plan(f, ::EnvironmentBindingSchema{Nothing,Nothing}, plan) = f(plan)
function _with_environment_plan(f,
    schema::EnvironmentBindingSchema{Vector{DataType},Vector{DataType}},
    plan::CompiledEnvironmentApplicationPlan,
)
    _remember_environment_type!(schema.plans, typeof(plan))
    return f(plan)
end

@generated function _with_environment_plan(f::F, schema::EnvironmentBindingSchema{PT,BT},
    plan::CompiledEnvironmentApplicationPlan,
) where {F,PT<:NamedTuple,BT<:NamedTuple}
    branches = Expr[]
    for Witness in fieldtypes(PT)
        Witness <: Val || error("Environment-plan metadata must contain type witnesses only.")
        P = only(Witness.parameters)
        P isa DataType && isconcretetype(P) && P <: CompiledEnvironmentApplicationPlan ||
            error("Environment-plan metadata needs actual concrete normalized plan types.")
        push!(branches, :(plan isa $P && return f(plan::$P)))
    end
    return quote
        $(branches...)
        throw(ArgumentError(string("The normalized environment plan for application `",
            getfield(plan, :application_id),
            "` is outside its prepared family schema. Prepare a new compilation schema for this configuration.")))
    end
end

_with_environment_binding(f, ::EnvironmentBindingSchema{Nothing,Nothing}, binding::CompiledEnvironmentBinding) = f(binding)
function _with_environment_binding(f,
    schema::EnvironmentBindingSchema{Vector{DataType},Vector{DataType}},
    binding::CompiledEnvironmentBinding,
)
    _with_environment_plan(identity, schema, getfield(binding, :plan)::CompiledEnvironmentApplicationPlan)
    _remember_environment_type!(schema.bindings, typeof(binding))
    return f(binding)
end

function _environment_binding_dispatch(EB)
    branches = Expr[]
    for Witness in fieldtypes(EB)
        Witness <: Val || error("Environment-binding metadata needs type witnesses only.")
        B = only(Witness.parameters)
        B isa DataType && isconcretetype(B) && B <: CompiledEnvironmentBinding ||
            error("Environment-binding metadata needs actual concrete binding types.")
        push!(branches, :(binding isa $B && return f(binding::$B)))
    end
    return quote
        $(branches...)
        throw(ArgumentError("The environment binding is outside its prepared family schema. Prepare complete present/call/future binding evidence."))
    end
end

@generated function _with_environment_binding(f::F, schema::EnvironmentBindingSchema{P,EB},
    binding::CompiledEnvironmentBinding,
) where {F,P<:NamedTuple,EB<:NamedTuple}
    return _environment_binding_dispatch(EB)
end

# Keep the dictionary read inside the finite dispatch. At this boundary a
# trimmed caller knows the index type, but cannot dispatch on its abstract value.
@generated function _with_indexed_environment_binding(f::F, schema::EnvironmentBindingSchema{P,EB},
    index, key,
) where {F,P<:NamedTuple,EB<:NamedTuple}
    return quote
        binding = get(index, key, nothing)
        isnothing(binding) && return f(nothing)
        $(_environment_binding_dispatch(EB))
    end
end

function _construct_environment_binding(schema, plan, object_id, handle, context,
    geometry_source_object_id, geometry_source,
)
    binding = CompiledEnvironmentBinding(plan, object_id, handle, context,
        geometry_source_object_id, geometry_source)
    return _with_environment_binding(identity, schema, binding)
end

function _new_environment_binding(
    schema::Union{EnvironmentBindingSchema{Nothing,Nothing},EnvironmentBindingSchema{Vector{DataType},Vector{DataType}}},
    plan, object_id, handle, context, geometry_source_object_id, geometry_source,
)
    return _construct_environment_binding(schema, plan, object_id, handle, context,
        geometry_source_object_id, geometry_source)
end

@generated function _new_environment_binding(schema::EnvironmentBindingSchema{P,EB},
    plan::CompiledEnvironmentApplicationPlan, object_id::ObjectId, handle, context,
    geometry_source_object_id::Union{Nothing,ObjectId}, geometry_source::Symbol,
) where {P<:NamedTuple,EB<:NamedTuple}
    branches = Expr[]
    for Witness in fieldtypes(EB)
        B = only(Witness.parameters)
        BP, H, C = (fieldtype(B, name) for name in (:plan, :handle, :context))
        # These describe the ordinary outer constructor's actual result. A
        # widened old H remains admissible, but does not predict a new H value.
        all(isconcretetype, (BP, H, C)) || continue
        push!(branches, quote
            if plan isa $BP && handle isa $H && context isa $C
                return _construct_environment_binding(schema, plan::$BP, object_id,
                    handle::$H, context::$C, geometry_source_object_id, geometry_source)
            end
        end)
    end
    return quote
        $(branches...)
        throw(ArgumentError("The real environment binding fields have no witnessed constructor family. An undeclared future handle family cannot be inferred."))
    end
end

_check_environment_schema_owner(::EnvironmentBindingSchema{Nothing,Nothing}, plans, bindings) = nothing
function _check_environment_schema_owner(schema::EnvironmentBindingSchema, plans, bindings)
    foreach(plan -> _with_environment_plan(identity, schema, plan), plans)
    foreach(binding -> _with_environment_binding(identity, schema, binding), bindings)
    return nothing
end

function _retype_environment_binding_owner(compiled, owner, schema)
    return _compiled_environment_bindings(owner.model, compiled,
        owner.application_plans, owner.application_plans_by_id,
        owner.bindings, owner.by_target, owner.sample_cache,
        owner.positions_by_target, owner.targets_by_object; environment_schema=schema)
end

function _compile_environment_bindings_for_applications(
    model::CompositeModel,
    applications,
    plans_by_id;
    environment_schema=EnvironmentBindingSchema(),
)
    bindings = CompiledEnvironmentBinding[]
    for application in applications
        application_id = application.id
        application_process = application.process
        target_ids = application.target_ids
        Base.@inline _with_environment_plan(environment_schema, plans_by_id[application_id]) do plan
            for object_id in target_ids
                object = _model_object(model, object_id)
                context = _object_environment_context(application_id, application_process, object, object_id)
                binding_object, geometry_source_object_id, geometry_source =
                    _environment_binding_object(model, object)
                handle = bind_environment(
                    plan.backend,
                    binding_object,
                    context,
                    _environment_config_payload(plan.config),
                )
                push!(
                    bindings,
                    _new_environment_binding(
                        environment_schema,
                        plan,
                        object_id,
                        handle,
                        context,
                        geometry_source_object_id,
                        geometry_source,
                    ),
                )
            end
        end
    end
    return bindings
end

function _compile_environment_bindings(
    model::CompositeModel,
    compiled::CompiledCompositeModel,
    plans_by_id;
    environment_schema=EnvironmentBindingSchema(),
)
    return _compile_environment_bindings_for_applications(
        model,
        compiled.applications,
        plans_by_id;
        environment_schema,
    )
end

function _missing_model_environment_input_detail(
    application_id, process, object_id, target, source, available,
)
    location = string(application_id, "/", _object_id_text(object_id), " (", process, ")")
    variables = join(sort!(collect(available); by=string), ", ")
    return string(location, " needs `", target, "` from source `", source,
        "`; available=(", variables, ")")
end

function _validate_model_environment_inputs!(bindings, applications_by_id,
    ::Type{I}; environment_schema=EnvironmentBindingSchema(),
) where {I<:ObjectId}
    missing_details = String[]
    for binding in bindings
        plan = getfield(binding, :plan)::CompiledEnvironmentApplicationPlan
        object_id = getfield(binding, :object_id)::I
        Base.@inline _with_environment_plan(environment_schema, plan) do plan
            application_id = getfield(plan, :application_id)
            no_inputs = _with_metadata_entry(applications_by_id, application_id) do application
                isempty(_model_environment_input_names(application))
            end
            no_inputs && return nothing
            available = environment_variables(plan.backend)
            isnothing(available) && return nothing
            application = applications_by_id[application_id]
            for (target, source) in plan.sampling_rules
                source in available && continue
                push!(missing_details, _missing_model_environment_input_detail(
                    application_id, application.process, object_id, target, source, available,
                ))
            end
        end
    end
    isempty(missing_details) && return nothing
    io = IOBuffer()
    print(io, "Composite model environment is missing required source inputs: ")
    join(io, missing_details, "; ")
    error(String(take!(io)))
end

struct PreparedGlobalEnvironmentRows{R}
    rows::R
end

@inline _environment_row_at_step(
    prepared::PreparedGlobalEnvironmentRows,
    step::Int,
) = prepared.rows[step]

# These are row-type declarations, not calls to sample arbitrary providers.
function _global_environment_raw_sample_type(source)
    DataFormat(source) isa SingletonAlike && return typeof(source)
    # A Tables.jl row table is its own row iterator. Its declared element type
    # also describes a cached row, without reading data during preparation.
    if Tables.isrowtable(source) && Base.IteratorEltype(typeof(source)) isa Base.HasEltype
        return eltype(source)
    end
    return Any
end
_global_environment_raw_sample_type(source::TimeStepTable) = eltype(source)
_global_environment_raw_sample_type(source::PreparedGlobalEnvironmentRows) = eltype(source.rows)

# Rule names are fixed in the compiled plan's tuple type. Materializing this
# zero-size schema is a compiler constant, not a scan or a sampled-value cache.
@generated function _prepared_environment_inputs(::R) where {R<:Tuple}
    targets = Tuple(rule.parameters[1] for rule in R.parameters)
    sources = Tuple(rule.parameters[2] for rule in R.parameters)
    return :(PreparedEnvironmentInputs{$(QuoteNode(targets)),$(QuoteNode(sources)),false}())
end

@inline function _sample_compiled_global_environment_row(row, rules::Tuple)
    return _sample_prepared_global_environment_row(row, _prepared_environment_inputs(rules))
end

# A `GlobalConstant` table is immutable simulation input. Materialize
# heterogeneous DataFrame rows once so model kernels receive concrete
# `NamedTuple` rows instead of type-erased `DataFrameRow` property values.
_prepare_global_environment(source::DataFrames.AbstractDataFrame) =
    PreparedGlobalEnvironmentRows(Tables.rowtable(source))
_prepare_global_environment(source) = source

function _compiled_environment_bindings(
    model::CompositeModel,
    compiled::CompiledCompositeModel,
    application_plans,
    application_plans_by_id,
    bindings,
    by_target,
    sample_cache=Dict{Tuple{Symbol,Int},Any}(),
    positions_by_target=_index_environment_binding_positions(
        bindings, keytype(model.registry.objects),
    ),
    targets_by_object=_index_environment_targets_by_object(
        bindings, keytype(model.registry.objects),
    );
    environment_schema=EnvironmentBindingSchema(),
)
    _check_environment_schema_owner(environment_schema, application_plans, bindings)
    return CompiledEnvironmentBindings(
        model,
        application_plans,
        application_plans_by_id,
        environment_schema,
        bindings,
        by_target,
        positions_by_target,
        targets_by_object,
        sample_cache,
        model.revision,
        model.environment_revision,
        compiled.applications,
    )
end

# The binding vector may contain several concrete handle/plan families. These
# indexes need only the fixed metadata fields, never a sampled environment.
@inline function _environment_binding_target_key(binding::CompiledEnvironmentBinding,
    ::Type{I},
) where {I<:ObjectId}
    plan = getfield(binding, :plan)::CompiledEnvironmentApplicationPlan
    return (getfield(plan, :application_id), getfield(binding, :object_id)::I)
end

function _index_environment_binding_positions(bindings, ::Type{I}) where {I<:ObjectId}
    result = _object_key_index(Tuple{Symbol,I}, Int)
    for (position, binding) in pairs(bindings)
        result[_environment_binding_target_key(binding, I)] = position
    end
    return result
end

function _index_environment_targets_by_object(bindings, ::Type{I}) where {I<:ObjectId}
    targets_by_object = Dict{I,Vector{Tuple{Symbol,I}}}()
    for binding in bindings
        target = _environment_binding_target_key(binding, I)
        push!(
            get!(targets_by_object, target[2]) do
                Tuple{Symbol,I}[]
            end,
            target,
        )
    end
    return targets_by_object
end

function _index_environment_bindings(bindings, ::Type{I}) where {I<:ObjectId}
    # Keep lifecycle indexing open to future binding families; reads validate the
    # CompiledEnvironmentBinding domain. Execution targets retain concrete
    # handles and sampling plans.
    by_target = _object_key_index(Tuple{Symbol,I}, Any)
    sizehint!(by_target, length(bindings))
    for binding in bindings
        by_target[_environment_binding_target_key(binding, I)] = binding
    end
    length(by_target) == length(bindings) || error(
        "Environment binding compilation produced duplicate `(application_id, object_id)` targets.",
    )
    return by_target
end

function compile_environment_bindings(model::CompositeModel, compiled::CompiledCompositeModel=refresh_bindings!(model))
    cached = getfield(model, :environment_binding_cache)::Union{Nothing,CompiledEnvironmentBindings}
    return _compile_environment_binding_owner(model, compiled, _environment_schema(cached))
end

function _compile_environment_binding_owner(model::CompositeModel,
    compiled::CompiledCompositeModel, environment_schema,
)
    _update_model_environment_indices!(model, compiled)
    application_plans, application_plans_by_id =
        _compile_environment_application_plans(model, compiled.applications,
            compiled.applications_by_id; environment_schema)
    bindings = _compile_environment_bindings(
        model,
        compiled,
        application_plans_by_id;
        environment_schema,
    )
    _validate_model_environment_inputs!(bindings, compiled.applications_by_id,
        keytype(model.registry.objects); environment_schema)
    by_target = _index_environment_bindings(bindings, keytype(model.registry.objects))
    return _compiled_environment_bindings(
        model,
        compiled,
        application_plans,
        application_plans_by_id,
        bindings,
        by_target;
        environment_schema,
    )
end

function _same_environment_backend(a, b)
    a === b && return true
    if a isa GlobalConstant && b isa GlobalConstant
        return environment_source(a) === environment_source(b)
    end
    return false
end

function _same_environment_context(a, b, ::Type{I}) where {I<:ObjectId}
    previous = a::EnvironmentContext
    current = b::EnvironmentContext
    return previous.application == current.application &&
           (previous.object_id::I) == (current.object_id::I) &&
           previous.scale == current.scale &&
           previous.process == current.process
end

function _same_environment_plan_configuration(
    a::CompiledEnvironmentApplicationPlan, b::CompiledEnvironmentApplicationPlan,
)
    return _same_environment_backend(a.backend, b.backend) &&
           isequal(a.config, b.config)
end

function _same_environment_application_plan(a, b)
    return _same_environment_backend(a.backend, b.backend) &&
           isequal(a.config, b.config) &&
           a.required_inputs == b.required_inputs &&
           a.source_inputs == b.source_inputs &&
           a.produced_outputs == b.produced_outputs &&
           a.sampling_rules == b.sampling_rules &&
           typeof(a.compiled_sampling_rules) ===
           typeof(b.compiled_sampling_rules) &&
           a.sampler === b.sampler &&
           a.prepared_source === b.prepared_source &&
           a.uses_raw_global_source == b.uses_raw_global_source &&
           typeof(a.sample_schema) === typeof(b.sample_schema) &&
           isequal(a.sample_schema.window, b.sample_schema.window) &&
           isequal(a.sample_schema.transforms, b.sample_schema.transforms)
end

function _reconciled_environment_application_plans(
    model::CompositeModel,
    compiled::CompiledCompositeModel,
    cached::CompiledEnvironmentBindings,
)
    candidates, _ = _compile_environment_application_plans(
        model,
        compiled.applications,
        compiled.applications_by_id;
        previous_plans_by_id=cached.application_plans_by_id,
        environment_schema=cached.environment_schema,
    )
    plans = CompiledEnvironmentApplicationPlan[]
    plans_by_id = Dict{Symbol,CompiledEnvironmentApplicationPlan}()
    environment_schema = cached.environment_schema
    for candidate in candidates
        accepted = Base.@inline _with_environment_plan(environment_schema, candidate) do admitted_candidate
            old = get(cached.application_plans_by_id, admitted_candidate.application_id, nothing)
            if isnothing(old)
                return _append_reconciled_environment_plan!(admitted_candidate, plans, plans_by_id)
            end
            Base.@inline _with_environment_plan(environment_schema, old) do admitted_old
                _same_environment_plan_configuration(admitted_old, admitted_candidate) ||
                    return false
                if _same_environment_application_plan(admitted_old, admitted_candidate)
                    return _append_reconciled_environment_plan!(admitted_old, plans, plans_by_id)
                end
                _append_reconciled_environment_plan!(admitted_candidate, plans, plans_by_id)
            end
        end
        accepted || return nothing
    end
    return plans, plans_by_id
end

function _append_reconciled_environment_plan!(plan, plans, plans_by_id)
    push!(plans, plan)
    plans_by_id[plan.application_id] = plan
    return true
end

function _reconcile_environment_binding_values(schema, old, old_plan, plan,
    object_id, context, geometry_source_object_id, geometry_source, ::Type{I},
) where {I<:ObjectId}
    _same_environment_plan_configuration(old_plan, plan) || return nothing
    old.geometry_source_object_id == geometry_source_object_id || return nothing
    old.geometry_source == geometry_source || return nothing
    _same_environment_context(old.context, context, I) || return nothing
    old.plan === plan && return old
    return Base.@inline _new_environment_binding(schema, plan, object_id, old.handle, context,
        geometry_source_object_id, geometry_source)
end

function _reconcile_environment_binding(
    schema::Union{EnvironmentBindingSchema{Nothing,Nothing},EnvironmentBindingSchema{Vector{DataType},Vector{DataType}}},
    old::CompiledEnvironmentBinding, plan::CompiledEnvironmentApplicationPlan,
    object_id, context, geometry_source_object_id, geometry_source, I::Type{<:ObjectId},
)
    _with_environment_binding(identity, schema, old)
    old_plan = getfield(old, :plan)::CompiledEnvironmentApplicationPlan
    _with_environment_plan(identity, schema, old_plan)
    return _reconcile_environment_binding_values(schema, old, old_plan, plan,
        object_id, context, geometry_source_object_id, geometry_source, I)
end

# Admit the real old EB and both actual plans before entering the worker. No
# closure or argument tuple is constructed from an existential old binding.
@generated function _reconcile_environment_binding(schema::EnvironmentBindingSchema{PT,BT},
    old::CompiledEnvironmentBinding, plan::CompiledEnvironmentApplicationPlan,
    object_id, context, geometry_source_object_id, geometry_source, I::Type{<:ObjectId},
) where {PT<:NamedTuple,BT<:NamedTuple}
    plan_types = [only(W.parameters) for W in fieldtypes(PT)]
    branches = Expr[]
    for Witness in fieldtypes(BT)
        B = only(Witness.parameters)
        old_plan = fieldtype(B, :plan)
        old_types = isconcretetype(old_plan) && old_plan <: CompiledEnvironmentApplicationPlan ?
                    (old_plan,) : plan_types
        for OP in old_types, NP in plan_types
            push!(branches, quote
                if old isa $B && getfield(old::$B, :plan) isa $OP && plan isa $NP
                    return Base.@inline _reconcile_environment_binding_values(schema, old::$B,
                        getfield(old::$B, :plan)::$OP, plan::$NP, object_id, context,
                        geometry_source_object_id, geometry_source, I)
                end
            end)
        end
    end
    return quote
        $(branches...)
        throw(ArgumentError("Environment reconciliation lacks a witnessed old binding/current plan family."))
    end
end

function _reconcile_environment_binding_metadata(
    model::CompositeModel,
    compiled::CompiledCompositeModel,
    cached::CompiledEnvironmentBindings,
)
    expected_count = sum(length(application.target_ids) for application in compiled.applications)
    expected_count == length(cached.bindings) || return nothing
    reconciled_plans = _reconciled_environment_application_plans(
        model,
        compiled,
        cached,
    )
    isnothing(reconciled_plans) && return nothing
    application_plans, application_plans_by_id = reconciled_plans

    bindings = CompiledEnvironmentBinding[]
    changed = false
    environment_schema = cached.environment_schema
    for application in compiled.applications
        application_id = application.id
        plan = application_plans_by_id[application_id]
        for object_id in application.target_ids
            key = (application_id, object_id)
            old = get(cached.by_target, key, nothing)::Union{Nothing,CompiledEnvironmentBinding}
            isnothing(old) && return nothing
            object = _model_object(model, object_id)
            context = _object_environment_context(application.id, application.process, object, object_id)
            _, geometry_source_object_id, geometry_source =
                _environment_binding_object(model, object)
            binding = Base.@inline _reconcile_environment_binding(environment_schema, old, plan,
                object_id, context, geometry_source_object_id, geometry_source,
                keytype(cached.targets_by_object))
            isnothing(binding) && return nothing
            changed |= binding !== old
            push!(bindings, binding)
        end
    end
    changed || return _compiled_environment_bindings(
        model,
        compiled,
        cached.application_plans,
        cached.application_plans_by_id,
        cached.bindings,
        cached.by_target,
        cached.sample_cache,
        cached.positions_by_target,
        cached.targets_by_object;
        environment_schema=cached.environment_schema,
    )
    _validate_model_environment_inputs!(bindings, compiled.applications_by_id,
        keytype(model.registry.objects);
        environment_schema=cached.environment_schema)
    by_target = _index_environment_bindings(bindings, keytype(model.registry.objects))
    return _compiled_environment_bindings(
        model,
        compiled,
        application_plans,
        application_plans_by_id,
        bindings,
        by_target,
        cached.sample_cache;
        environment_schema=cached.environment_schema,
    )
end

function _refresh_environment_bindings_for_objects(
    model::CompositeModel,
    compiled::CompiledCompositeModel,
    cached::CompiledEnvironmentBindings,
    dirty_object_ids,
)
    I = keytype(cached.targets_by_object)
    dirty_ids = I[]
    if Base.IteratorSize(typeof(dirty_object_ids)) isa Union{Base.HasLength,Base.HasShape}
        sizehint!(dirty_ids, length(dirty_object_ids))
    end
    for dirty_id in dirty_object_ids
        push!(dirty_ids, _index_object_id(cached.targets_by_object, dirty_id))
    end
    _sort_object_ids!(dirty_ids)
    _update_model_environment_indices_for_objects!(
        model,
        compiled,
        cached,
        dirty_ids,
    )
    K = keytype(cached.by_target)
    stale_targets = _object_key_set(K)
    replacements = _object_key_index(K, Any)
    empty_targets = K[]
    for dirty_id in dirty_ids
        object_id = _index_object_id(cached.targets_by_object, dirty_id)
        current_applications = _application_membership_slots(compiled, object_id)
        previous_targets = get(cached.targets_by_object, object_id, empty_targets)
        isempty(current_applications) && isempty(previous_targets) && continue
        current_application_ids = Set{Symbol}(_application_membership_names(current_applications))
        for target in previous_targets
            target[1] in current_application_ids ||
                push!(stale_targets, target)
        end
        haskey(model.registry.objects, object_id) || continue
        for slot in current_applications
            _with_metadata_entry(current_applications.applications, slot) do application
                partial_application = _partial_model_application(application, I[object_id])
                for binding in _compile_environment_bindings_for_applications(
                    model,
                    (partial_application,),
                    cached.application_plans_by_id;
                    environment_schema=cached.environment_schema,
                )
                    replacements[_environment_binding_target_key(binding, I)] = binding
                end
            end
        end
    end
    _validate_model_environment_inputs!(
        (binding::CompiledEnvironmentBinding for binding in values(replacements)),
        compiled.applications_by_id,
        keytype(model.registry.objects);
        environment_schema=cached.environment_schema,
    )

    for target in stale_targets
        position = pop!(cached.positions_by_target, target)
        last_position = lastindex(cached.bindings)
        if position != last_position
            moved_binding = cached.bindings[last_position]
            cached.bindings[position] = moved_binding
            cached.positions_by_target[_environment_binding_target_key(moved_binding, I)] = position
        end
        pop!(cached.bindings)
        delete!(cached.by_target, target)
        object_targets = cached.targets_by_object[target[2]]
        target_index = findfirst(key -> key[1] === target[1], object_targets)
        isnothing(target_index) || deleteat!(object_targets, target_index)
        isempty(object_targets) && delete!(cached.targets_by_object, target[2])
    end
    for (target, value) in replacements
        binding = value::CompiledEnvironmentBinding
        position = get(cached.positions_by_target, target, nothing)
        if isnothing(position)
            push!(cached.bindings, binding)
            cached.positions_by_target[target] =
                lastindex(cached.bindings)
            push!(
                get!(cached.targets_by_object, target[2]) do
                    K[]
                end,
                target,
            )
        else
            cached.bindings[position] = binding
        end
        cached.by_target[target] = binding
    end
    return _compiled_environment_bindings(
        model,
        compiled,
        cached.application_plans,
        cached.application_plans_by_id,
        cached.bindings,
        cached.by_target,
        cached.sample_cache,
        cached.positions_by_target,
        cached.targets_by_object;
        environment_schema=cached.environment_schema,
    )
end

function explain_environment_bindings(compiled::CompiledEnvironmentBindings)
    rows = [
        (
            application_id=binding.application_id,
            object_id=binding.object_id.value,
            backend_type=isnothing(binding.backend) ? nothing : typeof(binding.backend),
            handle=binding.handle,
            required_inputs=binding.required_inputs,
            source_inputs=binding.source_inputs,
            produced_outputs=binding.produced_outputs,
            sampling_rules=binding.sampling_rules,
            temporal_sampler=!isnothing(binding.sampler),
            geometry_source_object_id=isnothing(binding.geometry_source_object_id) ?
                                      nothing : binding.geometry_source_object_id.value,
            geometry_source=binding.geometry_source,
            context=binding.context,
            config=binding.config,
        )
        for binding in compiled.bindings
    ]
    sort!(
        rows;
        by=row -> (string(row.application_id), string(row.object_id)),
    )
    return rows
end

function explain_environment_bindings(model::CompositeModel)
    return explain_environment_bindings(refresh_environment_bindings!(deepcopy(model)))
end

function refresh_environment_bindings!(model::CompositeModel, compiled=refresh_bindings!(model); force::Bool=false)
    cached = getfield(model, :environment_binding_cache)::Union{Nothing,CompiledEnvironmentBindings}
    return _refresh_environment_bindings!(model, compiled, cached; force)
end

# Open canonical model caches keep the same container schema: plan/binding Vectors,
# Symbol/target/object Dicts, the sample Dict, and SC == typeof(model). Backends,
# handles, remapping, and alternate compiled applications remain values inside
# those containers. Targeted partial shells are never installed in this cache.
# Use the prepared shell only as its type witness; the current model cache is
# authoritative and can have been replaced by a public refresh in the meantime.
@inline function _current_environment_binding_owner(model::CompositeModel,
    ::E,
) where {E<:CompiledEnvironmentBindings}
    return getfield(model, :environment_binding_cache)::Union{Nothing,E}
end

function _refresh_environment_bindings!(model::CompositeModel, compiled,
    cached::Union{Nothing,CompiledEnvironmentBindings}; force::Bool=false,
    environment_schema=_environment_schema(cached),
)
    policy_changed = !isnothing(cached) && cached.environment_schema !== environment_schema
    if policy_changed && !force && !model.environment_bindings_dirty &&
       cached.model_revision == compiled.revision &&
       cached.environment_revision == model.environment_revision &&
       cached.compiled_applications === compiled.applications
        # Only the policy changes: validate current normalized values and retain
        # every existing handle/container, without replaying provider code.
        refreshed = _retype_environment_binding_owner(compiled, cached, environment_schema)
        model.environment_binding_cache = refreshed
        _record_runtime_owner_replacement!(model, cached, refreshed)
        return refreshed
    end
    if force || model.environment_bindings_dirty || isnothing(cached) || policy_changed
        delta = model.lifecycle_delta
        refreshed = if !force && !policy_changed && !isnothing(cached) && !delta.full_environment
            # A public Advanced refresh may have prepared another application
            # set. Reconcile that current owner before using its plans for a
            # partial event in this compiled scene.
            partial_owner = cached.compiled_applications === compiled.applications ?
                            cached : _reconcile_environment_binding_metadata(model, compiled, cached)
            if isnothing(partial_owner)
                _compile_environment_binding_owner(model, compiled, environment_schema)
            else
                _refresh_environment_bindings_for_objects(
                    model,
                    compiled,
                    partial_owner,
                    delta.environment_dirty_ids,
                )
            end
        else
            _compile_environment_binding_owner(model, compiled, environment_schema)
        end
        model.environment_binding_cache = refreshed
        _record_runtime_owner_replacement!(model, cached, refreshed)
        model.environment_bindings_dirty = false
        _reset_lifecycle_delta_if_consumed!(model)
        return refreshed
    elseif cached.model_revision == compiled.revision &&
           cached.environment_revision == model.environment_revision &&
           cached.compiled_applications === compiled.applications
        return cached
    else
        reconciled = _reconcile_environment_binding_metadata(model, compiled, cached)
        refreshed = isnothing(reconciled) ?
                    _compile_environment_binding_owner(model, compiled, environment_schema) : reconciled
        model.environment_binding_cache = refreshed
        _record_runtime_owner_replacement!(model, cached, refreshed)
        return refreshed
    end
end
