"""
    PlantSimEngine.CPU()

Use a CPU `run_batch!` method where available and ordinary scalar execution elsewhere.
The default `run!(scene)` keeps scalar execution even when batch methods are loaded.
"""
struct CPU end

"""
    PlantSimEngine.GPU()

Prefer a device implementation supplied by the model package. Try the CPU batch
method and then the scalar kernel when no device method is available. The engine
does not load a GPU library, transfer arrays or change numeric precision.
"""
struct GPU end

"""
    PlantSimEngine.Auto(; min_batch_size=1)

Try `GPU()` on batches of at least `min_batch_size` targets and `CPU()` on smaller
batches. The threshold is inclusive and counts all targets in a compatible
GPU batch, including applications combined through [`batch_key`](@ref).
"""
struct Auto
    min_batch_size::Int
    function Auto(; min_batch_size::Integer=1)
        min_batch_size > 0 || throw(ArgumentError("min_batch_size must be positive"))
        new(Int(min_batch_size))
    end
end

const BatchExecutor = Union{CPU,GPU,Auto}

"""
    PlantSimEngine.ModelBatch{M}

An invocation-scoped, ordered vector of independent targets for one concrete
model type `M`. Rows belong to one application unless [`batch_key`](@ref)
permits pooling. Each row provides `model`, `object_id`, `status`,
`environment`, `constants` and `context`. Read parameters from **each** model.
Statuses are the same live views used by scalar kernels. Do not retain rows or
contexts after returning.
"""
struct ModelBatch{M,R} <: AbstractVector{R}
    rows::Vector{R}
    owner::Union{Nothing,ExecutionBatchContextState}
end
ModelBatch{M}(rows::Vector{R}, owner=nothing) where {M,R} = ModelBatch{M,R}(rows, owner)
Base.size(batch::ModelBatch) = size(batch.rows)
Base.IndexStyle(::Type{<:ModelBatch}) = IndexLinear()
Base.getindex(batch::ModelBatch, i::Int) = batch.rows[i]

# Owner identity is checked when synchronizing the scheduled batch. An
# in-place lifecycle refresh can preserve both that identity and row count.
function _batch_signature(batch, key)
    model = first(batch).context.compiled.model
    return (eltype(batch), length(batch), model.revision, model.runtime_revision, key)
end

"""
    PlantSimEngine.batch_workspace!(allocate, batch::ModelBatch, key)

Request reusable scratch storage inside `run_batch!`. For a scheduled batch
from one application, retain one workspace in the simulation. A new key
replaces it. Include the backend, device and array layout in the key. The
engine checks the row type, length and model revisions automatically.
Manual calls and pools of applications allocate temporary storage.

Always fill inputs from the current rows, even if the workspace was reused.
A row may refer to a different object or model after a lifecycle change.
Never store statuses, contexts or local trial views here.
"""
function batch_workspace!(allocate::F, batch::ModelBatch, key) where {F}
    state = batch.owner
    isnothing(state) && return allocate()
    signature = _batch_signature(batch, key)
    cached = state.workspace
    if isnothing(cached) || !isequal(cached.signature, signature)
        cached = (; signature, buffers=allocate())
        state.workspace = cached
    end
    return cached.buffers
end

"""
    PlantSimEngine.run_batch!(batch::PlantSimEngine.ModelBatch{<:MyModel}, executor)

Optional alternative to the model's scalar `run!`. Specialize on `CPU` or `GPU`.
Implement this only for independent targets. All rows are prepared before the
kernel runs. Write each row's declared outputs, finish any device work and
return `nothing`. PlantSimEngine publishes afterwards. Do not change topology,
rely on inter-row writes, or commit shared environment state in a batch kernel.
A method that discovers an unsupported row while preparing inputs can return
[`BatchUnavailable`](@ref) before performing any work with side effects.
Kernel errors propagate without a retry.
"""
function run_batch! end

"""
    PlantSimEngine.BatchUnavailable()

Return this from `run_batch!` to decline the entire batch during read-only
preparation. This allows a method to check eligibility and gather its inputs
in one pass. The engine follows the same fallback path as for a false
[`batch_available`](@ref) result. Never return this after recording a trial,
writing state, launching device work or producing other side effects.
"""
struct BatchUnavailable end

"""
    PlantSimEngine.batch_available(batch::ModelBatch{<:MyModel}, ::PlantSimEngine.GPU)

Optional read-only check for a matching `run_batch!` method. Inspect the prepared
rows, hardware, precision or resolved dependencies before choosing a kernel.
Return `false` to decline the entire batch before making any changes. Defaults to
`true`. Only independent rows can opt in, including when a method declines.
"""
batch_available(::ModelBatch, ::Union{CPU,GPU}) = true

