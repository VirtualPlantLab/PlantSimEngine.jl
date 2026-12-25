# Reuse PlantBiophysics' own numerical references for Monteith, Fvcb and Medlyn.
using Dates, Test, PlantBiophysics
using PlantBiophysics.PlantMeteo
using PlantBiophysics.PlantSimEngine

@assert realpath(pkgdir(PlantSimEngine)) == realpath(joinpath(@__DIR__, "..", ".."))
@assert realpath(pkgdir(PlantBiophysics)) == realpath(joinpath(@__DIR__, "..", "..", "downstream"))

leaf_status(scene) = only(model_objects(scene)).status
@testset verbose = true "PlantBiophysics energy balance" begin
    include(joinpath(pkgdir(PlantBiophysics), "test", "test-energy_balance.jl"))
end
