import Metal
include("gpu.jl")

# The driver loads KernelAbstractions and activates the optional extensions.
BatchGPUExample.check(:Metal)
