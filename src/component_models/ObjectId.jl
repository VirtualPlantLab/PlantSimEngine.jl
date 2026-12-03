"""
    ObjectId(value)

Stable identity of one [`Object`](@ref) in a [`CompositeModel`](@ref).
Strings are normalized to symbols; an existing `ObjectId` is returned
unchanged.
"""
struct ObjectId{T}
    value::T
end
ObjectId(id::ObjectId) = id
ObjectId(id::AbstractString) = ObjectId(Symbol(id))

function Base.show(io::IO, id::ObjectId)
    print(io, "ObjectId(")
    value = id.value
    if value isa Union{Symbol,Tuple{Vararg{Union{Int,Symbol}}}}
        _show_object_id_element(io, value)
    else
        show(io, value)
    end
    print(io, ')')
end
