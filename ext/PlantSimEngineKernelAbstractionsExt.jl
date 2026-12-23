module PlantSimEngineKernelAbstractionsExt

import PlantSimEngine as PSE
import KernelAbstractions as KA
using KernelAbstractions: @kernel, @index, @private

function PSE._resolve_gpu(backend::KA.Backend)
    backend isa KA.CPU && throw(ArgumentError("Use PlantSimEngine.CPU() for CPU batches."))
    KA.functional(backend) === false && throw(ArgumentError("The selected backend is unavailable."))
    return backend
end
PSE.gpu_device_key(backend::KA.Backend) = (backend, KA.device(backend))
PSE.gpu_vector(backend::KA.Backend, ::Type{T}, n::Int) where {T} =
    KA.allocate(backend, T, (n,))

@kernel function _model_kernel!(outputs, rows, constants, names)
    # The storage lifetime is a single work item. A mutable heap object here
    # would exhaust the device allocation pool over repeated launches.
    storage = @private fieldtype(eltype(rows), :status) (1,)
    i = @index(Global, Linear)
    @inbounds begin
        row = rows[i]
        outputs[i] = PSE.kernel_step!(storage, row.model, row.status, row.environment, constants, names)
    end
end

function PSE.run_kernel!(outputs::AbstractVector, rows::AbstractVector, constants, names::Val;
    workgroupsize=128)
    Base.require_one_based_indexing(outputs, rows)
    length(outputs) == length(rows) || throw(DimensionMismatch("Expected one output per row"))
    isempty(rows) && return outputs
    backend = KA.get_backend(rows)
    KA.get_backend(outputs) == backend || throw(ArgumentError("Input and output backends must match"))
    _model_kernel!(backend, workgroupsize)(outputs, rows, constants, names; ndrange=length(rows))
    KA.synchronize(backend)
    return outputs
end

include("kernel_batch.jl")

end
