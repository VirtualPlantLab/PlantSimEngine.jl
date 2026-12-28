"""
    PlantSimEngine.CPU()

Use a CPU `run_batch!` method, an eligible [`cpu_batch`](@ref) declaration or ordinary scalar execution, in that order.
The default `run!(scene)` keeps scalar execution even when batch methods are loaded.
"""
struct CPU end

"""
    PlantSimEngine.GPU(; backend=nothing, strict=false)
    PlantSimEngine.GPU(backend; strict=false)

Prefer a device implementation supplied by the model package. Try the CPU batch
method and then the scalar kernel when no device method is available. The engine
does not load a GPU library, transfer arrays or change numeric precision.

Import the driver before `run!`. A single functional driver from
`PlantSimEngine.available_devices()` is selected automatically. Choose a
driver explicitly with e.g. `GPU(:CUDA)` when several are available, or
pass a concrete backend. Without a driver, strict mode fails before setup.

Set `strict=true` to reject fallback when a GPU method declines a batch. Models
without a matching GPU method can still run on the CPU in a mixed scene. Each
nonempty `run!` or `continue!` must complete at least one GPU batch, scheduled or
called manually. This last check happens after execution and does not roll back
changes to state. It is skipped for `steps=0`.
"""
struct GPU{B}
    backend::B
    strict::Bool
    accepted::Union{Nothing,Base.RefValue{Int}}
end
GPU(backend; strict::Bool=false) = GPU(backend, strict, nothing)
GPU(; backend=nothing, strict::Bool=false) = GPU(backend; strict)

# Never share a counter between simulations, even if they use the same GPU
# preference. Strict mode does not require the performance instrumentation.
@inline _track_batch_executor(executor) = executor
@inline _track_batch_executor(executor::GPU) =
    executor.strict ? GPU(executor.backend, true, Ref(0)) : executor
@inline _gpu_batch_count(executor) = 0
@inline _gpu_batch_count(executor::GPU) = isnothing(executor.accepted) ? 0 : executor.accepted[]
@inline _check_gpu_execution(executor, before, steps) = nothing
@inline function _check_gpu_execution(executor::GPU, before, steps)
    if executor.strict && steps > 0 && _gpu_batch_count(executor) == before
        throw(ArgumentError("No GPU batch ran during this advance. " *
            "Check the loaded GPU extensions and the models scheduled for these steps."))
    end
    return nothing
end

"""
    PlantSimEngine.Auto(; min_batch_size=1, backend=nothing)

Try `GPU(backend)` on batches of at least `min_batch_size` targets and `CPU()` on smaller
batches. The threshold is inclusive and counts all targets in a compatible
GPU batch, including applications combined through [`batch_key`](@ref).
"""
struct Auto{B}
    min_batch_size::Int
    backend::B
    function Auto(; min_batch_size::Integer=1, backend=nothing)
        min_batch_size > 0 || throw(ArgumentError("min_batch_size must be positive"))
        new{typeof(backend)}(Int(min_batch_size), backend)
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
struct ModelBatch{M,R,V<:AbstractVector{R}} <: AbstractVector{R}
    rows::V
    owner::Union{Nothing,ExecutionBatchContextState}
end
ModelBatch{M}(rows::V, owner=nothing) where {M,V<:AbstractVector} =
    ModelBatch{M,eltype(V),V}(rows, owner)
Base.size(batch::ModelBatch) = size(batch.rows)
Base.IndexStyle(::Type{<:ModelBatch}) = IndexLinear()
Base.@propagate_inbounds Base.getindex(batch::ModelBatch, i::Int) = batch.rows[i]

# A workspace and its local trials may be requested on different steps (e.g.
# Auto switches backend). Track changes since each cache's last successful use.
mutable struct BatchLayout{I}
    ids::Vector{I}
    dirty::Union{Nothing,Set{I}}
end
_batch_layout(batch) = BatchLayout(map(row -> row.object_id, batch), nothing)
_batch_signature(batch, key) = (eltype(batch), key)

