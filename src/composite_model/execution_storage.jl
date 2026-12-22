abstract type ExecutionTopology end
struct DynamicExecution <: ExecutionTopology end
struct FixedExecution{S} <: ExecutionTopology
    status::S
end
FixedExecution() = FixedExecution(nothing)

"""Mutable storage owned by one simulation, shared by scheduled and manual execution.

Stream values retain the existing dictionary interface. Execution cohorts share
that lifetime, rather than the model's reusable structural plan, so a fresh run
cannot replace another simulation's targets or call-context leases.
"""
struct RuntimeStorage{K,V,D<:AbstractDict{K,V},S<:ExecutionCohortStore,T<:ExecutionTopology,E} <: AbstractDict{K,V}
    streams::D
    cohorts::S
    topology::T
    executor::E
end

const FixedRuntimeStorage = RuntimeStorage{K,V,D,S,T} where {K,V,D,S,T<:FixedExecution}
RuntimeStorage(streams::AbstractDict, cohorts::ExecutionCohortStore) =
    RuntimeStorage(streams, cohorts, DynamicExecution(), nothing)
RuntimeStorage(streams::AbstractDict) = RuntimeStorage(streams, ExecutionCohortStore())
RuntimeStorage(streams::AbstractDict, registry::ObjectFamilyStore, executor=nothing) =
    RuntimeStorage(streams, ExecutionCohortStore(registry), DynamicExecution(), executor)

# No new producers can appear once the scene is closed. Keep the existing
# history objects and cohorts, and narrow just their lookup directory.
function _fixed_runtime_storage(storage::RuntimeStorage{K}, topology::FixedExecution) where {K}
    histories = unique(typeof(stream) for stream in values(storage))
    return RuntimeStorage(Dict{K,Union{histories...}}(storage.streams), storage.cohorts, topology, storage.executor)
end

Base.length(storage::RuntimeStorage) = length(storage.streams)
Base.iterate(storage::RuntimeStorage, state...) = iterate(storage.streams, state...)
Base.getindex(storage::RuntimeStorage, key) = storage.streams[key]
function _runtime_storage_history(storage::RuntimeStorage{K,H}, value) where {K,H}
    value isa H || throw(ArgumentError("The output stream is outside the prepared history family."))
    return value::H
end
Base.setindex!(storage::RuntimeStorage, value, key) =
    setindex!(storage.streams, _runtime_storage_history(storage, value), key)
Base.haskey(storage::RuntimeStorage, key) = haskey(storage.streams, key)
Base.get(storage::RuntimeStorage, key, default) = get(storage.streams, key, default)
Base.get!(storage::RuntimeStorage, key, default) =
    get!(() -> _runtime_storage_history(storage, default), storage.streams, key)
Base.get!(default::Union{Function,Type}, storage::RuntimeStorage, key) =
    get!(() -> _runtime_storage_history(storage, default()), storage.streams, key)
Base.delete!(storage::RuntimeStorage, key) = (delete!(storage.streams, key); storage)
Base.empty!(storage::RuntimeStorage) = (empty!(storage.streams); storage)
Base.empty(storage::RuntimeStorage) = RuntimeStorage(empty(storage.streams), typeof(storage.cohorts)(), storage.topology, storage.executor)
Base.copy(storage::RuntimeStorage) = RuntimeStorage(copy(storage.streams), typeof(storage.cohorts)(), storage.topology, storage.executor)
Base.keys(storage::RuntimeStorage) = keys(storage.streams)
Base.values(storage::RuntimeStorage) = values(storage.streams)
Base.pairs(storage::RuntimeStorage) = pairs(storage.streams)
Base.sizehint!(storage::RuntimeStorage, n::Integer) = (sizehint!(storage.streams, n); storage)

_execution_cohort_store(storage::RuntimeStorage) = storage.cohorts
_execution_cohort_store(::Nothing) = ExecutionCohortStore()

_insert_with_spare_capacity!(rows::ExecutionCohortRows, position::Integer, target) =
    insert!(rows, position, target)

