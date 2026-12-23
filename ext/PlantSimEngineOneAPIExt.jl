module PlantSimEngineOneAPIExt

import oneAPI
import KernelAbstractions as KA

function active_backend()
    backend = oneAPI.oneAPIBackend()
    return KA.functional(backend) === true ? backend : nothing
end

end
