module PlantSimEngineMetalExt

import Metal
import KernelAbstractions as KA
import PlantSimEngine as PSE

function active_backend()
    backend = Metal.MetalBackend()
    return KA.functional(backend) === true ? backend : nothing
end

# Use shared memory for the repeatedly updated host/device staging columns.
PSE.gpu_device_key(backend::Metal.MetalBackend) = (backend, Metal.device())
PSE.gpu_vector(backend::Metal.MetalBackend, ::Type{T}, n::Int) where {T} =
    KA.allocate(backend, T, (n,); unified=true)

end
