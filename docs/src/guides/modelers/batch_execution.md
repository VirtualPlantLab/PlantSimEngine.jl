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

## Reuse a scalar model on a fixed CPU batch

Suppose a leaf model reads `light`, writes `rate` and uses only its own
parameters. If the leaves are independent, the model package can keep the
equation in its usual `run!` method and declare how the CPU may execute it.

```@example leaf_columns
using PlantSimEngine, Dates
const PSE = PlantSimEngine

PSE.@process "light_response" verbose=false
struct LightGain{T} <: AbstractLight_ResponseModel
    slope::T
end
PSE.inputs_(::LightGain) = (light=Required(Real),)
PSE.outputs_(m::LightGain) = (rate=zero(m.slope),)

function PSE.run!(model::LightGain, status, environment, constants, context)
    status.rate = model.slope * status.light
    return nothing
end

PSE.cpu_batch(::Type{<:LightGain}) =
    PSE.CPUBatch(columns=(:light, :rate), context=false)

scene = CompositeModel(
    Object(:a; scale=:Leaf, status=Status(light=30.0)),
    Object(:b; scale=:Leaf, status=Status(light=80.0));
    applications=(ModelSpec(LightGain(0.5); name=:light, on=Many(scale=:Leaf)),),
    environment=(duration=Hour(1),))
sim = PSE.Compilation.prepare(scene; growth=false, executor=PSE.CPU(), outputs=:none)
step!(sim)
(final_state(sim, :a).rate, final_state(sim, :b).rate)
```

The two options are independent.

- `CPUBatch(columns=(:light, :rate))` keeps each object's context. List every
  field the equation reads or writes. The first eligible execution builds
  a column of references for each field in target order. Later steps see
  current values immediately. Each row still uses its own model parameters.
  Use property access and leave the status argument untyped. The row
  exposes just the listed fields.
- `CPUBatch(context=false)` keeps the ordinary status and passes `nothing` as
  the last argument. Use it only when the model does not need the context,
  including its object ID, time and other processes.
- Combine the two as above when both conditions hold. Do not retain rows
  between calls or modify other objects, the environment or the topology.

The declaration must be constant for a model type. The engine considers
it for scheduled batches and manual `Many` calls on an explicit `CPU()`.
A custom CPU `run_batch!` has priority. The default executor, `Auto()`
and `GPU()` keep their usual behavior. Growing simulations, per-object
environment sampling, temporal input materialization, nested calls from
the kernel, distributed writes and staged evaluations use ordinary execution.
The original method must therefore also accept a regular status and context.

Measure the complete simulation after warmup. The cache uses memory
proportional to the number of targets and selected fields. Small groups
or expensive scalar equations may see little change.

## What does a batch contain?

A `ModelBatch` is a vector of rows prepared by PlantSimEngine for one call
to `run_batch!`. Each row represents one object at the current step. The
four cacao leaves can share a GPU batch because this example explicitly
opts into sharing between plants. Here are the fields used by the equation
and the value it writes, shown in object ID order.

| `row.object_id.value` | `row.status.aPPFD` | `row.model.capacity` | `row.status.assimilation` after the call |
| --- | ---: | ---: | ---: |
| `:a1` | 64 | 16 | 4 |
| `:a2` | 384 | 16 | 16 |
| `:b1` | 64 | 8 | 4 |
| `:b2` | 384 | 8 | 8 |

Leaves `:a2` and `:b2` receive the same light. Their rates differ because
the equation is `min(light / 16, capacity)` and the second plant has a
lower capacity. Reading `first(batch).model.capacity` for all four leaves
would silently give the wrong answer. The shade leaf uses another equation,
so it is absent from this batch.

You can use `length(batch)`, `batch[i]` and `for row in batch` inside the
method. The row also gives you the sampled `environment`, `constants` and
the `context` used for model calls. The status is a live view. Copy any
numbers you need for debugging and let the view go when the method returns.

[Run your model on a GPU](gpu_models.md) prints the rows of a real batch
on the CPU and runs the same equation on a GPU.

## Choose an executor

Pass the executor when you call `run!`. For example, use
`run!(scene; executor=PlantSimEngine.CPU(), outputs=:all)`. The choice belongs
to this simulation and applies to subsequent `step!` and `continue!` calls.

You can make the same choice when preparing a fresh scene for repeated steps.
With a fixed topology, light, leaf area and weather can still vary at each step.

```julia
sim = PlantSimEngine.Compilation.prepare(scene; executor=PlantSimEngine.CPU(), outputs=:all)
step!(sim)
continue!(sim; steps=2)
```

