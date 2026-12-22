# Hello batch processing

Run this from the repository root with the PlantSimEngine project active.

```julia
include("examples/batch_processing/cpu.jl")
```

[The scene](scene.jl) has five leaves. Two cacao plants share a template.
The second overrides the cap on gross assimilation from 16 to 8 μmol CO₂ m⁻² s⁻¹.
A shade tree uses a different, linear light response. Each leaf has an area
of 0.125 m². A downstream model multiplies the rate by this area.

| Execution | Cacao A | Cacao B | Shade tree |
| --- | --- | --- | --- |
| Default | 2 scalar calls | 2 scalar calls | 1 scalar call |
| `executor=PlantSimEngine.CPU()` | 1 batch of 2 | 1 batch of 2 | 1 scalar call |
| `executor=PlantSimEngine.GPU()` with Metal | 1 shared batch of 4 | same batch | 1 scalar call |

The scripts return the call log and check the five leaf uptake rates against
`(0.5, 2, 0.5, 1, 2)` μmol CO₂ s⁻¹. Each cacao instance has its own application.
Both batch implementations read each row's own model parameters. After the
light responses, one shared CPU batch multiplies all five rates by leaf area,
including the shade tree's rate. Its log entry is `(:uptake_cpu, 5)`.

## Run on Apple silicon

Start in this example directory with its optional `Project.toml` active
and Julia 1.12 or later. It points to the local PlantSimEngine checkout.

```julia
using Pkg
Pkg.instantiate()
include("metal.jl")
```

[The Metal implementation](metal.jl) packs the light and capacity of each
leaf and keeps the call log on the CPU. `PlantSimEngine.run_kernel!` calls
the ordinary `CappedResponse` method on the device. All four cacao leaves
share one launch. The adapter writes each result back to its original leaf. It checks that both `GPU()` and `Auto(min_batch_size=4)` actually
launch Metal kernels. A second check compares two steps of output history
for 131 leaves, including a parameter override on one leaf and a partially
filled final workgroup. These examples test dispatch and numerical agreement.
They provide no timing or calibration data.
