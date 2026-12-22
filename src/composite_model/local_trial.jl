# Keep the host owner for its current child bindings and evaluation stamp.
# Only the numerical projection of model and status belongs on the device.
struct LocalTrial{T,C}
    owner::T
    context::C
end

@inline function Base.getproperty(trial::LocalTrial, name::Symbol)
    owner = getfield(trial, :owner)
    name === :model && return owner.model
    name === :status && return owner.status_view.status
    return getfield(trial, name)
end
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
