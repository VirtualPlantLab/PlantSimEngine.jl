```@meta
CurrentModule = PlantSimEngine
```

```@setup home
using PlantSimEngine, PlantMeteo, Dates, DataFrames, CairoMakie
using PlantSimEngine.Examples

# The bundled file contains daily radiation totals; Beer expects mean fluxes.
meteo_day = read_weather(
    joinpath(pkgdir(PlantSimEngine), "examples/meteo_day.csv"),
    :Ri_SW_f => (x -> x .* 1e6 ./ 86_400) => :Ri_SW_f,
    :Ri_PAR_f => (x -> x .* 1e6 ./ 86_400) => :Ri_PAR_f,
    :Ri_NIR_f => (x -> x .* 1e6 ./ 86_400) => :Ri_NIR_f;
    duration=Dates.Day,
)
canopy = CompositeModel(
    ToyDegreeDaysCumulModel(), ToyLAIModel(), Beer(0.6);
    environment=meteo_day,
)
canopy_sim = run!(canopy; steps=length(meteo_day), outputs=:all)
canopy_out = collect_outputs(canopy_sim; sink=DataFrame)
lai = canopy_out[canopy_out.variable .== :LAI, :value]
appfd = canopy_out[canopy_out.variable .== :aPPFD, :value]
tt_cu = canopy_out[canopy_out.variable .== :TT_cu, :value]
seconds_per_day = Dates.value.(Second.(meteo_day[:duration]))
absorbed_par_day = appfd .* seconds_per_day ./ 1e6

include("light_demo.jl")
LightDemo.write_data(meteo_day, tt_cu, lai, absorbed_par_day)

canopy_figure = Figure(size=(720, 490), fontsize=16)
ax_lai = Axis(canopy_figure[1, 1], ylabel="LAI (m² m⁻²)")
lines!(ax_lai, tt_cu, lai, color="#156f64", linewidth=2.5)
ax_par = Axis(canopy_figure[2, 1],
    xlabel="Growing degree days since sowing (°C d)",
    ylabel="Absorbed PAR\n(mol m⁻² d⁻¹)",
)
lines!(ax_par, tt_cu, absorbed_par_day, color="#b46237", linewidth=2)
save("home-canopy.svg", canopy_figure)

include(joinpath(pkgdir(PlantSimEngine), "skills", "plantsimengine", "assets", "alternative-model.jl"))
using .AlternativeModelExample
linear = LinearCarbonGain(0.2)
saturating = SaturatingCarbonGain(10.0, 5.0)
@assert Authoring.compare_models(linear, saturating).override_compatible

function carbon_response(process_model, light)
    model = CompositeModel(process_model;
        id=:plant, scale=:Plant, kind=:plant,
        status=(absorbed_par=light,),
    )
    final_state(run!(model)).carbon_gain
end
light_values = collect(0.0:1.0:50.0)
linear_gain = [carbon_response(linear, light) for light in light_values]
saturating_gain = [carbon_response(saturating, light) for light in light_values]
@assert all(isfinite, linear_gain) && all(isfinite, saturating_gain)
@assert first(linear_gain) == first(saturating_gain) == 0.0
comparison_figure = Figure(size=(760, 400), fontsize=16)
ax_response = Axis(comparison_figure[1, 1],
    xlabel="Absorbed PAR (mol photons plant⁻¹ d⁻¹)",
    ylabel="Carbon gain (g C plant⁻¹ d⁻¹)",
)
lines!(ax_response, light_values, linear_gain;
    label="Linear response", color="#156f64", linewidth=3)
lines!(ax_response, light_values, saturating_gain;
    label="Saturating response", color="#b46237", linewidth=3)
axislegend(ax_response; position=:lt, framevisible=false)
save("home-model-comparison.svg", comparison_figure)
```

