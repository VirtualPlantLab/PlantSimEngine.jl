abstract type AbstractObjectSelector end
abstract type AbstractObjectMultiplicity end

struct ObjectRefVector{R} <: AbstractVector{Any}
    refs::R
end

Base.size(v::ObjectRefVector) = size(v.refs)
Base.length(v::ObjectRefVector) = length(v.refs)
Base.getindex(v::ObjectRefVector, i::Int) = v.refs[i][]
Base.setindex!(v::ObjectRefVector, value, i::Int) = (v.refs[i][] = value)
Base.parent(v::ObjectRefVector) = v.refs
Base.dataids(v::ObjectRefVector) = Base.dataids(parent(v))

# The registry holds the only strong reference to its lifetime. Objects share
# one weak link, so keeping a leaf cannot keep the whole scene alive.
mutable struct _ObjectOwner
    link::Union{Nothing,WeakRef}
end

mutable struct _RegistryLifetime
    owner::_ObjectOwner
    function _RegistryLifetime(owner=_ObjectOwner(nothing))
        lifetime = new(owner)
        owner.link = WeakRef(lifetime)
        return lifetime
    end
end

# Copying an object alone detaches it. A model copy reconnects every copied
# object to the same new lifetime, regardless of traversal order.
Base.deepcopy_internal(owner::_ObjectOwner, memo::IdDict) =
    get!(() -> _ObjectOwner(nothing), memo, owner)::_ObjectOwner
Base.deepcopy_internal(lifetime::_RegistryLifetime, memo::IdDict) =
    get!(() -> _RegistryLifetime(Base.deepcopy_internal(lifetime.owner, memo)), memo, lifetime)::_RegistryLifetime

"""
    Object(id; scale=nothing, kind=nothing, species=nothing, name=nothing,
           parent=nothing, children=ObjectId[], geometry=nothing,
           status=nothing, applications=())

One simulated entity, such as a canopy, plant, leaf, or soil volume. `id` is
its stable [`ObjectId`](@ref). Select one object with `id=...`, or a group with
labels such as `scale`, `kind`, and `species`. Parent and child IDs describe
topology. The optional `name` is display text: it need not be unique and never
changes which object a selector matches. Displays use the ID when no name is given.

Supply initial model values with [`Status`](@ref). Models can share fixed
parameters while each object owns its changing state. `geometry` may hold
the spatial information needed by an environment provider or visualization.

Each mutable `Object` belongs to one [`CompositeModel`](@ref) at a time.
Create fresh objects with the same IDs for independent simulations, or use
`deepcopy(object)` for a detached copy of its current state.

For changes during a simulation, use [`register_object!`](@ref),
`remove_object!`, and `reparent_object!` so the runtime can
refresh affected connections.
"""
mutable struct Object
    id::ObjectId
    scale::Union{Nothing,Symbol}
    kind::Union{Nothing,Symbol}
    species::Union{Nothing,Symbol}
    name::Union{Nothing,String}
    parent::Union{Nothing,ObjectId}
    children::Vector{ObjectId}
    geometry::Any
    status::Any
    applications::Any
    _owner::Union{Nothing,_ObjectOwner}

    function Object(id, scale, kind, species, name, parent, children, geometry, status, applications)
        return new(id, scale, kind, species, name, parent, children, geometry, status, applications, nothing)
    end
end

@inline function _require_unregistered_object(object::Object)
    owner = object._owner
    isnothing(owner) && return
    link = owner.link
    (isnothing(link) || isnothing(link.value)) && return
    throw(ArgumentError("This Object already belongs to a CompositeModel. " *
        "Use a fresh Object or deepcopy the object for an independent scenario."))
end

"""
    CompositeModelTemplate(applications=(); kind=nothing, species=nothing, parameters=NamedTuple())

Reusable model-application bundle for one kind of model object, such as a plant
species. Each mounted `ObjectInstance` scopes unqualified `ModelSpec(...; on=...)`
selectors to its own object subtree. Model objects are shared between instances
unless an instance supplies an override.

`parameters` stores template-level metadata. Parameter-field merging is not
implicit: use an instance model override when model parameters differ.
"""
struct CompositeModelTemplate{A,P}
    kind::Union{Nothing,Symbol}
    species::Union{Nothing,Symbol}
    applications::A
    parameters::P
end

_as_tuple(value::Tuple) = value
_as_tuple(value::AbstractVector) = Tuple(value)
_as_tuple(value) = (value,)

function CompositeModelTemplate(
    applications=();
    kind=nothing,
    species=nothing,
    parameters=NamedTuple(),
)
    normalized_applications = _as_tuple(applications)
    return CompositeModelTemplate(
        _maybe_symbol(kind),
        _maybe_symbol(species),
        normalized_applications,
        parameters,
    )
end

"""
    Override(; object, application, model)

Replace one template model application on one exceptional object. Select the
template application by its application name. The replacement must implement
the same process and variable contract.
"""
struct Override{M<:AbstractModel}
    object::ObjectId
    application::Symbol
    model::M
end

function Override(; object, application, model::AbstractModel)
    return Override(
        ObjectId(object),
        Symbol(application),
        model,
    )
end

"""
    ObjectInstance(name, template; root, objects=(), overrides=NamedTuple(), object_overrides=())

Mount a `CompositeModelTemplate` on one concrete object subtree.

`root` may be an `Object` owned by the instance or the id of an object supplied
separately to `CompositeModel`. `objects` contains additional owned descendants.
`overrides` maps one template application name to a replacement model
implementing the same process. `object_overrides` contains `Override` entries
for exceptional organs.
"""
struct ObjectInstance{T<:CompositeModelTemplate,R<:Union{Object,ObjectId},O,OV,OOV}
    name::Symbol
    template::T
    root::R
    objects::O
    overrides::OV
    object_overrides::OOV
end

function ObjectInstance(
    name,
    template::CompositeModelTemplate;
    root,
    objects=(),
    overrides=NamedTuple(),
    object_overrides=(),
)
    normalized_objects = _as_tuple(objects)
    normalized_object_overrides = _as_tuple(object_overrides)
    all(object -> object isa Object, normalized_objects) || error(
        "`ObjectInstance(...; objects=...)` must contain `Object` values."
    )
    overrides isa NamedTuple || error(
        "`ObjectInstance(...; overrides=...)` must be a NamedTuple keyed by application name."
    )
    all(override -> override isa Override, normalized_object_overrides) || error(
        "`ObjectInstance(...; object_overrides=...)` must contain `Override` values."
    )
    return ObjectInstance(
        Symbol(name),
        template,
        root isa Object ? root : ObjectId(root),
        normalized_objects,
        overrides,
        normalized_object_overrides,
    )
end

# Configured variants and their value-free port metadata have one typed owner.
# The ID map stores only slots; numerical state remains in the actual models.
struct ConfiguredModelVariants{V,I<:ObjectId} <: AbstractDict{I,AbstractModel}
    entries::V
    object_slots::Dict{I,Int}
end
Base.length(owner::ConfiguredModelVariants) = length(owner.object_slots)
Base.keys(owner::ConfiguredModelVariants) = keys(owner.object_slots)
Base.haskey(owner::ConfiguredModelVariants, id) = haskey(owner.object_slots, id)
function Base.getindex(owner::ConfiguredModelVariants, id)
    return _with_metadata_entry(entry -> entry.model, owner.entries, owner.object_slots[id])
end
function Base.get(owner::ConfiguredModelVariants, id, default)
    slot = get(owner.object_slots, id, 0)
    return iszero(slot) ? default :
        _with_metadata_entry(entry -> entry.model, owner.entries, slot)
end
function Base.iterate(owner::ConfiguredModelVariants, state=nothing)
    item = isnothing(state) ? iterate(owner.object_slots) : iterate(owner.object_slots, state)
    isnothing(item) && return nothing
    (id, _), next = item
    return id => owner[id], next
end

struct ObjectModelOverrides{V} <: AbstractModel
    variants::V
end
_object_override_base(model::ObjectModelOverrides) = first(model.variants.entries).model

process(model::ObjectModelOverrides) = process(_object_override_base(model))
inputs_(model::ObjectModelOverrides) = inputs_(_object_override_base(model))
outputs_(model::ObjectModelOverrides) = outputs_(_object_override_base(model))
dep(model::ObjectModelOverrides) = dep(_object_override_base(model))
timespec(model::ObjectModelOverrides) = timespec(_object_override_base(model))
output_policy(model::ObjectModelOverrides) = output_policy(_object_override_base(model))
timestep_hint(model::ObjectModelOverrides) = timestep_hint(_object_override_base(model))
environment_hint(model::ObjectModelOverrides) = environment_hint(_object_override_base(model))
environment_inputs_(model::ObjectModelOverrides) = environment_inputs_(_object_override_base(model))
environment_outputs_(model::ObjectModelOverrides) = environment_outputs_(_object_override_base(model))
variable_contracts_(model::ObjectModelOverrides) = variable_contracts_(_object_override_base(model))

function Object(
    id;
    scale=nothing,
    kind=nothing,
    species=nothing,
    name=nothing,
    parent=nothing,
    children=ObjectId[],
    geometry=nothing,
    status=nothing,
    applications=(),
)
    return _new_object(id, scale, kind, species, name, parent, children, geometry, status, applications)
end

# Each field is converted independently, including when the MTG carries
# heterogeneous geometry and label columns.
@inline function _new_object(id, scale, kind, species, name, parent, children, geometry, status, applications)
    return Object(
        ObjectId(id),
        _maybe_symbol(scale),
        _maybe_symbol(kind),
        _maybe_symbol(species),
        isnothing(name) ? nothing : String(name),
        isnothing(parent) ? nothing : ObjectId(parent),
        ObjectId[ObjectId(child) for child in children],
        geometry,
        status,
        applications,
    )
end

include("object_families.jl")

