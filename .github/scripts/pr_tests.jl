# Run the existing contracts together so they share compiled methods.
# The complete suite and its test-only dependencies stay in test/runtests.jl.
using PlantSimEngine, Test

const root = pkgdir(PlantSimEngine)
@assert realpath(root) == realpath(joinpath(@__DIR__, "..", ".."))
include(joinpath(root, "test", "test_groups.jl"))

@testset verbose = true "PlantSimEngine pull request" begin
    @testset "Full test partitions" begin
        listed = [file for (_, files) in TEST_GROUPS for file in files]
        @test sort(listed) == filter(f -> startswith(f, "test-") && endswith(f, ".jl"),
            readdir(joinpath(root, "test")))
        for count in (4, 5)
            shards = [test_group_indices(i, count) for i in 1:count]
            @test all(!isempty, shards)
            @test sort(reduce(vcat, shards)) == collect(eachindex(TEST_GROUPS))
        end
    end
    for file in (
        "test-model-runtime-matrix.jl",
        "test-prepared-daily-weather.jl",
        "test-execution-cohorts.jl",
        "test-execution-cohort-refresh.jl",
        "test-model-authored-call-plans.jl",
        "test-model-batch-calls.jl",
        "test-model-cpu-columns.jl",
        "test-model-local-leaf-birth.jl",
        "test-model-lifecycle-empty-targets.jl",
        "test-two-plant-allocation.jl",
    )
        @testset "$file" begin
            include(joinpath(root, "test", file))
        end
    end
end
