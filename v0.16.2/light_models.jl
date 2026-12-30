# WebAssembly entry points for the home page. Each calls the same run! method
# as the reference CompositeModel. These models do not use a RunContext.
module LightModels

using PlantMeteo, PlantSimEngine, PlantSimEngine.Examples

const CONSTANTS = (J_to_umol=PlantMeteo.Constants().J_to_umol,)
const CANOPY = ToyLAIModel()

function thermal_lai(thermal_time)
    status = Status(TT_cu=thermal_time, LAI=0.0)
    run!(CANOPY, status, nothing, CONSTANTS, nothing)
    return status.LAI
end

# Incident flux in W m⁻². Integrate absorbed PPFD over the interval in seconds.
function absorbed(lai, flux, k, seconds)
    status = Status(LAI=lai, aPPFD=0.0)
    run!(Beer(k), status, (Ri_PAR_f=flux,), CONSTANTS, nothing)
    return status.aPPFD * seconds / 1e6
end

end