mutable struct ObjectRegistry{O}
    const lifetime::_RegistryLifetime
    objects::O
    by_scale::Dict{Symbol,Set{ObjectId}}
    by_kind::Dict{Symbol,Set{ObjectId}}
    by_species::Dict{Symbol,Set{ObjectId}}
    ancestor_ids_by_object::Dict{ObjectId,Vector{ObjectId}}
end

ObjectRegistry() = ObjectRegistry(
    _RegistryLifetime(),
    ObjectFamilyStore(),
    Dict{Symbol,Set{ObjectId}}(),
    Dict{Symbol,Set{ObjectId}}(),
    Dict{Symbol,Set{ObjectId}}(),
    Dict{ObjectId,Vector{ObjectId}}(),
)

# Standalone projection deliberately carries accessors only. Lifecycle identity
# indexes belong exclusively to `MTGObjectAdapter`, which a CompositeModel keeps.
struct MTGObjectAccessors{I,S,K,SP,N,G,ST}
    id::I
    scale::S
    kind::K
    species::SP
    name::N
    geometry::G
    status::ST
end

struct MTGObjectAdapter{R,I,S,K,SP,N,G,ST,FI,RI,E}
    root::R
    id::I
    scale::S
    kind::K
    species::SP
    name::N
    geometry::G
    status::ST
    max_node_id::Base.RefValue{Int}
    object_ids_by_node::FI
    nodes_by_object_id::RI
    node_edits::E
end

# An open tree admits new column types. A prepared adapter also retains
# the edit plan of its source tree when the MTG version supports it.
function _prepared_mtg_edits(root)
    if isdefined(MultiScaleTreeGraph, :prepare_node_edits) &&
       applicable(MultiScaleTreeGraph.prepare_node_edits, root)
        return (MultiScaleTreeGraph.prepare_node_edits(root),)
    end
    return ()
end

function _closed_mtg_object_adapter(adapter::MTGObjectAdapter, ::Type{I}) where {I<:ObjectId}
    R = typeof(adapter.root)
    edits = _prepared_mtg_edits(adapter.root)
    kind, species, name = _prepared_mtg_labels(adapter, edits)
    return MTGObjectAdapter(
        adapter.root, adapter.id, adapter.scale, kind, species,
        name, adapter.geometry, adapter.status, adapter.max_node_id,
        IdDict{R,I}(adapter.object_ids_by_node),
        Dict{I,R}(adapter.nodes_by_object_id),
        edits,
    )
end

function _register_mtg_object_identity!(adapter::MTGObjectAdapter, node)
    haskey(adapter.object_ids_by_node, node) && error(
        "MTG node $(MultiScaleTreeGraph.node_id(node)) is already registered by this model.",
    )
    id = ObjectId(adapter.id(node))
    if haskey(adapter.nodes_by_object_id, id)
        existing = adapter.nodes_by_object_id[id]
        error(
            "The MTG id accessor maps nodes " *
            "$(MultiScaleTreeGraph.node_id(existing)) and " *
            "$(MultiScaleTreeGraph.node_id(node)) to duplicate ObjectId `$(_object_id_text(id))`.",
        )
    end
    adapter.object_ids_by_node[node] = id
    adapter.nodes_by_object_id[id] = node
    return id
end

function _unregister_mtg_object_identity!(adapter::MTGObjectAdapter, node)
    haskey(adapter.object_ids_by_node, node) || return nothing
    id = pop!(adapter.object_ids_by_node, node)
    if get(adapter.nodes_by_object_id, id, nothing) === node
        delete!(adapter.nodes_by_object_id, id)
    end
    return id
end

function _unregister_mtg_object_identity!(adapter::MTGObjectAdapter, id::ObjectId)
    haskey(adapter.nodes_by_object_id, id) || return nothing
    node = pop!(adapter.nodes_by_object_id, id)
    if haskey(adapter.object_ids_by_node, node) &&
       isequal(adapter.object_ids_by_node[node], id)
        delete!(adapter.object_ids_by_node, node)
    end
    return node
end

@inline function _mtg_object_id(adapter::MTGObjectAdapter, node)
    haskey(adapter.object_ids_by_node, node) || throw(
        ArgumentError(
            "MTG node $(MultiScaleTreeGraph.node_id(node)) is not registered by this model.",
        ),
    )
    return adapter.object_ids_by_node[node]
end

"""Labels and topology captured for one object at a lifecycle event."""
struct LifecycleObjectSnapshot
    id::ObjectId
    scale::Union{Nothing,Symbol}
    kind::Union{Nothing,Symbol}
    species::Union{Nothing,Symbol}
    name::Union{Nothing,String}
    parent::Union{Nothing,ObjectId}
    children::Tuple
    ancestors::Tuple
    geometry::Any
end

"""One subtree reparenting recorded before runtime buffers refresh."""
struct LifecycleReparentEvent
    root_id::ObjectId
    descendant_ids::Tuple
    old_parent::Union{Nothing,ObjectId}
    new_parent::Union{Nothing,ObjectId}
    old_ancestors_by_object::Dict{ObjectId,Tuple}
end

"""One geometry mutation and every environment handle it can affect."""
struct LifecycleMoveEvent{O,N}
    object_id::ObjectId
    affected_object_ids::Tuple
    old_geometry::O
    new_geometry::N
end

"""
Append-only object lifecycle events pending the next runtime refresh barrier.
The dirty-id sets are derived indices shared by every runtime consumer.
"""
abstract type AbstractTargetedTopologyRuntime end

mutable struct LifecycleDelta
    added::Vector{LifecycleObjectSnapshot}
    removed::Vector{LifecycleObjectSnapshot}
    reparented::Vector{LifecycleReparentEvent}
    moved::Vector{LifecycleMoveEvent}
    structural_dirty_ids::Set{ObjectId}
    environment_dirty_ids::Set{ObjectId}
    initialized_targets::Set{Tuple{Symbol,ObjectId}}
    targeted_topology_runtime::Union{Nothing,AbstractTargetedTopologyRuntime}
    structural_kind::Symbol
    full_environment::Bool
    structural_generation::Int
    environment_generation::Int
    mutation_generation::UInt64
end

function LifecycleDelta(;
    structural_kind::Symbol=:clean,
    full_environment::Bool=false,
)
    structural_kind in (:clean, :addition, :structural, :full) || error(
        "Unsupported lifecycle structural kind `$(structural_kind)`.",
    )
    return LifecycleDelta(
        LifecycleObjectSnapshot[],
        LifecycleObjectSnapshot[],
        LifecycleReparentEvent[],
        LifecycleMoveEvent[],
        Set{ObjectId}(),
        Set{ObjectId}(),
        Set{Tuple{Symbol,ObjectId}}(),
        nothing,
        structural_kind,
        full_environment,
        0,
        0,
        UInt64(0),
    )
end

mutable struct CompositeModel{R,A,E,I,SA,SC}
    registry::R
    applications::A
    environment::E
    instances::I
    source_adapter::SA
    status_conversion::SC
    status_conversion_records::Dict{Any,Any}
    status_source_owners::IdDict{Base.RefValue{Nothing},ObjectId}
    status_source_identities::Dict{ObjectId,Base.RefValue{Nothing}}
    scenario_plan_cache::Any
    binding_cache::Any
    environment_binding_cache::Any
    bindings_dirty::Bool
    environment_bindings_dirty::Bool
    lifecycle_delta::LifecycleDelta
    input_default_status_variables::Dict{ObjectId,Set{Symbol}}
    runtime_revision::Int
    revision::Int
    environment_revision::Int
end

function _normalize_object_instances(instances)
    instances isa ObjectInstance && return (instances,)
    normalized = _as_tuple(instances)
    all(instance -> instance isa ObjectInstance, normalized) || error(
        "CompositeModel instances must be `ObjectInstance` values."
    )
    return normalized
end

@inline function _instance_root_id(instance::ObjectInstance)
    root = instance.root
    return root isa Object ? root.id : root
end

function _collect_model_items(items, instances)
    objects = Object[]
    mounted_instances = ObjectInstance[]
    for item in items
        if item isa Object
            push!(objects, item)
        elseif item isa ObjectInstance
            push!(mounted_instances, item)
        else
            error("A `CompositeModel` can contain only `Object` and `ObjectInstance` values, got `$(typeof(item))`.")
        end
    end
    append!(mounted_instances, _normalize_object_instances(instances))
    for instance in mounted_instances
        instance.root isa Object && push!(objects, instance.root)
        append!(objects, instance.objects)
    end
    ids = Set{ObjectId}()
    for object in objects
        # Check the whole batch before assigning labels or changing topology.
        _require_unregistered_object(object)
        object.id in ids && error("CompositeModel contains object id `$(_object_id_text(object.id))` more than once.")
        push!(ids, object.id)
    end
    return objects, mounted_instances
end

function _object_descendant_ids(objects_by_id, root_id::ObjectId)
    ids = ObjectId[root_id]
    frontier = ObjectId[root_id]
    while !isempty(frontier)
        parent_id = popfirst!(frontier)
        for object in values(objects_by_id)
            object.parent == parent_id || continue
            object.id in ids && continue
            push!(ids, object.id)
            push!(frontier, object.id)
        end
    end
    return ids
end

function _prepare_object_instances!(objects, instances)
    instance_ids = Dict{Symbol,Vector{ObjectId}}()
    isempty(instances) && return instance_ids
    objects_by_id = Dict(object.id => object for object in objects)
    claimed_ids = Dict{ObjectId,Symbol}()
    for instance in instances
        root_id = _instance_root_id(instance)
        haskey(objects_by_id, root_id) || error(
            "Object instance `$(instance.name)` refers to missing root object `$(_object_id_text(root_id))`."
        )
        ids = _object_descendant_ids(objects_by_id, root_id)
        for id in ids
            if haskey(claimed_ids, id)
                error(
                    "Object `$(_object_id_text(id))` belongs to both instances `$(claimed_ids[id])` and `$(instance.name)`."
                )
            end
            claimed_ids[id] = instance.name
            object = objects_by_id[id]
            isnothing(object.kind) && (object.kind = instance.template.kind)
            isnothing(object.species) && (object.species = instance.template.species)
        end
        instance_ids[instance.name] = ids
    end
    length(instance_ids) == length(instances) || error("Object instance names must be unique within a model.")
    return instance_ids