```@raw html
<section class="pse-light-demo" aria-labelledby="light-question" hidden>
  <div class="labintro">
    <div>
      <h2 id="light-question">How much light does a crop absorb?</h2>
      <p>Pick one model for each process, or select a result in the table to see how it was calculated.</p>
    </div>
    <div class="day">
      <button aria-label="Previous day">‹</button>
      <label class="date">
        <output for="light-day"></output>
        <input id="light-day" type="range" min="0" value="13" aria-label="Day of the example">
      </label>
      <button aria-label="Next day">›</button>
    </div>
  </div>
  <div class="experiment">
    <div class="mode" role="status">Showing results computed in Julia at k = 0.60.</div>
    <div class="parameter" hidden>
      <label for="light-k">Light extinction <i>k</i></label>
      <input id="light-k" type="range" min="0.2" max="1" step="0.01" value="0.6">
      <output for="light-k">0.60</output>
      <button type="button" aria-label="Reset light extinction to 0.60">Reset</button>
    </div>
  </div>
  <div class="labcols">
    <div class="choices" role="group" aria-labelledby="area-choice">
      <h3 id="area-choice"><span>1</span> Leaf area</h3>
      <button><span>Thermal time</span><small>Whole canopy · Daily</small></button>
      <button><span>Sum leaf areas</span><small>Leaves → plants · Daily</small></button>
      <button><span>Use observations</span><small>Plot · Weekly sample</small></button>
    </div>
    <div class="choices" role="group" aria-labelledby="light-choice">
      <h3 id="light-choice"><span>2</span> Light interception</h3>
      <button><span>Daily light budget</span><small>Uniform canopy · Daily</small></button>
      <button><span>Hourly light profile</span><small>Uniform canopy · Hourly</small></button>
      <button><span>Patchy canopy</span><small>Two patches · Hourly</small></button>
    </div>
    <div class="readout">
      <div class="result-top">
        <h3>Absorbed <abbr title="Photosynthetically active radiation">PAR</abbr></h3>
        <span></span>
      </div>
      <div class="metric" aria-live="polite" aria-atomic="true">
        <b></b> <span>mol photons m⁻² d⁻¹</span>
      </div>
      <div class="profile"></div>
      <div class="legend"><span>Incoming</span><span>Absorbed</span><span class="unit"></span></div>
    </div>
  </div>
  <div class="flow" aria-live="polite"><span></span><i>→</i><b></b><i>→</i><span></span></div>
  <div class="compare">
    <div>
      <h3>Nine ways to model the same day</h3>
      <p>Daily absorbed PAR in mol photons per m² of ground.</p>
      <table class="matrix" aria-label="Absorbed PAR by model combination">
        <thead><tr>
          <th scope="col">Leaf area ↓</th><th scope="col">Daily</th>
          <th scope="col">Hourly</th><th scope="col">Patchy</th>
        </tr></thead>
        <tbody></tbody>
      </table>
    </div>
    <aside aria-live="polite">
      <h3></h3><p></p><p></p>
      <button></button>
    </aside>
  </div>
  <div class="footnote">
    Leaf masses, survey data and hourly light profiles are illustrative.
  </div>
  <details>
    <summary>See the equations, inputs and assumptions</summary>
    <p><b>Weather.</b> The daily light budget comes from the bundled weather file.
      We convert photosynthetically active radiation (PAR) to photons at 4.57 µmol J⁻¹.
      The hourly profile follows a half-sine from 05:00 to 19:00, normalized to preserve the daily total.</p>
    <p><b>Leaf area index (LAI).</b> Each choice supplies m² of leaves per m² of ground.
      The canopy model uses accumulated thermal time through the selected day.
      Alternatively, sum the areas of three leaves on each of two plants occupying 1 m² of ground.
      A third option uses a synthetic weekly survey and holds the last observation for seven days.</p>
    <p><b>Light interception.</b> Beer’s law gives an absorbed fraction of 1 − exp(−k × LAI).
      A higher extinction coefficient <i>k</i> means more light is absorbed at the same leaf area.
      Each day we hold LAI constant. The patchy model uses two equal areas with 0.4 and 1.6 times the
      mean LAI, under the same incident light. We average their absorption and sum the hourly amounts.</p>
    <p><b>What runs where?</b> Julia prepares the weather, thermal time and reference simulations
      when this site is built. In browsers with WebAssembly support, the page runs the Julia
      models for leaf area and light interception at the selected <i>k</i>. If the module
      cannot load, you can still explore the reference runs at <i>k</i> = 0.60.</p>
    <p><a href="light_models.jl">Browser models in Julia</a> ·
      <a href="light_demo.jl">Reference simulations</a> ·
      <a href="guides/data/forcing_observations.html">Use observations</a> ·
      <a href="journeys/users/cadences.html">Combine time steps</a></p>
  </details>
</section>
```

