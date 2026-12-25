# Run the existing contracts together so they share compiled methods.
# The complete suite and its test-only dependencies stay in test/runtests.jl.
using PlantSimEngine, Test

const root = pkgdir(PlantSimEngine)
@assert realpath(root) == realpath(joinpath(@__DIR__, "..", ".."))

@testset verbose = true "PlantSimEngine pull request" begin
    for file in (
        "test-model-runtime-matrix.jl",
        "test-prepared-daily-weather.jl",
        "test-execution-cohorts.jl",
        "test-execution-cohort-refresh.jl",
        "test-model-authored-call-plans.jl",
        "test-model-batch-calls.jl",
        "test-model-local-leaf-birth.jl",
        "test-model-lifecycle-empty-targets.jl",
        "test-two-plant-allocation.jl",
    )
        @testset "$file" begin
            include(joinpath(root, "test", file))
        end
    end
end
