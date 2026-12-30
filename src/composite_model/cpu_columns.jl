"""
    PlantSimEngine.cpu_batch(::Type{<:MyModel})

Declare that independent instances can share a CPU loop over their ordinary
`run!` method. Return a constant [`CPUBatch`](@ref) for the concrete model
type. The default `nothing` leaves execution unchanged.

The optimization requires `executor=PlantSimEngine.CPU()`, fixed topology
and a common environment. An explicit CPU [`run_batch!`](@ref) takes priority.
Ineligible batches run normally, so the scalar method must still accept
a regular status and context. This declaration never enables GPU pooling.
"""
cpu_batch(::Type) = nothing

"""
    PlantSimEngine.CPUBatch(; columns=(), context=true)

Options for [`cpu_batch`](@ref). List every status field used by the kernel
in `columns` to access live cells through a lightweight row. Use ordinary
property reads and writes, e.g. `status.y = model.k * status.x`. An empty
tuple keeps the regular status. Set `context=false` only if the kernel also
works with `nothing` as its last argument.

Rows must be independent. Do not retain a row, mutate other objects or the
environment, change topology, or re-enter the simulation. Parameters still
come from each object's model. For example:

```julia
PSE.cpu_batch(::Type{<:Gain}) = PSE.CPUBatch(columns=(:x, :y), context=false)
```
"""
struct CPUBatch{Names,Context}
    function CPUBatch(; columns::Tuple=(), context::Bool=true)
        all(name -> name isa Symbol, columns) && allunique(columns) ||
            throw(ArgumentError("columns must be a tuple of distinct field names"))
        isempty(columns) && context &&
            throw(ArgumentError("Specify columns or set context=false"))
        new{columns,context}()
    end
end

# Only the declared fields are exposed. A field may itself be named :index
# or :columns, so the two internal fields always use getfield.
struct _CPUColumnRow{C}
    columns::C
    index::Int
end
Base.propertynames(row::_CPUColumnRow) = keys(getfield(row, :columns))
@inline function refvalue(row::_CPUColumnRow, name::Symbol)
    @inbounds return getproperty(getfield(row, :columns), name)[getfield(row, :index)]
end
@inline Base.getproperty(row::_CPUColumnRow, name::Symbol) = refvalue(row, name)[]
@inline Base.setproperty!(row::_CPUColumnRow, name::Symbol, value) = refvalue(row, name)[] = value

# Cache only references into this simulation's compiled targets. An ineligible
# cohort is remembered too. Never share the workspace owned by a custom kernel.
function _build_cpu_plan(policy::CPUBatch{Names,Context}, batch, ::Val{manual}) where {Names,Context,manual}
    targets = batch.targets
    app = batch.application
    if !isconcretetype(eltype(targets)) || !isempty(app.call_plans) ||
       !isempty(updates(app.spec)) || !isempty(_model_distributed_output_names(app)) ||
       !isempty(_model_environment_output_names(app)) ||
       !all(t -> isempty(t.input_bindings) && t.context isa RunContext, targets)
        return nothing
    end
    all(name -> all(t -> hasproperty(t.status_view.status, name), targets), Names) ||
        return nothing
    columns = NamedTuple{Names}(map(Names) do name
        map(t -> refvalue(t.status_view.status, name), targets)
    end)
    all(col -> isconcretetype(eltype(col)) && eltype(col) <: Base.RefValue, columns) ||
        return nothing
    models = isempty(Names) ? nothing : map(t -> t.model, targets)
    stamps = manual && !Context ? map(t -> t.call_context_cache.execution_stamp, targets) : nothing
    publish = manual && any(t -> !isempty(t.output_bindings), targets)
    return (; policy, columns, models, stamps, publish)
end

# Make the cached type visible to inference before inspecting its fields.
# Scheduled and manual execution differ in whether they keep execution stamps.
struct _CPUPlanCache{Targets,Policy,Plan}
    targets::Targets
    plan::Plan
