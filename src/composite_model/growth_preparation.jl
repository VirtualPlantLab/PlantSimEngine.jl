# Build the finite storage owners first. The types of execution targets embed
# those owners, so their final batch schemas must use the final simulation.
function _prospective_storage(simulation, schemas, environment)
    history_types = Set{DataType}(typeof(stream) for stream in values(simulation.temporal_streams))
    views = map(values(schemas)) do schema
        view_types = Set{DataType}()
        for batch in _prepared_execution_batch_types(only(typeof(schema).parameters))
            target = eltype(fieldtype(batch, :targets))
            push!(view_types, fieldtype(target, :status_view))
            binding = fieldtype(target, :environment_binding)
            binding === Nothing || _remember_environment_type!(environment.bindings, binding)
            for output in fieldtypes(fieldtype(target, :output_bindings))
                stream = output <: RuntimeDistributedOutputStream ?
                    eltype(fieldtype(output, :streams)) : fieldtype(output, :stream)
                stream === Union{} || push!(history_types, stream)
            end
        end
        return Vector{Union{view_types...}}()
    end
    inputs = _prepared_input_bindings(length(simulation.compiled.scenario_plan.input_plans),
        _prospective_input_families(simulation))
    return (; input_binding_storage=inputs,
        status_view_schema=CompiledMetadataTable(NamedTuple{keys(schemas)}(views)),
        environment_schema=_freeze_environment_binding_schema(environment),
        output_stream_type=Union{history_types...})
end

# Current objects and literal application selectors both name real ID classes.
# Keep an already sealed registry's domain, including classes with no live row.
function _with_growth_object_ids(model, added_id_types)
    objects = model.registry.objects
    current = keytype(objects)
    if current !== ObjectId
        domain = isempty(added_id_types) ? nothing : Union{current,added_id_types...}
        return _with_object_id_domain(model, domain)
    end
    types = Set{DataType}(added_id_types)
    union!(types, (typeof(id) for id in keys(objects)))
    for recipe in _authored_application_recipes(_scenario_preparation(model))
        ids = recipe.target_matcher.id
        isnothing(ids) && continue
        for id in _selector_candidate_values(ids)
            push!(types, typeof(id))
        end
    end
    return _with_object_id_domain(model, isempty(types) ? nothing : Union{types...})
end

function _prepare_growing_simulation(model; constants, outputs, object_id_types, executor)
    isnothing(model.binding_cache) && isnothing(model.environment_binding_cache) ||
        throw(ArgumentError("Prepare growth on a fresh CompositeModel before running its simulation."))
    object_id_types isa Tuple || throw(ArgumentError("object_id_types must be a tuple of concrete ID value types."))
    added_id_types = map(object_id_types) do T
        T isa DataType && isconcretetype(T) && !(T <: ObjectId) ||
            throw(ArgumentError("object_id_types expects concrete ID value types such as Int or Tuple{Symbol,Symbol,Int}."))
        T <: AbstractString ? ObjectId{Symbol} : ObjectId{T}
    end
    environment = _collecting_environment_binding_schema()
    function fresh(; storage...)
        owned_model, owned_constants = deepcopy((model, constants))
        return _prepare_simulation!(_with_growth_object_ids(owned_model, added_id_types);
            steps=0, constants=owned_constants, outputs, executor, storage...)
    end
    initial = fresh(; environment_schema=environment)
    schemas = _prospective_execution_schemas(initial)
    storage = _prospective_storage(initial, schemas, environment)
    simulation = fresh(; storage...)
    return _prepare_execution_batch_schemas(simulation, _prospective_execution_schemas(simulation))
end

function _prospective_publication_batches(simulation, application, batches)
    retention = simulation.output_retention
    retention.retain_all && return batches
    compiled = simulation.compiled
    required = Symbol[name for (id, name) in retention.requested_outputs if id === application.id]
    activations = Dict{Pair{Symbol,Symbol},Set{Symbol}}()
    for plan in compiled.scenario_plan.input_plans
        application.id in plan.potential_source_application_ids || continue
        plan.source_var in required && continue
        _input_route_from_status(plan.route) && continue
        policy = _model_selector_policy(plan.selector, compiled.applications_by_id, (application.id,), plan.source_var)
        if _carrier_hint(plan.selector, policy, plan.window) === :temporal_stream ||
                _has_stream_only_output(application, plan.source_var)
            # All mandatory named inputs of one consumer acquire their source
            # together. Keep these variables in the same publication shape.
            key = plan.selector isa One && plan.application === application.id ?
                :consumer => plan.application_id : :variable => plan.source_var
            push!(get!(Set{Symbol}, activations, key), plan.source_var)
        end
    end
    isempty(activations) && return batches

    # Each dependency-only stream is introduced by an actual consumer at
    # runtime. Admit its storage types here without creating a stream early.
    selections = Set{Tuple{Vararg{Symbol}}}([Tuple(sort!(required))])
    for fields in values(activations)
        additions = [Tuple(sort!(union(collect(Symbol, names), fields))) for names in selections]
        union!(selections, additions)
    end
    push!(selections, Tuple(get(retention.retained_outputs_by_application, application.id, ())))
    result = Set{DataType}()
    for B in batches, names in selections
        push!(result, _prospective_publication_batch(application, B, names, required))
    end
    return result
end

function _prospective_publication_batch(application, B, names, required)
    OriginalRows = fieldtype(B, :targets)
    Target = eltype(OriginalRows)
    Hot = fieldtype(fieldtype(Target, :status_view), :status)
    fields = _status_schema_names(Hot)
    refs = _status_schema_references(Hot)
    Views = fieldtype(Target, :output_targets)
    outputs = DataType[]
    # Keep the runtime's two orders: local streams follow publication order,
    # distributed streams follow the declared destination groups and columns.
    for name in names
        name in _model_output_names(application) || continue
        index = findfirst(isequal(name), fields)
        isnothing(index) && _prospective_batch_error(application, "local output `$name` has no status field")
        R = fieldtype(refs, index)
        T = eltype(R)
        stream = name in required ? Vector{Tuple{Float64,T}} : TemporalDependencyBuffer{T}
        push!(outputs, RuntimeOutputStream{name,stream,R})
    end
    for name in fieldnames(Views)
        name in names || continue
        view = fieldtype(Views, name)
        binding = _output_target_binding_type(view)
        column = fieldtype(_output_target_columns_type(view), name)
        T = eltype(column)
        isconcretetype(T) || _prospective_batch_error(application,
            "retained distributed output `$name` needs a concrete destination value type")
        stream = name in required ? Vector{Tuple{Float64,T}} : TemporalDependencyBuffer{T}
        push!(outputs, RuntimeDistributedOutputStream{name,binding,Vector{stream},column})
    end
    parameters = collect(Target.parameters)
    parameters[6] = Tuple{outputs...}
    NewTarget = Core.apply_type(CompiledExecutionTarget, parameters...)
    Rows = ExecutionCohortRows{NewTarget,OriginalRows.parameters[2:end]...}
    return CompiledExecutionBatch{fieldtype(B, :application),Rows,fieldtype(B, :environment_provider),
        CompiledOutputPublication{typeof(names)}}
end
