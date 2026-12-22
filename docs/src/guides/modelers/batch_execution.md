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

The [Metal example](https://github.com/VirtualPlantLab/PlantSimEngine.jl/blob/main/examples/batch_processing/metal.jl)
implements `PSE.run_batch!(batch::PSE.ModelBatch{<:CappedResponse}, ::PSE.GPU)`.
It gathers numerical inputs and parameters in row order, launches a
KernelAbstractions kernel, waits for completion and writes the results back to
the same rows. The example uses its own Julia environment for the optional
packages. The model package chooses the precision and manages device memory.

A matching method can decline a whole batch before writing anything. For
example, after importing Metal you could check both the device and the input type.

```julia
PSE.batch_available(batch::PSE.ModelBatch{<:CappedResponse}, ::PSE.GPU) =
    Metal.functional() && all(row -> row.status.aPPFD isa Float32, batch)
```

This predicate must be read-only. You can also inspect the resolved child model
with `call_model(row.context, :name)` for a singular dependency. Returning
`false` lets the engine try the next implementation. An exception propagates
without replaying the rows, because a kernel may already have changed state.