# From process models to plant simulations

PlantSimEngine connects and runs models of processes such as light interception,
photosynthesis and growth. You choose the equations, the objects they apply
to and how often they run. PlantSimEngine handles the exchange of values,
execution order and simulation outputs.

## Which model choices matter?

Two processes with three choices each gave you nine combinations.
**Now imagine a crop model with 50 processes.** Two hypotheses per process
already give 2⁵⁰ possible combinations (about 1.13 × 10¹⁵). With three each,
the count rises to 3⁵⁰ (about 7.18 × 10²³).

Those counts assume you can choose each model independently. In practice,
some combinations need extra inputs or different units and time steps.
A model that responds to soil water, for example, needs a source for that
information. Which combinations are worth testing for your question?

The idea behind **Model Architecture Discovery** is to test which processes,
equations and scales are worth including for a particular question. In the
example above, a single daily calculation gives the same total as 24 hourly
calculations for a uniform canopy. To estimate the midday peak, you need a
finer time step. To test whether modelling patches improves the prediction,
compare both versions against independent measurements and consider the data
and computing time each requires.

## Explore three modelling approaches

```@raw html
<div class="VPFeatures">
  <a class="VPFeature" href="journeys/users/one_object.html">
    <div class="title">Crop and canopy models</div>
    <div class="details">Connect phenology, canopy development and resource capture without representing every organ.</div>
  </a>
  <a class="VPFeature" href="journeys/users/one_plant.html">
    <div class="title">Functional–structural models</div>
    <div class="details">Apply processes to individual organs and connect their exchanges as plants grow.</div>
  </a>
  <a class="VPFeature" href="journeys/users/maespa_synthesis.html">
    <div class="title">Plant–environment interactions</div>
    <div class="details">Combine leaf, canopy and soil processes with different time steps and shared resources.</div>
  </a>
</div>
```

## Bridging the gap between crop and functional–structural modelling

PlantSimEngine helps bridge the gap between crop and functional–structural
modelling by letting you develop a common core of process models and choose
the level of structural detail your question needs. Represent a canopy as a
whole, describe individual organs, or include their positions in 3D. Reuse
the shared models and adapt the processes and connections that depend on
that detail.

In XPalm, the same core growth and development models can
run with or without a 3D representation of the palm. This provides a
foundation for investigating questions about spatial differences in light
or local carbon allocation, by adding the appropriate models while
retaining the shared core.

## A canopy over a season and a plant in 3D

These examples illustrate two levels of detail: a whole crop canopy and a
plant described by individual organs.

```@raw html
<div class="pse-home-examples">
  <figure>
    <img src="home-canopy.svg" alt="Teaching simulation: leaf area index rises and falls over the season, while absorbed light responds to both canopy development and weather." loading="lazy">
    <figcaption><strong>A crop canopy over a season.</strong> Connect thermal time, leaf area index (LAI) and light interception without describing individual organs. <a href="journeys/users/one_object.html">Couple models for a canopy →</a></figcaption>
  </figure>
  <figure>
    <img class="pse-plant-illustration" src="www/toy_plant.png" alt="Static illustration of a plant with a stem, branches and individual leaves in three dimensions." loading="lazy">
    <figcaption><strong>A plant described by its organs.</strong> Apply models to individual organs and combine their outputs at plant level. <a href="journeys/users/one_plant.html">Connect organ and plant models →</a></figcaption>
  </figure>
</div>
```

