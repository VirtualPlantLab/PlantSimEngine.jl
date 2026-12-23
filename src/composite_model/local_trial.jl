# Keep the host owner for its current child bindings and evaluation stamp.
# Only the numerical projection of model and status belongs on the device.
struct LocalTrial{T,C}
    owner::T
    context::C
end

# Keep only target owners and their local calls. Never retain the
# invocation's synchronized context in the cache.
struct BoundTrial{T,C<:NamedTuple}
    owner::T
    calls::C
end
BoundTrial(owner) = BoundTrial(owner, NamedTuple())

@inline function Base.getproperty(trial::Union{LocalTrial,BoundTrial}, name::Symbol)
    owner = getfield(trial, :owner)
    name === :model && return owner.model
    name === :status && return owner.status_view.status
    return getfield(trial, name)
end
Base.propertynames(::BoundTrial, private::Bool=false) =
    private ? (:model, :status, :calls, :owner) : (:model, :status, :calls)
Base.propertynames(::LocalTrial, private::Bool=false) =
    private ? (:model, :status, :owner, :context) : (:model, :status)

"""
    PlantSimEngine.local_trial(context, name::Symbol)
    PlantSimEngine.local_trial(parent::LocalTrial, name::Symbol)

Inspect a manual `One` call on the same object without running it. Returns
an invocation-scoped view with `model` and `status`, or `nothing` when the
call cannot use the shared local state. A trial must use the caller's
sampled environment, write only shared outputs and never publish. Inspect
all nested calls and decline the batch if any required trial is unavailable.

Use the view only on the host. Call [`record_trial!`](@ref) for each trial
executed by the batch before writing the results to the live status.
"""
@inline local_trial(parent::LocalTrial, name::Symbol) =
    local_trial(parent.context, name)

@inline function local_trial(context::RunContext, name::Symbol)
    isempty(context.bound_inputs) || return nothing
    _trial_local_outputs(context.application) || return nothing
    return _local_trial(context.calls, context, name)
end

@inline _trial_local_outputs(app) =
    isempty(_model_environment_output_names(app)) &&
    isempty(_model_distributed_output_names(app)) &&
    _model_canonical_output_names(app) == _model_output_names(app)

@inline _local_trial(::Tuple{}, context, name) = nothing
@inline function _local_trial(calls::Tuple, context, name)
    targets = first(calls)
    binding = targets.binding
    if _compiled_call_name(binding) !== name
        return _local_trial(Base.tail(calls), context, name)
    end
    _compiled_call_mode(binding) === :manual || return nothing
    binding.selector isa One && binding.matcher.scope isa Self || return nothing
    targets = _synchronized_named_call(targets, context, name)
    batch = _single_local_call_batch(targets, _materialize_call_execution_batches!(targets))
    isnothing(batch) && return nothing
    child = batch.application
    _trial_local_outputs(child) || return nothing
    # Only the parent publishes. Every trial output must survive its write-back.
    all(in(_model_output_names(context.application)), _model_output_names(child)) || return nothing
    target = first(batch.targets)
    target.object_id == context.object_id && !target.call_context_cache.in_use || return nothing
    isempty(target.input_bindings) && isempty(target.bound_inputs) &&
        isempty(target.status_view.private_outputs) || return nothing
    target.context isa RunContext || return nothing
    # A retained target can have a stale prototype after a lifecycle change.
    # Ask the normal call cache for the current descendant bindings. This
    # only prepares a context, without evaluating or stamping the child.
    trial_context = _prepare_cached_call_context!(
        target.call_context_cache, true, context.compiled, context.environment_bindings,
        child, target.object_id, target.bound_inputs, target.output_targets, target.call_bindings,
        context.temporal_streams, context.output_retention, context.time,
        context.constants, false, context.environment)
    trial_context isa typeof(target.context) || return nothing
    return LocalTrial(target, trial_context)
end

"""
    PlantSimEngine.record_trial!(trial::LocalTrial)

Record a successful unpublished local execution on the calling task. This
invalidates earlier evaluations of that target and updates any enclosing
evaluation. Record each executed descendant once before writing results.
"""
@inline function record_trial!(trial::LocalTrial)
    _record_call_execution!(trial.owner.call_context_cache)
    return nothing
end

_trial_path(parent, ::Tuple{}) = ()
function _trial_path(parent, path::Tuple)
    trial = local_trial(parent, first(path))
    isnothing(trial) && return nothing
    children = _trial_path(trial, Base.tail(path))
    isnothing(children) && return nothing
    return (BoundTrial(trial.owner), children...)
end

# A missing path requests the entire resolved tree. Even a root without
# children must be able to use the kernel's private scalar state.
_trial_path(context, ::Nothing) = nothing
function _trial_path(context::RunContext, ::Nothing)
    isempty(context.bound_inputs) || return nothing
    _trial_local_outputs(context.application) || return nothing
    return _bound_trials(context, context.calls)
end