# The caller identity and the callee identity schema are independent. The
# latter comes only from this already admitted application's target families.
@generated function _execution_retirement_key_type(::ClosedExecutionCohortSchema{T}) where {T}
    ids = unique(fieldtype(Target, :object_id) for Target in fieldtypes(T))
    Key = Tuple{Symbol,Union{ids...}}
    return :($Key)
end

@inline _with_execution_retirement_id(f, ::OpenExecutionCohortSchema, id) = f(id)
@generated function _with_execution_retirement_id(f, ::ClosedExecutionCohortSchema{T}, id) where {T}
    ids = unique(fieldtype(Target, :object_id) for Target in fieldtypes(T))
    branches = [:(id isa $I && return f(id::$I)) for I in ids]
    return quote
        $(branches...)
        throw(ArgumentError("The retired target identity is outside its prepared callee schema."))
    end
end

# Keep the ordinary representation and its equality behavior unchanged.
_call_retirement_current(::OpenExecutionCohortSchema, batches, batch_schema) =
    Set((batch.application.id, target.object_id) for batch in batches for target in batch.targets)
_call_retirement_obsolete(::OpenExecutionCohortSchema) = Tuple{Symbol,ObjectId}[]
_call_retirement_obsolete(schema::ClosedExecutionCohortSchema) = Vector{_execution_retirement_key_type(schema)}()

function _collect_call_retirement_current!(current, schema, batch)
    for raw_target in batch.targets
        _with_execution_cohort_target(schema, raw_target) do target
            # Selection of the concrete target precedes pair construction.
            push!(current, (batch.application.id, target.object_id))
        end
    end
    return nothing
end

function _call_retirement_current(schema::ClosedExecutionCohortSchema, batches, batch_schema)
    current = _object_key_set(_execution_retirement_key_type(schema))
    for batch in batches
        if isnothing(batch_schema)
            _collect_call_retirement_current!(current, schema, batch)
        else
            _with_execution_batch(batch_schema, batch) do actual
                _collect_call_retirement_current!(current, schema, actual)
            end
        end
    end
    return current
end

@inline _retirement_owner_matches(::OpenExecutionCohortSchema, owner, stored) = isequal(owner, stored)
@inline _retirement_owner_matches(schema::ClosedExecutionCohortSchema, owner, stored) =
    _execution_cohort_owner_matches(schema, stored, owner)

# A matching key and a count of one prove that no second location belongs to
# this owner, even when a partial selection or a retained view wrote the row.
function _sole_retirement_location_is_current(store::ExecutionCohortStore{I,O}, owner, current, schema) where {I,O}
    owner isa O || return false
    length(current) == 1 && _owner_location_count(store, owner) == 1 || return false
    application_id, object_id = only(current)
    object_id isa I || return false
    requested = _execution_location_key(store, owner, application_id, object_id)
    stored = getkey(store.locations, requested, nothing)
    isnothing(stored) && return false
    _retirement_owner_matches(schema, owner, _execution_key_owner(stored)) || return false
    # Equal ordinary keys can contain identities of different concrete types.
    # Admit the identity actually stored, just as the exhaustive scan does.
    return _with_execution_retirement_id(schema, _execution_key_item(stored)) do actual_id
        (_execution_key_application(stored), actual_id) in current
    end
end

function _retire_call_cohort_targets!(storage::RuntimeStorage, binding, batches;
    schema=OpenExecutionCohortSchema(), batch_schema=nothing)
    store = storage.cohorts
    owner = _execution_call_owner(binding)
    current = _call_retirement_current(schema, batches, batch_schema)
    _sole_retirement_location_is_current(store, owner, current, schema) && return nothing
    obsolete = _call_retirement_obsolete(schema)
    for store_key in keys(store.locations)
        candidate_owner = _execution_key_owner(store_key)
        application_id = _execution_key_application(store_key)
        object_id = _execution_key_item(store_key)
        _retirement_owner_matches(schema, owner, candidate_owner) || continue
        _with_execution_retirement_id(schema, object_id) do admitted_id
            key = (application_id, admitted_id)
            key in current || push!(obsolete, key)
        end
    end
    # Admit every existing payload/namespace before clearing the first row.
    for (application_id, object_id) in obsolete
        _with_execution_retirement_id(schema, object_id) do admitted_id
            location = cohort_location(store, application_id, admitted_id; owner)
            _with_execution_cohort_location(identity, schema, store, location, owner, application_id, admitted_id)
        end
    end
    for (application_id, object_id) in obsolete
        _with_execution_retirement_id(schema, object_id) do admitted_id
            remove_cohort_target!(store, application_id, admitted_id; owner, schema)
        end
    end
    return nothing