end

function _register_objects!(
    model::CompositeModel,
    objects;
    status_values_materialized::Bool=false,
)
    # An empty registry with no supplied child lists gets one new child per
    # successful registration. Scanning the growing sibling list would be quadratic.
    new_children = isempty(model.registry.objects) && _no_status_conversion(model.status_conversion) &&
                   all(object -> isempty(object.children), objects)
    pending = copy(objects)
    added = Object[]
    while !isempty(pending)
        registered = false
        for index in reverse(eachindex(pending))
            object = pending[index]
            if isnothing(object.parent) || haskey(model.registry.objects, object.parent)
                _register_object_without_lifecycle!(
                    model,
                    object;
                    status_values_materialized=status_values_materialized,
                    new_child=new_children,
                )
                push!(added, object)
                deleteat!(pending, index)
                registered = true
            end
        end
        registered && continue
        unresolved = [(object.id.value, isnothing(object.parent) ? nothing : object.parent.value) for object in pending]
        error("Cannot register model objects because parent objects are missing or cyclic: $(unresolved).")
    end
    _record_added_objects!(model, added)
    return model
end

_register_model_objects!(model::CompositeModel, objects; kwargs...) =
    _register_objects!(model, objects; kwargs...)

"""
    CompositeModel(items...; applications=(), instances=(), environment=nothing,
                   type_promotion=nothing, status_transform=nothing)

Create a model from `Object` and `ObjectInstance` values. Global applications
and applications mounted from object instances are compiled through the same
composite-model/object dependency graph.

`type_promotion` maps source value types to target types for one-time status
materialization. `status_transform(variable, value)` optionally handles
variable-specific cases first; the mapping is applied to its returned value.
Numeric `Array` values are mapped element by element while arbitrary user
structs are left untouched. The policy applies to statuses registered later,
but not to model parameters or environment values.
"""
function CompositeModel(
    items::Union{Object,ObjectInstance}...;
    applications=(),
    instances=(),
    environment=nothing,
    source_adapter=nothing,
    type_promotion=nothing,
    status_transform=nothing,
    _status_conversion=nothing,
    _status_values_materialized::Bool=false,
    _status_conversion_records=nothing,
)
    return _with_model_registry(items, instances; applications, environment, source_adapter,
        type_promotion, status_transform, _status_conversion, _status_values_materialized,
        _status_conversion_records) do model
        _install_prepared_canonical_registry(model, _scenario_preparation(model))
    end
end

# Graph-editor transactions finalize preparation after their last edit.
_assemble_composite_model(items::Union{Object,ObjectInstance}...; instances=(), kwargs...) =
    _with_model_registry(identity, items, instances; kwargs...)

function _with_model_registry(f, items, instances; kwargs...)
    objects, mounted_instances = _collect_model_items(items, instances)
    registry = ObjectRegistry()
    # Reserve the batch before an override, conversion or declaration can reenter.
    for object in objects
        object._owner = registry.lifetime.owner
    end
    try
        return f(_assemble_registered_model(registry, objects, mounted_instances; kwargs...))
    catch
        registry.lifetime.owner.link = nothing
        rethrow()
    end
end

function _assemble_registered_model(
    registry, objects, mounted_instances;
    applications=(),
    environment=nothing,
    source_adapter=nothing,
    type_promotion=nothing,
    status_transform=nothing,
    _status_conversion=nothing,
    _status_values_materialized::Bool=false,
    _status_conversion_records=nothing,
)
    instance_ids = _prepare_object_instances!(objects, mounted_instances)
    mounted_applications = _mount_object_instance_applications(mounted_instances, instance_ids)
    normalized_applications = collect(Any, _as_tuple(applications))
    append!(normalized_applications, mounted_applications)
    if !isnothing(_status_conversion) &&
       (!isnothing(type_promotion) || !isnothing(status_transform))
        error(
            "Internal materialized model reconstruction cannot combine a " *
            "normalized status policy with public status-conversion keywords.",
        )
    end
    status_conversion = isnothing(_status_conversion) ?
                        _status_conversion_policy(type_promotion, status_transform) :
                        _status_conversion
    conversion_records = isnothing(_status_conversion_records) ?
                         Dict{Any,Any}() :
                         copy(_status_conversion_records)
    model = CompositeModel(
        registry,
        normalized_applications,
        environment,
        mounted_instances,
        source_adapter,
        status_conversion,
        conversion_records,
        IdDict{Base.RefValue{Nothing},ObjectId}(),
        Dict{ObjectId,Base.RefValue{Nothing}}(),
        nothing,
        nothing,
        nothing,
        true,
        true,
        LifecycleDelta(;
            structural_kind=:full,
            full_environment=true,
        ),
        Dict{ObjectId,Set{Symbol}}(),
        0,
        0,
        0,
    )
    _register_model_objects!(
        model,
        objects;
        status_values_materialized=_status_values_materialized,
    )
    return model
end


# Host-side candidate only: the caller publishes it together with its new
# ScenarioPreparation after every representability check has succeeded.
function _registry_with_prepared_status_manifest(model, manifest)
    previous = model.registry
    store = previous.objects
    catalog = store.catalog
    catalog isa ClosedObjectFamilyCatalog || return previous # constructor assembly
    old = catalog.status_manifest
    (manifest.status_type === old.status_type && typeof(manifest) === typeof(old)) ||
        throw(ArgumentError("This authoring refresh changes the prepared Status or typed configuration schema. " *
            "Construct a new CompositeModel for this configuration."))
    replacement = ObjectFamilyStore(ClosedObjectFamilyCatalog(catalog.families, manifest),
        store.locations, store.status_owners, store.changed_status_ids, store.change_sink)
    registry = ObjectRegistry(previous.lifetime, replacement, previous.by_scale, previous.by_kind,
        previous.by_species, previous.ancestor_ids_by_object)
    typeof(registry) === typeof(previous) || throw(ArgumentError(
        "This authoring refresh needs a new registry schema. Construct a new CompositeModel."))
    return registry
end

function _install_prepared_canonical_registry(model::CompositeModel, preparation)
    manifest = preparation.status_manifest
    # A valid captured manifest can represent the raw data and the valid
    # authored recipes even when another declaration failed. Install that same
    # schema for topology admission and partial diagnostics, without retrying a
    # hook. The preparation validator still blocks all execution on its error.
    manifest isa ScenarioPreparationFailure && return model
    return _install_prepared_canonical_registry(model, manifest, manifest.status_type)
end

function _install_prepared_canonical_registry(model, manifest, ::Type{S}) where {S<:Status}
    previous = model.registry
    K = keytype(previous.objects)
    pending = Pair{Object,Union{Nothing,S}}[]
    sizehint!(pending, length(previous.objects))
    for object in values(previous.objects)
        source = object.status
        _validate_prepared_initial_status(manifest, model, object, source, object.parent)
        push!(pending, object => (isnothing(source) ? nothing : _new_prepared_status(S, source)))
    end
    families = (ObjectFamily{K,Nothing}(Union{Nothing,ObjectFamilyRow{K,Nothing}}[]),
        ObjectFamily{K,S}(Union{Nothing,ObjectFamilyRow{K,S}}[]))
    store = ObjectFamilyStore(ClosedObjectFamilyCatalog(families, manifest),
        Dict{K,ObjectFamilyLocation}(), IdDict{Base.RefValue{Nothing},K}())
    populated = count(pair -> !isnothing(last(pair)), pending)
    sizehint!(families[1].rows, length(pending) - populated)
    sizehint!(families[2].rows, populated)
    sizehint!(store.locations, length(pending))
    sizehint!(store.status_owners, populated)
    for (object, status) in pending
        _store_object_family_row!(store, object, object.id::K, status)
    end
    # Publish only after every source/configuration and owner check succeeded.
    # A dense->fixed header gets its own token; source reservations stay exactly
    # those recorded by the original one-time registration/conversion.
    for (object, status) in pending
        setfield!(object, :status, status)
    end
    return _model_with_object_store(model, store, model.source_adapter, model.scenario_plan_cache)
end

function _model_with_object_store(model, store, adapter, preparation)
    previous = model.registry
    registry = ObjectRegistry(previous.lifetime, store, previous.by_scale, previous.by_kind,
        previous.by_species, previous.ancestor_ids_by_object)
    fields = map(fieldnames(typeof(model))) do name
        name === :registry && return registry
        name === :source_adapter && return adapter
        return getfield(model, name)
    end
    prepared = CompositeModel(fields...)
    _model_owned_scenario_preparation(prepared, preparation)
    return prepared
end

# An authored executable can fix its object ID types while keeping the status
# cells, applications and source nodes prepared by the original CompositeModel.
function _with_object_id_domain(model::CompositeModel, id_type=nothing)
    isnothing(model.binding_cache) && isnothing(model.environment_binding_cache) ||
        throw(ArgumentError("Prepare object ID types before binding a simulation."))
    preparation = _scenario_preparation(model)
    objects = model.registry.objects
    store = isnothing(id_type) ? _closed_object_family_store(objects) :
                                 _closed_object_family_store(objects, id_type)
    adapter = model.source_adapter
    if adapter isa MTGObjectAdapter
        adapter = _closed_mtg_object_adapter(adapter, keytype(store))
    end
    return _model_with_object_store(model, store, adapter, preparation)
end

