# Changelog

## v0.16.2

### Faster preparation and execution

- Reduce first-call compilation when resolving model inputs. The search for
  applications that can supply an input reuses compiled code across more
  model types and preserves the original application order.
- Speed up model construction when many objects read their own initial status.
  A temporary index groups identical declarations while keeping distinct
  objects separate, even when their hashes collide.
- Prepare sparse status schemas with fewer temporary allocations. Copies
  preserve shared references when some fields are unavailable to some objects.
- Avoid repeating checks on shared streams, output retention and constants in
  nested `run_call!` on fixed topologies. Each child call still checks its
  binding, owners and membership. Simulations with growth retain all checks.

### Optional CPU batches

Independent models can [reuse their scalar equations on a fixed CPU batch](docs/src/guides/modelers/batch_execution.md#reuse-a-scalar-model-on-a-fixed-cpu-batch).
With `executor=PlantSimEngine.CPU()`, model authors can declare
`PlantSimEngine.cpu_batch` to access live status columns, skip unused
per-object contexts or combine both options. Existing models keep their
current execution path unless they opt in.

## v0.16.1

- Use `PlantSimEngine.prepare_daily_weather(source, applications)` with
  fixed daily inputs and fully declared weather reads to share compiled
  code across compatible weather layouts. Rebuild the prepared input
  after changing the weather or applications.

- Reduce the cost of nested `run_call!` trials with environment overrides.
  Growing simulations reuse the prepared descendant types when they still
  match, and recheck bindings and output ownership before every reuse.
- Look up a single explicit target ID directly when checking initial or
  newly registered status data, avoiding a scan of unrelated objects.
- Opt in to [batch execution](docs/src/guides/modelers/batch_execution.md)
  with `run!(scene; executor=PlantSimEngine.CPU())`, `PlantSimEngine.GPU()` or
  `PlantSimEngine.Auto()`. Models can supply collective methods for scheduled
  applications and manual `Many` calls. The default remains scalar.
  The [mixed scene](examples/batch_processing) includes an optional Metal example.
- `Compilation.prepare` accepts the same `executor` choices for fixed and
  growing simulations. Fixed `Many` calls can share a weather sample and
  read live rows directly while keeping publication under the caller's control.
- Fixed simulations can inline nested calls that evaluate a trial environment.
  Their context checks and output publication rules stay unchanged.

## v0.16.0

You can now turn a `CompositeModel` into a standalone executable with JuliaC.
The application runs the same equations, schedule and data exchanges as
an interactive simulation. For example, a plant can start without leaves,
grow its first leaf and pass its width to another model.

This release includes **breaking changes** for packages that create organs,
share mutable objects or implement custom environments. Start with the
[upgrade guide](docs/src/migration_composite_model.md#upgrading-from-v0151).
The usual `run!(model; ...)` call still works on Julia 1.10 and later.

### Build a standalone simulation

- Call `Compilation.prepare(model)` on a fresh model to get an independent
  simulation at step zero. Use `step!` or `continue!` to advance it. The
  default `growth=false` fixes the objects and their connections. Weather,
  state and model inputs can still change at every step.
- Use `Compilation.prepare(model; growth=true)` for a growing plant.
  PlantSimEngine prepares the types and possible calls for future organs
  from your model declarations. Your models decide when organs appear.
  Supply `object_id_types` only if PlantSimEngine cannot infer a future ID type.
- Build an application with `Compilation.compile(app_project; destination, name)`
  and distribute the whole output directory. Building requires Julia 1.13
  or later, JuliaC and a C compiler. The [JuliaC guide](docs/src/guides/compile_scenario.md)
  shows how to pass values at launch and compare the results with Julia.

### Breaking changes and migration

#### Growing plants from an MTG

`CompositeModel(root; status=status_from_node)` calls the importer once
per node of the initial tree. For a new organ, move scientific values
previously supplied by the importer or MTG attributes into `initial_status`.
Keep annotations such as a field tag on the node.

```julia
leaf = add_organ!(parent, model, :/, :Leaf, 2;
    initial_status=(carbon_biomass=2.5,), attributes=(tag="L3",))
node = source_node(model, leaf)
```

Remove the `use_status_adapter` keyword and replace `leaf.node` with
`source_node(model, leaf)`. Inside a kernel, `source_node(context)` gives the
current object's node. Both `add_organ!` and `register_object!` check that
the new status fits the fields and types prepared for that object after
conversion. Declare the inputs and outputs of models that will use those
fields. See [importing and growing a plant](docs/src/guides/multiscale/import_mtg.md).

#### Object and status identity

Sharing one mutable `Object` between live models now raises an error.
Create a separate object for each model, or use `deepcopy` to copy its
current state. For identity lookups, use `status = model_status(model, id)`
and `object_id(model, status)`.
The originally supplied status can share values with the registered one
but has a different identity. Prefer `status.area` to positional access
because preparation fixes the order used by `status[i]` and `Tuple(status)`.

#### Application definitions

`ModelSpec` reads default connections from `dep(model)` once. Rebuild the
specification to change them. Pass application specifications to the
`CompositeModel` constructor. The advanced methods
`Advanced.compile_composite_model(model)` and `Advanced.refresh_bindings!(model)`
no longer accept a separate set of specifications.

#### Custom environments

In whole-row `EnvironmentAPI.sample_environment` methods, replace the
final `ModelSpec` argument with
`EnvironmentAPI.PreparedEnvironmentInputs` for both stored and trial values.
Scheduled targets now consistently receive a floating-point step index.
If your sampling method requires `time::Int`, accept `time::Real` instead.
See the [backend example](docs/src/guides/extensions/environment_backends.md).

#### Recovery after an error

If a model throws during a step, `current_step(sim)` reports the last
completed step. The failed step may already have changed values or published
outputs. Start again from a valid initial state. `step!` and `continue!`
reject further execution on that simulation. You can still correct a
validation error before the step starts and retry.

### Calls between models

- Iterative solvers can use `evaluate_call!` to inspect a candidate and
  `accept_call!` to publish the accepted result without running the equations
  again. Trials still change live state. `with_call_targets` lets repeated
  calls reuse target storage for the duration of a callback.
- `run_call!(target; environment=trial_state)` lets a single target and its
  descendants sample a trial environment through their own bindings.
  `sampled_environment` supplies values only to the immediate target.
  See [manual calls](docs/src/guides/multiscale/manual_calls.md).

### Performance and fixes

- Preparation reuses application declarations and groups targets with the
  same execution types. After growth, the engine refreshes affected bindings
  while retaining unaffected targets and references.
- Fixed simulations can reuse compiled code across different group sizes in
  `One`, `OptionalOne` and `Many` when the ID, model and status types stay the
  same. Selectors copy the supplied IDs. The `object_address` diagnostic
  still returns a tuple for an ID list.
- `collect_outputs` scans each retained series forward for `HoldLast`
  requests. Row order is preserved when organs leave and re-enter a selection.
- Output histories now include newly created manual-call targets and track
  which objects were selected when an accepted call published its results.
- Inspecting a scenario with `Diagnostics.explain_schedule` or
  `Diagnostics.explain_bindings` leaves it available for `Compilation.prepare`.

### MultiScaleTreeGraph compatibility

Both 0.16 and 0.17 are supported. With 0.17, `deepcopy(node)` detaches the
branch rooted at that node. This can save time and memory when extracting
one plant from a larger scene. To keep the plant connected to a copy of the
entire scene, use `scene, plant = deepcopy((get_root(node), node))`.

### Documentation

The [interactive example](https://VirtualPlantLab.github.io/PlantSimEngine.jl/stable/)
compares daily and hourly light interception with a 3D calculation on two
AMAPSim tree architectures. The [agent guide](docs/src/agent_skill.md)
now covers setting up the bundled skill, calibrating selected parameters
and checking predictions against independent observations.

## v0.15.1

- Improved selection of organs within large plant subtrees by reusing the
  results of repeated selector queries during preparation.
- Reduced peak memory use in the XPalm benchmark by releasing each full
  history before the next sample. This change affects the benchmark harness.
- Added examples for [implementing a model from a paper](docs/src/guides/modelers/from_paper.md),
  forcing a model with observations and fitting model parameters.

## v0.15.0

### Summary

PlantSimEngine 0.15 is a breaking release that replaces the historical
`ModelMapping`/`MultiScaleModel` execution stack with one compiled
`CompositeModel`/`Object` runtime. The same scenario representation now covers
single objects, multiscale plants, several plants or species, shared resources,
dynamic topology, multirate models, global or spatial environments, and retained
output streams.

The redesign makes coupling and execution explicit. Model applications declare
where they run, which values they read, which models they call, where they write,
their cadence, and their environment through one `ModelSpec` grammar. The
compiler validates and resolves those declarations before execution, while the
`Diagnostics` and `Authoring` namespaces expose structured explanations for
users, graphical tools, tests, and coding agents.

Scientific equations can usually remain unchanged, but model packages must
adopt `PlantSimEngine.run!(model, status, environment, constants, context)`,
read parameters from `model`, and update input declarations as well as scenario
assembly and coupling.

### Breaking changes

- The historical scenario and execution APIs were removed without a
  compatibility layer: `ModelList`, `ModelMapping`, `GraphSimulation`,
  `MultiScaleModel`, their direct and batch `run!` methods, and the separate
  mapping dependency/runtime stack. Scenarios must use `CompositeModel`,
  `Object`, and named `ModelSpec` applications.
- Mapping-era configuration wrappers were removed, including `SameScale`,
  `TimeStepModel`, `InputBindings`, `MeteoBindings`, `MeteoWindow`, and
  `ScopeModel`, and `OutputRouting`. Their replacements are selectors and the
  `on`, `inputs`, `every`, `environment`, and `output_routing` fields of
  `ModelSpec`.
- Model kernels now read their parameters from `model` and receive a
  `RunContext` through
  `PlantSimEngine.run!(model, status, environment, constants, context)`.
  Direct recursive dependency execution and the former mapping-runtime kernel
  signatures are no longer supported.
- `inputs_(model)` must distinguish required inputs from genuine fallbacks with
  `Required(T)` and `Default(value)`. Plain input literals are rejected because
  they do not state whether a value is required or optional. Use
  `init_variables(model)` to obtain only real input defaults and initial output
  values.
- `Self()` now selects only the object where the consumer runs. Use `Subtree()`
  for that object and its descendants, `SelfPlant()` for the nearest containing
  `scale=:Plant` object and its subtree, or an explicit `SceneScope()`,
  `Ancestor(...)`, `Scope(...)`, or `Relation(...)` selector for other topology
  scopes.
- Repeated applications must be named explicitly. Scenario inputs, calls,
  output requests, overrides, and ordered updates use canonical application
  identity rather than assuming that a process identifies one unique
  application.
- Singular scenario `process=...` references, output-request `process=...`, and
  process-only overrides were removed. Use `application=...`; `Many(process=...)`
  remains available as an explicit multi-application discovery query.
- Legacy string-keyed mapping scales were removed. Composite-model labels are
  stored canonically as symbols; use `:Leaf` and `:Plant` in new code.
- `run!(model; ...)` always starts a fresh timeline and returns a `Simulation`.
  Use `continue!(simulation)` or `step!(simulation)` to preserve the timeline,
  temporal histories, environment position, and multirate phase.
- The `tracked_outputs` keyword was removed. Output retention is explicit with
  `outputs=:none`, `outputs=:all`, or one or more `OutputRequest`s; the safe
  default is `outputs=:none`.
- MTG-backed runtime `Status` objects are owned by the `CompositeModel` registry
  instead of being stored as live status columns in MTG node attributes.
- Compiler representations and cache controls moved to
  `PlantSimEngine.Advanced`. Model discovery, supported diagnostics, graph
  editing, environment extensions, and evaluation APIs live in the qualified
  `Authoring`, `Diagnostics`, `GraphEditor`, `EnvironmentAPI`, and `Evaluation`
  namespaces.
- PlantMeteo reducers are no longer re-exported. Use qualified names such as
  `PlantMeteo.MeanReducer` and `PlantMeteo.RadiationEnergy`.
- Graph visualization and editing moved to the qualified `GraphEditor`
  namespace. In particular, use `GraphEditor.model_graph_view`,
  `GraphEditor.write_model_graph_view`, and `GraphEditor.current_model` instead
  of `graph_view`, `write_graph_view`, and `current_mapping`.
- Object and instance overrides now require the complete compiled model
  interface to match: full status/environment schemas, variable contracts,
  model-authored dependencies, cadence, output policy, timestep hint, and
  environment hint. Alternatives of the same process that differ in any of
  these declarations must use a reconfigured `ModelSpec` instead.
- Environment backends now compile an opaque per-target handle with
  `EnvironmentAPI.bind_environment`. Accepted state is committed explicitly with
  `commit_environment!`, while provider-aware trial state is passed with
  `run_call!(context, name; environment=state)`. The former support/scatter,
  scoped override, and context-level meteorology APIs were removed.
- Hard dependencies now execute through
  `run_call!(context::RunContext, name::Symbol; ...)`, which executes every
  selector-resolved target and always returns a vector-like `CallTargets`
  collection. Calls default to `publish=false` for trial states; accepted
  iterative states must be published explicitly with `publish=true`.
  Applications used exclusively as manual-call targets are skipped by the root
  scheduler.
- String-name hard-call methods were removed. `call_model(context, :name)` is
  the singular convenience for retrieving the concrete model behind a call
  that resolves exactly one target; use `call_targets(context, :name)` for
  target status, selective execution, or plural calls.
- Declare outputs written to selected objects inside `outputs_` with
  `Distributed(Default(value))` or `Distributed(Required(T))`. These variables
  are now visible when inspecting a model before building a scenario.
- `outputs_to` now takes an anonymous tuple of `OutputTo` entries. One entry
  can omit `vars` to bind all distributed outputs; multiple entries must
  explicitly partition variable names. Defaults and types belong to the model.
- Request destination columns with `output_targets(context, (:x, :y))`.
  Missing, duplicate, and incompatible destination declarations fail before
  initialization. Named output groups and schemas in `OutputTo.vars` were removed.
  
### Added

- A unified runtime object registry with stable `ObjectId` identities and an
  architecture-neutral `Object` hierarchy. `CompositeModelTemplate`,
  `ObjectInstance`, and `Override` reuse one configuration across several
  plants or species while allowing compatible object-specific alternatives.
- One application grammar:
  `ModelSpec(model; name=..., on=..., inputs=..., calls=..., outputs_to=...,
  every=..., environment=..., output_routing=..., updates=...)`. Unique
  same-object inputs are inferred; cross-object couplings remain explicit and
  are compiled to scalar references, homogeneous reference vectors,
  heterogeneous object-reference vectors, or typed temporal streams.
- Model-author dependency defaults through `dep(model)` using `Input(...)`,
  `Call(...)`, and `Initializer(...)`. Scenario-level `ModelSpec` declarations
  through `inputs=...` and `calls=...` can replace those defaults.
- Uniform selectors with `One`, `OptionalOne`, and `Many` multiplicity;
  `SceneScope`, `Self`, `Subtree`, `SelfPlant`, `Ancestor`, `Scope`, and
  `Relation` scope; and `kind`, `species`, `scale`, and `name` label criteria.
- Identity-aware many-input access through `bound_input`, `BoundMany`, and
  `object_ids`, preserving the alignment between values and source objects.
- Distributed output assignment with `OutputTo`, `OutputTargets`,
  `output_targets`, and `assign_outputs!`. Applications can own an output while
  storing its values on explicitly selected destination objects, with exact
  identity and writer validation.
- `Updates(:variable; after=:application)` for intentional writer order and
  `output_routing=(variable=:stream_only,)` for retaining a publisher's stream
  without giving it canonical status ownership.
- `VariableContract` metadata for validating unit, spatial or object basis,
  temporal basis, aggregation meaning, and intensive/extensive semantics at
  compiled producer-consumer boundaries without wrapping runtime values.
- Integrated multirate execution through `ModelSpec(...; every=Dates.Period)`
  and the `HoldLast`, `Interpolate`, `Integrate`, and `Aggregate` temporal
  policies. `PreviousTimeStep` expresses an explicit lag and breaks
  same-timestep dependency cycles.
- Global and spatial environment backends with compiled per-target handles,
  source remapping through `Environment`, model-authored environment defaults,
  and targeted rebinding after geometry changes.
- MTG adaptation with `objects_from_mtg` and `CompositeModel(mtg; ...)`, plus a
  complete dynamic lifecycle API for registering, adding, removing,
  reparenting, moving, and updating the geometry of objects. Affected targets,
  input carriers, call targets, schedules, writer checks, execution batches,
  and environment bindings are refreshed automatically.
- `Initializer` and `run_initializer!` for running an already scheduled
  application once on a newly registered object during its creation event.
- `add_organ!(...; use_status_adapter=false)` for MTG-backed models whose new
  node attributes already form the authoritative initialization payload. The
  default remains `true`; opting out skips only the stored adapter status
  initializer while preserving node attributes, explicit initial-value
  precedence, node identity, object registration, and binding invalidation.
- `Simulation`, `continue!`, `step!`, `current_step`, `final_state`, `outputs`,
  `OutputRequest`, and `collect_outputs` for explicit timeline continuation and
  typed output inspection. Streams are keyed by application, object, and
  variable so repeated processes cannot overwrite one another.
- Bounded retention of internal streams required by temporal dependencies, plus
  `Diagnostics.explain_output_retention` for explaining why each stream is
  retained.
- `PlantSimEngine.Authoring`, a versioned, serializable API for process/model
  discovery, exact instance descriptions, optional parameter metadata,
  interface comparison, and structured model/scenario validation.
- `Authoring.scenario_source` for reconstructing an editable
  `CompositeModel`, plus `Authoring.compiled_model_source` and
  `Authoring.write_compiled_model_source` for reviewing an executable,
  readable view of the resolved application plan.
- A package-owned PlantSimEngine agent skill organized as a short router with
  focused authoring, coupling, lifecycle, diagnostics, and repository
  references. Its canonical examples are executed by the package test suite.
- `CallTargets`, a cached `AbstractVector` view over compiled hard-call targets
  that is allocation-free to retrieve.
- `run_call!(context, name)` for the common execute-all operation while
  retaining `run_call!(target::CallTarget)` for selective, per-target, and
  iterative control.
- Structured diagnostics for objects, instances, scopes, applications, value
  bindings, calls, distributed outputs, environment bindings, schedules,
  writers, initialization, execution plans, retained outputs, and collected
  streams.

### Changed

- Model applications are compiled into dependency-ordered, homogeneous
  execution batches with cached value carriers, hard-call targets, schedules,
  and environment handles. Dynamic dispatch occurs at concrete batch
  boundaries instead of once per object.
- Structural lifecycle changes use targeted indexes to refresh only affected
  selectors and carriers when possible. Geometry-only changes can refresh
  environment bindings without rebuilding structural bindings.
- Compilation now rejects missing required inputs, invalid selectors,
  cardinality mismatches, incompatible declared `VariableContract`s, ambiguous
  or unordered writers, unsupported override interfaces, and same-timestep
  dependency cycles before the simulation starts.
- Output streams preserve their concrete value type through publication,
  interpolation, integration, and collection without coercing stream values to
  `Float64`.
- Status conversion is configured on
  `CompositeModel(...; type_promotion=..., status_transform=...)` and applied
  when status storage is materialized for initial objects, model defaults, and
  objects registered later.
- The GraphEditor now edits and visualizes `CompositeModel` scenarios.
- Compatibility was updated to MultiScaleTreeGraph 0.16 and PlantMeteo 0.9.

### Fixed

- Retained outputs and temporal dependency streams snapshot mutable values, so
  later in-place model updates do not overwrite historical samples. This also
  covers the initial values of output requests, including selector reentry.
- Temporal history buffers grow when newly added consumers need longer windows.
  `PreviousTimeStep` retains the preceding publication even when fractional
  clocks or manual calls leave gaps between publications.
- `Many` inputs respect application and process filters for local producers.
  Positional `Relation(...)` selectors keep separate bindings for each consumer
  after objects are added.
- Newborn initializers can read fully initialized sources registered in the same
  lifecycle event. Unrelated distributed outputs no longer hide newborn sources
  from `Many` inputs.
- Mixed-type object IDs with the same text remain distinct during sorting and
  identity-based lookup.
- Temporal inputs and `final_state` snapshots no longer alias nested mutable
  producer values. Explicitly declared environment durations also survive
  forcing-source remapping without duplicate fields or replacement.
- Fixed-period cadences now support subsecond durations. A cadence that is not
  an integer multiple of the simulation base step is rejected with an explicit
  error instead of silently running less often than requested.
- Model validation checks the five-argument kernel signature, including
  variadic implementations. Model comparison treats reordered named output
  policies consistently with runtime override compatibility.
- Type-only model discovery no longer executes guessed placeholder constructors
  and reports field-level provenance when an exact instance is unavailable.
- Removed ambiguities in distributed-output runtime dispatch when temporal
  streams are absent and output retention is either absent or compiled.
- Construct dynamic `Status` values directly from the final ordered payload,
  preserving precedence and independent `Ref` storage without the generic
  iterable-to-`NamedTuple` merge path.

### Migration guide

This release intentionally does not retain aliases or fallback methods for the
removed mapping runtime. The
[`CompositeModel`/`Object` migration guide](docs/src/migration_composite_model.md)
provides executable translations for scenario structure, multiscale inputs,
hard calls, multiple plants, multirate coupling, environments, dynamic organs,
and output collection.

The principal replacements are:

| Historical configuration | v0.15 replacement |
| --- | --- |
| `ModelMapping` scale assembly | `CompositeModel` objects and model applications |
| `MultiScaleModel(...)` | consumer-side `ModelSpec(...; inputs=...)` |
| `TimeStepModel(...)` | `ModelSpec(...; every=...)` |
| `InputBindings(...)` | selector, policy, and window in `ModelSpec(...; inputs=...)` |
| `MeteoBindings(...)` / `MeteoWindow(...)` | automatic binding, `environment_hint`, and `Environment(...)` |
| `ScopeModel(...)` | `ModelSpec(...; on=...)` and selector scopes |
| `SameScale()` | `One(within=Self(), var=:source)` |
| `OutputRouting(...)` | `ModelSpec(...; output_routing=(...))` |
| mapping status conversion | `CompositeModel(...; type_promotion=..., status_transform=...)` |
| mapping output indexing | `outputs(sim)`, `OutputRequest`, and `collect_outputs` |

## v0.14.1

Changes in this section are based on the git history since [`v0.14.0`](https://github.com/VirtualPlantLab/PlantSimEngine.jl/releases/tag/v0.14.0), corresponding to the GitHub compare view for [`v0.14.1`](https://github.com/VirtualPlantLab/PlantSimEngine.jl/compare/v0.14.0...v0.14.1).

### Summary

This release adds a dependency graph visualizer and an interactive graph editor.
The new tooling makes it possible to inspect a `ModelMapping`, see which models
produce and consume each variable, diagnose missing initialization values, and
interactively build or revise a mapping from a browser UI.

The static graph viewer is available directly from `PlantSimEngine` through
`write_graph_view`, `graph_view`, and `graph_view_json`. The live editor is
provided by the `PlantSimEngineGraphEditorExt` package extension and is loaded
when `HTTP.jl` is available in the session. The release also includes benchmark
and CI maintenance, updated developer guidance, and a new agent skill for
working with PlantSimEngine internals.

### Added

- New dependency graph visualization API:
  `graph_view`, `graph_view_json`, `compile_graph_view`, and
  `write_graph_view`.
- A standalone HTML graph viewer with model nodes, variable ports, hard-call
  edges, variable dependency edges, scale filters, relationship filters, search,
  overview/detail modes, and an inspector.
- An interactive browser-based graph editor through `edit_graph`, backed by a
  local `HTTP.jl` server and WebSocket session.
- The live graph editor runs as a package extension that depends on
  `HTTP.jl`; static graph visualization is available without loading
  `HTTP`.
- Editing support for adding, updating, removing, and reconnecting models in a
  `ModelMapping`.
- Support for starting the editor from a blank mapping with `edit_graph()`.
- Mapping-code generation from the editor, including `using PackageName`
  statements for loaded model packages and a top-level `mapping` variable.
- Save, autosave, recent-file reopening, undo, and redo support in live graph
  editing sessions.
- Model discovery helpers:
  `available_processes`, `available_models`, `model_descriptor`, and
  `model_constructor_descriptor`.
- Editor suggestions for adding producer models from input variables and
  consumer models from output variables.
- Cycle diagnostics in the graph UI, including highlighted cycle edges and an
  interactive way to wrap selected inputs in `PreviousTimeStep`.
- Visualization of required initialization values and graph diagnostics even
  when a mapping is incomplete or cyclic.
- A new documentation page for graph visualization and editing:
  [`docs/src/guides/graph_visualizer_editor.md`](docs/src/guides/graph_visualizer_editor.md).
- Playwright end-to-end tests for the browser editor and new Julia tests for
  the static graph viewer and editor extension.
- A local `plantsimengine` Codex skill describing the package architecture and
  contributor workflow.

### Fixed

- Fixed type promotion behavior with `ModelMapping`.
- Fixed benchmark and documentation issues that were blocking CI.

## v0.14.0

Changes in this section are based on the git history since [`v0.13.2`](https://github.com/VirtualPlantLab/PlantSimEngine.jl/releases/tag/v0.13.2), corresponding to the GitHub compare view for [`v0.14.0`](https://github.com/VirtualPlantLab/PlantSimEngine.jl/compare/v0.13.2...v0.14.0).

### Summary

This release introduces first-class multi-rate execution for MTG simulations.
The main addition is a new configuration layer around `ModelMapping` and
`ModelSpec`, making it possible to run models at different cadences in the same
simulation, define how inputs and weather are resampled across rates, and export
derived time series at requested clocks.

The release also consolidates mapping APIs, improves validation and
introspection, updates the package to the newer MultiScaleTreeGraph release,
and substantially expands the documentation.

### Breaking changes

The main user-facing breaking change in this release is the move toward
`Symbol`-based scale names in mappings and multi-scale configuration. Code that
still uses string scales such as `"Leaf"` or `"Plant"` should be updated to use
symbols such as `:Leaf` and `:Plant`, especially in `PlantSimEngine.ModelMapping(...)`,
`MultiScaleModel(...)`, and explicit multi-rate bindings. `ModelList` is also on
the deprecation path in favor of `ModelMapping`, so this release is a good time
to migrate mapping code to the newer API.

### Added

- First-class multi-rate MTG execution support, including runtime clocks,
  temporal input resolution, weather sampling, stream publishing, scoping, and
  requested-output export.
- New multi-rate configuration building blocks:
  `ModelMapping`, `ModelSpec`, `ClockSpec`, `TimeStepModel`,
  `InputBindings`, `MeteoBindings`, `MeteoWindow`, `OutputRouting`, and
  `ScopeModel`.
- New model traits for multi-rate inference and defaults:
  `output_policy`, `timestep_hint`, and `environment_hint`.
- New export API for resampled output streams with `OutputRequest(...)` and
  `collect_outputs(...)`.
- New debugging/introspection helpers:
  `resolved_model_specs(mapping)` and `explain_model_specs(mapping_or_sim)`.
- Support for calendar-aligned weather windows through PlantMeteo windows such
  as `CalendarWindow(:day, ...)`.
- Support for `Dates` periods in model timesteps
  (`Dates.Minute`, `Dates.Hour`, `Dates.Day`, ...), in addition to numeric steps
  and `ClockSpec`.
- `Interpolate()` as a policy for slow-to-fast couplings, alongside clarified
  `Integrate()` and `Aggregate()` behavior.
- A dedicated benchmark suite for the multi-rate implementation.
- A new multi-rate documentation track:
  [introduction](https://github.com/VirtualPlantLab/PlantSimEngine.jl/blob/v0.14.0/docs/src/multirate/introduction.md),
  [step-by-step tutorial](https://github.com/VirtualPlantLab/PlantSimEngine.jl/blob/v0.14.0/docs/src/multirate/multirate_tutorial.md),
  and [advanced configuration](https://github.com/VirtualPlantLab/PlantSimEngine.jl/blob/v0.14.0/docs/src/multirate/advanced_configuration.md).

### Changed

- `ModelMapping` is now the canonical mapping type for both single-scale and
  multiscale usage. It replaces the old "plain `Dict` for multiscale,
  `ModelList` for single-scale" split.
- Multi-rate execution is now inferred from the mapping/runtime configuration.
  The old explicit `multirate=true` flag has been removed.
- Runtime timestep resolution is now explicit and consistent:
  `ModelSpec.timestep` > non-default `timespec(model)` > meteo base timestep.
- Input-source inference is more capable and more predictable:
  same-scale unique producers are preferred, mapped variables participate in
  inference, and the runtime gives better errors when ambiguity remains.
- Multi-rate weather aggregation now relies on PlantMeteo’s sampling APIs and
  default transforms for common `Atmosphere` variables.
- Same-rate hard dependencies no longer require the explicit multi-rate
  machinery that slower/faster couplings need.
- Scale names are moving toward `Symbol` consistently across the API and docs.
- Package compatibility was updated to newer core dependencies:
  Julia `1.10`, `MultiScaleTreeGraph = 0.15.1`, `PlantMeteo = 0.8.2`,
  `Term = 2`.

### Deprecated

- `run!(::ModelList, ...)` is deprecated. Use `run!(PlantSimEngine.ModelMapping(...), ...)`
  instead.
- `run!` with collections of `ModelList` is deprecated. Use collections of
  `ModelMapping` instead.
- `run!(mtg, mapping::AbstractDict, ...)` is deprecated. Construct a
  `PlantSimEngine.ModelMapping(...)` first, or call `run!(mtg, PlantSimEngine.ModelMapping(mapping), ...)`.
- String scale names are deprecated in multi-scale mapping APIs. Use `Symbol`
  scales such as `:Leaf` instead of `"Leaf"`.
- `ModelList` remains available for now but is being phased out in favor of
  `ModelMapping`.

### Migration guide

#### 1. Replace ad hoc mappings with `ModelMapping`

If you previously used `ModelList(...)` directly for single-scale runs, or a
plain `Dict` for MTG runs, migrate to `PlantSimEngine.ModelMapping(...)`.

Before:

```julia
leaf = ModelList(
    process1 = Process1Model(),
    process2 = Process2Model(),
    status = (x = 1.0,),
)

mapping = Dict(
    :Leaf => (ToyAssimModel(),),
    :Plant => (ToyGrowthModel(),),
)
```

After:

```julia
leaf = PlantSimEngine.ModelMapping(
    process1 = Process1Model(),
    process2 = Process2Model(),
    status = (x = 1.0,),
)

mapping = PlantSimEngine.ModelMapping(
    :Leaf => (ToyAssimModel(),),
    :Plant => (ToyGrowthModel(),),
)
```

#### 2. Use rate-specific behavior in `ModelSpec(...)`

When a model should run at a cadence different from the meteo, wrap it in
`ModelSpec(...)` and add the relevant transforms.

Typical pattern:

```julia
mapping = PlantSimEngine.ModelMapping(
    :Leaf => (
        ModelSpec(HourlyLeafModel()) |> TimeStepModel(1.0),
    ),
    :Plant => (
        ModelSpec(DailyPlantModel()) |>
        TimeStepModel(Dates.Day(1)) |>
        InputBindings(; A=(process=:hourlyleaf, var=:A, scale=:Leaf, policy=Integrate())) |>
        MeteoBindings(; T=MeanWeighted()),
    ),
)
```

You do not always need explicit `InputBindings(...)` or `MeteoBindings(...)`:
the runtime can infer simple cases, and PlantMeteo already defines defaults for
common weather variables. But this is now the place where explicit multi-rate
behavior belongs.

#### 3. Ensure weather rows define `duration`

When meteo is provided, `duration` is now mandatory on every weather row.
Without it, PlantSimEngine cannot determine the meteo base timestep or perform
correct aggregation over coarser model clocks.

Before:

```julia
Weather([
    Atmosphere(T=20.0, Wind=1.0, Rh=0.65),
])
```

After:

```julia
Weather([
    Atmosphere(duration=Dates.Hour(1), T=20.0, Wind=1.0, Rh=0.65),
])
```

#### 4. Use `Symbol` scale names

If your mappings still use string scales, migrate them to symbols.

Before:

```julia
mapping = PlantSimEngine.ModelMapping(
    "Leaf" => (ToyAssimModel(),),
)

ModelSpec(DailyPlantModel()) |>
MultiScaleModel([:A => "Leaf"])
```

After:

```julia
mapping = PlantSimEngine.ModelMapping(
    :Leaf => (ToyAssimModel(),),
)

ModelSpec(DailyPlantModel()) |>
MultiScaleModel([:A => :Leaf])
```

#### 5. Prefer `OutputRequest(...)` for explicit exported clocks

If you want clean hourly/daily/weekly exports from a multi-rate simulation, use
`OutputRequest(...)` in `tracked_outputs` and optionally return them directly
from `run!`.

```julia
req = OutputRequest(:Plant, :plant_assim_d;
    name=:plant_assim_daily,
    clock=ClockSpec(24.0, 0.0),
)

out_status, exported = run!(
    mtg,
    mapping,
    meteo;
    tracked_outputs=[req],
    return_requested_outputs=true,
)
```

This is the recommended way to export resampled streams instead of manually
rebuilding them from mixed-rate internal outputs.

#### 6. Add trait defaults where they improve clarity

For reusable models, it is now often worth defining:

- `output_policy(::Type{<:MyModel})` to describe the natural aggregation rule
  for a produced variable,
- `timestep_hint(::Type{<:MyModel})` to declare valid/preferred cadences,
- `environment_hint(::Type{<:MyModel})` to declare default environment aggregation rules.

This is optional, but it makes inference more useful and error messages more
actionable.

### Documentation

The documentation was significantly reorganized and expanded around this
release:

- multi-rate now has dedicated introduction, tutorial, and advanced pages;
- the model execution and API pages describe the new scheduling and inference
  rules;
- outdated draft pages were removed from the published docs;
- multiscale docs were refreshed to match the newer mapping APIs.

### Internal and maintenance notes

- CI and benchmark workflows were refreshed around the new multi-rate runtime.
- Downstream/benchmark setup was cleaned up as part of the release prep.
- Several doc and benchmark follow-up commits after the core implementation were
  included in this release range.

### Included pull requests

- Downstream testing CI changes by @Samuel-amap in [#154](https://github.com/VirtualPlantLab/PlantSimEngine.jl/pull/154)
- AirSpeedVelocity.jl benchmarks by @Samuel-amap in [#155](https://github.com/VirtualPlantLab/PlantSimEngine.jl/pull/155)
- Fix #144 and add to tests by @Samuel-amap in [#156](https://github.com/VirtualPlantLab/PlantSimEngine.jl/pull/156)
- Remove windows and mac from the .yml by @Samuel-amap in [#157](https://github.com/VirtualPlantLab/PlantSimEngine.jl/pull/157)
- Filter out empty status vectors by @Samuel-amap in [#160](https://github.com/VirtualPlantLab/PlantSimEngine.jl/pull/160)
- Streamline graphsim initialisation by @Samuel-amap in [#169](https://github.com/VirtualPlantLab/PlantSimEngine.jl/pull/169)
- Small addendum to the list of PlantSimEngine Julia errors, also used by @Samuel-amap in [#172](https://github.com/VirtualPlantLab/PlantSimEngine.jl/pull/172)
- Bump actions/checkout from 4 to 6 by @dependabot[bot] in [#167](https://github.com/VirtualPlantLab/PlantSimEngine.jl/pull/167)
- Use dependabot action and remove compathelper by @VEZY in [#175](https://github.com/VirtualPlantLab/PlantSimEngine.jl/pull/175)
- Unified interface for model mapping by @VEZY in [#177](https://github.com/VirtualPlantLab/PlantSimEngine.jl/pull/177)
- `ModelMapping` validations at construction by @VEZY in [#178](https://github.com/VirtualPlantLab/PlantSimEngine.jl/pull/178)
- Add `PlantSimEngine.output_policy` trait by @VEZY in [#179](https://github.com/VirtualPlantLab/PlantSimEngine.jl/pull/179)
- Upgrade to MultiScaleTreeGraph v0.15.0 by @VEZY in [#180](https://github.com/VirtualPlantLab/PlantSimEngine.jl/pull/180)
- Fix world age issues by @VEZY in [#184](https://github.com/VirtualPlantLab/PlantSimEngine.jl/pull/184)
- Implement multirate simulations - take 3 by @VEZY in [#174](https://github.com/VirtualPlantLab/PlantSimEngine.jl/pull/174)
