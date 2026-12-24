"""
    PlantSimEngine.Compilation

Prepare a supported `CompositeModel` for a standalone application and build
that application with JuliaC. See [`prepare`](@ref) and [`compile`](@ref).
"""
module Compilation

import ..PlantSimEngine as PSE

export prepare, compile

"""
    prepare(model::CompositeModel; constants=Constants(), growth=false, outputs=:none, object_id_types=(), executor=nothing)

Prepare private execution state for a standalone application from a fresh
`CompositeModel` at build time.

By default, the objects, applications and bindings stay fixed. Their values
can change on every step. The scene may include several objects, manual calls,
temporal inputs and changing weather. Use `outputs` as for `run!`.

For interactive simulations, `executor` selects the same optional batch
methods as [`PlantSimEngine.run!`](@ref). By default execution stays scalar.
The executor is resolved once during preparation. The simulation owns its
batch workspaces. A standalone build also requires that its chosen methods
and backend support JuliaC.

Both modes return a private `Simulation` at step zero. The model and constants
are copied together. Advance it with `continue!` or `step!`. Read a snapshot
with `final_state(sim, id)` or, for a single object, `final_state(sim)`.

With `growth=true`, the ordinary lifecycle remains active. Preparation
derives execution types for future targets from the model's declarations.
It reports an application whose future types it cannot determine before
a kernel runs.

Growing models normally infer their object ID types from existing objects and
literal application selectors. If growth introduces another type of ID, list
its concrete value type in `object_id_types`. For example, a future organ
identified by `(:palm, :Leaf, 1)` needs `object_id_types=(Tuple{Symbol,Symbol,Int},)`.
Objects are still created by the model during the simulation. String IDs follow
the usual `ObjectId` conversion to symbols.
"""
function prepare(model::PSE.CompositeModel; constants=PSE.Constants(), growth::Bool=false,
    outputs=:none, object_id_types=(), executor::Union{Nothing,PSE.BatchExecutor}=nothing)
    resolved = PSE._resolve_batch_executor(executor)
    if growth
        return PSE._prepare_growing_simulation(model; constants, outputs, object_id_types, executor=resolved)
    end
    object_id_types === () || throw(ArgumentError("Preparing future object ID types requires growth=true."))
    isnothing(model.binding_cache) && isnothing(model.environment_binding_cache) ||
        throw(ArgumentError("Prepare a fresh CompositeModel before running its simulation."))
    owned, owned_constants = deepcopy((model, constants))
    return PSE._prepare_simulation!(PSE._with_object_id_domain(owned); steps=0, outputs, constants=owned_constants,
        topology=PSE.FixedExecution(), executor=resolved)
end

"""
    compile(app_project; destination, name="simulation")

Build a named Julia application project with an `@main` entry point as a
JuliaC `safe` executable. Load `JuliaC` and PlantSimEngine in the build
session. The build requires Julia 1.13 or later and a C toolchain.
In the application's source, use [`prepare`](@ref) for a fixed scene or
`prepare(model; growth=true)` for a growing plant. Its `@main`
advances the prepared simulation with `step!` or `continue!`.

`destination` must be a new directory. Return a named tuple containing the
absolute `directory` and `executable` paths. Keep the full bundle together
when moving the executable.
"""
function compile(app_project::AbstractString; destination::AbstractString, name::AbstractString="simulation")
    VERSION >= v"1.13" || throw(ArgumentError("Safe application builds require Julia 1.13 or later."))
    extension = Base.get_extension(PSE, :PlantSimEngineJuliaCExt)
    isnothing(extension) && throw(ArgumentError("Load JuliaC before calling Compilation.compile."))
    return extension.build_bundle(app_project, destination, name)
end

end # module Compilation
