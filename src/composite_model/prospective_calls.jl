# Host preparation at step zero. Manual applications have no scheduler group,
# but their current targets use the same execution payload and batch constructors.
function _prospective_current_batches(simulation, application, scratch, calls)
    slot = application.plan.slot
    group = simulation.execution_plan.groups_by_application_slot[slot]
    if !isnothing(group)
        schema = _execution_group_batch_schema(group)
        if schema isa PreparedExecutionBatchSchema
            return _prepared_execution_batch_types(only(typeof(schema).parameters))
        end
        isempty(group.batches) || return unique(typeof(batch) for batch in group.batches)
    end
    isempty(application.target_ids) &&
        return _prospective_execution_batch_types(simulation, application, calls)

    batches = AbstractExecutionBatch[]
    _refresh_model_execution_group!(CompiledApplicationExecutionGroup[], batches,
        nothing, scratch.cohorts, simulation.compiled, simulation.environment_bindings,
        application, scratch, simulation.output_retention, simulation.constants,
        nothing, nothing)
    return unique(typeof(batch) for batch in batches)
end

# A future caller constructs exactly the bindings and typed containers used
# by _compile_call_plan_binding! and CallTargets, including empty initializer storage.
function _prospective_target_call_types(simulation, application, ::Type{I}, schemas) where {I<:ObjectId}
    plans = _application_plans(simulation.compiled.scenario_plan.call_plans_by_application, application.id)
    J = keytype(simulation.model.registry.objects)
    bindings = DataType[]
    calls = DataType[]
    for plan in plans
        B = CompiledModelCallBinding{typeof(plan),I,J}
        schema = getproperty(schemas, plan.call)
        batches = _prepared_call_batch_storage_type(B, only(typeof(schema).parameters))
        push!(bindings, B)
        push!(calls, CallTargets{typeof(simulation.compiled),typeof(simulation.environment_bindings),B,
            typeof(simulation.temporal_streams),typeof(simulation.output_retention),
            typeof(simulation.constants),batches,typeof(schema),Any})
    end
    return Tuple{bindings...}, Tuple{calls...}
end

function _prospective_complete_batches(simulation, application, batches, calls)
    targets = [eltype(fieldtype(B, :targets)) for B in batches]
    present = Set((fieldtype(T, :model), fieldtype(T, :object_id)) for T in targets)
    expected = _prospective_model_id_pairs(application, keytype(simulation.model.registry.objects))
    missing = filter(pair -> pair ∉ present, expected)
    if !isempty(missing)
        projected = _prospective_execution_batch_types(simulation, application, calls, missing)
        for B in projected
            T = eltype(fieldtype(B, :targets))
            push!(present, (fieldtype(T, :model), fieldtype(T, :object_id)))
        end
        for pair in missing
            pair in present || _prospective_batch_error(application,
                "model $(first(pair)) and consumer ID type $(last(pair)) have no certified joint batch")
        end
        batches = union(collect(batches), projected)
    end
    batches = _prospective_scalar_batches(simulation, application, batches, calls)
    schema = simulation.compiled.status_view_schema
    if schema isa CompiledMetadataTable
        views = Set(fieldtype(eltype(fieldtype(B, :targets)), :status_view) for B in batches)
        for V in _model_status_view_family_types(eltype(schema[application.id]))
            V in views || _prospective_batch_error(application,
                "configured status view $V has no certified execution batch")
        end
    end
    return batches
end

function _prospective_call_schema(plan, schemas)
    callees = plan.potential_callee_application_ids
    isempty(callees) && throw(ArgumentError(
        "Call `$(plan.call)` on application `$(plan.application_id)` has no prospective callee application."))
    length(callees) == 1 && return schemas[only(callees)]
    batches = DataType[]
    for callee in callees
        storage = only(typeof(schemas[callee]).parameters)
        append!(batches, Base.uniontypes(eltype(storage)))
    end
    return PreparedExecutionBatchSchema{Vector{Union{batches...}}}()
end

function _prospective_execution_schemas(simulation::Simulation)
    iszero(simulation.current_step) && !bindings_dirty(simulation.model) ||
        throw(ArgumentError("Prospective execution schemas need current bindings at step zero."))
    compiled = simulation.compiled
    # Scheduling treats initializer targets as roots. Their batch schema is
    # also required by the creator, just like that of a manual callee.
    callers = Dict{Symbol,Set{Symbol}}()
    for plan in compiled.scenario_plan.call_plans, callee in plan.potential_callee_application_ids
        push!(get!(Set{Symbol}, callers, callee), plan.application_id)
    end
    order = try
        _stable_topological_application_order(compiled.applications, callers)
    catch err
        err isa ErrorException || rethrow()
        throw(ArgumentError("Cannot assemble recursive hard-call/initializer schemas. " * err.msg))
    end
    schemas = Dict{Symbol,PreparedExecutionBatchSchema}()
    scratch = RuntimeStorage(simulation.temporal_streams.streams, simulation.model.registry.objects,
        simulation.temporal_streams.executor)
    for id in order
        application = compiled.applications_by_id[id]
        plans = _application_plans(compiled.scenario_plan.call_plans_by_application, id)
        names = Tuple(plan.call for plan in plans)
        calls = NamedTuple{names}(Tuple(_prospective_call_schema(plan, schemas) for plan in plans))
        batches = _prospective_current_batches(simulation, application, scratch, calls)
        isempty(batches) && throw(ArgumentError("No exact execution batch family for application `$id`."))
        batches = _prospective_complete_batches(simulation, application, batches, calls)
        batches = _prospective_publication_batches(simulation, application, batches)
        closed = DataType[_execution_batch_type_with_call_schemas(B, calls) for B in batches]
        schemas[id] = PreparedExecutionBatchSchema{Vector{Union{closed...}}}()
    end
    ids = keys(compiled.applications_by_id)
    return NamedTuple{ids}(Tuple(schemas[id] for id in ids))
end
