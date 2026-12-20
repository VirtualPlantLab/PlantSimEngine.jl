# Compile a scenario with JuliaC

Use JuliaC to turn a `CompositeModel` into a standalone executable. This
guide starts with a fixed one-object model. For a plant that starts
without leaves, creates one and measures its width, go directly to
[Prepare a growing plant](@ref).

Both apps use the same model kernels as an interactive `run!`. Their
source code defines the models and connections. Each executable reads
its input values at launch, so you can change the number of steps or the
new leaf's initial width between runs.

| Goal | Start with | Result |
|:-----|:-----------|:-------|
| Explore a model in Julia | `run!(model)` | A simulation advanced through the requested steps |
| Check that the model can be prepared | `Compilation.prepare(model)` | A separate simulation at step zero, ready for `step!` |
| Distribute an application | `Compilation.compile(...)` | A folder containing the executable and its libraries |

!!! compat "Julia versions for these examples"
    The interactive comparison below needs Julia 1.11 or later because the
    example module defines `@main`. To reproduce the Linux executable builds,
    use Julia 1.13.4, JuliaC 0.3.12 and a C compiler.

## Compare the two executions in Julia

You can run this comparison in your own Julia project. The call to
`pkgdir(PlantSimEngine)` locates the example in the installed package.

The repository's `examples/compiled_scenario` app contains two teaching
models. One reads an increment of `2.5` from its local environment. The
other reads a coefficient from a second provider, mapped to its `factor`
input, and adds the scaled increment to a running total. The consumer is
listed first in the `CompositeModel`. PlantSimEngine's scenario plan puts
the producer first because the consumer needs its output.

```@example compile_scenario
using PlantSimEngine
include(joinpath(pkgdir(PlantSimEngine), "examples", "compiled_scenario", "src", "PSECompiledScenario.jl"))

ordinary = run!(PSECompiledScenario.make_model(); steps=4, outputs=:none)
model = PSECompiledScenario.make_model()
Diagnostics.explain_schedule(model)
program = Compilation.prepare(model)
continue!(program; steps=2)
step!(program)
step!(program)
@assert final_state(program) == final_state(ordinary)
(current_step=current_step(program), total=final_state(program).total)
```

`Compilation.prepare` takes an authored `CompositeModel` before a run binds
its live status. Diagnostics such as `explain_schedule` and
`explain_bindings` leave it available for preparation. To compare with an
ordinary run, construct both models from the same recipe, as above.
The prepared program owns its status. Use `current_step` and `final_state`
to inspect it, and `continue!` or `step!` to advance it.

## Build the example executable

Julia 1.13.5 with JuliaC 0.3.12 can report an unresolved call to `foldl`
in `REPL.History.__init__` even for an application
that only imports `REPL`. You can still run PlantSimEngine interactively
on Julia 1.13.5.

Build from a writable PlantSimEngine checkout. If you installed the package
with `Pkg.add`, first clone the repository in a separate directory.

```sh
git clone https://github.com/VirtualPlantLab/PlantSimEngine.jl.git
cd PlantSimEngine.jl
```

For a released version, check out the matching release tag. From the
repository root, instantiate the app project once.

```sh
julia --project=examples/compiled_scenario -e 'using Pkg; Pkg.instantiate()'
```

The app project points to the local PlantSimEngine checkout in `[sources]`.
The example pins `Libiconv_jll` to 1.18.0 in the app's `Project.toml`.
With version 1.18.1 on Linux, JuliaC 0.3.12 reports unresolved calls to
`string` and `convert` in `Libiconv_jll.__init__`. If your build reports
these errors, use the same dependency and compatibility entries in your app.

Use a separate environment for the build tools. From the repository root,
start a fresh Julia session and run:

```julia
using Pkg
Pkg.activate(; temp=true)
Pkg.develop(path=pwd())
Pkg.add(Pkg.PackageSpec(name="JuliaC", version=v"0.3.12"))

using JuliaC, PlantSimEngine
bundle = Compilation.compile(
    abspath("examples", "compiled_scenario");
    destination=abspath("compiled-scenario"),
    name="simulation",
)
```

