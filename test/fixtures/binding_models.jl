# Both binding suites use these types so Julia can reuse specializations.
# Each test still constructs its own objects, statuses and capture cell.
module BindingTestModels

using PlantSimEngine
const PSE = PlantSimEngine

PSE.@process "binding_reader" verbose=false
PSE.@process "binding_capture" verbose=false

struct Reader{T} <: AbstractBinding_ReaderModel end
Reader() = Reader{Float64}()
PSE.inputs_(::Reader{T}) where {T} = (single=Required(Float32), values=Default(T[]))
PSE.outputs_(::Reader) = (total=0.0,)
function PSE.run!(::Reader, status, environment, constants, context)
    status.total = Float64(status.single) + sum(bound_input(context, :values); init=0.0)
    return nothing
end

struct Capture <: AbstractBinding_CaptureModel
    context::Base.RefValue{Any}
end
PSE.inputs_(::Capture) = NamedTuple()
PSE.outputs_(::Capture) = (visits=0,)
function PSE.run!(model::Capture, status, environment, constants, context)
    model.context[] = context
    status.visits += 1
    return nothing
end

end # module BindingTestModels
