# Look up extensions at run time, so import order does not matter. Probing a
# driver here never loads one, and does not run on the ordinary CPU path.
const _GPU_EXTENSIONS = (
    Metal=:PlantSimEngineMetalExt,
    CUDA=:PlantSimEngineCUDAExt,
    AMDGPU=:PlantSimEngineAMDGPUExt,
    oneAPI=:PlantSimEngineOneAPIExt,
)

function _loaded_gpu(name::Symbol)
    haskey(_GPU_EXTENSIONS, name) || return nothing
    ext = Base.get_extension(@__MODULE__, _GPU_EXTENSIONS[name])
    return isnothing(ext) ? nothing : ext.active_backend()
end

"""
    PlantSimEngine.available_devices()

Return `:CPU` and the names of functional GPU backends whose optional
extensions have loaded. Each name represents its driver's current device.
This does not enumerate physical cards or load a driver. If more than one
driver is active, select one explicitly, e.g. `PlantSimEngine.GPU(:CUDA)`.
"""
available_devices() = (:CPU, (name for name in keys(_GPU_EXTENSIONS)
                                if !isnothing(_loaded_gpu(name)))...)

function _unique_gpu(lookup, names)
    selected = nothing
    for name in names
        backend = lookup(name)
        isnothing(backend) && continue
        isnothing(selected) || throw(ArgumentError(
            "Multiple GPU backends are available. Choose one with GPU(:$name) or Auto(backend=:$name)."))
        selected = backend
    end
    return selected
end

_resolve_gpu(::Nothing) = _unique_gpu(_loaded_gpu, keys(_GPU_EXTENSIONS))
function _resolve_gpu(name::Symbol)
    backend = _loaded_gpu(name)
    isnothing(backend) && throw(ArgumentError(
        "GPU backend :$name is unavailable. Import the corresponding driver and check PlantSimEngine.available_devices()."))
    return backend
end

# Explicit backend objects also allow external model packages to implement
# their own device methods without joining the built-in discovery list.
_resolve_gpu(backend) = backend
_resolve_gpu(::CPU) = throw(ArgumentError("Use CPU() directly for CPU batches."))
@inline _resolve_batch_executor(executor::Union{Nothing,CPU}) = executor
function _resolve_batch_executor(executor::GPU)
    backend = _resolve_gpu(executor.backend)
    if isnothing(backend) && executor.strict
        throw(ArgumentError("No GPU backend is available. Import a GPU driver before using GPU(strict=true)."))
    end
    return GPU(backend; strict=executor.strict)
end
_resolve_batch_executor(executor::Auto) =
    Auto(; min_batch_size=executor.min_batch_size, backend=_resolve_gpu(executor.backend))

"""
    PlantSimEngine.gpu_device_key(backend)

Return a workspace key for the backend and its current device. Include this
in the key for device buffers passed to [`batch_workspace!`](@ref).
"""
function gpu_device_key end

"""
    PlantSimEngine.gpu_vector(backend, T, n)

Allocate a vector of `n` elements of type `T` on a KernelAbstractions backend.
An optional driver extension can specialize the storage mode.
"""
function gpu_vector end