# Keep the ordinary path statically free of batch discovery and staging.
@inline _batch_executor(storage, batch) = nothing
@inline _batch_executor(storage::RuntimeStorage, batch) =
    _select_batch_executor(storage.executor, batch.targets)
@inline _select_batch_executor(::Nothing, targets) = nothing

function _select_batch_executor(executor::BatchExecutor, targets)
    isempty(targets) && return nothing
    M = typeof(first(targets).model)
    if executor isa GPU || (executor isa Auto && length(targets) >= executor.min_batch_size)
        _has_batch_method(M, GPU()) && return GPU()
    end
    return _has_batch_method(M, CPU()) ? CPU() : nothing
end

@inline _has_batch_method(::Type{M}, executor::E) where {M,E} =
    hasmethod(run_batch!, Tuple{ModelBatch{M},E})

# Shared and explicitly supplied environments already have a single lifetime.
# A spatial sampler may reuse its mutable scratch row for the next object.
@inline function _batch_row(target, status, value, constants, context, sampled)
    binding = target.environment_binding
    spatial = sampled isa UnspecifiedModelEnvironment && !isnothing(binding) &&
        !isnothing(binding.backend) && !(binding.backend isa GlobalConstant)
    environment = spatial && !isbits(value) ? deepcopy(value) : value
    return (; target.object_id, target.model, status, environment, constants, context)
end

function _run_prepared_batch!(rows, executor, performance=nothing, segments=nothing, owner=nothing)
    batch = ModelBatch{typeof(first(rows).model)}(rows, owner)
    if !batch_available(batch, executor) || run_batch!(batch, executor) isa BatchUnavailable
        if executor isa GPU && applicable(run_batch!, batch, CPU())
            # A GPU key grants no permission to combine applications on CPU.
            isnothing(segments) && return _run_prepared_batch!(rows, CPU(), performance, nothing, owner)
            for segment in segments
                _run_prepared_batch!(segment, CPU(), performance)
            end
            return nothing
        end
        for row in rows
            run!(row.model, row.status, row.environment, row.constants, row.context)
        end
        return nothing
    end
    _runtime_performance_count!(performance,
        executor isa GPU ? :scheduled_gpu_batches : :scheduled_cpu_batches)
    return nothing
end

function _prepare_scheduled_rows(batch, compiled, env_bindings, time,
    constants, temporal_streams, output_retention, shared_environment, performance)
    return map(batch.targets) do target
        status, environment, context = _prepare_scheduled_target!(
            compiled, env_bindings, batch.application, target, time, constants,
            temporal_streams, output_retention, shared_environment, performance)
        _batch_row(target, status, environment, constants, context, shared_environment)
    end
end

function _publish_scheduled_batch!(batch, time, performance)
    if batch.output_publication.enabled
        started_at = _runtime_performance_start(performance)
        for target in batch.targets
            isempty(target.output_bindings) || _model_publish_runtime_outputs!(target.output_bindings, time)
        end
        _runtime_performance_finish!(performance, :output_publication, started_at)
    end
    return nothing
end

function _execute_scheduled_batch!(executor, batch, compiled, env_bindings, time,
    constants, temporal_streams, output_retention, shared_environment, performance)
    rows = _prepare_scheduled_rows(batch, compiled, env_bindings, time,
        constants, temporal_streams, output_retention, shared_environment, performance)
    started_at = _runtime_performance_start(performance)
    _run_prepared_batch!(rows, executor, performance, nothing, batch.context_state)
    _runtime_performance_finish!(performance, :scientific_kernel_execution, started_at)
    return _publish_scheduled_batch!(batch, time, performance)
end

# The caller owns the publication decision. Hold every context lease until the
# kernel and any staging into an evaluate_call! frame have finished.
function _execute_call_batch!(executor, targets, batch, publish, sampled_environment, environment, frame)
    try
        rows = map(batch.targets) do target
            target.call_context_cache.in_use = true
            value, context = _prepare_call_batch_row!(
                targets, batch.application, target, publish, sampled_environment, environment, frame)
            _batch_row(target, target.status_view.status, value, targets.constants, context, sampled_environment)
        end
        _run_prepared_batch!(rows, executor)
        if publish && targets.publication_allowed
            for (target, row) in zip(batch.targets, rows)
                _publish_evaluated_call!(frame, target.output_bindings, row.context)
            end
        end
    finally
        for target in batch.targets
            target.call_context_cache.in_use = false
        end
    end
    return nothing
end

