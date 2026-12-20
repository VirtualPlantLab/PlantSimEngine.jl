# Inputs and simulations for the interactive comparison on the home page.
module LightDemo

using Dates, DataFrames, PlantMeteo, PlantSimEngine, PlantSimEngine.Examples
import JSON

# Six illustrative leaf carbon masses (g C) on two plants occupying 1 m².
function leaf_areas(day)
    masses = (12, 9, 6, 8, 7, 3) .+ day .* (2, 1.5, 1, 1.5, 1, 0.5)
    leaves = [
        Object(Symbol("leaf_", i); parent=i <= 3 ? :a : :b, scale=:Leaf, status=Status(carbon_biomass=mass))
        for (i, mass) in enumerate(masses)
    ]
    model = CompositeModel(
        Object(:plot; scale=:Plot),
        Object(:a; scale=:Plant, parent=:plot),
        Object(:b; scale=:Plant, parent=:plot),
        leaves...;
        applications=(
            ModelSpec(ToyLeafSurfaceModel(0.02); name=:leaf, on=Many(scale=:Leaf)),
            ModelSpec(ToyPlantLeafSurfaceModel(); name=:plant, on=Many(scale=:Plant),
                inputs=(:leaf_surfaces => Many(scale=:Leaf, within=Subtree(), application=:leaf, var=:surface),)),
            ModelSpec(ToyLAIfromLeafAreaModel(1.0); name=:plot, on=One(scale=:Plot),
                inputs=(:plant_surfaces => Many(scale=:Plant, within=Subtree(), application=:plant, var=:surface),)),
        ),
    )
    sim = run!(model; steps=1, outputs=:none)
    areas = [final_state(sim, id).surface for id in (:a, :b)]
    lai = final_state(sim, :plot).LAI
    @assert areas ≈ [sum(masses[1:3]), sum(masses[4:6])] .* 0.02
    @assert lai ≈ sum(areas) # 1 m² of ground
    return masses, areas, lai
end

# Fluxes are W m⁻² of ground. Integrate the model's µmol m⁻² s⁻¹
# over each interval and report mol photons m⁻² of ground.
function absorbed(lai, fluxes, duration)
    environment = [(Ri_PAR_f=flux, duration=duration) for flux in fluxes]
    model = CompositeModel(Beer(0.6); status=(LAI=lai,), environment)
    sim = run!(model; steps=length(fluxes), outputs=:all)
    rows = collect_outputs(sim; sink=DataFrame)
    return rows[rows.variable .== :aPPFD, :value] .* (Dates.value(Second(duration)) / 1e6)
end

function compare_light(lai, daily_flux, hourly_flux)
    daily = only(absorbed(lai, (daily_flux,), Day(1)))
    hourly = absorbed(lai, hourly_flux, Hour(1))
    # Two equal areas. This imposed contrast preserves the mean LAI.
    sparse, dense = 0.4 * lai, 1.6 * lai
    patchy = (absorbed(sparse, hourly_flux, Hour(1)) .+ absorbed(dense, hourly_flux, Hour(1))) ./ 2
    @assert sum(hourly) ≈ daily
    @assert all(0 .<= patchy .<= hourly)
    return (; lai, sparse, dense, daily, hourly, patchy)
end

function write_data(weather, thermal_time, canopy_lai, canopy_absorption)
    # Use the same days and canopy run as the seasonal figure. Hourly values
    # are illustrative. Normalize the profile to conserve the supplied energy.
    daylight = [max(0.0, sinpi((h + 0.5 - 5) / 14)) for h in 0:23]
    profile = daylight .* (24 / sum(daylight))
    surveys = (1.12, 2.25, 3.80)
    days = map(0:20) do day
        i = 172 + day
        date = Date(weather[i].date)
        @assert date == Date(2021, 6, 21) + Day(day)
        masses, areas, leaf_lai = leaf_areas(day)
        # Hold the last weekly sample, including the day it was taken.
        sample_day = date - Day(day % 7)
        sample = surveys[1 + day ÷ 7]
        flux = weather[i].Ri_PAR_f
        hourly_flux = profile .* flux
        incoming = hourly_flux .* (PlantMeteo.Constants().J_to_umol * 3600 / 1e6)
        results = [compare_light(lai, flux, hourly_flux) for lai in (canopy_lai[i], leaf_lai, sample)]
        @assert first(results).daily ≈ canopy_absorption[i]
        @assert all(all(row.hourly .<= incoming) for row in results)
        (; date=string(date), sample_day=string(sample_day), thermal=thermal_time[i],
            masses, sample, flux, hourly_flux, incoming, areas, results)
    end
    # Keep the native results as a reference and for browsers without Wasm.
    write("light-data.js", "export default ", JSON.json(days), ";\n")
end

end
