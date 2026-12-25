# Hello batch processing

Start at the repository root with the PlantSimEngine project active. This
example needs only the CPU.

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
| `executor=PlantSimEngine.GPU(strict=true)` | 1 shared batch of 4 | same batch | 1 scalar call |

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

## Choose a GPU driver

[The Metal entry point](metal.jl) imports one driver. The driver loads
KernelAbstractions and activates the PlantSimEngine extensions. To inspect
device selection in a fresh session, run the following in this directory.

```julia
import PlantSimEngine as PSE
import Metal
PSE.available_devices()  # (:CPU, :Metal) with one functional Metal driver
include("gpu.jl")

BatchGPUExample.simulate(; executor=PSE.GPU(strict=true))
BatchGPUExample.check(:Metal)
```

With one functional driver, `GPU(strict=true)` selects it automatically.
When several drivers are available, use `GPU(:Metal; strict=true)` or name
the driver you want. Strict mode rejects a declined GPU batch and requires
at least one GPU batch during a nonempty run. The shade response and the
uptake model still run on the CPU because they have no GPU method.

For a different device, use an environment with the local PlantSimEngine
checkout and its driver package. For example, replace `import Metal` with
`import CUDA` and call `BatchGPUExample.check(:CUDA)`. The other driver
names are `:AMDGPU` and `:oneAPI`.

[The shared example](gpu.jl) removes the diagnostic log from the device
parameters. `PlantSimEngine.run_kernel_batch!` reads each leaf's light,
uses its own capacity, runs the ordinary `CappedResponse` method and
writes the result back to the original leaf. PlantSimEngine handles
allocation, transfers and synchronization.

`check` verifies one launch for all four cacao leaves with both strict GPU
execution and `Auto(min_batch_size=4)`. It also compares two steps of output
history with the scalar reference for 131 leaves, including a parameter
override on one leaf and a partially filled final workgroup. These examples
test dispatch and numerical agreement. They provide no timing or calibration data.

## Try units and uncertain numbers

[The numeric types example](numeric_types.jl) multiplies intercepted light
by radiation-use efficiency. The model stores a parameter of type `T` and
declares the input type `X` separately. The product determines the output
type. For example, an efficiency in g/mol and an input in mol give a result
in g.

To try this optional experiment, start Julia in the repository root.
Use a temporary project so the extra packages stay out of the main project.
Choose the driver for your machine. The example was tested with Metal.

```julia
using Pkg
Pkg.activate(; temp=true)
Pkg.develop(path=pwd())
Pkg.add(["KernelAbstractions", "Unitful", "MonteCarloMeasurements", "Metal"])
import Metal
include("examples/batch_processing/numeric_types.jl")
```

The example checks one GPU batch for plain `Float32`, quantities with units
and four paired `StaticParticles` samples. It deliberately routes ordinary
`Particles` to the CPU. Both representations must produce exactly the same
four results for each plant. This small product uses exactly representable
numbers. Set appropriate tolerances for other equations.
