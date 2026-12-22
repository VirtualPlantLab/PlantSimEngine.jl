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
batches. The threshold is inclusive and applies to each current execution batch.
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

An invocation-scoped, ordered vector of independent targets for one application
and concrete model type `M`. Each row provides `model`, `object_id`, `status`,
`environment`, `constants` and `context`. Read parameters from **each** model.
Statuses are the same live views used by scalar kernels. Do not retain rows or
contexts after returning.
"""
struct ModelBatch{M,R} <: AbstractVector{R}
    rows::Vector{R}
end
ModelBatch{M}(rows::Vector{R}) where {M,R} = ModelBatch{M,R}(rows)
Base.size(batch::ModelBatch) = size(batch.rows)
Base.IndexStyle(::Type{<:ModelBatch}) = IndexLinear()
Base.getindex(batch::ModelBatch, i::Int) = batch.rows[i]

"""
    PlantSimEngine.run_batch!(batch::PlantSimEngine.ModelBatch{<:MyModel}, executor)

Optional alternative to the model's scalar `run!`. Specialize on `CPU` or `GPU`.
Implement this only for independent targets. All rows are prepared before the
kernel runs. Write each row's declared outputs, finish any device work and
return `nothing`. PlantSimEngine publishes afterwards. Do not change topology,
rely on inter-row writes, or commit shared environment state in a batch kernel.
Kernel errors propagate without a retry.
"""
function run_batch! end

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

function _run_prepared_batch!(rows, executor, performance=nothing)
    batch = ModelBatch{typeof(first(rows).model)}(rows)
    if !batch_available(batch, executor)
        if executor isa GPU && applicable(run_batch!, batch, CPU())
            return _run_prepared_batch!(rows, CPU(), performance)
        end
        for row in rows
            run!(row.model, row.status, row.environment, row.constants, row.context)
        end
        return nothing
    end
    run_batch!(batch, executor)
    _runtime_performance_count!(performance,
        executor isa GPU ? :scheduled_gpu_batches : :scheduled_cpu_batches)
    return nothing
end

function _execute_scheduled_batch!(executor, batch, compiled, env_bindings, time,
    constants, temporal_streams, output_retention, shared_environment, performance)
    rows = map(batch.targets) do target
        status, environment, context = _prepare_scheduled_target!(
            compiled, env_bindings, batch.application, target, time, constants,
            temporal_streams, output_retention, shared_environment, performance)
        _batch_row(target, status, environment, constants, context, shared_environment)
    end
    started_at = _runtime_performance_start(performance)
    _run_prepared_batch!(rows, executor, performance)
    _runtime_performance_finish!(performance, :scientific_kernel_execution, started_at)
    if batch.output_publication.enabled
        started_at = _runtime_performance_start(performance)
        for target in batch.targets
            isempty(target.output_bindings) || _model_publish_runtime_outputs!(target.output_bindings, time)
        end
        _runtime_performance_finish!(performance, :output_publication, started_at)
    end
    return nothing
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
