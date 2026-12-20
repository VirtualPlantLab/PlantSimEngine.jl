# Installing PlantSimEngine

[Install Julia](https://julialang.org/downloads/) and start it in the folder
where you keep your projects. At the Julia prompt (the **REPL**), create a
separate environment for your simulation and install the released packages.

```julia
using Pkg
Pkg.activate("my_simulation")
Pkg.add(["PlantSimEngine", "PlantMeteo", "DataFrames", "CairoMakie"])
```

PlantMeteo supplies weather data, DataFrames organizes the results, and
CairoMakie draws the tutorial figures. Julia records your dependencies in
`my_simulation/Project.toml` and their exact versions in `my_simulation/Manifest.toml`.
Keep both files with your simulation.

To reopen the project, start Julia in the same parent folder and run
`using Pkg` followed by `Pkg.activate("my_simulation")`. You only need to
install the packages once.

Projects that still use the mapping API from v0.14 can follow the
[v0.14.1 manual](https://VirtualPlantLab.github.io/PlantSimEngine.jl/v0.14.1/).

!!! note "Development documentation and pull request previews"
    To follow the development manual, use a separate project in a fresh
    Julia session. For a pull request preview, replace `"main"` with the
    branch name or commit hash of that pull request.

    ```julia
    using Pkg
    Pkg.activate("my_simulation_dev")
    Pkg.add(url="https://github.com/VirtualPlantLab/PlantSimEngine.jl", rev="main")
    Pkg.add(["PlantMeteo", "DataFrames", "CairoMakie"])
    ```

## First Simulation

This small example calculates how much light a canopy absorbs. Its leaf area
index is 2 m² of leaves per m² of ground, and incoming photosynthetically
active radiation (PAR) is 500 W m⁻² of ground. The canopy is one simulated
object; individual leaves are not represented.

```@example install
using PlantSimEngine, PlantMeteo, Dates
using PlantSimEngine.Examples

meteo = Atmosphere(
    T=20.0,
    Wind=1.0,
    Rh=0.65,
    Ri_PAR_f=500.0,
    duration=Hour(1),
)

model = CompositeModel(
    Beer(0.5);
    status=(LAI=2.0,),
    id=:canopy,
    scale=:Canopy,
    environment=meteo,
)

simulation = run!(model)
(absorbed_PAR_umol_m2_ground_s=final_state(simulation).aPPFD,)
```

`using PlantSimEngine.Examples` loads the example models, including `Beer`.
These models are included for learning and testing.

The result is the amount of light absorbed by the canopy, expressed in μmol
of photons per m² of ground per second. The inputs are
illustrative, not a calibrated crop scenario. Next,
[couple three models over time](../journeys/users/one_object.md), then
[collect and plot their outputs](../guides/data/outputs_plotting.md).
