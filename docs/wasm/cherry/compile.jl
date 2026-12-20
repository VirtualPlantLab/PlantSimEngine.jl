# The upstream compiler writes into its own checkout. Always use a fresh copy.
import ArchimedLight

for name in ("browser_light_kernel", "browser_scattering_kernel", "browser_options_kernel", "compile_kernel")
    include(joinpath(pkgdir(ArchimedLight), "docs", "live_wheat", name * ".jl"))
end
@assert isfile(browser_module_path)
