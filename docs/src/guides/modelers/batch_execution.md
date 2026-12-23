# Run models in batches

Suppose four cacao leaves use the same light response and a fifth leaf belongs
to a shade tree with a different response. You can run the cacao calculations
in batches and keep the shade tree's ordinary scalar method. The applications,
plant templates and input connections stay the same.

## Try the mixed scene

The [CPU example](https://github.com/VirtualPlantLab/PlantSimEngine.jl/tree/main/examples/batch_processing)
builds a fresh scene for each run. Its simple equations illustrate dispatch.
The log shows which implementation ran and how many leaves it processed.

```@example mixed_batch
using PlantSimEngine
script = joinpath(pkgdir(PlantSimEngine), "examples", "batch_processing", "cpu.jl")
result = Base.include(@__MODULE__, script)
(result.scalar.log, result.cpu.log, result.cpu.uptake)
```

The two cacao plants share a template. The second plant overrides the maximum
assimilation rate. The scalar implementation visits all four cacao leaves
separately. The CPU batch implementation receives two leaves at a time, once
for each instance's application. The shade leaf still runs once. A single
downstream application multiplies each leaf's assimilation by its area. It
processes all five leaves in one CPU batch, including the shade leaf. Both
runs give the same five uptake rates.

## Choose an executor

Pass the executor when you call `run!`. For example, use
`run!(scene; executor=PlantSimEngine.CPU(), outputs=:all)`. The choice belongs
to this simulation and applies to subsequent `step!` and `continue!` calls.

| Executor | Order of preference within each batch |
| --- | --- |
| Omitted | Scalar `run!` |
| `PlantSimEngine.CPU()` | CPU batch, scalar |
| `PlantSimEngine.GPU()` | GPU batch, CPU batch, scalar |
| `PlantSimEngine.Auto(min_batch_size=256)` | Try GPU for 256 or more targets, then CPU batch and scalar. Smaller batches start at CPU. |

The default threshold for `Auto()` is one. Choose a threshold using timings
that include input preparation, transfers and synchronization on your hardware.
The engine checks membership at each invocation, so adding or removing leaves
may change the choice. With `performance=true`, the counters
`:scheduled_cpu_batches` and `:scheduled_gpu_batches` in
`Advanced.runtime_performance(sim).counts` count scheduled collective kernels.
They exclude nested calls.

## Choose a GPU

Install the Julia package for your hardware in the simulation project.
On an Apple silicon Mac, for instance, load Metal before running a scene
that has a GPU method.

```julia
using PlantSimEngine
import Metal
const PSE = PlantSimEngine
PSE.available_devices()  # (:CPU, :Metal) on a working Mac
sim = run!(scene; executor=PSE.GPU(strict=true), performance=true)
get(PSE.Advanced.runtime_performance(sim).counts, :scheduled_gpu_batches, 0)
```

For NVIDIA, AMD or Intel, replace `import Metal` with `import CUDA`,
`import AMDGPU` or `import oneAPI`. KernelAbstractions and the drivers are
optional. If your driver version leaves KernelAbstractions unloaded, add
it to your project and run `import KernelAbstractions` as well.

`available_devices()` lists functional drivers already loaded in Julia.
Each name uses the driver's current device. Choose the physical card in
the driver before calling `run!`. With a single driver, `GPU()` and `Auto()`
pick it automatically. With several, specify e.g. `PSE.GPU(:CUDA)` or
`PSE.Auto(backend=:CUDA, min_batch_size=256)`. An explicit unavailable
name raises an error. You can also pass a concrete backend object.

With no driver, the ordinary GPU preference allows CPU fallback. Strict
mode raises an error before simulation if there is no device, or when
a matching GPU method declines a batch. CPU-only models can still run
alongside the GPU. Each nonempty `run!`, `step!` or `continue!` must
complete at least one GPU batch, including manual calls. This last check
happens **after** the advance and does not undo changes.

## Provide a collective method

Keep the scalar method and add an optional method for the same model type.
The example uses this pattern with its `CappedResponse` model.

```julia
const PSE = PlantSimEngine

function PSE.run_batch!(batch::PSE.ModelBatch{<:CappedResponse}, ::PSE.CPU)
    for row in batch
        row.status.assimilation = capped_rate(row.status.aPPFD, row.model.capacity)
    end
    return nothing
end
```

By default, a batch contains independent targets of one application with a common
compiled target type. One application may produce several batches. Instances
keep distinct application names even if they use the same model. Each row gives
you the resolved `model`, `object_id`, `status`, `environment`, `constants` and
`context`. Read the parameters from each row to respect object overrides.
Keep these views only for the duration of the call.

PlantSimEngine prepares all inputs and samples the environment before the
collective method runs. It publishes the outputs once the method returns.
Only opt in if rows are independent, including their nested calls. Keep
order-dependent updates, shared state changes and topology edits scalar.

A manual call to `run_call!(context, :leaves)` with a `Many` selector can use
the same batch methods. Each row can use its own `run_call!` or `call_model`.
The original publication rules still apply, including unpublished trials and
[`evaluate_call!`](@ref) followed by [`accept_call!`](@ref). Singular calls,
individual targets and initializers keep their scalar execution.

## Share a GPU launch between plants

The two cacao plants keep their own applications and output histories.
Their light response reads only the inputs and capacity of each leaf.
The model author can let these applications share one GPU launch.

```julia
PSE.batch_key(::CappedResponse, ::PSE.GPU) = :capped_rate
```

With this method, `PSE.Auto(min_batch_size=4)` can send all four cacao
leaves to the GPU together. Without it, each pair falls below the threshold.
The CPU method still runs once per plant. No changes to the templates or
`ModelSpec` declarations are needed.

Return a common key only when processing the rows together preserves the
result, including any effects of preparing their inputs. Use different keys
for incompatible configurations. The default `nothing` keeps applications
separate. PlantSimEngine only considers consecutive scheduled applications
with disjoint objects, compatible types and no dependencies between them.
Applications with hard calls keep their own batches.

## Add a device method

The [GPU example](https://github.com/VirtualPlantLab/PlantSimEngine.jl/blob/main/examples/batch_processing/gpu.jl)
implements `PSE.run_batch!(batch::PSE.ModelBatch{<:CappedResponse}, ::PSE.GPU)`.
It gathers numerical inputs and parameters in row order, launches a
KernelAbstractions kernel, waits for completion and writes the results back to
the same rows. The example uses its own Julia environment for the optional
packages. The model package chooses the precision and manages device memory.

The executor carries the resolved backend. Use `PSE.gpu_vector(gpu.backend, T, n)`
to allocate device storage and include `PSE.gpu_device_key(gpu.backend)` in
the workspace key. For model packages, define the device method in a
KernelAbstractions extension with a `PSE.GPU{<:KernelAbstractions.Backend}`
argument. A matching method can decline a whole batch before writing anything.

```julia
PSE.batch_available(batch::PSE.ModelBatch{<:CappedResponse}, gpu::PSE.GPU) =
    applicable(PSE.gpu_device_key, gpu.backend) && all(row -> row.status.aPPFD isa Float32, batch)
```

This predicate must be read-only. You can also inspect the resolved child model
with `call_model(row.context, :name)` for a singular dependency. Returning
`false` lets the engine try the next implementation. An exception propagates
without replaying the rows, because a kernel may already have changed state.

If the eligibility check already has to gather every input, you can do
both in one pass at the start of `run_batch!`. Return `PSE.BatchUnavailable()`
when any row is unsupported. This declines the entire batch and allows the
usual fallback. Make this decision before launching a kernel, modifying a
status, recording a trial or making any other observable change.

## Reuse device buffers

Inside `run_batch!`, ask for scratch space with a key that identifies the
backend, device and data layout. For example, a CPU method can reuse a vector.

```julia
inputs = PSE.batch_workspace!(batch, (:cpu, Float32)) do
    Vector{Float32}(undef, length(batch))
end
for (i, row) in enumerate(batch)
    inputs[i] = row.status.aPPFD
end
```

A scheduled batch keeps one workspace in its simulation. A new key or row
type starts a fresh workspace. Pooled applications and manual calls get
temporary buffers. Refill inputs from live values on every invocation,
including weather and values provided by other models. Keep all status,
context and trial references local to the current invocation.

### Keep parameters when a plant grows

Suppose leaves `a` and `c` already have converted parameters. A new leaf
`b` enters the batch between them. PlantSimEngine can pass `[1, 0, 2]`
to an optional update function. The first and third rows reuse the old
parameters. Only the middle row needs a conversion. Removing `a` on the
next step would give `[2, 3]`.

For the example's `CappedResponse`, a batch method could maintain a column
of capacities like this.

```julia
update = function (previous, sources)
    return [iszero(src) ? batch[i].model.capacity : previous[src]
            for (i, src) in enumerate(sources)]
end
capacities = PSE.batch_workspace!(batch, (:cpu, :capacity); update) do
    [row.model.capacity for row in batch]
end
```

Indices refer to the last use of this workspace, even if several edits
occurred while the batch was skipped. A zero also marks changed bindings,
including a replacement at the same batch size. An update may return new
storage or reuse the old allocation. A backend can keep spare device slots
and transfer only changed parameters. Without an update function, changes
to the batch trigger a fresh allocation. A refresh without reliable target
information also starts fresh. Unaffected applications keep their caches.

The first flower on a plant may start an output history of its own. If all
new histories belong to newly registered organs and the existing histories
are unchanged, the leaf batches keep their workspaces. A new reader of
past leaf values can require a wider refresh, as can a change in the length
of an existing history.

For a scheduled batch with shared weather, the engine prepares the inputs
of every target before the first write. It then exposes the rows through
an indexed view, so the weather and constants are stored once per batch.
Spatial samplers can still supply a different weather row for each leaf.

## Compile the same model for a device

Try one row from the cacao example on the CPU first. The first argument to
`KernelModel` is the same model that implements `run!`. Passing `nothing` to
`CappedResponse` disables the host log. Every field the method reads or writes
has an initial value and a fixed type.

```@example mixed_batch
leaf = BatchCPUExample.CappedResponse(16f0, nothing)
model = PlantSimEngine.KernelModel(leaf)
initial = (aPPFD=384f0, assimilation=0f0)
result = PlantSimEngine.kernel_step(model, initial, nothing, nothing, Val((:assimilation,)))
@assert result.assimilation == 16f0
result
```

With KernelAbstractions loaded, `PlantSimEngine.run_kernel!` runs that same
step for each independent row. The [GPU adapter](https://github.com/VirtualPlantLab/PlantSimEngine.jl/blob/main/examples/batch_processing/gpu.jl)
builds a vector of rows, transfers it, checks the backend and writes back the
results. A row contains `model`, `status` and `environment`. The output is a
vector of named tuples in the requested field order.

### Keep a local trial inside a single kernel

A leaf energy balance can call photosynthesis repeatedly as it updates leaf
temperature. Photosynthesis can in turn call a stomatal model. If all three
share the same leaf state, the model package can prepare a concrete tree
for each row.

```julia
law = PSE.KernelModel(stomata)
photo = PSE.KernelModel(photosynthesis; stomatal_conductance=law)
tree = PSE.KernelModel(balance; photosynthesis=photo)
```

The child names match the symbols passed to `call_model` and `run_call!`.
Julia specializes the kernel on the concrete models. Two leaves can have
different parameter values in the same launch. Group different concrete
trees into separate launches.

Inside `run_batch!`, request the local calls in order. Each row gives you the
two child models and their live inputs.

```julia
trials = PSE.local_trials(batch, (:photosynthesis, :stomatal_conductance))
isnothing(trials) && return PSE.BatchUnavailable()
photo, law = trials[1]
photo.model, law.model, photo.status.aPPFD
```

The scheduler already knows which object each call targets. On first use
the engine checks that the two calls can share local state. A scheduled
batch reuses the resulting links across steps. After a targeted change,
only new and affected rows need their links resolved again. Manual batches
and pooled applications prepare the links for each invocation.

When every row has executed the whole chain, validate all results, then
call `PSE.record_trials!(trials)` once before updating live statuses.
This tells the engine which evaluations are out of date. To inspect an
individual call, use `PSE.local_trial(row.context, :photosynthesis)` and
`PSE.record_trial!` for each executed child instead.

### Keep model parameters on the device

A model package can use a custom kernel to keep a vector of model trees
on the device while updating a smaller array of inputs. Use
`PSE.kernel_step!` with private storage inside the kernel. For example,
when every leaf shares the same weather and `initial` contains all typed
status fields, one work item can supply its own irradiance.

```julia
@kernel function canopy!(out, trees, light, initial, weather, constants)
    storage = @private typeof(initial) (1,)
    i = @index(Global, Linear)
    state = merge(initial, (; aPPFD=light[i]))
    out[i] = PSE.kernel_step!(storage, trees[i], state, weather, constants, Val((:A,)))
end
```

For spatial weather, supply the sample for the current leaf. Once the device
has finished, copy the requested fields back to the corresponding rows.
The model author remains responsible for all declared outputs.

!!! compat "Experimental model kernels"
    The device context supports local unpublished calls with an explicit
    `sampled_environment` and `publish=false`. The models must share scalar
    fields and use operations supported by the device. Scheduling, temporal
    resampling, logging, object changes and output publication stay on the
    host. A model package still provides the batch adapter and decides
    which combinations it can safely run.
