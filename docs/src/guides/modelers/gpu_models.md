# Run your model on a GPU

Start with the two plants from [your first model](../../journeys/modelers/basic_model.md).
Each plant multiplies intercepted light by a radiation-use efficiency.
We will look inside a batch, then ask PlantSimEngine to run this same
equation on a GPU. The first two steps work on any CPU.

## Get a reference result

Use the bundled teaching model. Its scalar `run!` writes
`status.biomass_increment = model.rue * status.intercepted_par`.
Each call to `plants()` gives us fresh state for a fair comparison.

```@example biomass_batch
using Dates, PlantSimEngine
const PSE = PlantSimEngine
include(joinpath(pkgdir(PSE), "skills", "plantsimengine", "assets", "minimal-model.jl"))
using .MinimalModelExample

function plants(rue=1.5f0, light=(10f0, 6f0))
    growth = ModelSpec(RadiationUseEfficiency(rue); on=Many(scale=:Plant))
    return CompositeModel(
        Object(:plant_1; scale=:Plant, status=Status(intercepted_par=light[1])),
        Object(:plant_2; scale=:Plant, status=Status(intercepted_par=light[2]));
        applications=(growth,), environment=(duration=Day(1),),
    )
end

function increments(sim)
    return (final_state(sim, :plant_1).biomass_increment,
            final_state(sim, :plant_2).biomass_increment)
end

reference = increments(run!(plants()))
@assert reference == (15f0, 9f0)
reference
```

The plants intercept 10 and 6 mol of photons. With an efficiency of
1.5 g dry matter per mol, we expect 15 and 9 g of dry matter for the day.

## Look inside one batch

PlantSimEngine calls `run_batch!` once with both plants. Inside this CPU
method, print the ID, input and parameter of each row, then call the original
equation. This diagnostic method is optional. You can skip the CPU loop when
adding GPU support.

```@example biomass_batch
function PSE.run_batch!(batch::PSE.ModelBatch{<:RadiationUseEfficiency}, ::PSE.CPU)
    for row in batch
        println((id=row.object_id.value, par=row.status.intercepted_par, rue=row.model.rue))
        PSE.run!(row.model, row.status, row.environment, row.constants, row.context)
    end
    return nothing
end

cpu = run!(plants(); executor=PSE.CPU())
@assert increments(cpu) == reference
```

The two rows are **two plants at the same time step**. Each has its own
status. PlantSimEngine fills the inputs before the call and publishes the
outputs afterwards. The same method works when more plants join the batch.

## Delegate the batch to PlantSimEngine

For this example add KernelAbstractions and the driver for your machine to
your simulation project. In a model package, put the following definitions
in its optional KernelAbstractions extension. Import your model type there
and use `import PlantSimEngine as PSE`. Keep the scientific `run!` method
in the main package so CPU users can load it without GPU packages.

```julia
import KernelAbstractions as KA

function PSE.run_batch!(batch::PSE.ModelBatch{<:RadiationUseEfficiency},
                        gpu::PSE.GPU{<:KA.Backend})
    return PSE.run_kernel_batch!(batch, gpu.backend)
end
```

PlantSimEngine supplies both arguments. When adapting this method to
another independent model with the same requirements, replace
`RadiationUseEfficiency` with your model's name.

| Part of the method | What it does |
| --- | --- |
| `PSE.ModelBatch{<:RadiationUseEfficiency}` | Matches batches for this model family. The `<:` includes concrete types such as `RadiationUseEfficiency{Float32}` and `RadiationUseEfficiency{Float64}`. |
| `PSE.GPU{<:KA.Backend}` | Matches GPU executors with a KernelAbstractions backend. A bare `PSE.GPU` would also match a missing backend or an unrelated custom one. |
| `PSE.run_kernel_batch!(batch, gpu.backend)` | Packs the data, launches the calculation and writes the outputs back. Return its result to let the engine handle a declined batch. |

Both `run_batch!` and the packing code run on the CPU. The GPU executes
the scalar `run!` with private numerical state for each plant. The
object graph, row views and diagnostic printing stay on the CPU.

### Specify which values the device method supports

The signature selects the method. Its equation must also work with the
actual values in the batch. For this demonstration we have tested the GPU
calculation with `Float32`. Limit the device method to those values with
a read-only check on the host.

```julia
function PSE.batch_available(batch::PSE.ModelBatch{<:RadiationUseEfficiency},
                             ::PSE.GPU{<:KA.Backend})
    return all(batch) do row
        row.model.rue isa Float32 &&
        row.status.intercepted_par isa Float32 &&
        row.status.biomass_increment isa Float32
    end
end
```

The check is specific to this example. In a model with weather or
constants, check those values too. A single unsupported row declines the
whole batch before launch. The regular `PSE.GPU()` preference then tries
a CPU batch or the scalar equation. Strict mode reports the decline.
An error during compilation or execution on the GPU propagates to the caller.

## Run the model on a GPU

Load one driver. Here we use Metal on Apple silicon. Substitute `CUDA`,
`AMDGPU` or `oneAPI` for the corresponding hardware. If several drivers
are loaded, pass the desired name, for example `PSE.GPU(:Metal; strict=true)`.

```julia
import Metal
PSE.available_devices()
gpu = run!(plants(); executor=PSE.GPU())
@assert increments(gpu) == reference
increments(gpu)
```