Choose a destination that does not yet exist. `Compilation.compile` uses safe
trimming and a generic CPU target. It returns the bundle's `directory` and
`executable` paths. JuliaC is only needed in the build environment. [JuliaC](https://github.com/JuliaLang/JuliaC.jl)

From a shell at the repository root, run the built executable. The two
commands should each print `4,10.0`.

```sh
./compiled-scenario/bin/simulation 4
./compiled-scenario/bin/simulation 2 2
```

The second command advances one program in two chunks. It keeps the
accumulated state between chunks. Distribute the whole bundle, including
its libraries. Build and test a bundle for each operating system and CPU
architecture you support. If your app uses bundled artifacts, point
`JULIA_DEPOT_PATH` to the bundle's `share/julia` directory when running it.

## Adapt the app to your model

Define your scenario in a named package with a `Project.toml` and a
`src/PackageName.jl` module. In the module, call
`const program = Compilation.prepare(make_model())` and add a `@main`
entry point. Use the entry point to parse arguments, advance the program,
and write the result. JuliaC loads the module during the build, so put the
fixed scenario in `make_model()` and handle runtime data in the entry point.

### Prepare a fixed scene

Use the default `growth=false` when all objects and their bindings are known
at preparation. A fixed scene can contain several plants, organs imported
from an MTG and a shared environment. Weather, model state and fluxes can
change every step. Applications can use different schedules, call other
models and exchange values through `Many` inputs or distributed outputs.

For example, run the two models above on two plants. Each plant has its
own accumulator. The same scheduler and kernels drive both simulations.

```@example compile_scenario
function pair()
    plants = Many(scale=:Plant)
    CompositeModel(Object(:east; scale=:Plant), Object(:west; scale=:Plant);
        applications=(
            ModelSpec(PSECompiledScenario.FixedRate(); name=:rate, on=plants,
                environment=Environment(backend=(rate=2.5,))),
            ModelSpec(PSECompiledScenario.Accumulate(); name=:total, on=plants,
                environment=Environment(backend=(factor=1.0,))),
        ))
end

scene = Compilation.prepare(pair(); growth=false, outputs=:all)
continue!(scene; steps=4)
reference = run!(pair(); steps=4, outputs=:all)
@assert final_state(scene, Many()) == final_state(reference, Many())
@assert collect(outputs(scene)[(:total, ObjectId(:west), :total)]) ==
        collect(outputs(reference)[(:total, ObjectId(:west), :total)])
final_state(scene, :west).total
```

Preparation resolves the current targets, including manual calls to groups.
Choose `outputs` as for `run!`. Its default, `:none`, skips optional histories.
A fixed simulation rejects changes that require rebuilding its topology or
bindings, such as adding an organ or moving an object to another provider.
Choose `growth=true` before preparation if the scene needs such changes.

An application captures the prepared state at build time. The executable
above reads the step count at launch. Any other launch-time inputs need
explicit handling in your entry point. Test the actual entry point with
JuliaC in safe mode. A successful preparation in Julia alone cannot verify
all calls made by your kernels and their dependencies.

### Prepare a growing plant

Use `growth=true` when an application can create objects during the
simulation, including its first step. Keep the growth rules, selectors
and calls in the same `ModelSpec` declarations you use with `run!`.
The growth model supplies the parent and initial values when it creates each
organ. Model ports and the source cells present at preparation determine the
storage types available to a new organ.

```julia
const simulation = Compilation.prepare(make_model(); growth=true, outputs=:all)
```

This returns a private `Simulation` at step zero. In the application's
`@main`, call `continue!(simulation; steps)` or `step!(simulation)` as usual.
Read an object's state with `final_state(simulation, id)` and its retained
history through `outputs(simulation)`.

#### From a bud to a measured leaf

The runnable app in `examples/compiled_leaf_growth/src/PSELeafGrowth.jl`
starts with one plant in an MTG and no leaves. Its three applications use
the public `ModelSpec` and `CompositeModel` constructors.

| Application | Runs on | Reads | Writes or calls |
|---|---|---|---|
| Emergence | Plant | Its own `Bud` | Advances `plant_day` and creates a leaf with its birth day and width |
| Expansion | Leaf | Its birth day and the parent plant's day | Grows `width_mm` and calls the observation model on the same leaf |
| Observation | Leaf | The live `width_mm` on that leaf | Publishes `observed_mm` |

The architecture model keeps the bud's opening date and state on its plant.
At emergence it calls `add_organ!(source_node(context), context, :/, :Leaf, 2;
initial_status=(born_on=status.plant_day, width_mm=bud.initial_width_mm))`.
PlantSimEngine registers the leaf and binds its models. The input and output
declarations supply the concrete types. The two width ports share a
`VariableContract` in millimetres. The expansion model owns the leaf's
width and updates the same cell on later days. Its `run_call!` publishes
the reader's measurement after each update.

To adapt the example, assemble the growth model, its possible consumers and
their calls before constructing the `CompositeModel`. To run emergence on
every plant in a stand, use `on=Many(scale=:Plant)` and give each plant its
own `Bud`. Only the emergence model reads that state. Each leaf reads its
own parent's clock through `Ancestor(scale=:Plant)` and retains its own width.
An architecture model can keep branch geometry and botanical annotations in
the MTG. When another model needs a changing quantity, publish it through an
output on the plant or organ where the consumer reads it.

Instantiate `examples/compiled_leaf_growth` with Julia 1.13.4. The example
accepts MultiScaleTreeGraph 0.17.x or 0.16.x starting at 0.16.1.
With that project active, obtain the reader's history from an ordinary simulation.

```julia
using PSELeafGrowth, PlantSimEngine
sim = run!(PSELeafGrowth.make_model(); steps=4, outputs=:all)
last.(outputs(sim)[(:observation, ObjectId(2), :observed_mm)]) # [1.5, 2.0, 2.5]
```

The executable reads the emergence day and initial width from its two
arguments. Its `@main` function sets these values on the plant's bud before
the first step, then prints the leaf width and the observation at each step
from emergence onwards.

```@eval
Main.DocsSources.section(
    "examples/compiled_leaf_growth/src/PSELeafGrowth.jl",
    "function (@main)(args)", "\n\nend",
)
```

Build the executable from the repository root in the
[JuliaC build environment](@ref "Build the example executable").

```julia
bundle = Compilation.compile(abspath("examples", "compiled_leaf_growth");
    destination=abspath("compiled-leaf-growth"), name="leaf-growth")
```

Run the same executable with two birth days and initial widths. Each line
gives the simulation time, the width in millimetres and the reader's measurement.

```console
$ ./compiled-leaf-growth/bin/leaf-growth 2 1.5
2.0,1.5,1.5
3.0,2.0,2.0
4.0,2.5,2.5
$ ./compiled-leaf-growth/bin/leaf-growth 4 7.25
4.0,7.25,7.25
5.0,7.75,7.75
6.0,8.25,8.25
```

The birth day and width are read at launch. The organ scale, port types,
units and possible call target are known when JuliaC builds the executable.

## Types available during growth

The preparer uses the ID types of registered objects and IDs named in
`ModelSpec(...; on=...)`, the declared input and output types, and the possible
callees for each application. For example, `on=Many(scale=:Leaf)` allows
the initial plant to have zero leaves. The prepared simulation stores the
types needed to attach the leaf model when a leaf appears. An application
declared with `on=One(...)` requires exactly one target at preparation.
Steps, organ counts and initial values can vary at runtime.

Suppose a plant starts as `Object(:palm; scale=:Plant)` and its architecture
model later registers leaves with IDs such as `(:palm, :Leaf, 1)`. The registry
sees only a `Symbol` at step zero. If no application names a leaf ID, supply
the future ID type once when preparing this scenario.

```julia
simulation = Compilation.prepare(model; growth=true,
    object_id_types=(Tuple{Symbol,Symbol,Int},))
```

The trailing comma makes this a tuple containing one ID type. It covers
different plant names, organ labels such as `:Leaf` and `:Internode`, and
every integer slot. With numeric plant IDs, a leaf such as `(1, :Leaf, 7)`
uses `Tuple{Int,Symbol,Int}`. Each object's scale selects the models that
apply to it.
Once the leaf exists, select it with `One(id=ObjectId((:palm, :Leaf, 1)))`.
The MTG example above uses integer IDs for both the plant and its leaves, so
its preparation already knows their type.

### Inputs and distributed outputs

If the declarations leave a port type undetermined, preparation reports the
application or input involved.
For example, the preparer can derive a new leaf's scalar inputs from a
declared source and its local outputs from the model's ports. A custom
environment binding that chooses its handle type at runtime needs additional
information. The current interface reports this case when preparing a family
with no targets yet. A writer present at step zero can keep distributing
outputs when a later reader requests the history of one of its local outputs.
A scene-wide light model can also start with zero leaves. Select the fixed
scene with `on=One(id=:scene)` and declare its leaf flux with
`Distributed(Default(0.0))` and `OutputTo(Many(SceneScope(); scale=:Leaf))`.
When every destination uses a `Float64` cell for that flux, the first leaf
receives its value at the next execution of the light model. A request for
the flux history records that first sample.
A distributed writer needs a representative at step zero for each combination
of model type and object ID type on which it may run. If a fixed set of emitters
sends values to a growing population, select the emitters by ID and the
destinations by scale. For example, `on=Many(id=(7, :lamp), scale=:Emitter)`
keeps the two emitters fixed while `OutputTo(Many(Subtree(); scale=:Leaf))`
includes leaves born later under either emitter.

For example, two parents may store the same field as `Float32` and
`Float64`. A newborn leaf with a single live `One(Ancestor(...))` input
can share either parent's reference, even if the initial plant has no
leaves. If several scalar inputs can each change reference type, preparation
requires examples of the possible combinations in the initial scene.
Run the app's JuliaC safe build and compare its trajectories with ordinary
Julia for the families your application creates.

## Troubleshoot a JuliaC build

For a multi-object app that reads values from other organs, declare what the
reader needs. For example, `ages=Required(Vector{Real})` with
`Many(scale=(:Leaf, :Flower), var=:birth, from_status=true)` lets the reader
use a leaf's `Float64` value and a flower's `Float32` value. Writing
`ages=Default(Real[])` also asks PSE to make a private copy of the default.
With Julia 1.13.3 and JuliaC 0.3.12, the safe verifier reports unresolved
calls in `deepcopy(::Vector{Real})` even when that array starts empty.

When a scenario mixes user-defined object ID types, selection uses
`string(T)` to order the different families. If JuliaC reports an unresolved
`show` in this lookup, a method such as `Base.string(::Type{MyLeafId}) = "MyLeafId"`
on your own ID type supplies its label. PlantSimEngine already prepares labels
for integer IDs, symbols and tuples of these types.

If preparation rejects a model, check the declarations for the reported
application. If JuliaC's safe verifier rejects a call,
start with the first unresolved call in its error output. Check the types
of its arguments and look for abstract containers, dynamic method lookup,
`eval`, or reflection on that path. Keep data parsing and file access in
the entry point where possible. After building, compare representative
final states and split runs with an independent ordinary `run!` before
measuring performance.
