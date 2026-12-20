# In Julia 1.12 with the docs/wasm project instantiated, rebuild a candidate
# outside the source tree with compile_light(joinpath(tempdir(), "light.wasm")).
# After building the docs, run node docs/wasm/check.mjs <candidate> before
# replacing docs/src/assets/light.wasm. The site itself needs no Julia server.
using WasmTarget
include(joinpath(@__DIR__, "..", "src", "light_models.jl"))

function compile_light(path)
    entries = [
        (LightModels.thermal_lai, (Float64,), "thermal_lai"),
        (LightModels.plant_area, (Float64, Float64, Float64), "plant_area"),
        (LightModels.plot_lai, (Float64, Float64), "plot_lai"),
        (LightModels.absorbed, (Float64, Float64, Float64, Float64), "absorbed"),
    ]
    wasm = WasmTarget.compile_module(entries)
    names = last.(entries)
    filter!(entry -> entry.name in names, wasm.exports)
    bytes = WasmTarget.optimize(WasmTarget.to_bytes(wasm); level=:size)
    write(path, bytes)
end