"""
    CompositeModel(template::CompositeModelTemplate;
                   root, objects=(), name=nothing, overrides=NamedTuple(),
                   object_overrides=(), applications=(), environment=nothing,
                   type_promotion=nothing, status_transform=nothing)

Build an executable composite model from a reusable template mounted on one
concrete object subtree. `root` may be the owned root `Object`, or its id when
the root is included in `objects`. When `name` is omitted, it is inferred from
the root object's ID. Its display name is kept unchanged.

This constructor is syntax lowering for an [`ObjectInstance`](@ref) passed to
the regular [`CompositeModel`](@ref) constructor. Use explicit
`ObjectInstance` values when the same composite model contains several mounted
templates.
"""
function CompositeModel(
    template::CompositeModelTemplate;
    root,
    objects=(),
    name=nothing,
    overrides=NamedTuple(),
    object_overrides=(),
    applications=(),
    environment=nothing,
    source_adapter=nothing,
    type_promotion=nothing,
    status_transform=nothing,
)
    inferred_name = if !isnothing(name)
        Symbol(name)
    elseif root isa Object
        Symbol(_object_id_text(root.id))
    else
        Symbol(_object_id_text(ObjectId(root)))
    end
    instance = ObjectInstance(
        inferred_name,
        template;
        root=root,
        objects=objects,
        overrides=overrides,
        object_overrides=object_overrides,
    )
    return CompositeModel(
        instance;
        applications=applications,
        environment=environment,
        source_adapter=source_adapter,
        type_promotion=type_promotion,
        status_transform=status_transform,
    )
end

"""
    CompositeModel(model::AbstractModel, models::AbstractModel...;
          status=NamedTuple(), id=:scene, scale=:Scene, kind=nothing,
          name=nothing, environment=nothing, timestep=nothing,
          type_promotion=nothing, status_transform=nothing)

Construct a concise one-object simulation. This is syntax lowering only: it
creates one ordinary [`Object`](@ref), one normal `ModelSpec` per model, and a
regular [`CompositeModel`](@ref). The returned model therefore uses the same compiler,
scheduler, diagnostics, lifecycle, and output system as explicitly assembled
composite models.

Use explicit `Object`, `ModelSpec`, and selector construction when applications
need names, different cadences, explicit coupling, or different target sets.
Use `timestep` to apply one common cadence to every supplied model.
"""
function CompositeModel(
    model::AbstractModel,
    models::AbstractModel...;
    status=NamedTuple(),
    id=:scene,
    scale=:Scene,
    kind=nothing,
    name=nothing,
    environment=nothing,
    timestep=nothing,
    type_promotion=nothing,
    status_transform=nothing,
)
    object_status = if status isa Status || isnothing(status)
        status
    elseif status isa Union{NamedTuple,AbstractDict,Base.Pairs}
        Status((; (Symbol(key) => value for (key, value) in pairs(status))...))
    else
        error(
            "One-object `CompositeModel(...; status=...)` requires a `Status`, `NamedTuple`, ",
            "`AbstractDict`, `Base.Pairs`, or `nothing`, got `$(typeof(status))`."
        )
    end
    selector = One(id=id)
    applications = map((model, models...)) do application_model
        ModelSpec(application_model; on=selector, every=timestep)
    end
    return CompositeModel(
        Object(
            id;
            scale=scale,
            kind=kind,
            name=name,
            status=object_status,
        );
        applications=applications,
        environment=environment,
        type_promotion=type_promotion,
        status_transform=status_transform,
    )
end

struct _MTGAttribute{K,T} end
_MTGAttribute(key::Symbol) = _MTGAttribute{key,Any}()
(accessor::_MTGAttribute{K})(node) where {K} = MultiScaleTreeGraph.attribute(node, K, nothing)

function _prepared_mtg_labels(adapter, edits)
    labels = (adapter.kind, adapter.species, adapter.name)
    # Custom accessors may change the new node before the next label is read.
    isempty(edits) && return labels
    adapter.id === MultiScaleTreeGraph.node_id && adapter.scale === MultiScaleTreeGraph.symbol &&
        all(f -> f isa _MTGAttribute, (labels..., adapter.geometry)) || return labels
    return map(f -> _prepared_mtg_label(f, adapter.root), labels)
end

function _prepared_mtg_label(::_MTGAttribute{K}, root) where {K}
    T = MultiScaleTreeGraph.attribute_type(root, K)
    return _MTGAttribute{K,Union{Nothing,T}}()
end

_mtg_birth_attribute(accessor, node, edits, row) = accessor(node)
_mtg_birth_attribute(::_MTGAttribute{K}, node, edits, row) where {K} =
    MultiScaleTreeGraph.attribute(edits..., node, K, nothing)

@inline function _mtg_birth_attribute(::_MTGAttribute{K,T}, node, edits::Tuple{P}, row::NamedTuple) where {K,T,P}
    value = MultiScaleTreeGraph.attribute(only(edits), node, K, nothing)
    accepted = hasfield(typeof(row), K) ? Union{T,fieldtype(typeof(row), K)} : T
    value isa accepted && return value
    throw(ArgumentError("A new MTG label type must be declared before preparing the tree or supplied in the organ attributes."))
end

# The open MTG API also accepts dictionary-backed attributes. Its prepared
# overload takes named rows, whose values retain the caller's objects.
_mtg_birth_attributes(::Tuple{}, attributes) = attributes
_mtg_birth_attributes(::Tuple{P}, attributes::NamedTuple) where {P} = attributes
_mtg_birth_attributes(::Tuple{P}, attributes) where {P} =
    (; (Symbol(key) => value for (key, value) in pairs(attributes))...)

_no_mtg_status(_) = nothing

"""
    objects_from_mtg(root; id=node_id, scale=symbol, kind=..., species=...,
                     name=..., geometry=..., status=...)

Adapt one MTG subtree to model `Object` values. The MTG is traversed once;
node ids and parent relations become stable model-object identities and
relations. Accessors may attach labels and geometry without prescribing a plant
architecture. Runtime status is not read from MTG attributes. Pass an explicit
`status=` accessor only at a deliberate import boundary. This standalone
projection retains no lifecycle identity index; construct `CompositeModel(root)`
when later node resolution or organogenesis is required.
"""
function objects_from_mtg(
    root::MultiScaleTreeGraph.Node;
    id=node_id,
    scale=symbol,
    kind=_MTGAttribute(:kind),
    species=_MTGAttribute(:species),
    name=_MTGAttribute(:name),
    geometry=_MTGAttribute(:geometry),
    status=_no_mtg_status,
)
    accessors = MTGObjectAccessors(
        id,
        scale,
        kind,
        species,
        name,
        geometry,
        status,
    )
    return _objects_from_mtg(root, accessors)
end

function _objects_from_mtg(root::MultiScaleTreeGraph.Node, accessors::MTGObjectAccessors)
    objects = Object[]
    MultiScaleTreeGraph.traverse!(root) do node
        node_parent = parent(node)
        parent_id =
            node === root || isnothing(node_parent) ? nothing : accessors.id(node_parent)
        push!(
            objects,
            Object(
                accessors.id(node);
                scale=accessors.scale(node),
                kind=accessors.kind(node),
                species=accessors.species(node),
                name=accessors.name(node),
                parent=parent_id,
                geometry=accessors.geometry(node),
                status=accessors.status(node),
            ),
        )
    end
    return objects
end

function _objects_from_mtg(root::MultiScaleTreeGraph.Node, adapter::MTGObjectAdapter)
    objects = Object[]
    MultiScaleTreeGraph.traverse!(root) do node
        id = _register_mtg_object_identity!(adapter, node)
        node_parent = parent(node)
        parent_id =
            node === root || isnothing(node_parent) ? nothing : _mtg_object_id(adapter, node_parent)
        push!(
            objects,
            Object(
                id;
                scale=adapter.scale(node),
                kind=adapter.kind(node),
                species=adapter.species(node),
                name=adapter.name(node),
                parent=parent_id,
                geometry=adapter.geometry(node),
                status=adapter.status(node),
            ),
        )
    end
    return objects
end

"""
    CompositeModel(root::MultiScaleTreeGraph.Node; applications=(), instances=(),
    environment=nothing, type_promotion=nothing, status_transform=nothing,
    id=node_id, scale=symbol, status=..., ...)

Build a unified model directly from an MTG subtree. The MTG accessors are
retained for labels, geometry and source identity during [`add_organ!`](@ref).
The `status(node)` accessor imports initial scientific values only; growth
receives its scientific data through `initial_status`.
"""
function CompositeModel(
    root::MultiScaleTreeGraph.Node;
    applications=(),
    instances=(),
    environment=nothing,
    id=node_id,
    scale=symbol,
    kind=_MTGAttribute(:kind),
    species=_MTGAttribute(:species),
    name=_MTGAttribute(:name),
    geometry=_MTGAttribute(:geometry),
    status=_no_mtg_status,
    type_promotion=nothing,
    status_transform=nothing,
)
    adapter = MTGObjectAdapter(
        root,
        id,
        scale,
        kind,
        species,
        name,
        geometry,
        status,
        Ref(MultiScaleTreeGraph.new_id(root) - 1),
        IdDict{typeof(root),ObjectId}(),
        Dict{ObjectId,typeof(root)}(),
        (),
    )
    objects = _objects_from_mtg(root, adapter)
    return CompositeModel(
        objects...;
        applications=applications,
        instances=instances,
        environment=environment,
        source_adapter=adapter,
        type_promotion=type_promotion,
        status_transform=status_transform,
    )
end

_lifecycle_object_ids(::Nothing) = nothing
_lifecycle_object_ids(object_id::ObjectId) = (object_id,)
_lifecycle_object_ids(object_ids) = object_ids

function _union_lifecycle_object_ids!(destination, objects::ObjectFamilyStore, ids)
    for raw_id in ids
        push!(destination, _index_object_id(objects, raw_id))
    end
    return destination
end

