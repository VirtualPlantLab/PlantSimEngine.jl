module PlantSimEngineCUDAExt

import CUDA
import KernelAbstractions as KA

function active_backend()
    backend = CUDA.CUDABackend()
    return KA.functional(backend) === true ? backend : nothing
end

end