end

_retire_call_cohort_targets!(::Nothing, binding, batches;
    schema=OpenExecutionCohortSchema(), batch_schema=nothing) = nothing

# A nonempty root group has at least one cohort of its own. Every other
# active owner needs at least one more. Equality rules out inactive families
# and extra cohorts, without an additional per-caller index.
function _one_cohort_per_call_owner(store, groups)
    roots = count(group -> !isempty(group.batches), groups)
    others = length(store.location_counts) - Int(_owner_location_count(store, nothing) > 0)
    return length(store.cohorts) == roots + others
end

_stored_cohort_key(store, cohort::ExecutionCohort{T}) where {T} =
    _execution_cohort_key(store, cohort.owner, cohort.application_id, T)

# Only ordinary simulations with canonical owners and an open ID domain
# recover an erased target type here. Prepared registries and arbitrary-owner
# stores keep the existing key-only retirement path.
_try_retire_local_call_cohorts!(::ExecutionCohortStore, model, plan, lifecycle, groups) = false
function _try_retire_local_call_cohorts!(
    store::ExecutionCohortStore{ObjectId,Union{Nothing,Tuple{Symbol,ObjectId,Symbol,Symbol}},CK,LK},
    model, plan, lifecycle, groups,
) where {CK,LK}
    isempty(lifecycle.added) && isempty(lifecycle.reparented) || return false
    dirty = lifecycle.structural_dirty_ids
    !isempty(dirty) && length(dirty) == length(lifecycle.removed) || return false
    _can_prune_local_bindings(model, plan, dirty) || return false
    _one_cohort_per_call_owner(store, groups) || return false

    # The unchanged declaration supplies every possible call namespace.
    # Singular Self calls cannot lose a target on any surviving object.
    # Stage all keys before detaching anything, including across nested calls.
    retired = Tuple{LK,CK}[]
    for snapshot in lifecycle.removed, call in plan.call_plans
        id = snapshot.id
        owner = (call.application_id, id, _compiled_call_name(call), _compiled_call_mode(call))
        n = _owner_location_count(store, owner)
        iszero(n) && continue  # This call has no live target on the removed object.
        n == 1 || return false
        found = false
        for app in call.potential_callee_application_ids
            key = _execution_location_key(store, owner, app, id)
            location = get(store.locations, key, nothing)
            isnothing(location) && continue
            cohort = location.cohort
            family = _stored_cohort_key(store, cohort)
            get(store.cohorts, family, nothing) === cohort || return false
            push!(retired, (key, family))
            found = true
            break
        end
        found || return false
    end
    for (key, family) in retired
        delete!(store.locations, key)
        _adjust_location_count!(store.location_counts, _execution_key_owner(key), -1)
        delete!(store.cohorts, family)
    end
    return true
end

# A retired caller cannot materialize its calls again to release their targets.
# Detach its namespaces from the simulation without touching target payloads or streams.
function _retire_orphaned_call_cohorts!(store::ExecutionCohortStore{I}, bindings_by_target, removed) where {I}
    removed_ids = Set{I}()
    for snapshot in removed
        push!(removed_ids, snapshot.id::I)
    end
    function keep_entry(entry)
        owner = _execution_key_owner(first(entry))
        owner isa Tuple{Symbol,ObjectId,Symbol,Symbol} || return true
        application_id, caller_id = owner
        return !(caller_id in removed_ids) && haskey(bindings_by_target, (application_id, caller_id))
    end
    filter!(store.locations) do entry
        keep_entry(entry) && return true
        _adjust_location_count!(store.location_counts, _execution_key_owner(first(entry)), -1)
        return false
    end
    filter!(keep_entry, store.cohorts)
    return nothing
end

_execution_call_owner(binding) = (
    binding.application_id,
    binding.consumer_id,
    _compiled_call_name(binding),
    _compiled_call_mode(binding),
)