function _mark_environment_bindings_dirty!(
    model::CompositeModel,
    object_ids=nothing,
)
    delta = model.lifecycle_delta
    # Public mutations may coalesce into an already dirty revision. Tokens
    # still need to distinguish every mutation within that pending event.
    delta.mutation_generation += UInt64(1)
    ids = _lifecycle_object_ids(object_ids)
    if isnothing(ids) || isnothing(model.environment_binding_cache)
        cached = model.environment_binding_cache
        # Keep explicit collection/frozen evidence while dirty; full_environment
        # still forces every handle to be rebuilt before the next execution.
        preserve_schema = cached isa CompiledEnvironmentBindings &&
                          !_is_open_environment_schema(getfield(cached, :environment_schema))
        model.environment_binding_cache = preserve_schema ? cached : nothing
        delta.full_environment = true
    elseif !delta.full_environment
        _union_lifecycle_object_ids!(delta.environment_dirty_ids, model.registry.objects, ids)
    end
    if !model.environment_bindings_dirty
        model.environment_revision += 1
        model.runtime_revision += 1
    end
    model.environment_bindings_dirty = true
    delta.environment_generation = model.environment_revision
    return model
end

function _mark_bindings_dirty!(
    model::CompositeModel,
    object_ids=nothing;
    kind::Symbol=:full,
)
    kind in (:addition, :structural, :full) || error(
        "Unsupported binding dirty kind `$(kind)`.",
    )
    ids = _lifecycle_object_ids(object_ids)
    if isnothing(ids) || kind === :full
        model.scenario_plan_cache = nothing
    elseif !isnothing(model.scenario_plan_cache)
        _model_owned_scenario_preparation(model, model.scenario_plan_cache).resolved = nothing
    end
    delta = model.lifecycle_delta
    if isnothing(ids)
        model.binding_cache = nothing
        delta.structural_kind = :full
    else
        _union_lifecycle_object_ids!(delta.structural_dirty_ids, model.registry.objects, ids)
        delta.structural_kind = if delta.structural_kind == :full
            :full
        elseif delta.structural_kind == :clean
            kind
        elseif delta.structural_kind == kind
            kind
        else
            :structural
        end
    end
    # Non-addition events cannot use targeted membership preparation. Keep its
    # execution stamps reachable until the barrier adopts them into ordinary
    # views; consuming the structural delta then releases the runtime.
    if !model.bindings_dirty
        model.revision += 1
    end
    model.bindings_dirty = true
    delta.structural_generation = model.revision
    return _mark_environment_bindings_dirty!(model, ids)
end

function _reset_lifecycle_delta_if_consumed!(model::CompositeModel)
    model.bindings_dirty && return model.lifecycle_delta
    model.environment_bindings_dirty && return model.lifecycle_delta
    consumed = model.lifecycle_delta
    model.lifecycle_delta = LifecycleDelta()
    return consumed
end

function _consume_structural_lifecycle_delta!(model::CompositeModel)
    consumed = model.lifecycle_delta
    if !model.environment_bindings_dirty
        model.lifecycle_delta = LifecycleDelta()
        return consumed
    end
    model.lifecycle_delta = LifecycleDelta(
        copy(consumed.added),
        copy(consumed.removed),
        copy(consumed.reparented),
        copy(consumed.moved),
        Set{ObjectId}(),
        copy(consumed.environment_dirty_ids),
        Set{Tuple{Symbol,ObjectId}}(),
        nothing,
        :clean,
        consumed.full_environment,
        consumed.structural_generation,
        consumed.environment_generation,
        consumed.mutation_generation,
    )
    return consumed
end

# A public refresh can replace a prepared owner without a topology or
# environment mutation. Publish that cold change through the same generation
# checked after each scheduled application. Clean identity-preserving refresh
# remains a no-op, and per-object execution performs no extra lookup.
function _record_runtime_owner_replacement!(model::CompositeModel, previous, current)
    previous === current || (model.runtime_revision += 1)
    return nothing
end

bindings_dirty(model::CompositeModel) = model.bindings_dirty
environment_bindings_dirty(model::CompositeModel) = model.environment_bindings_dirty
lifecycle_delta(model::CompositeModel) = model.lifecycle_delta
model_revision(model::CompositeModel) = model.revision
environment_revision(model::CompositeModel) = model.environment_revision
compiled_bindings(model::CompositeModel) = model.bindings_dirty ? nothing : model.binding_cache
compiled_environment_bindings(model::CompositeModel) = model.environment_binding_cache
mark_environment_binding_dirty!(model::CompositeModel) = _mark_environment_bindings_dirty!(model)
function mark_environment_binding_dirty!(model::CompositeModel, id)
    object_id = ObjectId(id)
    _model_object(model, object_id)
    return _mark_environment_bindings_dirty!(model, object_id)
end
function mark_environment_binding_dirty!(model::CompositeModel, object::Object)
    return mark_environment_binding_dirty!(model, object.id)
end

function _push_index!(index::Dict{Symbol,Set{ObjectId}}, key, id::ObjectId)
    isnothing(key) && return nothing
    ids = get!(index, key) do
        Set{ObjectId}()
    end
    push!(ids, id)
    return nothing
end

function _delete_index!(index::Dict{Symbol,Set{ObjectId}}, key, id::ObjectId)
    isnothing(key) && return nothing
    ids = get(index, key, nothing)
    isnothing(ids) && return nothing
    delete!(ids, id)
    isempty(ids) && delete!(index, key)
    return nothing
end

function _index_object_labels!(registry::ObjectRegistry, object::Object, id::ObjectId)
    _push_index!(registry.by_scale, object.scale, id)
    _push_index!(registry.by_kind, object.kind, id)
    _push_index!(registry.by_species, object.species, id)
    return nothing
end

function _deindex_object!(registry::ObjectRegistry, object::Object)
    id = _index_object_id(registry.objects, object.id)
    _delete_index!(registry.by_scale, object.scale, id)
    _delete_index!(registry.by_kind, object.kind, id)
    _delete_index!(registry.by_species, object.species, id)
    return nothing
end

@inline function _validate_status_source_identity_available!(
    model::CompositeModel,
    identity::Union{Nothing,Base.RefValue{Nothing}},
    object_id::ObjectId,
)
    isnothing(identity) && return nothing
    return _check_status_owner(model.registry.objects, model.status_source_owners, identity, object_id)
end

function _set_status_source_identity!(
    model::CompositeModel,
    object_id::ObjectId,
    identity::Union{Nothing,Base.RefValue{Nothing}},
)
    previous = get(model.status_source_identities, object_id, nothing)
    if !isnothing(previous) &&
       get(model.status_source_owners, previous, nothing) == object_id
        delete!(model.status_source_owners, previous)
    end
    if !isnothing(identity)
        model.status_source_owners[identity] = object_id
        model.status_source_identities[object_id] = identity
    else
        delete!(model.status_source_identities, object_id)
    end
    return nothing
end

function _delete_status_source_identity!(model::CompositeModel, object_id::ObjectId)
    identity = pop!(model.status_source_identities, object_id, nothing)
    isnothing(identity) && return nothing
    get(model.status_source_owners, identity, nothing) == object_id &&
        delete!(model.status_source_owners, identity)
    return nothing
end

function _replace_model_object_status!(
    model::CompositeModel,
    object::Object,
    status,
    ::Val{ADMITTED}=Val(false),
) where {ADMITTED}
    (isnothing(status) || status isa Status) || error(
        "Model object `$(_object_id_text(object.id))` status must be a `Status` or `nothing`, " *
        "got `$(typeof(status))`.",
    )
    object.status === status && return status
    store = model.registry.objects
    object_id = object.id::keytype(store)
    source_identity = isnothing(status) ? nothing : _status_identity(status)
    _validate_status_source_identity_available!(model, source_identity, object_id)
    if !ADMITTED
        raw_parent = object.parent
        parent_id = isnothing(raw_parent) ? nothing : _index_object_id(store, raw_parent)
        _validate_prepared_initial_status(model, object, status, parent_id)
    end
    return Base.@inline _with_prepared_canonical_status_type(model, object, object_id, status, source_identity) do S, object, object_id, source, identity
        admitted = isnothing(source) ? nothing : _new_prepared_status(S, source)
        _store_object_family_row!(store, object, object_id, admitted)
        setfield!(object, :status, admitted)
        _set_status_source_identity!(model, object_id, identity)
        return admitted
    end
end

function _replace_model_object_status!(model::CompositeModel, object_id, status)
    return _replace_model_object_status!(model, _model_object(model, object_id), status)
end

_object_id_text(id::ObjectId) = string(id.value)
_object_id_text(id::ObjectId{<:Tuple}) = sprint(_show_object_id_element, id.value)

_show_object_id_element(io, value) = show(io, value)
_show_object_id_element(io, value::Symbol) = _show_quoted_symbol(io, value)
# Preserve Base's quoted-Symbol spelling without its Any-valued Expr branch.
function _show_quoted_symbol(io, value::Symbol)
    if value in Base.quoted_syms
        print(io, ":(")
        print(io, value)
        print(io, ")")
    elseif Base.isidentifier(value) || (Base._isoperator(value) && value !== Symbol("'"))
        print(io, ':')
        print(io, value)
    else
        print(io, "Symbol(")
        show(io, String(value))
        print(io, ')')
    end
    return nothing
end

function _show_object_id_element(io, value::Tuple)
    print(io, '(')
    if !Base.show_circular(io, value)
        context = IOContext(io, :SHOWN_SET => value, :typeinfo => Any)
        _print_tuple_items(_show_object_id_element, context, value)
        length(value) == 1 && print(io, ',')
    end
    print(io, ')')
    return nothing
end

_model_object(model::CompositeModel, id) =
    _require_object_location(model.registry.objects, ObjectId(id)).object

"""
    model_object(model::CompositeModel, id) -> Object

Return the single object registered under `id`. The identifier may be either
an [`ObjectId`](@ref) or the value used to construct one. An error is raised
when the registry contains no matching object.
"""
model_object(model::CompositeModel, id) = _model_object(model, id)