end

function _cpu_plan!(policy::P, batch::B, manual::M) where {P,B,M}
    state = batch.context_state
    cache = state.cpu_plan
    Plan = Base.promote_op(_build_cpu_plan, P, B, M)
    Cache = _CPUPlanCache{typeof(batch.targets),Tuple{P,M},Plan}
    if cache isa Cache && cache.targets === batch.targets
        return cache.plan
    end
    plan = _build_cpu_plan(policy, batch, manual)
    state.cpu_plan = Cache(batch.targets, plan)
    return plan
end

@noinline function _cpu_loop!(plan, targets, environment, constants)
    if isnothing(plan.models)
        for t in targets
            run!(t.model, t.status_view.status, environment, constants, nothing)
        end
    else
        @inbounds for i in eachindex(targets)
            context = _cpu_context(plan.policy, targets, i)
            run!(plan.models[i], _CPUColumnRow(plan.columns, i), environment, constants, context)
        end
    end
    return nothing
end
@inline _cpu_context(::CPUBatch{N,false}, targets, i) where {N} = nothing
@inline _cpu_context(::CPUBatch{N,true}, targets, i) where {N} = @inbounds targets[i].context

function _try_scheduled_cpu!(policy::CPUBatch{N,Context}, batch, compiled, bindings, time,
    constants, streams, retention, shared, performance) where {N,Context}
    shared isa UnspecifiedModelEnvironment && return false
    plan = _cpu_plan!(policy, batch, Val(false))
    isnothing(plan) && return false
    if Context
        for t in batch.targets
            _prepare_scheduled_target!(compiled, bindings, batch.application, t,
                time, constants, streams, retention, shared, performance)
        end
    end
    started_at = _runtime_performance_start(performance)
    _cpu_loop!(plan, batch.targets, shared, constants)
    _runtime_performance_finish!(performance, :scientific_kernel_execution, started_at)
    _runtime_performance_count!(performance, :scheduled_cpu_batches)
    _publish_scheduled_batch!(batch, time, performance)
    return true
end

function _try_call_cpu!(policy::CPUBatch{N,Context}, targets, batch, publish, sampled,
    environment, frame) where {N,Context}
    # Trial frames capture per-target outputs and execution stamps, and
    # environment overrides may require a transient context.
    isnothing(frame) || return false
    head = first(batch.targets)
    if sampled isa UnspecifiedModelEnvironment
        binding = head.environment_binding
        environment isa NoEnvironmentOverride || return false
        (isnothing(binding) || binding.backend isa GlobalConstant) || return false
    end
    Context && !(head.context isa RunContext &&
        typeof(head.context.environment) === typeof(environment)) && return false
    plan = _cpu_plan!(policy, batch, Val(true))
    isnothing(plan) && return false
    if Context
        try
            rows = _prepare_call_rows(targets, batch, publish, sampled, environment, frame)
            _cpu_loop!(plan, batch.targets, rows.environment, targets.constants)
        finally
            for t in batch.targets
                t.call_context_cache.in_use = false
            end
        end
    else
        shared = sampled isa UnspecifiedModelEnvironment ?
            _model_environment_for_binding(targets.environment_bindings, batch.application,
                head.environment_binding, targets.time, environment) : sampled
        _run_context_free_call!(plan, batch.targets, shared, targets.constants)
    end
    if publish && targets.publication_allowed
        if plan.publish
            for t in batch.targets
                isempty(t.output_bindings) || _model_publish_runtime_outputs!(t.output_bindings, targets.time)
            end
        end
        _record_model_call_publication!(targets.output_retention, batch.application.id, targets.time)
    end
    return true
end

function _run_context_free_call!(plan, targets, shared, constants)
    # A previous evaluate_call! becomes stale even on an unpublished run.
    for stamp in plan.stamps
        stamp[] += UInt64(1)
    end
    _cpu_loop!(plan, targets, shared, constants)
end
