using WasmTarget
include(joinpath(pkgdir(PlantSimEngine), "docs", "src", "light_models.jl"))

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
