module BatchCPUExample

include("scene.jl")

function check()
    scalar = simulate()
    cpu = simulate(; executor=PSE.CPU())
    @assert cpu.uptake == scalar.uptake
    @assert count(==((:scalar, 1)), scalar.log) == 4
    @assert count(==((:cpu, 2)), cpu.log) == 2
    @assert last(cpu.log) == (:uptake_cpu, 5)
    return (; scalar, cpu)
end

end

BatchCPUExample.check()
