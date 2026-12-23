module BatchGPUExample

include("scene.jl")

# Each leaf depends only on its own inputs and parameters. Cacao plants
# may therefore share one launch even when their capacities differ.
PSE.batch_key(::CappedResponse, ::PSE.GPU) = :capped_rate
PSE.batch_available(::PSE.ModelBatch{<:CappedResponse}, gpu::PSE.GPU) =
    applicable(PSE.gpu_device_key, gpu.backend)

# Only the capacity belongs on the device. PlantSimEngine can derive all
# numerical inputs and outputs from the ordinary model declarations.
parameters(m::CappedResponse) = CappedResponse(m.capacity, nothing)
parameters(m) = nothing

function PSE.run_batch!(batch::PSE.ModelBatch{<:CappedResponse}, gpu::PSE.GPU)
    result = PSE.run_kernel_batch!(batch, gpu.backend; model=parameters)
    result isa PSE.BatchUnavailable && return result
    push!(first(batch).model.log, (:gpu, length(batch)))
    return nothing
end

# Cross the default workgroup boundary, including an incomplete final group.
# An override within this one application changes the cap on leaf 2 only.
function check_workgroups(executor)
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
    gpu = run!(canopy(log); steps=2, outputs=:all, executor)
    @assert log == [(:gpu, n), (:gpu, n)]
    @assert final_state(gpu, 2).assimilation == 1f0
    @assert isequal(collect_outputs(reference; sink=nothing), collect_outputs(gpu; sink=nothing))
    return log
end

function check(backend=nothing)
    executor = PSE.GPU(backend; strict=true)
    scalar = simulate()
    gpu = simulate(; executor)
    auto = simulate(; executor=PSE.Auto(; backend, min_batch_size=4))
    @assert gpu.uptake == auto.uptake == scalar.uptake
    for result in (gpu, auto)
        @assert count(==((:gpu, 4)), result.log) == 1
        @assert last(result.log) == (:uptake_cpu, 5)
    end
    return (; scalar, gpu, auto, workgroups=check_workgroups(executor))
end

end
