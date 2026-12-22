module BatchMetalExample

include("scene.jl")
import Metal
import KernelAbstractions
using KernelAbstractions: @kernel, @index

@kernel function capped_rates!(output, light, capacity)
    i = @index(Global, Linear)
    @inbounds output[i] = capped_rate(light[i], capacity[i])
end

# Each leaf depends only on its own inputs and parameters. Cacao plants
# may therefore share one launch even when their capacities differ.
PSE.batch_key(::CappedResponse, ::PSE.GPU) = :capped_rate
PSE.batch_available(::PSE.ModelBatch{<:CappedResponse}, ::PSE.GPU) = Metal.functional()

function PSE.run_batch!(batch::PSE.ModelBatch{<:CappedResponse}, ::PSE.GPU)
    # Only numerical columns cross the device boundary. Keep the same row
    # order when gathering inputs and assigning results to the leaf statuses.
    light = Metal.MtlArray(Float32[row.status.aPPFD for row in batch])
    capacity = Metal.MtlArray(Float32[row.model.capacity for row in batch])
    output = similar(light)
    backend = KernelAbstractions.get_backend(output)
    @assert backend isa KernelAbstractions.GPU
    capped_rates!(backend, 32)(output, light, capacity; ndrange=length(batch))
    KernelAbstractions.synchronize(backend)
    for (row, value) in zip(batch, Array(output))
        row.status.assimilation = value
    end
    push!(batch[1].model.log, (:metal, length(batch)))
    return nothing
end

# Cross several 32-thread workgroups, including an incomplete final group.
# An override within this one application changes the cap on leaf 2 only.
function check_workgroups()
    n = 131
    function canopy(log)
        template = plant_template(:cacao, CappedResponse(16f0, log))
        leaves = ntuple(n) do i
            Object(i; scale=:Leaf, parent=:plant, status=Status(aPPFD=Float32(mod1(i, 33) * 16)))
        end
        instance = ObjectInstance(:plant, template; root=Object(:plant; scale=:Plant),
            objects=leaves,
            object_overrides=(Override(object=2, application=:response, model=CappedResponse(1f0, log)),))
        return CompositeModel(instance; environment=(duration=Hour(1),))
    end
    reference = run!(canopy(Tuple{Symbol,Int}[]); steps=2, outputs=:all)
    log = Tuple{Symbol,Int}[]
    gpu = run!(canopy(log); steps=2, outputs=:all, executor=PSE.GPU())
    @assert log == [(:metal, n), (:metal, n)]
    @assert final_state(gpu, 2).assimilation == 1f0
    @assert isequal(collect_outputs(reference; sink=nothing), collect_outputs(gpu; sink=nothing))
    return log
end

function check()
    Metal.functional() || error("This example requires a functional Metal device.")
    scalar = simulate()
    gpu = simulate(; executor=PSE.GPU())
    auto = simulate(; executor=PSE.Auto(min_batch_size=4))
    @assert gpu.uptake == auto.uptake == scalar.uptake
    for result in (gpu, auto)
        @assert count(==((:metal, 4)), result.log) == 1
        @assert last(result.log) == (:uptake_cpu, 5)
    end
    return (; scalar, gpu, auto, workgroups=check_workgroups())
end

end

BatchMetalExample.check()