@inline function _registered_object_id(model::CompositeModel, id::ObjectId)
    _model_object(model, id)
    return id
end

"""
    object_id(model::CompositeModel, source) -> ObjectId

Return the registered [`ObjectId`](@ref) represented by `source`.

`source` may be an `ObjectId`, a registered [`Object`](@ref), a registered
[`Status`](@ref), an MTG node, or the raw value used to construct an
`ObjectId`. For an MTG model, the `id=` accessor is evaluated during initial
adaptation or organogenesis and the exact node-to-`ObjectId` association is
retained; `object_id` does not reevaluate the accessor. Later changes to a
node's attributes or raw MTG id therefore do not change its model identity. A
node from a copied or foreign MTG is rejected even when its raw node id is
identical.

Every result is checked against the live object registry. Removed or unknown
objects therefore raise an error instead of returning a stale identity.
[`RunContext`](@ref), [`CallTarget`](@ref), and [`Simulation`](@ref) delegate to
their live model.
"""
object_id(model::CompositeModel, id::ObjectId) = _registered_object_id(model, id)

function object_id(model::CompositeModel, object::Object)
    id = _index_object_id(model.registry.objects, object.id)
    registered = _model_object(model, id)
    registered === object || throw(
        ArgumentError(
            "Object `$(_object_id_text(id))` is not the Object instance registered by this model.",
        ),
    )
    return id
end

function object_id(model::CompositeModel, status::Status)
    index = model.registry.objects.status_owners
    identity = _status_identity(status)
    haskey(index, identity) || throw(
        ArgumentError("The supplied Status instance is not registered by this model."),
    )
    matched_id = index[identity]
    _model_object(model, matched_id).status === status || error(
        "PlantSimEngine's Status identity index is inconsistent for object " *
        "`$(_object_id_text(matched_id))`. Replace runtime status through the model API.",
    )
    return matched_id
end

function object_id(model::CompositeModel, node::MultiScaleTreeGraph.Node)
    adapter = model.source_adapter
    adapter isa MTGObjectAdapter || throw(
        ArgumentError(
            "An MTG Node can only be resolved by a CompositeModel constructed from an MTG.",
        ),
    )
    return _registered_object_id(model, _mtg_object_id(adapter, node))
end

object_id(model::CompositeModel, id) =
    _registered_object_id(model, ObjectId(id))

model_object(
    model::CompositeModel,
    source::Union{Object,Status,MultiScaleTreeGraph.Node},
) = _model_object(model, object_id(model, source))

"""
    model_status(model::CompositeModel, source)

Return the runtime [`Status`](@ref), or `nothing`, owned by the model object
represented by `source`. `source` accepts the same identities as
[`object_id`](@ref), including an exact MTG node. Runtime status belongs to the
model registry and is not stored in MTG attributes.
"""
model_status(model::CompositeModel, source) =
    _object_family_status(model.registry.objects, object_id(model, source))

model_status(model::CompositeModel, id::ObjectId) =
    _registered_object_status(model.registry.objects, id)

"""
    source_node(model::CompositeModel, source) -> MultiScaleTreeGraph.Node

Return the exact MTG node associated with a registered object identity. This is
available only for a model constructed from an MTG; copied, foreign, and removed
identities are rejected.
"""
function source_node(model::CompositeModel, source)
    adapter = model.source_adapter
    adapter isa MTGObjectAdapter || throw(
        ArgumentError(
            "A source node is available only from a CompositeModel constructed from an MTG.",
        ),
    )
    id = object_id(model, source)
    node = get(adapter.nodes_by_object_id, id, nothing)
    isnothing(node) && error(
        "No source MTG node is registered for model object `$(_object_id_text(id))`.",
    )
    return node
end

function _object_ancestor_ids(
    registry::ObjectRegistry,
    object_id::ObjectId,
)
    ancestors = get(registry.ancestor_ids_by_object, object_id, nothing)
    isnothing(ancestors) && error(
        "No cached topology path for model object `$(_object_id_text(object_id))`.",
    )
    return ancestors
end

function _lifecycle_object_snapshot(model::CompositeModel, object::Object)
    id = _index_object_id(model.registry.objects, object.id)
    ancestors = get(
        model.registry.ancestor_ids_by_object,
        id,
        (),
    )
    ancestor_snapshot = ancestors isa Tuple ? ancestors : Tuple(ancestors)
    # Freeze topology, but retain the same passive geometry object without copying.
    return LifecycleObjectSnapshot(
        id,
        object.scale,
        object.kind,
        object.species,
        object.name,
        object.parent,
        Tuple(object.children),
        ancestor_snapshot,
        object.geometry,
    )
end

function _record_added_objects!(model::CompositeModel, objects)
    isempty(objects) && return model
    object_ids = (object.id for object in objects)
    for object in objects
        push!(
            model.lifecycle_delta.added,
            _lifecycle_object_snapshot(model, object),
        )
    end
    return _mark_bindings_dirty!(
        model,
        object_ids;
        kind=:addition,
    )
end

function _append_object_ancestor_id(
    parent_ancestors::Vector{ObjectId},
    object_id::ObjectId,
)
    # `copy` followed by `push!` grows a just-copied path a second time. Reserve
    # the final slot up front: paths remain independent mutable registry caches.
    ancestors = Vector{ObjectId}(undef, length(parent_ancestors) + 1)
    copyto!(ancestors, 1, parent_ancestors, 1, length(parent_ancestors))
    ancestors[end] = object_id
    return ancestors
end

function _refresh_object_ancestor_ids!(
    model::CompositeModel,
    object_id::ObjectId,
    parent_ancestors::Vector{ObjectId},
)
    ancestors = _append_object_ancestor_id(parent_ancestors, object_id)
    model.registry.ancestor_ids_by_object[object_id] = ancestors
    object = _model_object(model, object_id)
    for raw_child_id in object.children
        child_id = _index_object_id(model.registry.objects, raw_child_id)
        _refresh_object_ancestor_ids!(
            model,
            child_id,
            ancestors,
        )
    end
    return nothing
end

function _instance_for_object(model::CompositeModel, id)
    isempty(model.instances) && return nothing
    objects = model.registry.objects
    I = keytype(objects)
    raw_id = ObjectId(id)
    raw_id isa I || return nothing
    current_id = raw_id::I
    while haskey(objects, current_id)
        for instance in model.instances
            root_id = _instance_root_id(instance)
            root_id isa I || continue
            (root_id::I) == current_id && return instance
        end
        parent = objects[current_id].parent
        isnothing(parent) && return nothing
        parent isa I || return nothing
        current_id = parent::I
    end
    return nothing
end

@inline function _instance_object_labels(object::Object, instance)
    isnothing(instance) && return (kind=object.kind, species=object.species)
    return (kind=isnothing(object.kind) ? instance.template.kind : object.kind,
        species=isnothing(object.species) ? instance.template.species : object.species)
end

@inline function _apply_instance_labels!(object::Object, instance)
    labels = _instance_object_labels(object, instance)
    object.kind = labels.kind
    object.species = labels.species
    return object
end

@inline function _register_object_without_lifecycle!(
    model::CompositeModel,
    object::Object;
    parent=object.parent,
    status_values_materialized::Bool=false,
    new_child::Bool=false,
)
    registry = model.registry
    id = _index_object_id(registry.objects, object.id)
    haskey(registry.objects, id) && error("CompositeModel already contains object id `$(_object_id_text(id))`.")
    parent_id = isnothing(parent) ? nothing : _index_object_id(registry.objects, ObjectId(parent))
    if !isnothing(parent_id) && !haskey(registry.objects, parent_id)
        error("No model object with id `$(_object_id_text(parent_id))`.")
    end
    return _register_object_status!(model, object, parent_id, status_values_materialized, new_child)
end

function _register_object_status!(model::CompositeModel, object::Object,
    parent_id, status_values_materialized::Bool, new_child::Bool)
    id = object.id::keytype(model.registry.objects)
    source_status = object.status
    source_status isa Union{Nothing,Status} || throw(ArgumentError(
        "Initial object status must be a Status or nothing."))
    source_identity = isnothing(source_status) ? nothing : _status_identity(source_status)
    _validate_status_source_identity_available!(model, source_identity, id)
    if status_values_materialized || _no_status_conversion(model.status_conversion)
        return Base.@inline _register_converted_status!(model, object, id, parent_id, source_identity, source_status, new_child)
    end
    conversion_records = Dict{Any,Any}()
    converted = _convert_incoming_status(model, object, id, source_status, conversion_records)
    converted isa Union{Nothing,Status} || throw(ArgumentError(
        "Converted object status must be a Status or nothing."))
    registered = Base.@inline _register_converted_status!(model, object, id, parent_id, source_identity, converted, new_child)
    merge!(model.status_conversion_records, conversion_records)
    return registered
end

# A user conversion can reenter a constructor. Reserve the object only during
# that hook. Keep exception handling out of the inlined parent-ID checks so
# JuliaC sees the concrete identity domain of each prepared registry.
function _convert_incoming_status(model, object, id, source_status, conversion_records)
    previous = object._owner
    object._owner = model.registry.lifetime.owner
    try
        return _convert_registered_status(model, id, source_status; conversion_records)
    finally
        object._owner = previous
    end
end

