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

function plants()
    growth = ModelSpec(RadiationUseEfficiency(1.5f0); on=Many(scale=:Plant))
    return CompositeModel(
        Object(:plant_1; scale=:Plant, status=Status(intercepted_par=10f0)),
        Object(:plant_2; scale=:Plant, status=Status(intercepted_par=6f0));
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

cpu = run!(plants(); executor=PSE.CPU(), performance=true)
@assert PSE.Advanced.runtime_performance(cpu).counts[:scheduled_cpu_batches] == 1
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
const Batch{M} = PSE.ModelBatch{<:M}
const KernelGPU = PSE.GPU{<:KA.Backend}

PSE.run_batch!(batch::Batch{RadiationUseEfficiency}, gpu::KernelGPU) =
    PSE.run_kernel_batch!(batch, gpu.backend)
```

`Batch` and `KernelGPU` are ordinary Julia type aliases. Define them once
per module. Neither alias creates an object.
For another compatible model, only the model name in the method changes.

| Part of the method | What it tells Julia |
| --- | --- |
| `Batch{RadiationUseEfficiency}` | Choose this method for a batch of this model, including parameterizations such as `RadiationUseEfficiency{Float32}`. |
| `gpu::KernelGPU` | Choose it when the executor has a KernelAbstractions backend. A bare `PSE.GPU` also matches an absent backend or a custom one. |
| `PSE.run_kernel_batch!(batch, gpu.backend)` | Pack the numerical data, launch the equation for each row and write the outputs back. Return the result so the engine can handle an unsupported batch. |

For comparison, here is the same method with the aliases expanded.
You only need to define it once.

```julia
PSE.run_batch!(batch::PSE.ModelBatch{<:RadiationUseEfficiency},
               gpu::PSE.GPU{<:KA.Backend}) =
    PSE.run_kernel_batch!(batch, gpu.backend)
```

Both `run_batch!` and the packing code run on the CPU. The GPU executes
the scalar `run!` with a private copy of each plant's numerical state.
The object graph, row views and diagnostic printing stay on the CPU.

## Check that the GPU actually ran

Load one driver. Here we use Metal on Apple silicon. Substitute `CUDA`,
`AMDGPU` or `oneAPI` for the corresponding hardware. If several drivers
are loaded, pass the desired name, for example `PSE.GPU(:Metal; strict=true)`.

```julia
import Metal
PSE.available_devices()
gpu = run!(plants(); executor=PSE.GPU(strict=true), performance=true)
@assert PSE.Advanced.runtime_performance(gpu).counts[:scheduled_gpu_batches] == 1
@assert increments(gpu) == reference
increments(gpu)
```

This scene has one scheduled application and takes one step, so we expect
one scheduled GPU batch. In a mixed scene, CPU-only models can still run
alongside it. The counter counts batches, and a batch can require several
launches when different child model types are present.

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

### Decline an unsupported precision

The example uses `Float32` throughout. If your device implementation only
supports that precision, check both the model and the inputs before doing
any work. For this model you can add the following method.

```julia
function PSE.batch_available(batch::Batch{RadiationUseEfficiency}, ::KernelGPU)
    return all(row -> row.model.rue isa Float32 &&
                      row.status.intercepted_par isa Float32, batch)
end
```

A single unsupported row declines this batch. The regular `PSE.GPU()`
preference then tries a CPU batch or the scalar equation. Strict mode
reports the decline. This check is optional and must be read-only.

## Check accuracy before measuring speed

1. Compare fresh CPU and GPU scenes over several steps. Include parameter
   overrides, boundary inputs and different numbers of objects. Compare
   every relevant output by object ID. The products above are exact. For
   nonlinear equations choose tolerances in physical units, check conserved
   quantities and inspect iteration limits.
2. Run once to compile each combination of model types. Time repeated
   advances with the same weather, outputs and step count. Include input
   preparation, transfers, synchronization and write-back. Disable
   `performance=true` for both timed runs.
3. Try several batch sizes on the target device. This two-plant example
   demonstrates dispatch. The transfer and launch costs can dominate small
   batches. Use `PSE.Auto(min_batch_size=...)` with a threshold measured
   for your workload.
