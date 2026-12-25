# Benchmarks

`Project.toml` contains the dependencies for the PlantSimEngine benchmarks.
The default suite runs only these benchmarks, both locally and in CI.
AirspeedVelocity resolves this project before loading `benchmarks.jl`, so
optional downstream packages must stay out of its dependencies and sources.

The dedicated PlantBiophysics and full downstream workflows add their checked-out
packages with `Pkg.develop` after running the corresponding helper in
`prepare_full_performance_project.jl`. The full workflow develops XPalm,
PlantBiophysics, PlantGeom, and the PlantSimEngine checkout together, so XPalm
uses the compatible PlantGeom source instead of an older registry release.

The full downstream benchmarks run on demand, for example before a release or
after changes to the engine's performance. In GitHub Actions, manually run
`Full downstream performance`, or run `Benchmarks` with `full_performance` enabled.
For a branch comparison, run `Benchmarks` on that branch with `full_performance`
unchecked. This compares the branch with the default branch and runs the
PlantBiophysics benchmark. Both benchmark modes are manual. Pull requests
and `Pkg.test()` skip the benchmarks.

The integration jobs test the proposed PlantSimEngine change with XPalm's
`main` branch. XPalm's own regression suite checks the 4,160-day trajectory
and harvests. The full performance workflow also defaults to XPalm `main`.
It reads the active reference and output variables from XPalm's
`test/reference_regression_helpers.jl`, then compares the final step, phytomer
count, LAI and FTSW with that reference outside the timed runs. A missing
or inconsistent reference stops the benchmark. Each report records the XPalm
commit, reference name and input hash.

For a local downstream run, follow the environment setup in
`.github/workflows/FullPerformance.yml`, then set
`PSE_BENCHMARK_INCLUDE_DOWNSTREAM=true` when loading `benchmarks.jl`.
The flag enables the downstream suite; it does not install its dependencies.

`benchmark/test/runtests.jl` uses the same default. Passing a test-name pattern explicitly
selects those tests, as the dedicated downstream CI jobs do.
The pinned release comparisons in `release_baselines/` use separate projects.
The optional [MAESPA comparison](downstream_maespa/README.md) likewise uses
separate temporary projects, pins the same downstream dependencies across
engine revisions, and checks complete final states and retained publications.

For the transient hard-call context cache and its local measurement protocol,
see [Reusing transient hard-call contexts](transient_contexts.md).

The full downstream workflow defaults to the complete output-retention matrix.
For diagnosis, its `warmed-no-output` option selects the existing 4,160-day
warmup and measured no-output run, including the unchanged 20-second gate.
This diagnostic does not replace acceptance of the complete matrix. Both modes
log stage/sample progress outside measured operations and record process memory
alongside the checkpoint CSVs, so interrupted runs can be investigated.

Repeated samples retain scalar measurements, and retain the first result only
when later validation needs it. For `outputs=:all`, the harness extracts that
first run's final state and runtime counters outside the timed operation, then
releases its complete history before the second sample. Each of the three
samples still retains all outputs for the full 4,160 days while it executes.
This avoids overlapping two large histories solely for benchmark bookkeeping.

For a focused diagnostic of collected target types and `Status` access, load
`call_target_access.jl` in a Kaimon session for the engine revision being checked:

```julia
include("/path/to/PlantSimEngine/benchmark/call_target_access.jl")
result = PSEStatusTargetMicrobench.run_microbench(calls=10_000, repetitions=5)
```

Run the same file in both isolated engine environments. The fixture uses public
calls for `One`, `OptionalOne`, empty and eight-target `Many`, nested calls,
trial environments and selected newborns. It also checks shared status bindings.
Construction and correctness checks precede timing; escaped views are retained
in a sink. Results are scalar timings and allocations per operation. These
measurements diagnose engine mechanisms; use complete downstream scenarios to
establish an application speedup. Run benchmarks serially after warmup and
outside regression-test execution.

To check scoped target-buffer reuse at different target counts, load the same
`reusable_targets.jl` asset in both engine environments:

```julia
include("/path/to/PlantSimEngine/benchmark/reusable_targets.jl")
result = ReusableTargetsBenchmark.run_benchmark()
```

The diagnostic compares fresh collection plus Status reads with
`with_call_targets` when the loaded engine provides it. Preparation and 2,304
warmup operations precede timing; the default target counts are 8 and 64.
Use complete fresh downstream scenarios to include first-use preparation and
to establish application gains.