function _mark_batch_layout!(layout::BatchLayout{I}, changed) where {I}
    # Even an empty set asks for a membership check. A run can be split,
    # merged, or reused for a different range of the same cohort.
    dirty = isnothing(layout.dirty) ? (layout.dirty = Set{I}()) : layout.dirty
    ids = layout.ids
    # Only previous members can become stale. Both lists are in object order.
    if length(changed) <= length(ids)
        for id in changed
            first(_sorted_object_id_position(ids, id)) && push!(dirty, id)
        end
    else
        for id in ids
            first(_sorted_object_id_position(changed, id)) && push!(dirty, id)
        end
    end
    return nothing
end

# Keep heterogeneous workspace access unreachable for scalar-only execution.
_uses_batch_caches(storage) = false
_uses_batch_caches(storage::RuntimeStorage) = !isnothing(storage.executor)

function _mark_batch_changes!(state, changed)
    state.cpu_plan = nothing
    if isnothing(changed)
        # No trustworthy target delta (e.g. full rebind).
        state.workspace = nothing
        state.local_trials = nothing
    else
        isnothing(state.workspace) || _mark_batch_layout!(state.workspace.layout, changed)
        isnothing(state.local_trials) || _mark_batch_layout!(state.local_trials.layout, changed)
    end
    return nothing
end

function _batch_sources(layout::BatchLayout, batch)
    ids, dirty = layout.ids, layout.dirty
    same = length(ids) == length(batch)
    isnothing(dirty) && same && return nothing
    sources = Vector{Int}(undef, length(batch))
    cursor = 1
    for i in eachindex(batch)
        id = batch[i].object_id
        if !isnothing(dirty) && id in dirty
            source = 0
        elseif cursor <= length(ids) && ids[cursor] == id
            source = cursor
        else
            found, position = _sorted_object_id_position(ids, id)
            source = found ? position : 0
        end
        sources[i] = source
        same &= source == i
        iszero(source) || (cursor = source + 1)
    end
    same || return sources
    layout.dirty = nothing
    return nothing
end

"""
    PlantSimEngine.batch_workspace!(allocate, batch::ModelBatch, key; update=nothing)

Request reusable scratch storage inside `run_batch!`. For a scheduled batch
from one application, retain one workspace in the simulation. Include the
backend, device and array layout in the key. A different key or row type,
or a refresh without reliable change information, calls `allocate()` again.
Manual calls and pools of applications allocate temporary storage.

When rows change, the default is to allocate again. Optionally supply
`update(previous, sources)` returning the refreshed workspace. For current
row `i`, `sources[i]` is its previous one-based index, or zero for a new
object or changed bindings. Discard old rows absent from `sources`.
The indices refer to the last use of this workspace, even across skipped steps.

Always fill live inputs from the current rows. Never store statuses, contexts
or local trial views here.
"""
function batch_workspace!(allocate::F, batch::ModelBatch, key; update=nothing) where {F}
    state = batch.owner
    isnothing(state) && return allocate()
    signature = _batch_signature(batch, key)
    cached = state.workspace
    buffers = if isnothing(cached) || !isequal(cached.signature, signature)
        allocate()
    else
        sources = _batch_sources(cached.layout, batch)
        isnothing(sources) && return cached.buffers
        # A throwing in-place update must never leave a reusable partial result.
        state.workspace = nothing
        isnothing(update) ? allocate() : update(cached.buffers, sources)
    end
    state.workspace = (; signature, buffers, layout=_batch_layout(batch))
    return buffers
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
@inline function _batch_executor(storage::RuntimeStorage, batch)
    executor = _select_batch_executor(storage.executor, batch.targets)
    if isnothing(executor) && storage isa FixedRuntimeStorage &&
       storage.executor isa CPU && !isempty(batch.targets)
        return cpu_batch(typeof(first(batch.targets).model))
    end
    return executor
end
@inline _select_batch_executor(::Nothing, targets) = nothing