For plant–environment interactions, the
[MAESPA-style example](journeys/users/maespa_synthesis.md) combines two species,
leaf exchanges, soil water and daily carbon allocation. This teaching example
illustrates how the processes interact. It has not been validated against MAESPA.

## Compare a different hypothesis

What happens if carbon gain stops increasing in proportion to absorbed light?
Here, the same small simulation is run with a linear response and then a
saturating response. Only the carbon-gain model changes. Both equations have
compatible inputs and outputs, so the rest of the simulation can stay the same.

![Two teaching models predict different carbon gains from the same absorbed light: a linear response and a saturating response.](home-model-comparison.svg)

The models come from the [examples supplied for model authors and AI agents](agent_skill.md).
Follow the [model replacement guide](step_by_step/model_switching.md) to try
alternatives and check whether their inputs require different connections.

## Build and change simulations with confidence

- **Keep equations separate from the scenario.** Write a process model once,
  then choose which plants or organs use it, its parameters and its connections.
  [Reuse models across several plants](journeys/users/several_plants.md).
- **Combine different time steps.** Connect hourly exchanges and daily growth,
  stating when values should be accumulated, averaged or held between updates.
  [Connect hourly and daily models](journeys/users/cadences.md).
- **Follow changes in plant structure.** Add or remove organs during a
  simulation and let PlantSimEngine update the affected model connections.
  [Model a changing structure](journeys/users/structure_changes.md).
- **Inspect what is connected.** Find the source of an input, inspect the
  execution order and diagnose missing or ambiguous connections.
  [Explore a model graph](guides/graph_visualizer_editor.md).
- **Control interactions that need iteration.** For example, a canopy solver
  can repeatedly call leaf models until an energy balance converges, then
  record the accepted result. [Control iterative calculations](guides/multiscale/manual_calls.md).
- **Run repeated simulations efficiently.** PlantSimEngine prepares model
  connections before the time loop and reuses them during execution. This
  avoids resolving those connections again at every time step, including when
  models run on many organs.
  [Read about the design and performance of PlantSimEngine](introduction/why_plantsimengine.md).

## Compile and share your simulation

Explore a model interactively in Julia, then use the same equations to build
a standalone executable. See how a [growing plant](guides/compile_scenario.md)
creates its first leaf and passes the new width to another process. The
application reads input values at launch.

## Choose your starting point

| Your next step | What you will do |
|:--|:--|
| [Couple existing models](journeys/users/one_object.md) | Start with three teaching models, supply weather, run a simulation and read its results. |
| [Write a process model](journeys/modelers/basic_model.md) | Implement an equation, declare its inputs and outputs, test it and use it in a simulation. |
| [Build an executable with JuliaC](guides/compile_scenario.md) | Run a fixed scene or a growing plant with the same model equations you use in Julia. Change input values at launch and compare the results with `run!`. |
| [Understand how the pieces fit together](journeys/users/mental_model.md) | Learn how objects, models and their connections form a simulation. |

The examples introduce Julia as it is needed. If you are new to the language,
start with [installation](prerequisites/installing_plantsimengine.md) and
[Julia basics](prerequisites/julia_basics.md).

## A small simulation in Julia

The canopy example above connects three existing models: temperature drives
thermal time, thermal time drives LAI, and LAI and radiation determine absorbed
photosynthetically active radiation (PAR).

First follow the [installation instructions](prerequisites/installing_plantsimengine.md)
to get the package version used by this manual and the tutorial dependencies.

Read the weather supplied with PlantSimEngine. This file stores daily radiation
totals in MJ m⁻² d⁻¹; the three conversions below give the mean fluxes in
W m⁻² required by the light-interception model.