The GPU preference allows CPU fallback. To require GPU execution in this
example, use `executor=PSE.GPU(strict=true)`. Strict mode works with the
default settings for performance counters.

## Will my equation work?

Start with a single question. Can you compute each object's result from
its own inputs, parameters and sampled weather, in any row order?

| If your model does this | How to prepare it |
| --- | --- |
| Reads another leaf's new result or changes a shared total | Separate independent leaf calculations from the reduction. Keep growth, topology edits and shared updates on the CPU. |
| Carries a log, dictionary or mutable workspace in its parameters | Supply a `model` conversion that keeps only immutable numerical fields on the device. Keep logging on the host. |
| Builds a temporary vector, grows an array or dispatches through an abstract field | Use concrete fields, scalar accumulators and fixed-size tuples. Check every helper called by the equation. Adding `@inline` alone cannot make unsupported operations work. |
| Uses a hard-coded `Float64` constant | Check the device's precision support. Use `zero(x)`, `one(x)` or `oftype(x, 0.5)` where the value should follow `x`. Test with the chosen precision. |
| Reads constants or values missing from the declarations | The defaults read declared inputs, the root's declared weather and current outputs. Pass `constants` explicitly when needed. The default is `nothing`. |
| Throws errors or prints inside the equation | Check domains before launch. Use the host-side `validate` callback to check results before write-back. A failed launch is never retried on the CPU. |

For a coupled model, only the scheduled parent needs the device method.
A leaf energy balance can call photosynthesis repeatedly on private state.
Every declared child must run at least once on that same object with the
same sampled weather, sharing state and using `publish=false`. Consult
[the batch guide](batch_execution.md) for all restrictions, input conversions,
fallback and the example that removes a diagnostic log.

## Keep your model parametric

Keep the parameter field `rue::T` in `RadiationUseEfficiency{T}`. Julia
knows the concrete type for each instance. A field declared without a
type has type `Any`. Writing `rue::Float32` would force every simulation
to use that representation. Let the caller choose the values instead.

The call `plants()` uses `Float32` inputs. Use the same model with ordinary
`Float64` values and the check above keeps this calculation on the CPU.

```julia
wide = run!(plants(1.5, (10.0, 6.0)); executor=PSE.GPU())
@assert increments(wide) === (15.0, 9.0)
```

Other implementations can support `Float64` directly or explicitly
prepare a `Float32` copy in their device method. Document any conversion
and test its precision. PlantSimEngine does not automatically narrow the
input values.

### Units and uncertainty

Choose output storage for the **result of the equation**. Multiplying
g/mol by mol produces g. An output initialized with `zero(model.rue)`
would still have units of g/mol. Likewise, a fixed parameter times
uncertain light needs an output that can hold the uncertainty. See
[uncertainty propagation](../data/uncertainty_propagation.md) for a
`status_transform` example.

A custom number can run on a GPU if its data fit in the device
representation and all required operations compile there. The generic
launcher checks that the packed values are `isbits`. This check alone
cannot guarantee that a particular equation will compile.

The optional [numerical types example](https://github.com/VirtualPlantLab/PlantSimEngine.jl/blob/main/examples/batch_processing/numeric_types.jl)
uses a separate model whose input and output types follow the quantities.
For this multiplication on Metal, unit-bearing `Float32` quantities kept
their units and four `StaticParticles` samples matched the CPU one by one.
Ordinary `Particles` contain a vector and the batch took the CPU path.
These checks cover this equation and these specific types.

If an implementation accepts plain numbers, convert quantities to the
declared units before extracting magnitudes. A variable contract describes
the expected units. It does not convert values. To propagate uncertainty,
keep the distribution on the CPU or run individual draws as independent
simulations. Preserve paired inputs and shared draws across objects and
steps. Replacing a distribution by its mean loses the spread.

## Optional diagnostics for GPU execution and CPU fallback

If you want to see which method ran, enable counters for a separate
diagnostic run. The executor selects the device. `performance=true`
records what happened and is off by default.

```julia
function batch_counts(scene)
    probe = run!(scene; executor=PSE.GPU(), performance=true)
    counts = PSE.Advanced.runtime_performance(probe).counts
    return (cpu=get(counts, :scheduled_cpu_batches, 0),
            gpu=get(counts, :scheduled_gpu_batches, 0))
end

@assert batch_counts(plants()) == (cpu=0, gpu=1)
@assert batch_counts(plants(1.5, (10.0, 6.0))) == (cpu=1, gpu=0)
```

These checks assume a working GPU and the optional CPU method above.
Both plants share one scheduled batch. Without the CPU method, the
second case runs the scalar equation and both counters are zero.

## Check accuracy before measuring speed

1. Compare fresh CPU and GPU scenes over several steps. Include parameter
   overrides, boundary inputs and different numbers of objects. Compare
   every relevant output by object ID. The products above are exact. For
   nonlinear equations choose tolerances in physical units, check conserved
   quantities and inspect iteration limits.
2. Run once to compile each combination of model types. Time repeated
   advances with the same weather, outputs and step count. Include input
   preparation, transfers, synchronization and write-back. Leave the
   counters off for both timed runs.
3. Try several batch sizes on the target device. This two-plant example
   demonstrates dispatch. The transfer and launch costs can dominate small
   batches. Use `PSE.Auto(min_batch_size=...)` with a threshold measured
   for your workload.