_bound_trials(context, ::Tuple{}) = NamedTuple()
function _bound_trials(context, calls::Tuple)
    # The compiled binding carries the call name as a type parameter.
    # Start at the current sibling to avoid searching the tuple again.
    name = _compiled_call_name(first(calls).binding)
    trial = _local_trial(calls, context, name)
    isnothing(trial) && return nothing
    children = _bound_trials(trial.context, trial.context.calls)
    isnothing(children) && return nothing
    siblings = _bound_trials(context, Base.tail(calls))
    isnothing(siblings) && return nothing
    node = BoundTrial(trial.owner, children)
    return merge(NamedTuple{(name,)}((node,)), siblings)
end

# A target leased by a reentrant call is unavailable for this invocation.
# Its execution stamp and live status belong to the same compiled owner.
@inline _trial_path_available(::Tuple{}, id) = true
@inline function _trial_path_available(path::Tuple, id)
    trial = first(path)
    return trial.owner.object_id == id && !trial.owner.call_context_cache.in_use &&
           _trial_path_available(values(trial.calls), id) &&
           _trial_path_available(Base.tail(path), id)
end

function _available_trial_paths(batch, paths)
    for i in eachindex(batch)
        _trial_path_available(values(paths[i]), batch[i].object_id) || return nothing
    end
    return paths
end

"""
    PlantSimEngine.local_trials(batch)
    PlantSimEngine.local_trials(batch, (:photosynthesis, :stomatal_conductance))

Inspect the resolved local hard calls of each [`ModelBatch`](@ref) row.
Without a path each result is a named tuple of all child calls. A child
exposes its `model`, live `status` and nested `calls`. A leaf has empty
`calls`. With a path each result is a flat tuple of handles in path order.
Return `nothing` if any requested link cannot use the local trial contract
described by [`local_trial`](@ref).

A scheduled batch keeps the validated bindings per row until its bindings or
the requested path change. Manual batches and pools prepare fresh paths.
Treat the result as read-only and use it only in this invocation. Read
current inputs and weather on every step. After validating the complete
batch, call [`record_trials!`](@ref) once before writing results. Use the
whole tree only if all its calls execute as unpublished local trials.
"""
function local_trials(batch::ModelBatch, path::Union{Nothing,Tuple{Symbol,Vararg{Symbol}}}=nothing)
    state = batch.owner
    signature = _batch_signature(batch, path)
    cached = isnothing(state) ? nothing : state.local_trials
    paths = if !isnothing(cached) && cached.signature == signature
        sources = _batch_sources(cached.layout, batch)
        isnothing(sources) && return _available_trial_paths(batch, cached.paths)
        _refresh_trial_paths(batch, path, cached.paths, sources)
    else
        map(row -> _trial_path(row.context, path), batch)
    end
    any(isnothing, paths) && return nothing
    if !isnothing(state)
        state.local_trials = (; signature, paths, layout=_batch_layout(batch))
    end
    return _available_trial_paths(batch, paths)
end

"""
    PlantSimEngine.kernel_tree(project, model, calls::NamedTuple)

Build a [`KernelModel`](@ref) from the resolved calls of one row returned by
[`local_trials`](@ref) without a path. Apply `project` to each model, including
the root. A projection accepting `project(model, call_names)` can also
check the tuple of bound child names before accepting that model.
The projection should return immutable device parameters or
`nothing` for unsupported models. A missing or non-isbits projection at
any depth declines the whole tree by returning `nothing`.

Use `kernel_tree(identity, batch[i].model, trials[i])` when the models
already contain only device-compatible parameters.
"""
function kernel_tree(project::F, model, calls::NamedTuple) where {F}
    names = keys(calls)
    projected = applicable(project, model, names) ? project(model, names) : project(model)
    !isnothing(projected) && isbits(projected) || return nothing
    children = map(calls) do trial
        kernel_tree(project, trial.model, trial.calls)
    end
    any(isnothing, children) && return nothing
    return KernelModel(projected, children)
end

function _refresh_trial_paths(batch, path, previous, sources)
    return map(batch, sources) do row, source
        iszero(source) ? _trial_path(row.context, path) : previous[source]
    end
end

"""
    PlantSimEngine.record_trials!(paths)

Record one successful unpublished execution per child in [`local_trials`](@ref).
Use this only when every path ran. Update the same execution stamps and
enclosing evaluation as [`record_trial!`](@ref).
"""
function record_trials!(paths::AbstractVector)
    frame = _active_call_evaluation()
    for path in paths
        _record_trial_path!(values(path), frame)
    end
    return nothing
end

# Preserve the concrete owner type at each depth. Iterating over a tuple
# of different child types introduces dynamic dispatch for every leaf.
@inline _record_trial_path!(::Tuple{}, frame) = nothing
@inline function _record_trial_path!(path::Tuple, frame)
    trial = first(path)
    _record_call_execution!(trial.owner.call_context_cache, frame)
    _record_trial_path!(values(trial.calls), frame)
    return _record_trial_path!(Base.tail(path), frame)
end
