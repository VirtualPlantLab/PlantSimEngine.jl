module BatchMetalExample

include("scene.jl")
import Metal
import KernelAbstractions

# Each leaf depends only on its own inputs and parameters. Cacao plants
# may therefore share one launch even when their capacities differ.
PSE.batch_key(::CappedResponse, ::PSE.GPU) = :capped_rate
PSE.batch_available(::PSE.ModelBatch{<:CappedResponse}, ::PSE.GPU) = Metal.functional()

function PSE.run_batch!(batch::PSE.ModelBatch{<:CappedResponse}, ::PSE.GPU)
    # Keep the diagnostic log on the host. The same scalar run! method
    # now sees one independent leaf with an immutable parameter set.
    rows = Metal.MtlArray(map(batch) do row
        model = PSE.KernelModel(CappedResponse(row.model.capacity, nothing))
        status = (aPPFD=row.status.aPPFD, assimilation=0f0)
        (; model, status, environment=nothing)
    end)
    @assert KernelAbstractions.get_backend(rows) isa KernelAbstractions.GPU
    output = similar(rows, typeof((assimilation=0f0,)))
    PSE.run_kernel!(output, rows, nothing, Val((:assimilation,)); workgroupsize=32)
    for (row, value) in zip(batch, Array(output))
        row.status.assimilation = value.assimilation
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
