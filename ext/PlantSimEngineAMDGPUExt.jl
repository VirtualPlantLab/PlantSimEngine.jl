module PlantSimEngineAMDGPUExt

import AMDGPU
import KernelAbstractions as KA

function active_backend()
    backend = AMDGPU.ROCBackend()
    return KA.functional(backend) === true ? backend : nothing
end

end