"""
    PlantSimEngine.batch_key(model, ::PlantSimEngine.GPU)
    PlantSimEngine.batch_key(model, ::PlantSimEngine.CPU)

Return a shared key, e.g. `:leaf_response`, to allow independent scheduled
applications to share a `run_batch!` invocation on that backend. The default
`nothing` keeps applications separate. A key must be read-only and stable
throughout a step. Each target, including overrides, must agree on the key
and concrete model type. Read model parameters from each row.

Only consecutive, due applications with one batch each, disjoint targets
and no ordering edge between them can share a kernel. Calls, live
`from_status` inputs, updates, distributed outputs and environment writes
keep applications separate. Manual calls keep their own batch boundaries.
"""
batch_key(model, ::Union{CPU,GPU}) = nothing

function _single_scheduled_batch(groups, entry)
    group = groups[entry.application_slot]
    isnothing(group) && return nothing
    length(group.batches) == 1 || return nothing
    batch = first(group.batches)
    return isempty(batch.targets) ? nothing : batch
end

# Only local writes and declared producer reads can rely on the schedule's
# ordering edges. A direct Status read may have no producer edge at all.
function _admit_pooled_batch!(ids, blocked, batch, plan, ::Type{M}, executor, key) where {M}
    application = batch.application
    application.id in blocked && return false
    isempty(application.call_plans) || return false
    isempty(updates(application.spec)) || return false
    isempty(_model_distributed_output_names(application)) || return false
    isempty(_model_environment_output_names(application)) || return false
    for input in plan.input_plans_by_application[application.id]
        _input_route_from_status(input.route) && return false
    end
    for target in batch.targets
        typeof(target.model) === M || return false
        isequal(batch_key(target.model, executor), key) || return false
        target.object_id in ids && return false
        push!(ids, target.object_id)
    end
    union!(blocked, plan.application_children[application.id])
    return true
end

# Never cache a target vector across a refresh. Stop at the first gap, even
# if a later application has the same key. The schedule remains in its order.
function _run_scheduled_pool!(requested::BatchExecutor, simulation, schedule, due, start)
    start == lastindex(due) && return (false, start)
    groups = simulation.execution_plan.groups_by_application_slot
    head = _single_scheduled_batch(groups, schedule.entries[due[start]])
    isnothing(head) && return (false, start)
    model = first(head.targets).model
    M = typeof(model)
    executor = requested isa Auto ? (_has_batch_method(M, GPU()) ? GPU() : CPU()) : requested
    key = batch_key(model, executor)
    isnothing(key) && return (false, start)
    _has_batch_method(M, executor) || return (false, start)

    plan = simulation.compiled.scenario_plan
    ids, blocked = Set{ObjectId}(), Set{Symbol}()
    pool = CompiledExecutionBatch[]
    for index in start:lastindex(due)
        due[index] == due[start] + index - start || break
        batch = _single_scheduled_batch(groups, schedule.entries[due[index]])
        isnothing(batch) && break
        _admit_pooled_batch!(ids, blocked, batch, plan, M, executor, key) || break
        push!(pool, batch)
    end
    length(pool) > 1 || return (false, start)
    through = start + length(pool) - 1
    if requested isa Auto && executor isa GPU
        sum(batch -> length(batch.targets), pool) >= requested.min_batch_size || return (false, through)
    end
    _execute_scheduled_pool!(pool, executor, simulation)
    return (true, through)
end

function _execute_scheduled_pool!(pool, executor, simulation)
    step = simulation.execution_plan.schedule.last_step
    performance = simulation.performance
    # Each segment retains its own environment, status, context and publication
    # bindings. Only the scientific kernel sees the combined vector.
    segments = map(pool) do batch
        shared = _prepare_batch_environment_and_contexts!(batch, simulation.compiled,
            simulation.environment_bindings, step, simulation.constants,
            simulation.temporal_streams, simulation.output_retention, performance)
        _prepare_scheduled_rows(batch, simulation.compiled, simulation.environment_bindings,
            float(step), simulation.constants, simulation.temporal_streams,
            simulation.output_retention, shared, performance)
    end
    rows = reduce(vcat, segments)
    started_at = _runtime_performance_start(performance)
    _run_prepared_batch!(rows, executor, performance, segments)
    _runtime_performance_finish!(performance, :scientific_kernel_execution, started_at)
    for batch in pool
        _publish_scheduled_batch!(batch, float(step), performance)
    end
    _runtime_performance_count!(performance, :application_groups_considered, length(pool))
    _runtime_performance_count!(performance, :application_groups_visited, length(pool))
    _runtime_performance_count!(performance, :execution_batches_visited, length(pool))
    _runtime_performance_count!(performance, :execution_targets_visited, length(rows))
    return nothing
end