@inline function _register_converted_status!(model, object, id, parent_id,
    identity::Union{Nothing,Base.RefValue{Nothing}}, converted::Union{Nothing,Status}, new_child::Bool)
    catalog = model.registry.objects.catalog
    status = if catalog isa ClosedObjectFamilyCatalog
        manifest = catalog.status_manifest
        Base.@inline _validate_prepared_initial_status(manifest, model, object, converted, parent_id)
        isnothing(converted) ? nothing : (Base.@inline _new_prepared_status(manifest.status_type, converted))
    else
        converted
    end
    registry = model.registry
    _validate_object_family_status_owner!(registry.objects, status, id)
    object.status = status
    instance = isnothing(parent_id) ? nothing : _instance_for_object(model, parent_id)
    _apply_instance_labels!(object, instance)
    object.parent = parent_id
    store = registry.objects
    _store_object_family_row!(store, object, id, status)
    _index_object_labels!(registry, object, id)
    _set_status_source_identity!(model, id, identity)
    ancestors = isnothing(parent_id) ?
                ObjectId[id] :
                _append_object_ancestor_id(
                    _object_ancestor_ids(registry, parent_id), id,
                )
    registry.ancestor_ids_by_object[id] = ancestors
    if !isnothing(parent_id)
        children = registry.objects[parent_id].children
        if new_child || !(id in children)
            push!(children, id)
        end
    end
    return object
end

"""
    register_object!(model, object; parent=object.parent)

Register a fully initialized [`Object`](@ref) in `model`. Use a fresh object
or remove it from its previous model before registering it. Structural bindings
are marked dirty and become visible to execution after the next lifecycle
refresh boundary. Prefer [`add_organ!`](@ref) for MTG-backed growth.
"""
@inline function register_object!(model::CompositeModel, object::Object; parent=object.parent)
    if !(model.registry.objects.catalog isa ClosedObjectFamilyCatalog)
        _validate_authored_scenario(_scenario_preparation(model))
        throw(ArgumentError("The model has no executable prepared canonical registry."))
    end
    _require_unregistered_object(object)
    _register_object_without_lifecycle!(model, object; parent)
    object._owner = model.registry.lifetime.owner
    _record_added_objects!(model, (object,))
    return object
end

function _validate_organ_attributes(attributes)
    attributes isa Union{Status,NamedTuple,AbstractDict,Base.Pairs} || return attributes
    for key in keys(attributes)
        Symbol(key) == :plantsimengine_status || continue
        error(
            "`plantsimengine_status` is runtime state, not an organ attribute. " *
            "Pass scientific initial values through `initial_status` and resolve " *
            "runtime status with `model_status`.",
        )
    end
    return attributes
end

# MTG metadata never supplies newborn variables implicitly. A supplied Status
# retains its real references; registration admits the official prepared header.
_organ_status(status::Status) = (_validate_organ_attributes(status); status)
_organ_status(::Nothing) = Status()
function _organ_status(values::Union{NamedTuple,AbstractDict,Base.Pairs})
    _validate_organ_attributes(values)
    data = values isa NamedTuple ? values :
        (; (Symbol(key) => value for (key, value) in pairs(values))...)
    return Status(data)
end
function _organ_status(values)
    throw(ArgumentError("Initial organ status must be a Status, NamedTuple, AbstractDict, Base.Pairs or nothing."))
end

"""
    add_organ!(parent, runtime, link, symbol, scale; index=0, id=nothing, attributes=(;),
               initial_status=(;), kind=nothing,
               species=nothing, name=nothing)

Create an MTG node and register its corresponding model object as one operation.
`runtime` may be a [`CompositeModel`](@ref), [`RunContext`](@ref), or
[`Simulation`](@ref). Only `initial_status` supplies scientific initial values.
MTG `attributes` remain annotations and geometry on the source node. The
initial-import `status(node)` accessor is not called during growth, and no
`node` variable is inserted. Use [`source_node`](@ref) to retrieve that node.
The model's normal status conversion and prepared-family checks still apply.

This is the public growth API. [`register_object!`](@ref) remains the low-level
registry operation for callers that already own a fully initialized `Object`.
"""
function add_organ!(
    parent_node::MultiScaleTreeGraph.Node,
    runtime,
    link,
    organ_symbol,
    mtg_scale::Integer;
    index::Integer=0,
    id=nothing,
    attributes=NamedTuple(),
    initial_status=NamedTuple(),
    kind=nothing,
    species=nothing,
    name=nothing,
)
    model = runtime_model(runtime)
    adapter = model.source_adapter
    adapter isa MTGObjectAdapter || error(
        "`add_organ!` requires a model constructed from an MTG. Use ",
        "`register_object!` for composite models built directly from `Object` values."
    )
    # Reject the reserved runtime field before constructing the MTG node. A
    # rejected ColumnarAttrs insertion would otherwise leave an empty schema
    # column visible on later nodes of the same organ symbol.
    _validate_organ_attributes(attributes)
    status = _organ_status(initial_status)
    # Resolve the exact registered node before advancing ids or mutating either
    # the source MTG or the runtime registry.
    parent_id = object_id(model, parent_node)
    node_id = if isnothing(id)
        # `max_node_id` is initialized from every active id in the source
        # attribute store (store-wide for a columnar MTG) and is updated for
        # every explicit insertion, so the next automatic id is unique without
        # an O(n) tree lookup.
        adapter.max_node_id[] + 1
    else
        root = MultiScaleTreeGraph.get_root(parent_node)
        explicit_id = Int(id)
        isnothing(MultiScaleTreeGraph.get_node(root, explicit_id)) || error(
            "MTG node id `$(explicit_id)` already exists."
        )
        explicit_id
    end

    edits = adapter.node_edits
    encoding = MultiScaleTreeGraph.NodeMTG(Symbol(link), Symbol(organ_symbol), Int(index), Int(mtg_scale))
    row = _mtg_birth_attributes(edits, attributes)
    node = MultiScaleTreeGraph.addchild!(edits..., parent_node, node_id, encoding, row)
    try
        new_object_id = _register_mtg_object_identity!(adapter, node)
        object = _new_object(new_object_id, adapter.scale(node),
            isnothing(kind) ? _mtg_birth_attribute(adapter.kind, node, edits, row) : kind,
            isnothing(species) ? _mtg_birth_attribute(adapter.species, node, edits, row) : species,
            isnothing(name) ? _mtg_birth_attribute(adapter.name, node, edits, row) : name,
            parent_id, (), _mtg_birth_attribute(adapter.geometry, node, edits, row), status, ())
        registered = register_object!(model, object)
        adapter.max_node_id[] = max(adapter.max_node_id[], node_id)
        return _with_registered_status(identity, model.registry.objects.catalog, registered.status)::Status
    catch
        _unregister_mtg_object_identity!(adapter, node)
        MultiScaleTreeGraph.delete_node!(edits..., node)
        rethrow()
    end
end

function _unlink_from_parent!(model::CompositeModel, object::Object, child_id::ObjectId)
    parent = object.parent
    isnothing(parent) && return nothing
    parent_id = _index_object_id(model.registry.objects, parent)
    parent_object = _model_object(model, parent_id)
    filter!(!=(child_id), parent_object.children)
    return parent_id
end

function _mutable_subtree_ids(model::CompositeModel, root_id::ObjectId, operation::Symbol)
    descendant_ids = _descendant_ids(model, root_id)
    isempty(model.instances) && return descendant_ids
    subtree_ids = Set(descendant_ids)
    instance_roots = similar(descendant_ids, 0)
    for instance in model.instances
        id = _instance_root_id(instance)
        id isa eltype(descendant_ids) && id in subtree_ids && push!(instance_roots, id)
    end
    isempty(instance_roots) && return descendant_ids
    _sort_object_ids!(instance_roots)
    error(
        "Cannot $(operation) object `$(_object_id_text(root_id))` because its subtree contains ",
        "immutable ObjectInstance root(s) `", join((_object_id_text(id) for id in instance_roots), ", "), "`. ",
        "Mutate ordinary instance descendants instead.",
    )
end

function remove_object!(model::CompositeModel, id; recursive::Bool=true)
    object = _model_object(model, id)
    objects = model.registry.objects
    root_id = _index_object_id(objects, object.id)
    descendant_ids = _mutable_subtree_ids(model, root_id, :remove)
    if !recursive && !isempty(object.children)
        error("Cannot remove object `$(_object_id_text(root_id))` with children unless `recursive=true`.")
    end
    snapshots = LifecycleObjectSnapshot[
        _lifecycle_object_snapshot(model, _model_object(model, object_id))
        for object_id in descendant_ids
    ]
    _unlink_from_parent!(model, object, root_id)
    adapter = model.source_adapter
    for object_id in Iterators.reverse(descendant_ids)
        removed = _model_object(model, object_id)
        adapter isa MTGObjectAdapter &&
            _unregister_mtg_object_identity!(adapter, object_id)
        _deindex_object!(model.registry, removed)
        _delete_status_source_identity!(model, object_id)
        delete!(model.registry.objects, object_id)
        removed._owner = nothing
        delete!(model.registry.ancestor_ids_by_object, object_id)
        delete!(model.input_default_status_variables, object_id)
    end
    append!(model.lifecycle_delta.removed, snapshots)
    _mark_bindings_dirty!(model, descendant_ids; kind=:structural)
    return object
end

function reparent_object!(model::CompositeModel, id, new_parent)
    object = _model_object(model, id)
    objects = model.registry.objects
    root_id = _index_object_id(objects, object.id)
    descendant_ids = _mutable_subtree_ids(model, root_id, :reparent)
    parent = isnothing(new_parent) ? nothing : _model_object(model, new_parent)
    new_parent_id = if !isnothing(parent)
        parent_id = _index_object_id(objects, parent.id)
        parent_id == root_id && error(
            "Cannot reparent object `$(_object_id_text(root_id))` to itself.",
        )
        parent_id in descendant_ids && error(
            "Cannot reparent object `$(_object_id_text(root_id))` below its descendant `$(_object_id_text(parent_id))`.",
        )
        parent_id
    end
    old_ancestors_by_object = Dict{ObjectId,Tuple}()
    for i in eachindex(descendant_ids)
        get!(old_ancestors_by_object, descendant_ids[i]) do
            Tuple(_object_ancestor_ids(model.registry, descendant_ids[i]))
        end
    end
    old_parent_id = _unlink_from_parent!(model, object, root_id)
    object.parent = new_parent_id
    if !isnothing(parent)
        root_id in parent.children || push!(parent.children, root_id)
    end
    parent_ancestors = isnothing(new_parent_id) ?
                       ObjectId[] :
                       _object_ancestor_ids(model.registry, new_parent_id)
    _refresh_object_ancestor_ids!(
        model,
        root_id,
        parent_ancestors,
    )
    push!(
        model.lifecycle_delta.reparented,
        LifecycleReparentEvent(
            root_id,
            Tuple(descendant_ids),
            old_parent_id,
            new_parent_id,
            old_ancestors_by_object,
        ),
    )
    _mark_bindings_dirty!(model, descendant_ids; kind=:structural)
    return object
