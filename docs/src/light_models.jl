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

function leaf_area(mass)
    status = Status(carbon_biomass=mass, surface=0.0)
    run!(ToyLeafSurfaceModel(0.02), status, nothing, CONSTANTS, nothing)
    return status.surface
end

function plant_area(a, b, c)
    areas = [leaf_area(a), leaf_area(b), leaf_area(c)]
    status = Status(leaf_surfaces=areas, surface=0.0)
    run!(ToyPlantLeafSurfaceModel(), status, nothing, CONSTANTS, nothing)
    return status.surface
end

function plot_lai(a, b)
    status = Status(plant_surfaces=[a, b], total_surface=0.0, LAI=0.0)
    run!(ToyLAIfromLeafAreaModel(1.0), status, nothing, CONSTANTS, nothing)
    return status.LAI
end

# Incident flux in W m⁻². Integrate absorbed PPFD over the interval in seconds.
function absorbed(lai, flux, k, seconds)
    status = Status(LAI=lai, aPPFD=0.0)
    run!(Beer(k), status, (Ri_PAR_f=flux,), CONSTANTS, nothing)
    return status.aPPFD * seconds / 1e6
end

end