```@example home
using PlantSimEngine, PlantMeteo, Dates, DataFrames
using PlantSimEngine.Examples

meteo_day = read_weather(
    joinpath(pkgdir(PlantSimEngine), "examples/meteo_day.csv"),
    :Ri_SW_f => (x -> x .* 1e6 ./ 86_400) => :Ri_SW_f,
    :Ri_PAR_f => (x -> x .* 1e6 ./ 86_400) => :Ri_PAR_f,
    :Ri_NIR_f => (x -> x .* 1e6 ./ 86_400) => :Ri_NIR_f;
    duration=Dates.Day,
)
nothing # hide
```

Choose the models and run the full weather year:

```@example home
model = CompositeModel(
    ToyDegreeDaysCumulModel(),
    ToyLAIModel(),
    Beer(0.6);
    environment=meteo_day,
)

simulation = run!(model; steps=length(meteo_day), outputs=:all)
results = collect_outputs(simulation; sink=DataFrame)
nothing # hide
```

The thermal-time model supplies the LAI model, which supplies the light
model. PlantSimEngine connects them using their matching input and output
names. The result table contains their outputs over time. The
[step-by-step tutorial](journeys/users/one_object.md) explains these connections
and shows how to continue a simulation; the
[plotting guide](guides/data/outputs_plotting.md) explains how to display results.

## Work with an AI coding agent

```@example
Main.DocsSources.connect_agent() # hide
```

Copy the setup prompt and paste it into your coding agent to get started.

An **AI coding agent** is software that can read and edit code and run tests
with your development tools. With a recent frontier coding or reasoning model,
access to Julia, and the relevant papers and data, you can ask it to implement
scientific models, couple components, investigate unexpected results, or
prepare a calibration and independent evaluation.

> Compare my radiation-use efficiency model with the FvCB, Medlyn, and
> Monteith components from PlantBiophysics using [scenario and input data].
> Explain the required changes in inputs, units, and timing, then compare
> their predictions against [independent observations]. Keep any additional
> scientific assumptions explicit.

Install the versioned [AI agent skill](agent_skill.md) to provide the
PlantSimEngine API, scientific contracts, diagnostics, and executable examples.
The guide includes concise prompts for paper implementation, coupling,
debugging, observation forcing, calibration, and evaluation. Describe the
result you want and supply its evidence; the agent can choose its approach.
You remain responsible for the scientific question and the interpretation
of the results.

## Scientific models and further reading

PlantSimEngine provides the simulation tools. Model packages provide equations,
parameters and their scientific validation. Examples of packages using
PlantSimEngine include:

- [PlantBiophysics.jl](https://github.com/VEZY/PlantBiophysics.jl), for plant
  biophysical processes such as photosynthesis, stomatal conductance and energy balance.
- [XPalm](https://github.com/PalmStudio/XPalm.jl), for oil-palm growth and development.

Their documentation describes the models available, their assumptions and
supported package versions. To choose an approach, read
[Why PlantSimEngine?](introduction/why_plantsimengine.md). For a published
application and its validation, see the
[PlantBiophysics paper](https://doi.org/10.1093/insilicoplants/diaf021).

PlantSimEngine is open source under the MIT license. For questions or feedback,
[open an issue](https://github.com/VirtualPlantLab/PlantSimEngine.jl/issues)
or join the [Virtual Plant Lab discussion](https://fspm.discourse.group/c/software/virtual-plant-lab).

[![Build Status](https://github.com/VirtualPlantLab/PlantSimEngine.jl/actions/workflows/CI.yml/badge.svg?branch=main)](https://github.com/VirtualPlantLab/PlantSimEngine.jl/actions/workflows/CI.yml?query=branch%3Amain)
[![Coverage](https://codecov.io/gh/VirtualPlantLab/PlantSimEngine.jl/branch/main/graph/badge.svg)](https://codecov.io/gh/VirtualPlantLab/PlantSimEngine.jl)
[![DOI](https://zenodo.org/badge/571659510.svg)](https://zenodo.org/badge/latestdoi/571659510)
[![JOSS](https://joss.theoj.org/papers/137e3e6c2ddc349bec39e06bb04e4e09/status.svg)](https://joss.theoj.org/papers/137e3e6c2ddc349bec39e06bb04e4e09)