Preparation copies the scene and its constants. The original objects retain
their initial values. Read results from `sim`. Use `growth=true` when objects
can appear or disappear. An executor selects eligible scheduled applications
and manual `Many` calls. Each model in a row can still call individual children.
For a standalone executable, verify that the backend and batch methods also
support JuliaC.

| Executor | Order of preference within each batch |
| --- | --- |
| Omitted | Scalar `run!` |
| `PlantSimEngine.CPU()` | Custom CPU batch, eligible `cpu_batch` declaration, scalar |
| `PlantSimEngine.GPU()` | GPU batch, CPU batch, scalar |
| `PlantSimEngine.Auto(min_batch_size=256)` | Try GPU for 256 or more targets, then CPU batch and scalar. Smaller batches start at CPU. |

The default threshold for `Auto()` is one. Choose a threshold using timings
that include input preparation, transfers and synchronization on your hardware.
The engine checks membership at each invocation, so adding or removing leaves
may change the choice.

## Choose a GPU

Install the Julia package for your hardware in the simulation project.
On an Apple silicon Mac, for instance, load Metal before running a scene
that has a GPU method.

```julia
using PlantSimEngine
import Metal
const PSE = PlantSimEngine
PSE.available_devices()  # (:CPU, :Metal) on a working Mac
sim = run!(scene; executor=PSE.GPU())
```

For NVIDIA, AMD or Intel, replace `import Metal` with `import CUDA`,
`import AMDGPU` or `import oneAPI`. KernelAbstractions and the drivers are
optional. If your driver version leaves KernelAbstractions unloaded, add
it to your project and run `import KernelAbstractions` as well.

For NVIDIA, use CUDA.jl 6.6 or later in the 6.x series. Julia resolves
the compatible KernelAbstractions version when you install CUDA.jl.
With CUDA.jl 6.4, short simulations could pass before repeated batches
exhausted the device heap. Other GPU drivers can still use
KernelAbstractions 0.9.

`available_devices()` lists functional drivers already loaded in Julia.
Each name uses the driver's current device. Choose the physical card in
the driver before calling `run!`. With a single driver, `GPU()` and `Auto()`
pick it automatically. With several, specify e.g. `PSE.GPU(:CUDA)` or
`PSE.Auto(backend=:CUDA, min_batch_size=256)`. An explicit unavailable
name raises an error. You can also pass a concrete backend object.

With no driver, the ordinary GPU preference allows CPU fallback.
Use `PSE.GPU(strict=true)` to report a missing driver or a declined GPU
batch as an error. CPU-only models can still run alongside the GPU.
In strict mode, each nonempty `run!`, `step!` or `continue!` must
complete at least one GPU batch, including manual calls. This last check
happens **after** the advance and does not undo changes.

### Optional diagnostics

To count scheduled batches, start a separate run on a fresh scene.
`performance=true` records counters and timings. It is off by default
and adds overhead. Leave it out when timing normal execution.

```julia
probe = run!(scene; executor=PSE.GPU(), performance=true)
counts = PSE.Advanced.runtime_performance(probe).counts
(cpu=get(counts, :scheduled_cpu_batches, 0),
 gpu=get(counts, :scheduled_gpu_batches, 0))
```

These counters count scheduled batches. One batch can contain many
objects and launch several kernels. Scalar work and nested calls are
excluded. The [model tutorial](gpu_models.md) shows how to check both
GPU execution and CPU fallback.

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
keep distinct application names even if they use the same model.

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

For a complete example, start with [Run your model on a GPU](gpu_models.md).
For an independent numerical model, delegate the batch to
`run_kernel_batch!` in the package's optional KernelAbstractions extension.
Keep the model's parameter types generic. Specify the model family and
the supported backend in the method signature.

```julia
import PlantSimEngine as PSE
import KernelAbstractions as KA

function PSE.run_batch!(batch::PSE.ModelBatch{<:MyModel},
                        gpu::PSE.GPU{<:KA.Backend})
    return PSE.run_kernel_batch!(batch, gpu.backend)
end
```

This opt-in assumes that the concrete models contain only device-compatible
parameters, their scalar methods can run on the device, and the declared
inputs and live outputs give the complete private state. Each work item
uses the root's declared environment fields and receives `nothing` for constants
unless you pass them explicitly. Choose your own projections for other data
layouts or precision.