end

function move_object!(model::CompositeModel, id, geometry_or_position)
    return update_geometry!(model, id, geometry_or_position)
end

function update_geometry!(model::CompositeModel, id, geometry_or_position; invalidate_environment::Bool=true)
    object = _model_object(model, id)
    invalidate_environment || return update_geometry!(object, geometry_or_position)
    return _update_object_geometry!(model, object, object.geometry, geometry_or_position)
end

# These four arguments already match their fields. Construct the exact event
# type without dispatching to convert on the heterogeneous Object.geometry read.
@generated function _geometry_move_event(id::ObjectId, affected::Tuple, previous, replacement)
    return Expr(:new, :(LifecycleMoveEvent{typeof(previous),typeof(replacement)}),
        :id, :affected, :previous, :replacement)
end

Base.@nospecializeinfer @inline function _update_object_geometry!(
    model::CompositeModel, object::Object, @nospecialize(old_geometry), geometry_or_position,
)
    root_id = _index_object_id(model.registry.objects, object.id)
    affected_object_ids = keytype(model.registry.objects)[root_id]
    _append_geometry_inheriting_descendants!(affected_object_ids, model, root_id)
    object.geometry === old_geometry || throw(ArgumentError("The object's geometry changed before the update."))
    object.geometry = geometry_or_position
    push!(model.lifecycle_delta.moved, _geometry_move_event(
        root_id, Tuple(affected_object_ids), old_geometry, geometry_or_position,
    ))
    _mark_environment_bindings_dirty!(model, affected_object_ids)
    return object
end

function update_geometry!(object::Object, geometry_or_position)
    object.geometry = geometry_or_position
    return object
end

geometry(object::Object) = object.geometry
geometry(status::Status) = hasproperty(status, :geometry) ? status.geometry : nothing
geometry(x) = hasproperty(x, :geometry) ? getproperty(x, :geometry) : nothing

function _geometry_position(g::NamedTuple)
    haskey(g, :position) && return getproperty(g, :position)
    if haskey(g, :x) && haskey(g, :y) && haskey(g, :z)
        return (x=g.x, y=g.y, z=g.z)
    elseif haskey(g, :x) && haskey(g, :y)
        return (x=g.x, y=g.y)
    end
    return nothing
end
_geometry_position(_) = nothing

position(object::Object) = _geometry_position(geometry(object))
position(status::Status) = _geometry_position(geometry(status))

_geometry_bounds(g::NamedTuple) = haskey(g, :bounds) ? getproperty(g, :bounds) : nothing
_geometry_bounds(_) = nothing
bounds(object::Object) = _geometry_bounds(geometry(object))
bounds(status::Status) = _geometry_bounds(geometry(status))

function _append_geometry_inheriting_descendants!(ids, model::CompositeModel, root_id::ObjectId)
    for raw_child_id in _model_object(model, root_id).children
        child_id = _index_object_id(model.registry.objects, raw_child_id)
        child = _model_object(model, child_id)
        isnothing(geometry(child)) || continue
        push!(ids, child_id)
        _append_geometry_inheriting_descendants!(ids, model, child_id)
    end
    return ids
end


function _object_id_sort_order(ids)
    labels = Vector{String}(undef, length(ids))
    for index in eachindex(ids)
        labels[index] = _object_id_text(ids[index])
    end
    return sortperm(labels)
end

function object_ids(model::CompositeModel; scale=nothing, kind=nothing, species=nothing, id=nothing)
    ids = _indexed_object_ids(
        model;
        scale=_maybe_symbol_collection(scale),
        kind=_maybe_symbol_collection(kind),
        species=_maybe_symbol_collection(species),
        id=_normalize_object_id_criterion(id),
    )
    isnothing(ids) && (ids = collect(_registry_object_ids(model.registry.objects)))
    length(ids) < 2 && return ids
    order = _object_id_sort_order(ids)
    sorted = similar(ids)
    # sortperm supplies exactly one valid source index for each result slot.
    @inbounds for index in eachindex(order)
        sorted[index] = ids[order[index]]
    end
    return sorted
end

function model_objects(model::CompositeModel; kwargs...)
    ids = object_ids(model; kwargs...)
    objects = Vector{Object}(undef, length(ids))
    for index in eachindex(ids)
        objects[index] = _model_object(model, ids[index])
    end
    return objects
end

function _instance_object_ids(model::CompositeModel, instance::ObjectInstance)
    root_id = _instance_root_id(instance)
    haskey(model.registry.objects, root_id) || return ObjectId[]
    return _sort_object_ids!(_descendant_ids(model, root_id))
end

function _object_instance_name(model::CompositeModel, object_id::ObjectId)
    instance = _instance_for_object(model, object_id)
    return isnothing(instance) ? nothing : instance.name
end

function explain_objects(model::CompositeModel)
    return [
        (
            id=object.id.value,
            scale=object.scale,
            kind=object.kind,
            species=object.species,
            name=object.name,
            instance=_object_instance_name(model, object.id),
            parent=isnothing(object.parent) ? nothing : object.parent.value,
            children=[child.value for child in object.children],
            has_geometry=!isnothing(object.geometry),
            has_status=!isnothing(object.status),
            n_applications=length(object.applications),
        )
        for object in model_objects(model)
    ]
end

function _instance_application_ids(model::CompositeModel, instance::ObjectInstance)
    prefix = string(instance.name, "__")
    ids = Symbol[]
    for application in model.applications
        name = application_name(as_model_spec(application))
        isnothing(name) && continue
        startswith(string(name), prefix) && push!(ids, name)
    end
    return sort!(ids; by=string)
end

function explain_instances(model::CompositeModel)
    return [
        (
            name=instance.name,
            root_id=_instance_root_id(instance).value,
            kind=instance.template.kind,
            species=instance.template.species,
            object_ids=[id.value for id in _instance_object_ids(model, instance)],
            application_ids=_instance_application_ids(model, instance),
            instance_overrides=sort!(Symbol[Symbol(name) for name in keys(instance.overrides)]; by=string),
            object_overrides=[
                (
                    object_id=override.object.value,
                    application=override.application,
                    model_type=typeof(override.model),
                )
                for override in instance.object_overrides
            ],
            parameters_type=typeof(instance.template.parameters),
            parameters_shared_by_reference=true,
        )
        for instance in model.instances
    ]
end

function _object_id_values(ids)
    return [id.value for id in _sort_object_ids!(collect(ids))]
end

function _label_scope_rows(model::CompositeModel, scope_type::Symbol, label::Symbol, index)
    return [
        (
            scope_type=scope_type,
            selector=label => key,
            context=nothing,
            root_id=nothing,
            scale=label == :scale ? key : nothing,
            kind=label == :kind ? key : nothing,
            species=label == :species ? key : nothing,
            name=nothing,
            object_ids=_object_id_values(ids),
            n_objects=length(ids),
        )
        for (key, ids) in sort!(collect(index); by=pair -> string(first(pair)))
    ]
end

function explain_scopes(model::CompositeModel)
    rows = NamedTuple[]
    all_ids = object_ids(model)
    push!(
        rows,
        (
            scope_type=:scene,
            selector=SceneScope(),
            context=nothing,
            root_id=nothing,
            scale=nothing,
            kind=nothing,
            species=nothing,
            name=nothing,
            object_ids=[id.value for id in all_ids],
            n_objects=length(all_ids),
        ),
    )
    for object in model_objects(model)
        push!(
            rows,
            (
                scope_type=:object_self,
                selector=Self(),
                context=object.id.value,
                root_id=object.id.value,
                scale=object.scale,
                kind=object.kind,
                species=object.species,
                name=object.name,
                object_ids=[object.id.value],
                n_objects=1,
            ),
        )
        descendant_ids = _object_id_values(_descendant_ids(model, object.id))
        push!(
            rows,
            (
                scope_type=:object_subtree,
                selector=Subtree(),
                context=object.id.value,
                root_id=object.id.value,
                scale=object.scale,
                kind=object.kind,
                species=object.species,
                name=object.name,
                object_ids=descendant_ids,
                n_objects=length(descendant_ids),
            ),
        )
        push!(
            rows,
            (
                scope_type=:object_scope,
                selector=Scope(object.id),
                context=nothing,
                root_id=object.id.value,
                scale=object.scale,
                kind=object.kind,
                species=object.species,
                name=object.name,
                object_ids=descendant_ids,
                n_objects=length(descendant_ids),
            ),
        )
    end
    for instance in model.instances
        root_id = _instance_root_id(instance)
        haskey(model.registry.objects, root_id) || continue
        root = _model_object(model, root_id)
        ids = _object_id_values(_descendant_ids(model, root_id))
        push!(rows, (
            scope_type=:instance_scope,
            selector=Scope(instance.name),
            context=nothing,
            root_id=root_id.value,
            scale=root.scale,
            kind=root.kind,
            species=root.species,
            name=instance.name,
            object_ids=ids,
            n_objects=length(ids),
        ))
    end
    append!(rows, _label_scope_rows(model, :scale, :scale, model.registry.by_scale))
    append!(rows, _label_scope_rows(model, :kind, :kind, model.registry.by_kind))
    append!(rows, _label_scope_rows(model, :species, :species, model.registry.by_species))
    return rows
end
