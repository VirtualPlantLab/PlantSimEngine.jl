using WasmTarget
include(joinpath(@__DIR__, "..", "src", "light_models.jl"))

function compile_light(path)
    entries = [
        (LightModels.thermal_lai, (Float64,), "thermal_lai"),
        (LightModels.absorbed, (Float64, Float64, Float64, Float64), "absorbed"),
    ]
    wasm = WasmTarget.compile_module(entries)
    names = last.(entries)
    filter!(entry -> entry.name in names, wasm.exports)
    bytes = WasmTarget.optimize(WasmTarget.to_bytes(wasm); level=:size)
    write(path, bytes)
end