The [cacao example](https://github.com/VirtualPlantLab/PlantSimEngine.jl/blob/main/examples/batch_processing/gpu.jl)
has a host-side log. Its only custom projection removes that log before
sending each model to the device.

```julia
parameters(m::CappedResponse) = CappedResponse(m.capacity, nothing)
parameters(m) = nothing

function PSE.run_batch!(batch::PSE.ModelBatch{<:CappedResponse},
                        gpu::PSE.GPU{<:KA.Backend})
    result = PSE.run_kernel_batch!(batch, gpu.backend; model=parameters)
    result isa PSE.BatchUnavailable && return result
    push!(first(batch).model.log, (:gpu, length(batch)))
    return nothing
end
```

The example checks the backend before invoking this method. A matching
method can also decline a batch when an input has an unsupported type.

```julia
function PSE.batch_available(batch::PSE.ModelBatch{<:CappedResponse},
                             ::PSE.GPU{<:KA.Backend})
    return all(row -> row.status.aPPFD isa Float32, batch)
end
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

`run_kernel_batch!` handles device storage and transfers automatically.
For a custom implementation, use `PSE.gpu_vector(gpu.backend, T, n)`
to allocate device storage and include `PSE.gpu_device_key(gpu.backend)`
in the workspace key.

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

## Run local dependencies in one kernel

Consider a leaf energy balance that calls photosynthesis at every iteration.
Photosynthesis in turn calls stomatal conductance. Declare these dependencies
as usual. Only the scheduled energy balance needs the batch method.
PlantSimEngine follows the bound call names, including siblings, and builds
a concrete tree from the models selected for each leaf. Each GPU work item
executes the original scalar methods with a private status. Repeated trials
stay inside the kernel. PlantSimEngine writes the accepted outputs back to
the correct objects and records the child executions on the host.

Use this approach only for independent objects where **every** declared
child executes at least once as a local, unpublished `One` call within
`Self()`. Children must share state, receive the parent's sampled environment
and call their own children with `publish=false` too. A graph alone cannot
guarantee that a method always runs each child. Keep conditional, nonlocal
or independently publishing calls on their ordinary execution path.

### Choose projections only where needed

The optional keywords separate scientific choices from the launch.

| Keyword | Role |
| --- | --- |
| `model` | Convert one model's parameters, or return `nothing` to decline the entire batch. A two-argument method also receives the bound child names. |
| `inputs` | Read live external inputs from each model's own status and return a named tuple. |
| `environment` | Convert the root's sampled environment once for a shared sample or for each spatial sample. |
| `constants` | Supply immutable constants shared by the batch. |
| `outputs` | Supply fixed initial values in declaration order for outputs overwritten each step. The default carries each object's live outputs forward. |
| `validate` | Check each result and object ID before any write-back. Throw on invalid results. |
| `revision` | Change this immutable key if a parameter used by `model` changes in place without a rebind. |

For example, a photosynthesis model that reads leaf temperature from the energy
balance may need only `aPPFD` from its own status. A model that prescribes
assimilation can return an empty named tuple. The engine merges external
inputs into one private state. Give them distinct names and omit values
produced inside the iteration. Returning `nothing` from an input or weather
projection declines the batch before launch. A failed launch is never replayed.

The engine groups trees with the same concrete type for a single launch.
Parameters may differ across leaves. A different photosynthesis or stomatal
model type gets a separate launch. On the first use of a scheduled batch the
engine checks the local bindings and copies the projected models to the
device. The next step updates live data. Adding or removing an organ refreshes
affected rows and retains unchanged model trees when a reliable mapping exists.

### Inspect a tree on the host

Inside a custom batch method, you can inspect the resolved calls and
build the tree explicitly for debugging.

```julia
calls = PSE.local_trials(batch)
isnothing(calls) && return PSE.BatchUnavailable()
tree = PSE.kernel_tree(identity, batch[1].model, calls[1])
```

Use a projection in place of `identity` for models with host-only fields.
The lower-level `PSE.kernel_step` runs one such tree on the CPU. For instance,
you can try a single cacao leaf with the diagnostic log disabled.

```@example mixed_batch
leaf = BatchCPUExample.CappedResponse(16f0, nothing)
model = PlantSimEngine.KernelModel(leaf)
initial = (aPPFD=384f0, assimilation=0f0)
result = PlantSimEngine.kernel_step(model, initial, nothing, nothing, Val((:assimilation,)))
@assert result.assimilation == 16f0
result
```

For a custom kernel, `PSE.kernel_step!` accepts private storage. The
lower-level `PSE.run_kernel!` launches already packed rows. With either
custom approach, validate all results, then call `PSE.record_trials!(calls)`
once before updating live statuses if every child ran. `run_kernel_batch!`
already performs those steps.
