"""
    PlantSimEngine.KernelModel(model; children...)

A concrete tree of model instances for one independent object. Each named
child is another `KernelModel`, resolved from a local, unpublished hard call.
The tree stores only model parameters. Supply the status, sampled environment
and constants separately to [`kernel_step`](@ref).

Only use this representation for models whose child calls share local state,
pass an explicit sampled environment and request `publish=false`. The host
remains responsible for checking the bindings and recording executed trials.
"""
struct KernelModel{M,C<:NamedTuple}
    model::M
    calls::C
end
KernelModel(model; children...) = KernelModel(model, (; children...))

struct KernelContext{C,S,K}
    calls::C
    status::S
    constants::K
end

@inline call_model(ctx::KernelContext, name::Symbol) = getproperty(ctx.calls, name).model

@inline function run_call!(ctx::KernelContext, name::Symbol; sampled_environment, publish::Bool)
    publish && throw(ArgumentError("Only unpublished local trials can run inside a model kernel"))
    child = getproperty(ctx.calls, name)
    _run_kernel_model!(child, ctx.status, sampled_environment, ctx.constants)
    return nothing
end

@inline function _run_kernel_model!(tree::KernelModel, status, environment, constants)
    ctx = KernelContext(tree.calls, status, constants)
    run!(tree.model, status, environment, constants, ctx)
    return nothing
end

# One work item owns this value. Field names and types remain fixed throughout
# a step, including the calls which update the parent's trial state.
struct _KernelSlot{A}
    storage::A
end

@inline _read_slot(s::_KernelSlot) = @inbounds getfield(s, :storage)[1]
@inline _write_slot!(s::_KernelSlot, value) = @inbounds getfield(s, :storage)[1] = value
@inline _read_slot(s::_KernelSlot{<:Ref}) = getfield(s, :storage)[]
@inline _write_slot!(s::_KernelSlot{<:Ref}, value) = getfield(s, :storage)[] = value
@inline Base.getproperty(s::_KernelSlot, name::Symbol) = getproperty(_read_slot(s), name)
Base.propertynames(s::_KernelSlot, private::Bool=false) = keys(_read_slot(s))

# Updating a NamedTuple by symbol uses a dynamic merge on the device.
# Construct the same concrete tuple with exactly one replaced field instead.
@inline @generated function _with_field(values::V, ::Val{name}, value) where {V,name}
    index = Base.fieldindex(V, name)
    fields = [i == index ? :(convert(fieldtype(V, $i), value)) :
                           :(getfield(values, $i)) for i in 1:fieldcount(V)]
    return :(V(($(fields...),)))
end

Base.@constprop :aggressive @inline function Base.setproperty!(s::_KernelSlot, name::Symbol, value)
    _write_slot!(s, _with_field(_read_slot(s), Val(name), value))
    return value
end

"""
    PlantSimEngine.kernel_step(tree, initial, environment, constants, Val(outputs))

Try one row on the CPU using a private copy of the named tuple of scalar
state. Include a typed initial value for every written field. Use
`run_kernel!` for device execution so each work item gets private storage.
"""
@inline function kernel_step(tree::KernelModel, initial::NamedTuple, environment, constants,
    ::Val{names}) where {names}
    return kernel_step!(Ref(initial), tree, initial, environment, constants, Val(names))
end

"""
    PlantSimEngine.kernel_step!(storage, tree, initial, environment, constants, Val(outputs))

Execute [`kernel_step`](@ref) inside a custom kernel with its own data layout.
Pass a private, one-element buffer whose element type matches `initial`,
for example `@private typeof(initial) (1,)` with KernelAbstractions. Each
work item must have its own buffer. The initial state replaces its contents.
"""
@inline function kernel_step!(storage, tree::KernelModel, initial::NamedTuple, environment, constants,
    ::Val{names}) where {names}
    @boundscheck storage isa Ref || checkbounds(storage, 1)
    status = _KernelSlot(storage)
    _write_slot!(status, initial)
    _run_kernel_model!(tree, status, environment, constants)
    return NamedTuple{names}(_read_slot(status))
end

"""
    PlantSimEngine.run_kernel!(outputs, rows, constants, Val(output_names); workgroupsize=128)

With KernelAbstractions loaded, launch a single kernel over a nonempty vector
of independent rows with fields `model` (a [`KernelModel`](@ref)), `status` and
`environment`. Both vectors must already be on the same backend. This call
synchronizes before returning. The caller handles transfers and publication.
"""
function run_kernel! end

"""
    PlantSimEngine.run_kernel_batch!(batch, backend; outputs=nothing, inputs=...,
        model=identity, environment=..., constants=nothing, validate=..., revision=nothing)

Implement a root model's `run_batch!` with its ordinary scalar methods and
the resolved graph. Pass a KernelAbstractions backend, e.g. `gpu.backend`.
The engine builds one [`KernelModel`](@ref) per object, groups concrete trees,
packs current data, launches the kernel and writes the root outputs back.

For simple numerical models the defaults read each model's `inputs_`, use
the root's `environment_inputs_` and carry forward each row's live outputs.
Supply projections for other precision, shared inputs, environment fields
needed by children or values computed by a parent during an iteration.

- `model(m)` projects each model to immutable, device-compatible parameters.
  Use `model(m, call_names)` to check the resolved child names as well.
  Return `nothing` to decline an unsupported model. The projection is cached.
  If a parameter can change in place without a rebind, pass an immutable
  `revision` and change it whenever the projected parameters change.
- `inputs(m, status)` returns a named tuple of live external inputs for that
  model. Use distinct names and omit values computed within the kernel.
- `environment(row)` projects the sampled weather to a named tuple. It must
  depend only on `row.environment`. Shared samples are packed once.
- An explicit `outputs` tuple supplies fixed initial values for every root
  output. Include any state carried across steps in `inputs` in that case.
  Supply device-compatible `constants` shared by all rows if needed.
- `validate(result, object_id)` can throw before any results are published.

Opt in only for independent rows whose entire call tree executes local
`One(Self())` trials with `publish=false` and the same sampled environment.
Every child must execute at least once. All projections must be read-only.
Unsupported bindings or an input or weather projection returning `nothing`
decline the entire batch before launch. A failed launch is never replayed.
"""
function run_kernel_batch! end