function _select_batch_executor(executor::BatchExecutor, targets)
    isempty(targets) && return nothing
    M = typeof(first(targets).model)
    if executor isa GPU || (executor isa Auto && length(targets) >= executor.min_batch_size)
        gpu = executor isa GPU ? executor : GPU(executor.backend)
        _has_batch_method(M, gpu) && return gpu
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
        if executor isa GPU && executor.strict
            throw(ArgumentError("The GPU method for $(typeof(first(batch).model)) " *
                "declined a batch of $(length(batch)) targets. CPU fallback is disabled in strict mode."))
        end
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
    if executor isa GPU && !isnothing(executor.accepted)
        executor.accepted[] += 1
    end
    _runtime_performance_count!(performance,
        executor isa GPU ? :scheduled_gpu_batches : :scheduled_cpu_batches)
    return nothing
end

# Shared weather and constants can be large. Keep a single copy for this
# invocation and project rows from the live targets as the kernel reads them.
struct _SharedBatchRows{R,T,E,C} <: AbstractVector{R}
    targets::T
    environment::E
    constants::C
end
Base.size(rows::_SharedBatchRows) = size(rows.targets)
Base.IndexStyle(::Type{<:_SharedBatchRows}) = IndexLinear()
@inline _shared_row(target, environment, constants) =
    (; target.object_id, target.model, status=target.status_view.status,
        environment, constants, target.context)
function _shared_batch_rows(targets::T, environment::E, constants::C) where {T,E,C}
    R = typeof(_shared_row(first(targets), environment, constants))
    return _SharedBatchRows{R,T,E,C}(targets, environment, constants)
end
Base.@propagate_inbounds function Base.getindex(rows::_SharedBatchRows, i::Int)
    return _shared_row(rows.targets[i], rows.environment, rows.constants)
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
    targets = batch.targets
    rows = if !(shared_environment isa UnspecifiedModelEnvironment) &&
              isconcretetype(eltype(targets)) && first(targets).context isa RunContext
        # Materialize all temporal inputs before any model can write an output.
        for target in targets
            _prepare_scheduled_target!(compiled, env_bindings, batch.application, target,
                time, constants, temporal_streams, output_retention, shared_environment, performance)
        end
        _shared_batch_rows(targets, shared_environment, constants)
    else
        _prepare_scheduled_rows(batch, compiled, env_bindings, time,
            constants, temporal_streams, output_retention, shared_environment, performance)
    end
    started_at = _runtime_performance_start(performance)
    _run_prepared_batch!(rows, executor, performance, nothing, batch.context_state)
    _runtime_performance_finish!(performance, :scientific_kernel_execution, started_at)
    return _publish_scheduled_batch!(batch, time, performance)
end

function _prepare_call_rows(targets, batch, publish, sampled, environment, frame)
    rows = batch.targets
    head = first(rows)
    # A homogeneous fixed cohort can expose the leased contexts directly.
    # A spatial sampler or a transient context needs its own value per row.
    if targets.temporal_streams isa FixedRuntimeStorage && isconcretetype(eltype(rows)) &&
       head.context isa RunContext && typeof(head.context.environment) === typeof(environment) &&
       (!(sampled isa UnspecifiedModelEnvironment) ||
        (environment isa NoEnvironmentOverride &&
         (isnothing(head.environment_binding) || head.environment_binding.backend isa GlobalConstant)))
        head.call_context_cache.in_use = true
        shared, _ = _prepare_call_batch_row!(
            targets, batch.application, head, publish, sampled, environment, frame)
        for target in Iterators.drop(rows, 1)
            target.call_context_cache.in_use = true
            _prepare_call_batch_row!(targets, batch.application, target, publish, shared, environment, frame)
        end
        return _shared_batch_rows(rows, shared, targets.constants)
    end
    return map(rows) do target
        target.call_context_cache.in_use = true
        value, context = _prepare_call_batch_row!(
            targets, batch.application, target, publish, sampled, environment, frame)
        _batch_row(target, target.status_view.status, value, targets.constants, context, sampled)
    end
end

# The caller owns the publication decision. Hold every context lease until the
# kernel and any staging into an evaluate_call! frame have finished.
function _execute_call_batch!(executor, targets, batch, publish, sampled_environment, environment, frame)
    try
        rows = _prepare_call_rows(targets, batch, publish, sampled_environment, environment, frame)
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
    executor = if requested isa Auto
        gpu = GPU(requested.backend)
        _has_batch_method(M, gpu) ? gpu : CPU()
    else
        requested
    end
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
