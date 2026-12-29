# Compiled plans have a single owner and read-only fields. Store them by
# reference so a scenario and its bindings can share the same declarations
# without inlining large heterogeneous tuples in every compiled caller.
"""
Read-only scenario metadata for one model application. Runtime object
membership is stored separately in [`CompiledModelApplication`](@ref).
"""
mutable struct CompiledApplicationPlan{S,AT,TM,TS,CL,P,CP}
    const slot::Int
    const id::Symbol
    const spec::S
    const process::Symbol
    const name::Union{Nothing,Symbol}
    const applies_to::AT
    const target_matcher::TM
    const timestep::TS
    const clock::CL
    const ports::P
    const call_plans::CP
end

"""
Object-dependent runtime state for one compiled application.
"""
mutable struct CompiledModelApplication{P<:CompiledApplicationPlan,I<:ObjectId}
    const plan::P
    target_ids::Vector{I}
end

# Ordinary registries admit future identity types. Explicitly closed registries
# retain their finite identity family in the same mutable membership vectors.
_application_target_ids(::Type{I}, ids::Vector{I}) where {I<:ObjectId} = ids
_application_target_ids(::Type{I}, ids::AbstractVector{<:ObjectId}) where {I<:ObjectId} =
    I[object_id::I for object_id in ids]
_application_target_ids(model::CompositeModel, ids) =
    _application_target_ids(keytype(model.registry.objects), ids)

function _partial_model_application(application::CompiledModelApplication{P,I},
    target_ids::AbstractVector{<:ObjectId},
) where {P,I}
    return CompiledModelApplication(application.plan, _application_target_ids(I, target_ids))
end

@inline function Base.getproperty(
    application::CompiledModelApplication,
    name::Symbol,
)
    name === :plan && return getfield(application, :plan)
    name === :target_ids && return getfield(application, :target_ids)
    plan = getfield(application, :plan)
    name === :slot && return getfield(plan, :slot)
    name === :id && return getfield(plan, :id)
    name === :spec && return getfield(plan, :spec)
    name === :process && return getfield(plan, :process)
    name === :name && return getfield(plan, :name)
    name === :applies_to && return getfield(plan, :applies_to)
    name === :target_matcher && return getfield(plan, :target_matcher)
    name === :timestep && return getfield(plan, :timestep)
    name === :clock && return getfield(plan, :clock)
    return getproperty(plan, name)
end

Base.propertynames(application::CompiledModelApplication) =
    (:plan, :target_ids, propertynames(application.plan)...)

struct InputRouteTag{INPUT,SOURCE,FROM_STATUS}
    local_source_application_ids::Union{Nothing,Vector{Symbol}}
end

_input_route_input(::InputRouteTag{INPUT}) where {INPUT} = INPUT
_input_route_source(::InputRouteTag{INPUT,SOURCE}) where {INPUT,SOURCE} = Val(SOURCE)
_input_route_from_status(::InputRouteTag{INPUT,SOURCE,FROM_STATUS}) where {INPUT,SOURCE,FROM_STATUS} = FROM_STATUS

"""Read-only authored input declaration and reference-access recipe."""
mutable struct CompiledModelInputPlan{TAG,SEL,M,OA,PSA,W,RT<:Tuple}
    const route::TAG
    const slot::Int
    const application_slot::Int
    const application_id::Symbol
    const input::Symbol
    const selector::SEL
    const matcher::M
    const origin::Symbol
    const order_after_application_ids::OA
    const source_var::Symbol
    const process::Union{Nothing,Symbol}
    const application::Union{Nothing,Symbol}
    const potential_source_application_ids::PSA
    const breaks_same_step_cycle::Bool
    const window::W
    const reference_types::Type{RT}
end

@inline function Base.getproperty(plan::CompiledModelInputPlan, name::Symbol)
    name === :multiplicity && return multiplicity(getfield(plan, :selector))
    return getfield(plan, name)
end

_uses_planned_local_sources(selector, ids) = selector isa Many && length(ids) > 1

function _planned_local_source_ids(plan::CompiledModelInputPlan)
    _uses_planned_local_sources(plan.selector, plan.potential_source_application_ids) || return nothing
    return plan.route.local_source_application_ids::Vector{Symbol}
end

Base.propertynames(plan::CompiledModelInputPlan) =
    (fieldnames(typeof(plan))..., :multiplicity)

"""Fixed metadata schema whose scalar lookups stay inside its typed owner."""
mutable struct CompiledMetadataTable{T<:NamedTuple}
    const entries::T
end

@inline Base.getindex(table::CompiledMetadataTable, key::Union{Symbol,Int}) =
    _with_metadata_entry(identity, table, key)
@inline Base.get(table::CompiledMetadataTable, key::Symbol, default) =
    haskey(table, key) ? table[key] : default
@inline Base.haskey(::CompiledMetadataTable{T}, key::Symbol) where {T} =
    key in fieldnames(T)
@inline Base.keys(::CompiledMetadataTable{T}) where {T} = fieldnames(T)
@inline Base.length(::CompiledMetadataTable{T}) where {T} = fieldcount(T)
# Iterate through the owner; returning values(entries) would expose the complete
# tuple again at an unspecialized caller boundary.
Base.values(table::CompiledMetadataTable) = table
@inline function Base.iterate(table::CompiledMetadataTable, slot::Int=1)
    slot > length(table) && return nothing
    return (table[slot], slot + 1)
end

"""Prepared application input order and query sharing; no live object state."""
mutable struct CompiledApplicationInputRecipe{E,G,Q}
    const explicit::E
    const inferred::G
    const query_slots::Q
    const query_count::Int
end

function _input_query_key(plan::CompiledModelInputPlan)
    matcher = plan.matcher
    return (
        plan.multiplicity,
        matcher.scope, matcher.relation, matcher.scale, matcher.kind,
        matcher.species, matcher.id, matcher.defaults_to_context,
    )
end

function _compiled_application_input_recipe(plans)
    explicit = Tuple(plan for plan in plans if plan.origin != :inferred_same_object)
    inferred_names = Symbol[]
    inferred = Dict{Symbol,Vector{CompiledModelInputPlan}}()
    for plan in plans
        plan.origin == :inferred_same_object || continue
        if !haskey(inferred, plan.input)
            push!(inferred_names, plan.input)
            inferred[plan.input] = CompiledModelInputPlan[]
        end
        push!(inferred[plan.input], plan)
    end
    groups = Tuple(Tuple(inferred[name]) for name in inferred_names)
    keys = map(_input_query_key, explicit)
    counts = Dict{Any,Int}()
    for key in keys
        counts[key] = get(counts, key, 0) + 1
    end
    shared_slots = Dict{Any,Int}()
    query_slots = map(keys) do key
        counts[key] > 1 || return 0
        get!(shared_slots, key) do
            length(shared_slots) + 1
        end
    end
    return CompiledApplicationInputRecipe(explicit, groups, query_slots, length(shared_slots))
end

_compiled_application_input_recipes(plans_by_application) =
    CompiledMetadataTable(map(_compiled_application_input_recipe, plans_by_application))

"""Immutable authored hard-call declaration for one application."""
struct CompiledModelCallPlan{NAME,MODE,SEL,M,PCA}
    slot::Int
    application_slot::Int
    application_id::Symbol
    call::Symbol
    selector::SEL
    matcher::M
    origin::Symbol
    process::Union{Nothing,Symbol}
    application::Union{Nothing,Symbol}
    multiplicity::Symbol
    potential_callee_application_ids::PCA
end

function CompiledModelCallPlan(
    slot,
    application_slot,
    application_id,
    call::Symbol,
    mode::Symbol,
    selector,
    matcher,
    origin,
    process,
    application,
    multiplicity,
    potential_callee_application_ids,
)
    return CompiledModelCallPlan{
        call,
        mode,
        typeof(selector),
        typeof(matcher),
        typeof(potential_callee_application_ids),
    }(
        slot,
        application_slot,
        application_id,
        call,
        selector,
        matcher,
        origin,
        process,
        application,
        multiplicity,
        potential_callee_application_ids,
    )
end

_compiled_call_name(::CompiledModelCallPlan{NAME}) where {NAME} = NAME
@inline _compiled_call_mode(::CompiledModelCallPlan{NAME,MODE}) where {NAME,MODE} = MODE

"""Immutable value-free cross-object output route for one application."""
struct CompiledModelOutputDestinationPlan{GROUP,NAMES,SEL,M,C}
    slot::Int
    application_slot::Int
    application_id::Symbol
    group::Symbol
    selector::SEL
    matcher::M
    multiplicity::Symbol
    coverage::C
end

function CompiledModelOutputDestinationPlan(
    slot,
    application_slot,
    application_id,
    group::Symbol,
    selector,
    matcher,
    variable_names::Tuple{Vararg{Symbol}},
    multiplicity,
    coverage,
)
    return CompiledModelOutputDestinationPlan{
        group,
        variable_names,
        typeof(selector),
        typeof(matcher),
        typeof(coverage),
    }(
        slot,
        application_slot,
        application_id,
        group,
        selector,
        matcher,
        multiplicity,
        coverage,
    )
end

_output_destination_variable_names(::CompiledModelOutputDestinationPlan{GROUP,NAMES}) where {GROUP,NAMES} = NAMES

@inline function Base.getproperty(plan::CompiledModelOutputDestinationPlan, name::Symbol)
    name === :variable_names && return _output_destination_variable_names(plan)
    return getfield(plan, name)
end

Base.propertynames(plan::CompiledModelOutputDestinationPlan) =
    (fieldnames(typeof(plan))..., :variable_names)

"""Real effective declarations and membership before status references are constructed."""
struct ResolvedModelOutputDestination{P,D,I<:ObjectId}
    plan::P
    declarations::D
    execution_object_id::I
    destination_ids::Vector{I}
end

"""Compiled columnar references for one execution object and output group."""
mutable struct CompiledModelOutputDestinationBinding{P,C,I,ID<:ObjectId}
    const plan::P
    const execution_object_id::ID
    destination_ids::Vector{ID}
    columns::C
    destination_index::I
    membership_generation::UInt64
end

@inline function Base.getproperty(
    binding::CompiledModelOutputDestinationBinding,
    name::Symbol,
)
    name === :plan && return getfield(binding, :plan)
    name === :execution_object_id &&
        return getfield(binding, :execution_object_id)
    name === :destination_ids && return getfield(binding, :destination_ids)
    name === :columns && return getfield(binding, :columns)
    name === :destination_index &&
        return getfield(binding, :destination_index)
    name === :membership_generation &&
        return getfield(binding, :membership_generation)
    plan = getfield(binding, :plan)
    name === :slot && return getfield(plan, :slot)
    name === :application_slot && return getfield(plan, :application_slot)
    name === :application_id && return getfield(plan, :application_id)
    name === :group && return getfield(plan, :group)
    name === :selector && return getfield(plan, :selector)
    name === :matcher && return getfield(plan, :matcher)
    name === :multiplicity && return getfield(plan, :multiplicity)
    name === :coverage && return getfield(plan, :coverage)
    return getproperty(plan, name)
end

Base.propertynames(binding::CompiledModelOutputDestinationBinding) = (
    :plan,
    :execution_object_id,
    :destination_ids,
    :columns,
    :destination_index,
    :membership_generation,
    propertynames(binding.plan)...,
)

"""One declared owner of a status variable on a destination object."""
struct CompiledWriterOwner
    application_slot::Int
    application_id::Symbol
    execution_object_id::ObjectId
    group::Union{Nothing,Symbol}
    kind::Symbol
end

"""Zero-cost marker used when a scenario has no distributed outputs."""
struct NoCompiledDistributedOutputPlans end

"""Zero-cost marker used when a compiled scene has no distributed outputs."""
struct NoCompiledDistributedOutputs end

struct CompiledDistributedOutputPlans{P,I}
    plans::P
    by_application::I
end

struct CompiledDistributedOutputs{B,I,W,D}
    bindings::B
    by_execution_target::I
    writer_ownership::W
    destination_ids_by_application_variable::D
end

"""One immutable root-scheduler rule in stable topological order."""
struct CompiledApplicationScheduleEntry
    slot::Int
    application_slot::Int
    application_id::Symbol
    dt::Float64
    phase::Float64
    kind::Symbol
    period_steps::Union{Nothing,Int}
    phase_step::Union{Nothing,Int}
end

"""Immutable cadence definitions for root-scheduled applications."""
mutable struct CompiledApplicationSchedule{E,A,P,G}
    const entries::E
    const always_entry_indices::A
    const periodic_entry_indices::P
    const generic_entry_indices::G
end

# Membership lengths vary across object classes; they are runtime data rather
# than type parameters of the shared application-target cache.
struct _ApplicationTargetTemplate
    candidate_slots::Vector{Int}
    matched_slots::Vector{Int}
end

struct _ApplicationTargetTemplateKey{I<:ObjectId}
    scale::Union{Nothing,Symbol}
    kind::Union{Nothing,Symbol}
    species::Union{Nothing,Symbol}
    id::Union{Nothing,I}
    scope_roots::Union{Nothing,Vector{I}}

    # The registry always supplies I. There is no inferred constructor: both
    # identity-bearing fields can be nothing, which cannot determine I.
    function _ApplicationTargetTemplateKey{I}(
        scale::Union{Nothing,Symbol}, kind::Union{Nothing,Symbol},
        species::Union{Nothing,Symbol}, id::Union{Nothing,I},
        scope_roots::Union{Nothing,Vector{I}},
    ) where {I<:ObjectId}
        return new{I}(scale, kind, species, id, scope_roots)
    end
end

function Base.hash(key::_ApplicationTargetTemplateKey, seed::UInt)
    result = hash(key.scale, seed)
    result = hash(key.kind, result)
    result = hash(key.species, result)
    result = hash(key.id, result)
    roots = key.scope_roots
    result = hash(isnothing(roots) ? 0 : length(roots), result)
    if !isnothing(roots)
        for root in roots
            result = hash(root, result)
        end
    end
    return result
end

function Base.isequal(left::_ApplicationTargetTemplateKey, right::_ApplicationTargetTemplateKey)
    isequal(left.scale, right.scale) && isequal(left.kind, right.kind) &&
        isequal(left.species, right.species) && isequal(left.id, right.id) || return false
    a, b = left.scope_roots, right.scope_roots
    isnothing(a) && return isnothing(b)
    isnothing(b) && return false
    length(a) == length(b) || return false
    for index in eachindex(a)
        isequal(a[index], b[index]) || return false
    end
    return true
end
Base.:(==)(left::_ApplicationTargetTemplateKey, right::_ApplicationTargetTemplateKey) =
    isequal(left, right)

function _application_target_template_cache(::Type{I}) where {I<:ObjectId}
    return Dict{_ApplicationTargetTemplateKey{I},_ApplicationTargetTemplate}()
end

# A fixed key type also covers a registry with several concrete ID families.
# A missing label denotes the unqualified anchor; labeled values retain the
# same Symbol/ObjectId domain admitted by the selector index.
struct _SelectorScopeAnchorKey{I<:ObjectId}
    anchor::I
    label::Union{Nothing,Symbol}
    value::Union{Nothing,Symbol,I}
end

function _selector_scope_anchor_key(::Type{I}, anchor::I, label::Symbol, value) where {I<:ObjectId}
    value isa Union{Symbol,I} || return nothing
    return _SelectorScopeAnchorKey{I}(anchor, label, value)
end

"""Reverse candidate index for compiled selector matchers."""
struct SelectorCandidateIndex{W,S,K,SP,I,A,R,L,C}
    wildcard::W
    by_scale::S
    by_kind::K
    by_species::SP
    by_id::I
    by_scope_anchor::A
    scope_roots::R
    template_label_values::L
    application_target_templates::C
end

function _selector_candidate_index(model::CompositeModel, application_target_templates)
    I = keytype(model.registry.objects)
    return SelectorCandidateIndex(
        Int[],
        Dict{Symbol,Vector{Int}}(),
        Dict{Symbol,Vector{Int}}(),
        Dict{Symbol,Vector{Int}}(),
        Dict{I,Vector{Int}}(),
        Dict{
            _SelectorScopeAnchorKey{I},
            Vector{Int},
        }(),
        Set{I}(),
        Dict{Symbol,Set{Union{Symbol,I}}}(),
        application_target_templates,
    )
end

function _freeze_selector_candidate_index(index::SelectorCandidateIndex)
    freeze(groups::AbstractDict{K}) where {K} =
        Dict{K,Vector{Int}}(key => copy(values) for (key, values) in groups)
    return SelectorCandidateIndex(
        copy(index.wildcard),
        freeze(index.by_scale),
        freeze(index.by_kind),
        freeze(index.by_species),
        freeze(index.by_id),
        freeze(index.by_scope_anchor),
        Set(index.scope_roots),
        Dict(
            label => Set(values)
            for (label, values) in index.template_label_values
        ),
        _application_target_template_cache(keytype(index.by_id)),
    )
end

_selector_candidate_values(value) = value isa Union{Tuple,_SelectorIds} ? value : (value,)

function _selector_scope_anchor(
    model::CompositeModel,
    matcher::CompiledSelectorMatcher,
    context,
    default_scope,
)
    scope = if !isnothing(matcher.scope)
        matcher.scope
    elseif isnothing(matcher.relation)
        default_scope
    else
        nothing
    end
    scope isa CompiledNamedScope && return scope.root_id
    isnothing(context) && return nothing
    context_id = _object_id_from_context(context)
    scope isa Union{Self,Subtree} && return context_id
    scope isa Union{SelfPlant,Ancestor} && return _scope_anchor(model, scope, context_id)
    if isnothing(scope) && !isnothing(matcher.relation)
        relation = _compiled_relation_symbol(matcher.relation)
        relation in (:self, :children, :descendants) && return context_id
        relation in (:parent, :siblings) &&
            return _model_object(model, context_id).parent
    end
    return nothing
end

# Perform the insertion while the chosen dictionary retains its exact key type.
# Selector keys outside a closed registry's ID family remain empty matches.
function _index_selector_candidate_bucket!(index::SelectorCandidateIndex,
    groups::AbstractDict{K}, values, candidate_index::Int,
) where {K}
    for value in values
        value isa K || continue
        push!(get!(groups, value::K, Int[]), candidate_index)
        !isnothing(index.application_target_templates) &&
            groups === index.by_scope_anchor && push!(index.scope_roots,
                value isa _SelectorScopeAnchorKey ? value.anchor : value)
    end
    return index
end

function _index_selector_candidate_destination!(
    index::SelectorCandidateIndex,
    model::CompositeModel,
    matcher::CompiledSelectorMatcher,
    candidate_index::Int,
    context,
    default_scope,
)
    scope = isnothing(matcher.scope) ? default_scope : matcher.scope
    if scope isa Self && isnothing(matcher.relation)
        return index
    end
    # `Ancestor(scale=S)` combined with a source at `scale=S` selects the
    # nearest matching ancestor. Adding a descendant cannot change that source
    # for an existing consumer, so this binding only needs the structural
    # removal/reparenting refresh path.
    if isnothing(matcher.relation) &&
       scope isa Ancestor &&
       !isnothing(matcher.scale) &&
       matcher.scale == scope.scale
        return index
    end
    anchor = _selector_scope_anchor(
        model,
        matcher,
        context,
        default_scope,
    )
    if !isnothing(anchor)
        I = keytype(index.by_id)
        raw_anchor_id = ObjectId(anchor)
        # An out-of-family anchor cannot acquire an object in this registry.
        raw_anchor_id isa I || return index
        anchor_id = raw_anchor_id::I
        for (label, value) in (
            (:id, matcher.id),
            (:scale, matcher.scale),
            (:kind, matcher.kind),
            (:species, matcher.species),
        )
            isnothing(value) || return _index_selector_candidate_bucket!(
                index, index.by_scope_anchor,
                map(candidate -> _selector_scope_anchor_key(I, anchor_id, label, candidate),
                    _selector_candidate_values(value)),
                candidate_index,
            )
        end
        return _index_selector_candidate_bucket!(
            index, index.by_scope_anchor,
            (_SelectorScopeAnchorKey{I}(anchor_id, nothing, nothing),), candidate_index)
    end
    isnothing(matcher.id) || return _index_selector_candidate_bucket!(
        index, index.by_id, _selector_candidate_values(matcher.id), candidate_index)
    isnothing(matcher.scale) || return _index_selector_candidate_bucket!(
        index, index.by_scale, _selector_candidate_values(matcher.scale), candidate_index)
    isnothing(matcher.kind) || return _index_selector_candidate_bucket!(
        index, index.by_kind, _selector_candidate_values(matcher.kind), candidate_index)
    isnothing(matcher.species) || return _index_selector_candidate_bucket!(
        index, index.by_species, _selector_candidate_values(matcher.species), candidate_index)
    push!(index.wildcard, candidate_index)
    return index
end

function _index_selector_candidate!(
    index::SelectorCandidateIndex,
    model::CompositeModel,
    matcher::CompiledSelectorMatcher,
    candidate_index::Int,
    context,
    default_scope,
)
    tracks_application_targets =
        !isnothing(index.application_target_templates)
    if tracks_application_targets
        for label in (:scale, :kind, :species, :id)
            value = getproperty(matcher, label)
            isnothing(value) && continue
            I = keytype(index.by_id)
            labels = get!(index.template_label_values, label, Set{Union{Symbol,I}}())
            for candidate in _selector_candidate_values(value)
                candidate isa eltype(labels) || continue
                push!(labels, candidate)
            end
        end
    end
    return _index_selector_candidate_destination!(
        index, model, matcher, candidate_index, context, default_scope)
end

# Keep each dictionary/key pair concrete at its lookup rather than joining
# heterogeneous label buckets inside this growth-time query.
@inline function _union_selector_bucket!(candidates, groups, value)
    isnothing(value) || union!(candidates, get(groups, value, ()))
    return candidates
end

@inline function _union_selector_bucket!(candidates,
    groups::AbstractDict{_SelectorScopeAnchorKey{I}}, anchor::ObjectId,
) where {I}
    return _union_selector_bucket!(candidates, groups,
        _SelectorScopeAnchorKey{I}(anchor, nothing, nothing))
end

@inline function _union_selector_bucket!(candidates,
    groups::AbstractDict{_SelectorScopeAnchorKey{I}}, anchor, label, value,
) where {I}
    isnothing(value) || _union_selector_bucket!(candidates, groups,
        _SelectorScopeAnchorKey{I}(anchor, label, value))
    return candidates
end

function _union_selector_candidates!(
    candidates::Set{Int},
    index::SelectorCandidateIndex,
    model::CompositeModel,
    object_id::ObjectId,
)
    union!(candidates, index.wildcard)
    object = _model_object(model, object_id)
    id = _index_object_id(model.registry.objects, object_id)
    scale, kind, species = object.scale, object.kind, object.species
    _union_selector_bucket!(candidates, index.by_id, id)
    _union_selector_bucket!(candidates, index.by_scale, scale)
    _union_selector_bucket!(candidates, index.by_kind, kind)
    _union_selector_bucket!(candidates, index.by_species, species)
    # Ancestors cannot contribute without any scoped selector entries.
    isempty(index.by_scope_anchor) && return candidates
    for raw_anchor in _object_ancestor_ids(model.registry, id)
        anchor = _index_object_id(model.registry.objects, raw_anchor)
        _union_selector_bucket!(candidates, index.by_scope_anchor, anchor)
        _union_selector_bucket!(candidates, index.by_scope_anchor, anchor, :id, id)
        _union_selector_bucket!(candidates, index.by_scope_anchor, anchor, :scale, scale)
        _union_selector_bucket!(candidates, index.by_scope_anchor, anchor, :kind, kind)
        _union_selector_bucket!(candidates, index.by_scope_anchor, anchor, :species, species)
    end
    return candidates
end

function _application_target_candidate_index(model, application_plans)
    index = _selector_candidate_index(model,
        _application_target_template_cache(keytype(model.registry.objects)))
    for plan in application_plans
        _index_selector_candidate!(
            index,
            model,
            plan.target_matcher,
            plan.slot,
            nothing,
            nothing,
        )
    end
    return _freeze_selector_candidate_index(index)
end

function _exact_schedule_integer(value::Float64)
    isfinite(value) && isinteger(value) || return nothing
    return try
        Int(value)
    catch
        nothing
    end
end

function _compiled_application_schedule(
    applications_by_id,
    application_order,
    manual_application_ids,
)
    entries = CompiledApplicationScheduleEntry[]
    always_entry_indices = Int[]
    periodic_entry_indices = Int[]
    generic_entry_indices = Int[]
    for application_id in application_order
        application_id in manual_application_ids && continue
        application = applications_by_id[application_id]
        dt = float(application.clock.dt)
        phase = float(application.clock.phase)
        dt > 0.0 || error("Clock interval must be positive, got $(dt).")
        period_steps = _exact_schedule_integer(dt)
        phase_step = _exact_schedule_integer(phase)
        kind = if dt <= 1.0
            :always
        elseif !isnothing(period_steps) && !isnothing(phase_step)
            :periodic_integer
        else
            :generic
        end
        push!(
            entries,
            CompiledApplicationScheduleEntry(
                length(entries) + 1,
                application.slot,
                application.id,
                dt,
                phase,
                kind,
                kind === :periodic_integer ? period_steps : nothing,
                kind === :periodic_integer ? phase_step : nothing,
            ),
        )
        entry_indices = if kind === :always
            always_entry_indices
        elseif kind === :periodic_integer
            periodic_entry_indices
        else
            generic_entry_indices
        end
        push!(entry_indices, length(entries))
    end
    return CompiledApplicationSchedule(
        Tuple(entries),
        Tuple(always_entry_indices),
        Tuple(periodic_entry_indices),
        Tuple(generic_entry_indices),
    )
end

# Authoring records contain declarations, never current target identities,
# status values, resolved overrides, clocks, or simulation-owned storage.
struct AuthoredApplicationRecipe{S,M,H,P,CP}
    slot::Int
    id::Symbol
    spec::S
    process::Symbol
    name::Union{Nothing,Symbol}
    target_matcher::M
    environment_hint::H
    ports::P
    call_plans::CP
end

function _application_recipe_with_calls(recipe::AuthoredApplicationRecipe, call_plans::Tuple)
    return AuthoredApplicationRecipe(recipe.slot, recipe.id, recipe.spec,
        recipe.process, recipe.name, recipe.target_matcher, recipe.environment_hint,
        recipe.ports, call_plans)
end

# Logical declarations have no resolved object identity, clock, scientific
# default, live carrier or simulation owner. Keep one durable typed owner.
mutable struct AuthoredScenarioProgram{D,I,CP,G}
    const output_records::D
    const input_records::I
    const call_plans::CP
    const graph::G
end

mutable struct AuthoredScenarioGraph{CO,MA,AC,AO,F}
    const call_owners::CO
    const manual_application_ids::MA
    const application_children::AC
    const application_order::AO
    const failures::F
end

mutable struct ScenarioPreparation{M,S,A,F,P,SM}
    const owner::M
    const source_specs::S
    const authored::A
    const failure::F
    const program::P
    const status_manifest::SM
    resolved::Any
end

# Preserve the genuine owner, without copying its source snapshot or encoding
# declaration-hook result types in every runtime plan. Lifecycle refresh needs
# only the owner identity and its captured source declarations.
struct CompiledScenarioAuthoring{M,S}
    preparation::ScenarioPreparation{M,S}

    function CompiledScenarioAuthoring(preparation::ScenarioPreparation{M,S}) where {M,S}
        return new{M,S}(preparation)
    end
end

"""
Read-only application, dependency-declaration, and timeline metadata shared by
every lifecycle refresh of a compiled scenario.
"""
mutable struct CompiledScenarioPlan{SA,AP,AI,ATI,IP,IPI,IR,CP,CPI,DOP,CO,MA,AC,AO,OAP,AS,TL}
    const authoring::SA
    const applications::AP
    const applications_by_id::AI
    const application_target_candidates::ATI
    const input_plans::IP
    const input_plans_by_application::IPI
    const input_recipes_by_application::IR
    const call_plans::CP
    const call_plans_by_application::CPI
    const distributed_output_plans::DOP
    const call_owners::CO
    const manual_application_ids::MA
    const application_children::AC
    const application_order::AO
    const ordered_application_plans::OAP
    const application_schedule::AS
    const timeline::TL
end


# Compare the copied source cells without reading model parameters.
function _authored_specs_match(preparation::ScenarioPreparation, model::CompositeModel)
    source_specs = getfield(preparation, :source_specs)
    live_specs = getfield(model, :applications)
    length(source_specs) == length(live_specs) || return false
    for index in eachindex(source_specs)
        source_specs[index] === live_specs[index] || return false
    end
    return true
end

# Select an existing captured cause in the same order as scene resolution.
# This runs only while building a failed preparation, never in a kernel or the
# runtime validator, and does not re-evaluate a declaration or route.
function _first_authored_program_failure(program::AuthoredScenarioProgram)
    for records in program.output_records
        records isa ScenarioPreparationFailure && return records
        for record in records
            record isa ScenarioPreparationFailure && return record
        end
    end
    for record in program.input_records
        record isa ScenarioPreparationFailure && return record
    end
    for failure in values(program.graph.failures)
        failure isa ScenarioPreparationFailure && return failure
    end
    return nothing
end

function _prepare_authored_scenario(model::CompositeModel;
    raw_families=_prepared_raw_status_families(model))
    # Capture declarations before any hook can change applications. This local
    # snapshot is read-only after publication and shares the same source values.
    source_specs = collect(Any, model.applications)
    # Capture one declaration result per application. Invalid authoring does
    # not hide later valid applications from a read-only diagnostic report.
    counts = Dict{Symbol,Int}()
    prepared_specs = map(source_specs) do raw_spec
        phase = :model_specs
        try
            spec = as_model_spec(raw_spec)
            phase = :application_identifiers
            proc = process(spec)
            proc isa Symbol || throw(ArgumentError(
                "A model process identifier must be a Symbol, got `$(typeof(proc))`.",
            ))
            counts[proc] = get(counts, proc, 0) + 1
            (spec, proc)
        catch err
            err isa InterruptException && rethrow()
            ScenarioPreparationFailure(phase, nothing, err, catch_backtrace())
        end
    end
    authored = Any[]
    ids = Set{Symbol}()
    for (slot, prepared) in pairs(prepared_specs)
        if prepared isa ScenarioPreparationFailure
            push!(authored, prepared)
            continue
        end
        spec, proc = prepared
        phase = :application_identifiers
        application_id = nothing
        try
            name = application_name(spec)
            application_id = isnothing(name) ? proc : name
            selector = applies_to(spec)
            phase = :application_selector
            isnothing(selector) && error(
                "Model application for process `$(proc)` has no `ModelSpec(...; on=...)` selector.",
            )
            selector isa AbstractObjectMultiplicity || error(
                "`ModelSpec(...; on=...)` for process `$(proc)` must use an object selector such as `Many(scale=:Leaf)`.",
            )
            phase = :application_identifiers
            isnothing(name) && counts[proc] > 1 && error(
                "Composite model contains $(counts[proc]) unnamed applications for process `$(proc)`. " *
                "Give every repeated application a unique name with `ModelSpec(model; name=:application_name)`.",
            )
            application_id in ids && error("Duplicate compiled model application id `$(application_id)`.")
            push!(ids, application_id)
            phase = :application_selector
            matcher = _authored_selector_matcher(selector)
            phase = :environment_hint
            hint = environment_hint(model_(spec))
            phase = :output_ports
            ports = _prepare_authored_ports(spec, application_id)
            push!(authored, AuthoredApplicationRecipe(
                slot, application_id, spec, proc, name, matcher, hint,
                ports, (),
            ))
        catch err
            err isa InterruptException && rethrow()
            push!(authored, ScenarioPreparationFailure(phase, application_id, err, catch_backtrace()))
        end
    end
    # ModelSpec already owns normalized Call/Initializer declarations. Prepare
    # their logical routes after every application identifier is known, without
    # replaying dep or resolving any object/scope membership.
    declaration_applications = AuthoredApplicationRecipe[record for record in authored
        if record isa AuthoredApplicationRecipe]
    call_slot = 0
    for index in eachindex(authored)
        recipe = authored[index]
        recipe isa AuthoredApplicationRecipe || continue
        try
            call_plans = _prepare_authored_call_plans(recipe, declaration_applications, call_slot)
            authored[index] = _application_recipe_with_calls(recipe, call_plans)
            call_slot += length(call_plans)
        catch err
            err isa InterruptException && rethrow()
            authored[index] = ScenarioPreparationFailure(:call_declarations,
                recipe.id, err, catch_backtrace())
        end
    end
    return _finalize_authored_scenario(model, source_specs, authored, raw_families)
end

# Constructor and transactional edits share the same type/route preparation.
# Captured ports stay unchanged; new initial data can change from_status RT.
function _finalize_authored_scenario(model, source_specs, authored_records, raw_families)
    failure_index = findfirst(record -> record isa ScenarioPreparationFailure, authored_records)
    failure = isnothing(failure_index) ? nothing : authored_records[failure_index]
    recipes = _graph_record_vector(AuthoredApplicationRecipe,
        (record for record in authored_records if record isa AuthoredApplicationRecipe))
    program, input_plans = _prepare_authored_scenario_program(model, recipes)
    status_manifest = _capture_authored_metadata(:status_manifest, nothing) do
        _prepare_status_manifest(model, authored_records, program, input_plans,
            raw_families)
    end
    if isnothing(failure) && status_manifest isa ScenarioPreparationFailure
        # A missing field family may be downstream of a rejected logical route
        # or contract. Preserve that original cause rather than replacing it
        # with the secondary manifest diagnostic. Every saved record remains
        # available to the partial diagnostic compiler.
        failure = _first_authored_program_failure(program)
    end
    return ScenarioPreparation(model, source_specs, Tuple(authored_records), failure,
        program, status_manifest, nothing)
end

function _model_owned_scenario_preparation(model::CompositeModel, preparation::ScenarioPreparation)
    preparation.owner === model && return preparation
    # Internal reconstruction can share authored metadata, never the mutable
    # resolved target snapshot. This check is O(1) on lifecycle invalidation.
    owned = ScenarioPreparation(model, preparation.source_specs,
        preparation.authored, preparation.failure, preparation.program,
        preparation.status_manifest, nothing)
    model.scenario_plan_cache = owned
    return owned
end

function _publish_failed_scenario_preparation!(model::CompositeModel, preparation)
    previous = getfield(model, :scenario_plan_cache)
    model.scenario_plan_cache = preparation
    model.bindings_dirty = true
    # Reuse the generation already checked by fixed plans and application
    # barriers; ordinary execution gains no new lookup or scan.
    _record_runtime_owner_replacement!(model, previous, preparation)
    return preparation
end

function _scenario_preparation(model::CompositeModel; force::Bool=false)
    preparation = model.scenario_plan_cache
    if force || isnothing(preparation) ||
       !_authored_specs_match(preparation, model)
        candidate = _prepare_authored_scenario(model)
        if isnothing(candidate.failure) &&
           model.registry.objects.catalog isa ClosedObjectFamilyCatalog
            # A rejected logical route can remove alias metadata from an
            # otherwise valid candidate manifest. Preserve its captured cause
            # before comparing that secondary schema with the active registry.
            failure = _first_authored_program_failure(candidate.program)
            if !isnothing(failure)
                candidate = ScenarioPreparation(model, candidate.source_specs,
                    candidate.authored, failure, candidate.program,
                    candidate.status_manifest, nothing)
            end
        end
        if !isnothing(candidate.failure) || candidate.status_manifest isa ScenarioPreparationFailure
            # Keep captured authoring failures authoritative, as before. A later
            # run must not silently fall back to an older compiled preparation.
            return _publish_failed_scenario_preparation!(model, candidate)
        end
        registry = try
            _registry_with_prepared_status_manifest(model, candidate.status_manifest)
        catch error
            error isa ArgumentError || rethrow()
            failure = ScenarioPreparationFailure(:status_manifest, nothing, error, catch_backtrace())
            rejected = ScenarioPreparation(model, candidate.source_specs,
                candidate.authored, candidate.failure, candidate.program, failure, nothing)
            # Only the captured diagnostic becomes authoritative. The registry,
            # scientific headers and compiled caches remain exactly unchanged.
            return _publish_failed_scenario_preparation!(model, rejected)
        end
        # Validation and all potentially failing construction finished first.
        # These two assignments invoke no user code and preserve every header,
        # row, identity index and source reservation.
        model.registry = registry
        model.scenario_plan_cache = candidate
        preparation = candidate
    end
    return _model_owned_scenario_preparation(model, preparation)
end

@inline function _validate_authored_scenario(preparation::ScenarioPreparation)
    failure = getfield(preparation, :failure)
    if failure isa ScenarioPreparationFailure
        _throw_preparation_error(getfield(failure, :error))
    end
    manifest = getfield(preparation, :status_manifest)
    if manifest isa ScenarioPreparationFailure
        _throw_preparation_error(getfield(manifest, :error))
    end
    return nothing
end

function _authored_application_recipes(preparation::ScenarioPreparation)
    _validate_authored_scenario(preparation)
    return preparation.authored
end

# The snapshot owns its target lists. Runtime application membership can
# change during growth, so each binding compilation takes a private copy.
struct PreparedScenario{P,I<:ObjectId}
    plan::P
    target_ids::Vector{Vector{I}}
end

function _prepared_application_targets(model, applications; copy_targets=false)
    T = Vector{keytype(model.registry.objects)}
    return T[copy_targets ? copy(app.target_ids) : app.target_ids for app in applications]
end

Base.@nospecializeinfer function _scenario_applications(
    prepared::PreparedScenario, ::Type{I},
) where {I<:ObjectId}
    @nospecialize prepared
    return CompiledModelApplication{<:CompiledApplicationPlan,I}[
        CompiledModelApplication(plan, sizehint!(copy(ids), length(ids) + 1))
        for (plan, ids) in zip(prepared.plan.applications, prepared.target_ids)
    ]
end

function _plans_by_application(applications, plans)
    application_ids = Tuple(application.id for application in applications)
    grouped = Tuple(
        Tuple(plan for plan in plans if plan.application_id == application.id)
        for application in applications
    )
    return NamedTuple{application_ids}(grouped)
end

# Build each recipe from its own plans before freezing the two scenario indexes.
function _application_input_indexes(application_ids, input_plans)
    groups = Tuple[]
    recipes = CompiledApplicationInputRecipe[]
    for id in application_ids
        group = Tuple(plan for plan in input_plans if plan.application_id == id)
        push!(groups, group)
        push!(recipes, _compiled_application_input_recipe(group))
    end
    plans_by_application = NamedTuple{application_ids}(Tuple(groups))
    recipes_by_application = CompiledMetadataTable(NamedTuple{application_ids}(Tuple(recipes)))
    return plans_by_application, recipes_by_application
end

function _applications_by_id(applications)
    application_ids = Tuple(application.id for application in applications)
    return CompiledMetadataTable(NamedTuple{application_ids}(Tuple(applications)))
end

function _scenario_call_owners(applications, call_plans)
    owners = Dict{Symbol,Set{Symbol}}()
    for plan in call_plans
        _compiled_call_mode(plan) === :manual || continue
        for callee_id in plan.potential_callee_application_ids
            push!(get!(owners, callee_id, Set{Symbol}()), plan.application_id)
        end
    end
    application_ids = Tuple(application.id for application in applications)
    return NamedTuple{application_ids}(
        Tuple(
            Tuple(
                application.id for application in applications
                if application.id in get(owners, callee_id, Set{Symbol}())
            )
            for callee_id in application_ids
        ),
    )
end

function _initializer_call_application_ids(call_plans)
    ids = Set{Symbol}()
    for plan in call_plans
        _compiled_call_mode(plan) === :initializer || continue
        union!(ids, plan.potential_callee_application_ids)
    end
    return ids
end

function _potential_initializer_output_writers(
    applications,
    initializer_application,
    variable::Symbol,
    distributed_output_plans,
)
    writers = Symbol[]
    for application in applications
        application.id == initializer_application.id && continue
        local_writer =
            variable in _model_canonical_output_names(application) &&
            _selector_labels_may_overlap(
                initializer_application.applies_to,
                application.applies_to,
            )
        distributed_writer = _application_declares_distributed_output(
            application,
            variable,
            initializer_application.applies_to,
            distributed_output_plans,
        )
        (local_writer || distributed_writer) && push!(writers, application.id)
    end
    return writers
end

function _validate_initializer_call_plans!(
    model::CompositeModel,
    applications,
    input_plans,
    call_plans,
    distributed_output_plans,
)
    initializer_plans = [
        plan for plan in call_plans
        if _compiled_call_mode(plan) === :initializer
    ]
    isempty(initializer_plans) && return nothing

    applications_by_id = _applications_by_id(applications)
    manual_application_ids = Set{Symbol}()
    for plan in call_plans
        _compiled_call_mode(plan) === :manual || continue
        union!(manual_application_ids, plan.potential_callee_application_ids)
    end
    initializer_owner = Dict{Symbol,Tuple{Symbol,Symbol}}()

    for plan in initializer_plans
        isnothing(plan.application) && error(
            "Initializer `$(plan.call)` on application `$(plan.application_id)` " *
            "must name one scheduled target with `application=...`.",
        )
        plan.selector isa One || error(
            "Initializer `$(plan.call)` on application `$(plan.application_id)` " *
            "must use `Initializer(One(...))`.",
        )
        length(plan.potential_callee_application_ids) == 1 || error(
            "Initializer `$(plan.call)` on application `$(plan.application_id)` " *
            "must resolve exactly one scheduled application, got " *
            "`$(plan.potential_callee_application_ids)`.",
        )
        callee_id = only(plan.potential_callee_application_ids)
        callee = applications_by_id[callee_id]
        callee.applies_to isa Many || error(
            "Initializer `$(plan.call)` targets application `$(callee_id)`, whose " *
            "`on=...` selector must be `Many(...)` so newly registered objects can " *
            "join its normal schedule.",
        )
        callee_id in manual_application_ids && error(
            "Application `$(callee_id)` cannot be both a manual-call-only target and " *
            "an initializer target. Remove the ordinary `Call` binding and keep one " *
            "`Initializer` binding.",
        )
        plan.application_id in manual_application_ids && error(
            "Initializer caller `$(plan.application_id)` is itself manual-call-only. " *
            "Nested manual/initializer execution is not supported; keep the creator " *
            "application root-scheduled.",
        )
        any(candidate -> candidate.application_id == callee_id, call_plans) && error(
            "Initializer target application `$(callee_id)` declares hard calls. " *
            "Nested calls from targeted newborn initialization are not supported.",
        )
        isempty(outputs_to(callee.spec)) || error(
            "Initializer target application `$(callee_id)` declares `outputs_to`. " *
            "Targeted newborn initialization supports canonical local outputs only.",
        )
        stream_only = Symbol[
            variable for variable in _model_output_names(callee)
            if _publish_mode_for_output(callee.spec, Symbol(variable)) === :stream_only
        ]
        isempty(stream_only) || error(
            "Initializer target application `$(callee_id)` has stream-only output(s) " *
            "`$(Tuple(stream_only))`. Initializer outputs must be canonical so the " *
            "new object enters the normal scheduled state.",
        )
        for variable in _model_canonical_output_names(callee)
            other_writers = _potential_initializer_output_writers(
                applications,
                callee,
                variable,
                distributed_output_plans,
            )
            isempty(other_writers) || error(
                "Initializer target application `$(callee_id)` must be the sole " *
                "canonical writer of output `$(variable)` on its possible newborn " *
                "targets. Potential overlapping writer application(s): " *
                "`$(Tuple(other_writers))`. Remove the overlapping local or " *
                "distributed writer instead of relying on `Updates` ordering after " *
                "targeted initialization.",
            )
        end
        backend = _environment_backend_from_config(
            model,
            environment_config(callee.spec),
        )
        (isnothing(backend) || backend isa GlobalConstant) || error(
            "Initializer target application `$(callee_id)` uses a non-global " *
            "environment backend `$(typeof(backend))`. Targeted newborn " *
            "initialization currently supports only the global environment.",
        )
        for input_plan in input_plans
            input_plan.application_id == callee_id || continue
            policy = _model_selector_policy(
                input_plan.selector,
                applications_by_id,
                input_plan.potential_source_application_ids,
                input_plan.source_var,
            )
            carrier_hint = _carrier_hint(
                input_plan.selector,
                policy,
                input_plan.window,
            )
            carrier_hint === :temporal_stream &&
                !(policy isa PreviousTimeStep) && error(
                "Initializer target application `$(callee_id)` input " *
                "`$(input_plan.input)` requires temporal policy `$(typeof(policy))`. " *
                "Only `PreviousTimeStep` is defined for a newborn target; use a " *
                "non-temporal input or `PreviousTimeStep(:$(input_plan.input))`.",
            )
        end
        for consumer_plan in input_plans
            consumer_plan.application_id == callee_id && continue
            callee_id in consumer_plan.potential_source_application_ids ||
                continue
            policy = _model_selector_policy(
                consumer_plan.selector,
                applications_by_id,
                consumer_plan.potential_source_application_ids,
                consumer_plan.source_var,
            )
            carrier_hint = _carrier_hint(
                consumer_plan.selector,
                policy,
                consumer_plan.window,
            )
            carrier_hint === :temporal_stream || continue
            error(
                "Initializer target application `$(callee_id)` may provide newborn " *
                "output `$(consumer_plan.source_var)` to temporal input " *
                "`$(consumer_plan.input)` on downstream application " *
                "`$(consumer_plan.application_id)`. Targeted initialization does " *
                "not publish a mid-step temporal sample, so downstream temporal " *
                "policies (including `PreviousTimeStep`) are unsupported. Use a " *
                "direct non-temporal input, or publish the value from a distinct " *
                "scheduled application so temporal consumers can use its history " *
                "on a later timestep.",
            )
        end
        if haskey(initializer_owner, callee_id)
            previous = initializer_owner[callee_id]
            error(
                "Scheduled application `$(callee_id)` has several initializer " *
                "bindings: `$(previous[2])` on `$(previous[1])` and " *
                "`$(plan.call)` on `$(plan.application_id)`. Declare one owner so " *
                "each newborn target can be initialized exactly once.",
            )
        end
        initializer_owner[callee_id] = (plan.application_id, plan.call)
    end
    return nothing
end

function _scenario_root_call_owners(
    call_owners,
    application_id::Symbol,
    path=(),
)
    application_id in path && error(
        "Composite model hard-call ownership cycle detected among applications ",
        "`$((path..., application_id))`.",
    )
    direct_owners = get(call_owners, application_id, ())
    isempty(direct_owners) && return (application_id,)
    roots = Symbol[]
    for owner_id in direct_owners
        append!(
            roots,
            _scenario_root_call_owners(
                call_owners,
                owner_id,
                (path..., application_id),
            ),
        )
    end
    unique!(roots)
    return Tuple(roots)
end

function _validate_scenario_call_ownership!(
    call_owners,
    manual_application_ids,
)
    for application_id in manual_application_ids
        _scenario_root_call_owners(call_owners, application_id)
    end
    return nothing
end

function _scenario_input_order_edges!(children, input_plans, call_owners)
    for plan in input_plans
        plan.breaks_same_step_cycle && continue
        ordering_sources = (
            plan.potential_source_application_ids...,
            plan.order_after_application_ids...,
        )
        for source_id in unique(ordering_sources)
            direct_owners = get(call_owners, source_id, ())
            if isempty(direct_owners)
                _add_model_application_edge!(
                    children,
                    source_id,
                    plan.application_id,
                )
            else
                for owner_id in _scenario_root_call_owners(
                    call_owners,
                    source_id,
                )
                    _add_model_application_edge!(
                        children,
                        owner_id,
                        plan.application_id,
                    )
                end
            end
        end
    end
    return children
end

function _scenario_initializer_order_edges!(
    children,
    input_plans,
    call_plans,
    call_owners,
)
    initializer_owners = Dict{Symbol,Symbol}(
        only(plan.potential_callee_application_ids) => plan.application_id
        for plan in call_plans
        if _compiled_call_mode(plan) === :initializer
    )
    for initializer in call_plans
        _compiled_call_mode(initializer) === :initializer || continue
        callee_id = only(initializer.potential_callee_application_ids)
        caller_id = initializer.application_id
        # Existing targets run in their normal application slot before the
        # creator. The creator then initializes only its newborn target.
        _add_model_application_edge!(children, callee_id, caller_id)
        # A same-step consumer of the initialized application's output must
        # also wait for object creation and targeted initialization.
        for input_plan in input_plans
            input_plan.breaks_same_step_cycle && continue
            ordering_sources = (
                input_plan.potential_source_application_ids...,
                input_plan.order_after_application_ids...,
            )
            callee_id in ordering_sources || continue
            execution_owners = if haskey(
                initializer_owners,
                input_plan.application_id,
            )
                (initializer_owners[input_plan.application_id],)
            else
                _scenario_root_call_owners(
                    call_owners,
                    input_plan.application_id,
                )
            end
            for owner_id in execution_owners
                owner_id == caller_id && continue
                _add_model_application_edge!(
                    children,
                    caller_id,
                    owner_id,
                )
            end
        end
    end
    return children
end

function _scenario_update_order_edges!(
    children,
    applications,
    manual_application_ids,
    ::NoCompiledDistributedOutputPlans,
)
    for (application_index, application) in pairs(applications)
        application.id in manual_application_ids && continue
        for update in updates(application.spec)
            after_labels = _update_after(update)
            isempty(after_labels) && continue
            for variable in _update_variables(update)
                for previous_application in applications[1:(application_index - 1)]
                    previous_application.id in manual_application_ids &&
                        continue
                    variable in _model_canonical_output_names(
                        previous_application,
                    ) || continue
                    _selector_labels_may_overlap(
                        applies_to(previous_application.spec),
                        applies_to(application.spec),
                    ) || continue
                    any(
                        label -> _update_matches_application(
                            label,
                            previous_application,
                        ),
                        after_labels,
                    ) || continue
                    _add_model_application_edge!(
                        children,
                        previous_application.id,
                        application.id,
                    )
                end
            end
        end
    end
    return children
end

function _application_output_selectors(
    application,
    variable::Symbol,
    plans::CompiledDistributedOutputPlans,
)
    selectors = Any[]
    variable in _model_canonical_output_names(application) &&
        push!(selectors, applies_to(application.spec))
    for plan in _application_plans(plans.by_application, application.id)
        variable in plan.variable_names || continue
        push!(selectors, plan.selector)
    end
    return selectors
end

function _scenario_update_order_edges!(
    children,
    applications,
    manual_application_ids,
    plans::CompiledDistributedOutputPlans,
)
    for (application_index, application) in pairs(applications)
        application.id in manual_application_ids && continue
        for update in updates(application.spec)
            after_labels = _update_after(update)
            isempty(after_labels) && continue
            for variable in _update_variables(update)
                current_selectors = _application_output_selectors(
                    application,
                    variable,
                    plans,
                )
                isempty(current_selectors) && continue
                for previous_application in applications[1:(application_index - 1)]
                    previous_application.id in manual_application_ids && continue
                    any(
                        label -> _update_matches_application(
                            label,
                            previous_application,
                        ),
                        after_labels,
                    ) || continue
                    previous_selectors = _application_output_selectors(
                        previous_application,
                        variable,
                        plans,
                    )
                    any(
                        pair -> _selector_labels_may_overlap(pair[1], pair[2]),
                        Iterators.product(previous_selectors, current_selectors),
                    ) || continue
                    _add_model_application_edge!(
                        children,
                        previous_application.id,
                        application.id,
                    )
                end
            end
        end
    end
    return children
end

function _freeze_scenario_application_children(applications, children)
    application_ids = Tuple(application.id for application in applications)
    return NamedTuple{application_ids}(
        Tuple(
            Tuple(
                application.id for application in applications
                if application.id in get(
                    children,
                    parent_id,
                    Set{Symbol}(),
                )
            )
            for parent_id in application_ids
        ),
    )
end

_graph_record_vector(::Type{T}, records) where {T} =
    records isa Vector{T} ? records : collect(T, records)

function _prepare_authored_scenario_graph(application_records, input_records, call_records,
    distributed_output_plans)
    # Graph traversal needs scalar records, not a copied heterogeneous tuple
    # every time a generator or callback crosses an unspecialized boundary.
    applications = _graph_record_vector(AuthoredApplicationRecipe, application_records)
    input_plans = _graph_record_vector(CompiledModelInputPlan, input_records)
    call_plans = _graph_record_vector(CompiledModelCallPlan, call_records)
    call_owners = _scenario_call_owners(applications, call_plans)
    manual_application_ids = Tuple(application.id for application in applications
        if !isempty(call_owners[application.id]))
    ownership_failure = _capture_authored_metadata(:call_ownership, nothing) do
        _validate_scenario_call_ownership!(call_owners, manual_application_ids)
    end
    children = Dict{Symbol,Set{Symbol}}()
    dependency_failure = _capture_authored_metadata(:dependency_inputs, nothing) do
        _scenario_input_order_edges!(children, input_plans, call_owners)
        _scenario_initializer_order_edges!(children, input_plans, call_plans, call_owners)
        nothing
    end
    update_failure = _capture_authored_metadata(:update_order, nothing) do
        _scenario_update_order_edges!(children, applications, manual_application_ids,
            distributed_output_plans)
        nothing
    end
    frozen_children = _freeze_scenario_application_children(applications, children)
    order_result = _capture_authored_metadata(:schedule, nothing) do
        Tuple(_stable_topological_application_order(applications, frozen_children))
    end
    order = order_result isa ScenarioPreparationFailure ? () : order_result
    failures = (call_ownership=ownership_failure, dependency_inputs=dependency_failure,
        update_order=update_failure,
        schedule=order_result isa ScenarioPreparationFailure ? order_result : nothing)
    return AuthoredScenarioGraph(call_owners, manual_application_ids,
        frozen_children, order, failures)
end

function _prepare_authored_scenario_program(model, recipes)
    applications = _graph_record_vector(AuthoredApplicationRecipe, recipes)
    output_records = _prepare_authored_output_records(applications)
    destinations = _authored_distributed_output_plans(applications, output_records)
    # The graph and status manifest consume the successful plans in authoring order.
    # The program retains the complete ordered records, including captured failures.
    input_plans = CompiledModelInputPlan[]
    input_records = _prepare_authored_input_records!(input_plans, model, applications,
        destinations)
    calls = Tuple(plan for application in applications for plan in application.call_plans)
    graph = _prepare_authored_scenario_graph(applications, input_plans, calls, destinations)
    return AuthoredScenarioProgram(output_records, input_records, calls, graph), input_plans
end

function _authored_input_graph_matches(records::Tuple, plans)
    length(records) == length(plans) || return false
    return all(zip(records, plans)) do (authored, resolved)
        authored isa CompiledModelInputPlan &&
            authored.application_id === resolved.application_id &&
            authored.input === resolved.input && authored.selector === resolved.selector &&
            authored.origin === resolved.origin &&
            authored.reference_types === resolved.reference_types &&
            authored.potential_source_application_ids === resolved.potential_source_application_ids &&
            authored.order_after_application_ids === resolved.order_after_application_ids
    end
end

function _authored_call_graph_matches(records::Tuple, plans)
    length(records) == length(plans) || return false
    return all(zip(records, plans)) do (authored, resolved)
        authored.application_id === resolved.application_id &&
            authored.call === resolved.call && authored.selector === resolved.selector &&
            _compiled_call_mode(authored) === _compiled_call_mode(resolved) &&
            authored.potential_callee_application_ids === resolved.potential_callee_application_ids
    end
end

function _resolved_scenario_graph(preparation::ScenarioPreparation, applications,
    input_plans, call_plans, distributed_output_plans)
    program = preparation.program
    if _authored_program_matches(program, applications, distributed_output_plans) &&
       _authored_input_graph_matches(program.input_records, input_plans) &&
       _authored_call_graph_matches(program.call_plans, call_plans)
        return program.graph
    end
    # Diagnostics can deliberately omit applications or replace one failed
    # phase by empty metadata. Reuse the exact constructor graph factory for
    # that projected declaration set, with no author callback or fake object.
    return _prepare_authored_scenario_graph(
        _project_authored_applications(preparation, applications),
        input_plans, call_plans, distributed_output_plans)
end

function _compiled_scenario_plan(
    model::CompositeModel,
    preparation::ScenarioPreparation,
    applications,
    input_plans,
    call_plans,
    distributed_output_plans,
    timeline,
)
    application_plans = Tuple(application.plan for application in applications)
    application_ids = Tuple(plan.id for plan in application_plans)
    _validate_initializer_call_plans!(
        model,
        applications,
        input_plans,
        call_plans,
        distributed_output_plans,
    )
    graph = _resolved_scenario_graph(preparation, applications,
        input_plans, call_plans, distributed_output_plans)
    _authored_metadata_value(graph.failures.call_ownership)
    _authored_metadata_value(graph.failures.dependency_inputs)
    _authored_metadata_value(graph.failures.update_order)
    _authored_metadata_value(graph.failures.schedule)
    call_owners = graph.call_owners
    manual_application_ids = graph.manual_application_ids
    application_children = graph.application_children
    application_order = graph.application_order
    application_plans_by_id = CompiledMetadataTable(NamedTuple{application_ids}(application_plans))
    application_schedule = _compiled_application_schedule(
        application_plans_by_id,
        application_order,
        manual_application_ids,
    )
    input_plans_by_application, input_recipes_by_application =
        _application_input_indexes(application_ids, input_plans)
    return CompiledScenarioPlan(
        CompiledScenarioAuthoring(preparation),
        application_plans,
        application_plans_by_id,
        _application_target_candidate_index(model, application_plans),
        Tuple(input_plans),
        input_plans_by_application,
        input_recipes_by_application,
        Tuple(call_plans),
        CompiledMetadataTable(_plans_by_application(applications, call_plans)),
        distributed_output_plans,
        call_owners,
        manual_application_ids,
        application_children,
        Tuple(application_order),
        Tuple(
            application_plans_by_id[application_id]
            for application_id in application_order
        ),
        application_schedule,
        timeline,
    )
end

struct CompiledModelInputBinding{PL<:CompiledModelInputPlan,P,C,I<:ObjectId,SI<:AbstractVector{<:ObjectId}}
    plan::PL
    consumer_id::I
    source_ids::SI
    source_application_ids::Vector{Symbol}
    policy::P
    carrier_hint::Symbol
    carrier::C
end

@inline function Base.getproperty(
    binding::CompiledModelInputBinding,
    name::Symbol,
)
    name === :plan && return getfield(binding, :plan)
    name === :consumer_id && return getfield(binding, :consumer_id)
    name === :source_ids && return getfield(binding, :source_ids)
    name === :source_application_ids &&
        return getfield(binding, :source_application_ids)
    name === :policy && return getfield(binding, :policy)
    name === :carrier_hint && return getfield(binding, :carrier_hint)
    name === :carrier && return getfield(binding, :carrier)
    plan = getfield(binding, :plan)
    name === :slot && return getfield(plan, :slot)
    name === :application_slot && return getfield(plan, :application_slot)
    name === :application_id && return getfield(plan, :application_id)
    name === :input && return getfield(plan, :input)
    name === :selector && return getfield(plan, :selector)
    name === :matcher && return getfield(plan, :matcher)
    name === :origin && return getfield(plan, :origin)
    name === :order_after_application_ids &&
        return getfield(plan, :order_after_application_ids)
    name === :source_var && return getfield(plan, :source_var)
    name === :process && return getfield(plan, :process)
    name === :application && return getfield(plan, :application)
    name === :multiplicity && return multiplicity(getfield(plan, :selector))
    name === :potential_source_application_ids &&
        return getfield(plan, :potential_source_application_ids)
    name === :breaks_same_step_cycle &&
        return getfield(plan, :breaks_same_step_cycle)
    name === :window && return getfield(plan, :window)
    return getproperty(plan, name)
end

Base.propertynames(binding::CompiledModelInputBinding) = (
    :plan,
    :consumer_id,
    :source_ids,
    :source_application_ids,
    :policy,
    :carrier_hint,
    :carrier,
    propertynames(binding.plan)...,
)

# The existing storage element type owns any finite binding family. Tracing
# storage may retain the ordinary open element type during host preparation.
function _model_input_binding_family_types(B)
    B === Union{} && return ()
    families = Tuple(Base.uniontypes(B))
    all(T -> isconcretetype(T) && T <: CompiledModelInputBinding, families) ||
        throw(ArgumentError("Input binding storage requires concrete canonical binding types."))
    return families
end

_model_input_binding_storage(::Nothing) = CompiledModelInputBinding[]
function _model_input_binding_storage(prototype::AbstractVector)
    isempty(prototype) || throw(ArgumentError("Input binding storage must be an empty prototype."))
    B = eltype(prototype)
    B === CompiledModelInputBinding || _model_input_binding_family_types(B)
    return similar(prototype, 0)
end

@inline function _with_model_input_binding(f::F, ::AbstractVector{B}, binding,
    args::Vararg{Any,N},
) where {F,B,N}
    B === CompiledModelInputBinding && return f(binding, args...)
    return _apply_input_binding_family(f, Val(B), binding, args)
end

# Fixed schemas can carry either one concrete type or several possible
# types for the same plan slot. Establish membership before calling a worker.
@inline function _apply_input_binding_family(f::F, family::Val{B}, binding, args::Tuple) where {F,B}
    binding isa B || throw(ArgumentError("The input binding is outside its prepared storage family."))
    isconcretetype(B) && return f(binding::B, args...)
    return _with_input_binding_union(f, family, binding::B, args)
end

@generated function _with_input_binding_union(f::F, ::Val{B}, binding, args::Tuple) where {F,B}
    families = _model_input_binding_family_types(B)
    branches = [:(binding isa $T && return f(binding::$T, args...)) for T in families]
    return quote
        $(branches...)
        throw(ArgumentError("The input binding is outside its prepared storage family."))
    end
end

# A closed program admits each slot's witnessed binding types. Training may
# supply a future consumer's types even if it has no target at the initial step.
struct PreparedInputBindings{B,F<:Tuple} <: AbstractVector{B}
    entries::Vector{B}
    family_by_slot::Vector{Int}
    families::F
end

const _INPUT_BINDING_FAMILY_WIDTH = 16

function _prepared_input_bindings(slot_count::Int, observed)
    types = Type[Union{} for _ in 1:slot_count]
    for (slot, B) in observed
        B isa Type && isconcretetype(B) && B <: CompiledModelInputBinding ||
            throw(ArgumentError("A plan slot requires concrete input binding types."))
        types[slot] = Union{types[slot], B}
    end
    family_by_slot = zeros(Int, slot_count)
    family_ids = Dict{Type,Int}()
    families = Any[]
    for (slot, B) in pairs(types)
        B === Union{} && continue
        family_by_slot[slot] = get!(family_ids, B) do
            push!(families, Val(B))
            length(families)
        end
    end
    # Chunk the unique families so a callback need not inline a linear chain
    # over hundreds of them. Slots with the same types share one admission.
    chunks = Tuple(Tuple(chunk) for chunk in Iterators.partition(families, _INPUT_BINDING_FAMILY_WIDTH))
    B = isempty(family_ids) ? Union{} :
        length(family_ids) == 1 ? only(keys(family_ids)) : CompiledModelInputBinding
    return PreparedInputBindings(B[], family_by_slot, chunks)
end

# Carry the open binding value across admission by a single known call shape.
struct _UnadmittedInputBinding
    binding::CompiledModelInputBinding
end

@inline function _visit_input_family(family::Val, f::F, raw::_UnadmittedInputBinding, args::Tuple) where {F}
    return _apply_input_binding_family(f, family, getfield(raw, :binding), args)
end

@noinline function _visit_input_family_chunk(chunk::Tuple, index::Int,
    f::F, raw::_UnadmittedInputBinding, args::Tuple,
) where {F}
    return _with_metadata_entry(_visit_input_family, chunk, index, f, raw, args)
end

@inline function _with_model_input_binding(f::F, values::PreparedInputBindings{B},
    binding, args::Vararg{Any,N},
) where {F,B,N}
    b = binding::CompiledModelInputBinding
    family = values.family_by_slot[b.slot]
    iszero(family) && throw(ArgumentError("No input binding family was prepared for this slot."))
    # Every occupied slot uses B when the storage has a single family.
    B !== CompiledModelInputBinding && return _apply_input_binding_family(f, Val(B), b, args)
    chunk, index = divrem(family - 1, _INPUT_BINDING_FAMILY_WIDTH)
    return _with_metadata_entry(_visit_input_family_chunk, values.families,
        chunk + 1, index + 1, f, _UnadmittedInputBinding(b), args)
end

Base.IndexStyle(::Type{<:PreparedInputBindings}) = IndexLinear()
Base.size(values::PreparedInputBindings) = size(values.entries)
Base.getindex(values::PreparedInputBindings, i::Int) = values.entries[i]
Base.@nospecializeinfer function Base.setindex!(values::PreparedInputBindings{B}, @nospecialize(binding::CompiledModelInputBinding), i::Int) where {B}
    _with_model_input_binding(Returns(nothing), values, binding)
    values.entries[i] = binding::B
    return values
end
Base.@nospecializeinfer function Base.push!(values::PreparedInputBindings{B}, @nospecialize(binding::CompiledModelInputBinding)) where {B}
    _with_model_input_binding(Returns(nothing), values, binding)
    push!(values.entries, binding::B)
    return values
end
function Base.append!(values::PreparedInputBindings, other::PreparedInputBindings)
    if !(values.family_by_slot === other.family_by_slot && values.families === other.families)
        for binding in other
            _with_model_input_binding(identity, values, binding)
        end
    end
    append!(values.entries, other.entries)
    return values
end
function Base.similar(values::PreparedInputBindings{B}, ::Type{B}, dims::Dims{1}) where {B}
    return PreparedInputBindings(similar(values.entries, dims), values.family_by_slot, values.families)
end
Base.resize!(values::PreparedInputBindings, n::Integer) = (resize!(values.entries, n); values)
Base.empty!(values::PreparedInputBindings) = (empty!(values.entries); values)
function Base.sizehint!(values::PreparedInputBindings, n::Integer; kwargs...)
    sizehint!(values.entries, n; kwargs...)
    return values
end
Base.deleteat!(values::PreparedInputBindings, indices) = (deleteat!(values.entries, indices); values)

struct CompiledTemporalInput{B,S,I,R}
    binding::B
    source_applications::S
    initial::I
    reference::R
end

# One reference-backed owner keeps the immutable Status headers shared by
# compiled bindings and every execution owner. Numerical state remains in the
# existing reference carriers; only those carriers' values may change in place.
mutable struct CompiledModelStatusView{S,C,T,P,BI}
    # One logical application/object execution identity, shared by all context
    # leases and by rebuilt views of the same live scientific state.
    const execution_stamp::Base.RefValue{UInt64}
    # Scalar evidence belongs to this immutable projection, not to a later
    # canonical header. Keep it before the parameterized component fields.
    const canonical_identity::Base.RefValue{Nothing}
    const reference_epoch::UInt
    const status::S
    const canonical_status::C
    const temporal_inputs::T
    const private_outputs::P
    const bound_inputs::BI

    function CompiledModelStatusView{S,C,T,P,BI}(execution_stamp, status,
        canonical_status, temporal_inputs, private_outputs, bound_inputs,
    ) where {S,C,T,P,BI}
        return new{S,C,T,P,BI}(execution_stamp, _status_identity(canonical_status),
            _status_reference_epoch(status), status, canonical_status,
            temporal_inputs, private_outputs, bound_inputs)
    end
end
CompiledModelStatusView(execution_stamp, status::S, canonical_status::C,
    temporal_inputs::T, private_outputs::P, bound_inputs::BI,
) where {S,C,T,P,BI} = CompiledModelStatusView{S,C,T,P,BI}(execution_stamp,
    status, canonical_status, temporal_inputs, private_outputs, bound_inputs)

# Per-application view families are metadata only. A host-owned tracing schema
# may extend this narrow callback operation; no unknown schema falls back open.
@inline function _with_model_status_view(f::F, ::Nothing, application_id::Symbol,
    view, args::Vararg{Any,N},
) where {F,N}
    return f(view, args...)
end

function _model_status_view_family_types(V)
    V === Union{} && return ()
    families = Tuple(Base.uniontypes(V))
    all(T -> isconcretetype(T) && T <: CompiledModelStatusView, families) ||
        throw(ArgumentError("Status view families require concrete canonical view types."))
    return families
end

# Select the application before admitting its views. Dictionary values reach
# the callback only after crossing the concrete family checks in this branch.
function _model_status_view_dispatch(admission, T)
    branches = Expr[]
    for (index, application) in enumerate(fieldnames(T))
        Prototype = fieldtype(T, index)
        Prototype <: AbstractVector || throw(ArgumentError(
            "Status view family prototypes require vector storage."))
        families = _model_status_view_family_types(eltype(Prototype))
        admitted = admission(families)
        push!(branches, quote
            if application_id === $(QuoteNode(application))
                prototype = getfield(getfield(schema, :entries), $index)
                isempty(prototype) || throw(ArgumentError("Status view family prototypes must be empty."))
                $(admitted...)
                throw(ArgumentError("The status view is outside its prepared application family."))
            end
        end)
    end
    return quote
        $(branches...)
        throw(KeyError(application_id))
    end
end

@generated function _with_model_status_view(f::F, schema::CompiledMetadataTable{T},
    application_id::Symbol, view, args::Vararg{Any,N},
) where {F,T,N}
    return _model_status_view_dispatch(T) do families
        [:(view isa $V && return f(view::$V, args...)) for V in families]
    end
end

# This hook is also called for newly constructed ephemeral/private views.
@inline _admit_model_status_view!(schema, application_id::Symbol, view) =
    Base.@inline _with_model_status_view(identity, schema, application_id, view)

struct CompiledModelCallBinding{P<:CompiledModelCallPlan,I<:ObjectId,J<:ObjectId}
    plan::P
    consumer_id::I
    callee_object_ids::Vector{J}
    callee_application_ids::Vector{Symbol}
    # The binding stays immutable while lifecycle refreshes extend or rebuild
    # its shared target vectors in place. Keep the corresponding generation in
    # a reference so execution-target signatures can observe those mutations
    # without hashing every callee. This cache detail is intentionally omitted
    # from `propertynames`.
    membership_generation::Base.RefValue{UInt64}
    # Manual `Many` memberships stay cold until their complete target view is
    # materialized. The flag is reference-backed for the same reason as the
    # generation: incremental compiler shells retain binding identity.
    membership_observed::Base.RefValue{Bool}
end

function CompiledModelCallBinding(
    plan::P,
    consumer_id::I,
    callee_object_ids::Vector{J},
    callee_application_ids::Vector{Symbol},
) where {P<:CompiledModelCallPlan,I<:ObjectId,J<:ObjectId}
    return CompiledModelCallBinding{P,I,J}(
        plan,
        consumer_id,
        callee_object_ids,
        callee_application_ids,
        Ref(UInt64(0)),
        Ref(
            _compiled_call_mode(plan) !== :manual ||
            plan.multiplicity !== :many,
        ),
    )
end

# Resolved plan types and the registry identity family determine every call
# binding, including future targets. Empty real plan tuples need no bindings.
@generated function _model_call_binding_storage(
    ::P, ::Type{I},
) where {P<:Union{NamedTuple,CompiledMetadataTable},I<:ObjectId}
    T = P <: CompiledMetadataTable ? fieldtype(P, :entries) : P
    families = Any[]
    for Plans in fieldtypes(T), Plan in fieldtypes(Plans), CallerI in Base.uniontypes(I)
        B = isconcretetype(CallerI) ?
            CompiledModelCallBinding{Plan,CallerI,I} :
            (CompiledModelCallBinding{Plan,C,I} where {C<:CallerI})
        push!(families, B)
    end
    B = isempty(families) ? Union{} : Union{families...}
    return :(Vector{$B}())
end

@inline function Base.getproperty(
    binding::CompiledModelCallBinding,
    name::Symbol,
)
    name === :plan && return getfield(binding, :plan)
    name === :consumer_id && return getfield(binding, :consumer_id)
    name === :callee_object_ids && return getfield(binding, :callee_object_ids)
    name === :callee_application_ids &&
        return getfield(binding, :callee_application_ids)
    plan = getfield(binding, :plan)
    name === :slot && return getfield(plan, :slot)
    name === :application_slot && return getfield(plan, :application_slot)
    name === :application_id && return getfield(plan, :application_id)
    name === :call && return getfield(plan, :call)
    name === :mode && return _compiled_call_mode(plan)
    name === :selector && return getfield(plan, :selector)
    name === :matcher && return getfield(plan, :matcher)
    name === :origin && return getfield(plan, :origin)
    name === :process && return getfield(plan, :process)
    name === :application && return getfield(plan, :application)
    name === :multiplicity && return getfield(plan, :multiplicity)
    name === :potential_callee_application_ids &&
        return getfield(plan, :potential_callee_application_ids)
    return getproperty(plan, name)
end

Base.propertynames(binding::CompiledModelCallBinding) = (
    :plan,
    :consumer_id,
    :callee_object_ids,
    :callee_application_ids,
    :mode,
    propertynames(binding.plan)...,
)

@inline _compiled_call_name(binding::CompiledModelCallBinding) =
    _compiled_call_name(binding.plan)

@inline _compiled_call_mode(binding::CompiledModelCallBinding) =
    _compiled_call_mode(binding.plan)

@inline _compiled_call_membership_generation(
    binding::CompiledModelCallBinding,
) = getfield(binding, :membership_generation)[]

@inline function _mark_compiled_call_membership_changed!(
    binding::CompiledModelCallBinding,
    revision::Integer,
)
    getfield(binding, :membership_generation)[] = UInt64(revision)
    return binding
end

@inline _compiled_call_membership_is_observed(
    binding::CompiledModelCallBinding,
) = getfield(binding, :membership_observed)[]

@inline function _mark_compiled_call_membership_observed!(
    binding::CompiledModelCallBinding,
)
    getfield(binding, :membership_observed)[] = true
    return binding
end

struct CompiledEnvironmentSamplingRule{T,S} end

CompiledEnvironmentSamplingRule(target::Symbol, source::Symbol) =
    CompiledEnvironmentSamplingRule{target,source}()

# The result witness admits the existing shared Any-valued sample memo.
# Kind, window and transforms are prepared metadata, never sampled values.
struct GlobalEnvironmentSampleSchema{R,Kind,W,T}
    window::W
    transforms::T
end
@inline _global_environment_sample_value(::GlobalEnvironmentSampleSchema{R}, value) where {R} = value::R

struct CompiledEnvironmentApplicationPlan{B,C,RI,SI,PO,R,CR,S,P,GS}
    application_id::Symbol
    backend::B
    config::C
    required_inputs::RI
    source_inputs::SI
    produced_outputs::PO
    sampling_rules::R
    compiled_sampling_rules::CR
    sampler::S
    prepared_source::P
    uses_raw_global_source::Bool
    sample_schema::GS
end

struct CompiledEnvironmentBinding{P,H,C}
    plan::P
    object_id::ObjectId
    handle::H
    context::C
    geometry_source_object_id::Union{Nothing,ObjectId}
    geometry_source::Symbol
end

"""Type-only environment policy: open, collecting, or explicitly frozen."""
struct EnvironmentBindingSchema{P,EB}
    plans::P
    bindings::EB
    function EnvironmentBindingSchema(plans::P, bindings::EB) where {P,EB}
        valid = (plans isa Nothing && bindings isa Nothing) ||
                (plans isa Vector{DataType} && bindings isa Vector{DataType}) ||
                (plans isa NamedTuple && bindings isa NamedTuple)
        valid || throw(ArgumentError("An environment schema needs two matching open, collecting, or frozen type collections."))
        return new{P,EB}(plans, bindings)
    end
end

EnvironmentBindingSchema() = EnvironmentBindingSchema(nothing, nothing)

@inline function Base.getproperty(
    binding::CompiledEnvironmentBinding,
    name::Symbol,
)
    name === :plan && return getfield(binding, :plan)
    name === :object_id && return getfield(binding, :object_id)
    name === :handle && return getfield(binding, :handle)
    name === :context && return getfield(binding, :context)
    name === :geometry_source_object_id &&
        return getfield(binding, :geometry_source_object_id)
    name === :geometry_source && return getfield(binding, :geometry_source)
    plan = getfield(binding, :plan)
    name === :application_id && return getfield(plan, :application_id)
    name === :backend && return getfield(plan, :backend)
    name === :config && return getfield(plan, :config)
    name === :required_inputs && return getfield(plan, :required_inputs)
    name === :source_inputs && return getfield(plan, :source_inputs)
    name === :produced_outputs && return getfield(plan, :produced_outputs)
    name === :sampling_rules && return getfield(plan, :sampling_rules)
    name === :compiled_sampling_rules &&
        return getfield(plan, :compiled_sampling_rules)
    name === :sampler && return getfield(plan, :sampler)
    name === :prepared_source && return getfield(plan, :prepared_source)
    name === :uses_raw_global_source &&
        return getfield(plan, :uses_raw_global_source)
    return getproperty(plan, name)
end

Base.propertynames(binding::CompiledEnvironmentBinding) = (
    :plan,
    :object_id,
    :handle,
    :context,
    :geometry_source_object_id,
    :geometry_source,
    propertynames(binding.plan)...,
)

# Share one heap identity across typed simulation fields and context caches.
# Providers and cache contents keep their existing live sampling semantics.
mutable struct CompiledEnvironmentBindings{SC,AP,API,B,I,PI,OI,C,S}
    const model::SC
    const application_plans::AP
    const application_plans_by_id::API
    # Only plan/binding TYPES enter this policy, never targets or live contexts.
    const environment_schema::S
    const bindings::B
    const by_target::I
    const positions_by_target::PI
    const targets_by_object::OI
    const sample_cache::C
    const model_revision::Int
    const environment_revision::Int
    # Generation identity token only; executable membership stays in compiled.applications.
    const compiled_applications::Any
end

# Keep a stable heap identity at dynamic execution-batch boundaries. The
# scenario plan and application plans remain immutable values; only their
# runtime shell is reference-backed so passing it across a batch boundary does
# not box and copy the complete typed scenario-plan tuple.
mutable struct CompiledCompositeModel{SC,SP,AP,AI,OA,ABO,IB,CB,IBI,CBI,DBI,DCBI,MCBI,MBC,DO,CO,AC,SVI,SVS,CE,CET,PA,AO}
    model::SC
    scenario_plan::SP
    applications::AP
    applications_by_id::AI
    ordered_applications::OA
    applications_by_object::ABO
    input_bindings::IB
    call_bindings::CB
    input_bindings_by_target::IBI
    call_bindings_by_target::CBI
    dynamic_input_binding_indices::DBI
    dynamic_call_binding_indices::DCBI
    # Observed manual bindings are indexed by executable callee
    # application/object targets so lifecycle propagation can start from an
    # exact changed target rather than scanning every owner binding.
    observed_manual_call_binding_indices_by_callee_target::MCBI
    many_input_binding_cache::MBC
    distributed_outputs::DO
    call_owners::CO
    application_children::AC
    status_views_by_target::SVI
    status_view_schema::SVS
    changed_execution_application_ids::CE
    changed_execution_target_ids::CET
    status_view_refresh_is_pure_addition::PA
    application_order::AO
    revision::Int
    execution_generation::UInt64
end

# Public configuration refresh is the authoring boundary. It selects one
# genuine preparation, then gives the shared worker a resolved snapshot only
# when the existing lifecycle metadata cannot be extended.
function refresh_bindings!(
    model::CompositeModel;
    force::Bool=false,
    performance=nothing,
)
    # A running prepared simulation keeps its finite binding and view families.
    # Rebuild their contents on force without switching to open storage.
    current = getfield(model, :binding_cache)
    if force && current isa CompiledCompositeModel && !isnothing(current.status_view_schema)
        return _refresh_bindings!(model; force, performance,
            input_binding_storage=similar(current.input_bindings, 0),
            status_view_schema=current.status_view_schema)
    end
    return _refresh_bindings!(model; force, performance)
end

function _refresh_bindings!(
    model::CompositeModel;
    force::Bool=false,
    performance=nothing,
    input_binding_storage=nothing,
    status_view_schema=nothing,
)
    if force && !(model.registry.objects.catalog isa ClosedObjectFamilyCatalog)
        throw(ArgumentError("This model has no prepared canonical Status registry. " *
            "Fix the authoring declarations and construct a new CompositeModel."))
    end
    rebuild = force || !isnothing(input_binding_storage) || !isnothing(status_view_schema)
    preparation = _scenario_preparation(model; force)
    _validate_authored_scenario(preparation)
    previous = model.binding_cache
    prepared = preparation.resolved
    owner_changed = !isnothing(previous) &&
                    previous.scenario_plan.authoring.preparation !== preparation
    if owner_changed || _binding_refresh_required(model, previous, prepared, rebuild)
        if owner_changed || !_can_extend_binding_refresh(model, previous, prepared, rebuild)
            if owner_changed || isnothing(prepared)
                plan, applications = _resolve_prepared_scenario(
                    model, preparation, _model_timeline(model); performance,
                )
                prepared = PreparedScenario(plan,
                    _prepared_application_targets(model, applications))
            end
        end
    end
    return _refresh_prepared_bindings!(model, previous, prepared;
        force=rebuild, performance, input_binding_storage, status_view_schema)
end

_binding_refresh_required(model, previous, prepared, force) =
    force || model.bindings_dirty || isnothing(previous) ||
    (!isnothing(prepared) && prepared.plan !== previous.scenario_plan)

function _can_extend_binding_refresh(model, previous, prepared, force)
    delta = model.lifecycle_delta
    return !force && isnothing(prepared) && !isnothing(previous) &&
           !isempty(delta.structural_dirty_ids) &&
           delta.structural_kind in (:addition, :structural)
end

# This is the sole binding refresh algorithm. Its inputs are already-owned
# declaration metadata and live membership; it does not invoke author hooks.
function _refresh_prepared_bindings!(
    model::CompositeModel, previous, prepared;
    force::Bool=false, performance=nothing, input_binding_storage=nothing,
    status_view_schema=nothing,
)
    _binding_refresh_required(model, previous, prepared, force) || return previous
    delta = model.lifecycle_delta
    dirty_object_ids = delta.structural_dirty_ids
    can_extend = _can_extend_binding_refresh(model, previous, prepared, force)
    if can_extend && delta.structural_kind === :addition
        refreshed = _extend_compiled_scene(model, previous, dirty_object_ids; performance)
    elseif can_extend && delta.structural_kind === :structural
        structural = _prepare_structural_compiled_delta(model, previous, dirty_object_ids, performance)
        refreshed = _extend_compiled_scene(
            model, structural.compiled, dirty_object_ids;
            forced_input_binding_keys=structural.forced_input_binding_keys,
            forced_call_target_keys=structural.forced_call_target_keys,
            previous_temporal_sources_seed=structural.previous_temporal_sources,
            changed_application_ids_seed=structural.changed_application_ids,
            changed_target_ids_seed=structural.changed_target_ids,
            local_removal=structural.local_removal,
            pure_addition=false, structural_dirty_ids=dirty_object_ids, performance,
        )
        _remove_stale_status_views!(refreshed, structural.changed_target_ids)
    else
        prepared isa PreparedScenario || _unprepared_runtime_configuration()
        refreshed = _compile_scene(model, prepared; performance, input_binding_storage, status_view_schema)
        if !force && !isnothing(previous) && previous.distributed_outputs isa CompiledDistributedOutputs
            _preserve_recompiled_model_status_views!(refreshed, previous)
        end
    end
    model.binding_cache = refreshed
    _record_runtime_owner_replacement!(model, previous, refreshed)
    model.bindings_dirty = false
    _consume_structural_lifecycle_delta!(model)
    empty!(model.registry.objects.changed_status_ids)
    return refreshed
end

function _unprepared_runtime_configuration()
    throw(ArgumentError("The authored model configuration changed after preparation. " *
        "Call Advanced.refresh_bindings!(model; force=true) before continuing the simulation."))
end

# A running simulation already fixes its compiled representation. Read the
# CURRENT model-owned cache through that witness, including a cache replaced
# by public force, rather than reusing an old simulation's metadata owner.
function _refresh_runtime_bindings!(
    model::CompositeModel, witness::C; performance=nothing,
) where {C<:CompiledCompositeModel}
    current = getfield(model, :binding_cache)
    current isa C || _unprepared_runtime_configuration()
    return _refresh_owned_runtime_bindings!(model, current::C; performance)
end

function _refresh_owned_runtime_bindings!(
    model::CompositeModel, current::CompiledCompositeModel; performance=nothing,
)
    preparation = getfield(getfield(current.scenario_plan, :authoring), :preparation)
    preparation.owner === model || _unprepared_runtime_configuration()
    published = getfield(model, :scenario_plan_cache)
    if published !== preparation
        published isa ScenarioPreparation || _unprepared_runtime_configuration()
        _validate_authored_scenario(published)
        _unprepared_runtime_configuration()
    end
    _authored_specs_match(preparation, model) || _unprepared_runtime_configuration()
    # Adapter snapshots do not replace live metadata. The current published
    # owner and lifecycle delta determine the running simulation's refresh.
    return _refresh_prepared_bindings!(model, current, nothing; performance)
end

function _index_dynamic_input_binding!(
    binding::CompiledModelInputBinding,
    index::SelectorCandidateIndex,
    model::CompositeModel,
    binding_index::Int,
    many_binding_cache,
)
    binding.origin == :inferred_same_object && return index
    if _input_binding_shares_canonical_sources(binding, model, many_binding_cache)
        return index
    end
    _index_selector_candidate!(
        index,
        model,
        binding.matcher,
        binding_index,
        binding.consumer_id,
        _default_dependency_scope(
            model,
            binding.consumer_id,
        ),
    )
    return index
end

function _index_dynamic_input_bindings(
    model::CompositeModel,
    bindings,
    many_binding_cache,
)
    index = _selector_candidate_index(model, nothing)
    for (binding_index, binding) in pairs(bindings)
        _with_model_input_binding(
            _index_dynamic_input_binding!, bindings, binding, index, model, binding_index,
            many_binding_cache,
        )
    end
    return index
end

function _index_dynamic_call_binding!(
    index::SelectorCandidateIndex,
    model::CompositeModel,
    binding::CompiledModelCallBinding,
    binding_index::Int,
)
    _compiled_call_mode(binding) === :manual || return index
    _compiled_call_membership_is_observed(binding) || return index
    binding.origin == :inferred_same_object && return index
    _index_selector_candidate!(
        index,
        model,
        binding.matcher,
        binding_index,
        binding.consumer_id,
        _default_dependency_scope(
            model,
            binding.consumer_id,
        ),
    )
    return index
end

function _index_dynamic_call_bindings(model::CompositeModel, bindings)
    index = _selector_candidate_index(model, nothing)
    for (binding_index, binding) in pairs(bindings)
        _index_dynamic_call_binding!(
            index,
            model,
            binding,
            binding_index,
        )
    end
    return index
end

function _push_observed_manual_call_binding_index!(
    index::AbstractDict{Tuple{Symbol,I}},
    callee_application_id::Symbol,
    callee_object_id::ObjectId,
    binding_index::Int,
) where {I<:ObjectId}
    callee_object_id isa I || throw(ArgumentError("A manual call target identity is outside its prepared registry schema."))
    binding_indices = get!(
        index,
        (callee_application_id, callee_object_id::I),
    ) do
        Int[]
    end
    position = searchsortedfirst(binding_indices, binding_index)
    if position > lastindex(binding_indices) ||
       @inbounds(binding_indices[position] != binding_index)
        insert!(binding_indices, position, binding_index)
    end
    return index
end

_single_call_target(binding) =
    binding.multiplicity != :many && length(binding.callee_application_ids) == 1

function _call_binding_target_matches(
    binding,
    application,
    object_id::ObjectId,
)
    return _single_call_target(binding) ||
           first(_sorted_object_id_position(application.target_ids, object_id))
end

function _index_observed_manual_call_binding_application_targets!(
    index,
    binding::CompiledModelCallBinding,
    binding_index::Int,
    callee_application_id::Symbol,
    application_target_ids,
)
    if _single_call_target(binding)
        for callee_object_id in binding.callee_object_ids
            _push_observed_manual_call_binding_index!(
                index,
                callee_application_id,
                callee_object_id,
                binding_index,
            )
        end
        return index
    end

    binding_target_ids = binding.callee_object_ids
    shorter, longer = length(application_target_ids) <= length(binding_target_ids) ?
        (application_target_ids, binding_target_ids) : (binding_target_ids, application_target_ids)
    for callee_object_id in shorter
        first(_sorted_object_id_position(longer, callee_object_id)) || continue
        _push_observed_manual_call_binding_index!(
            index, callee_application_id, callee_object_id, binding_index,
        )
    end
    return index
end

function _index_observed_manual_call_binding_by_callee_target!(
    index,
    binding::CompiledModelCallBinding,
    binding_index::Int,
    applications_by_id,
)
    _compiled_call_mode(binding) === :manual || return index
    _compiled_call_membership_is_observed(binding) || return index
    for callee_application_id in binding.callee_application_ids
        target_ids = getfield(applications_by_id[callee_application_id], :target_ids)
        _index_observed_manual_call_binding_application_targets!(
            index, binding, binding_index, callee_application_id, target_ids,
        )
    end
    return index
end

function _index_observed_manual_call_bindings_by_callee_target(
    bindings,
    applications_by_id,
    objects::ObjectFamilyStore{I},
) where {I<:ObjectId}
    index = _object_key_index(Tuple{Symbol,I}, Vector{Int})
    for (binding_index, binding) in pairs(bindings)
        _index_observed_manual_call_binding_by_callee_target!(
            index,
            binding,
            binding_index,
            applications_by_id,
        )
    end
    return index
end

function _extend_observed_manual_call_binding_callee_target_index!(
    index,
    binding::CompiledModelCallBinding,
    binding_index::Int,
    previous_object_count::Int,
    previous_application_count::Int,
    applications_by_id,
    applications_by_object,
)
    _compiled_call_mode(binding) === :manual || return index
    _compiled_call_membership_is_observed(binding) || return index

    # Index new objects through their actual applications rather than scanning
    # the application/object product. A newly discovered application is then
    # intersected with the complete binding membership to cover any existing
    # targets without materializing that product.
    new_object_positions =
        (previous_object_count + 1):length(binding.callee_object_ids)
    for object_position in new_object_positions
        callee_object_id = binding.callee_object_ids[object_position]
        for entry in get(
            applications_by_object,
            callee_object_id,
            (),
        )
            application = entry::CompiledModelApplication
            callee_application_id = application.id
            callee_application_id in binding.callee_application_ids ||
                continue
            _push_observed_manual_call_binding_index!(
                index,
                callee_application_id,
                callee_object_id,
                binding_index,
            )
        end
    end
    new_application_positions =
        (previous_application_count + 1):length(binding.callee_application_ids)
    for application_position in new_application_positions
        callee_application_id =
            binding.callee_application_ids[application_position]
        target_ids = getfield(applications_by_id[callee_application_id], :target_ids)
        _index_observed_manual_call_binding_application_targets!(
            index, binding, binding_index, callee_application_id, target_ids,
        )
    end
    return index
end

@inline function _model_binding_target_key(
    binding::CompiledModelInputBinding, ::Type{I},
) where {I<:ObjectId}
    plan = getfield(binding, :plan)::CompiledModelInputPlan
    return (getfield(plan, :application_id), getfield(binding, :consumer_id)::I)
end

@inline function _model_binding_target_key(
    binding::CompiledModelCallBinding, ::Type{I},
) where {I<:ObjectId}
    plan = getfield(binding, :plan)::CompiledModelCallPlan
    return (getfield(plan, :application_id), getfield(binding, :consumer_id)::I)
end

function _group_model_bindings(bindings::AbstractVector{B}, ::Type{I}) where {B,I<:ObjectId}
    K = Tuple{Symbol,I}
    grouped = _object_key_index(K, Vector{B})
    for binding in bindings
        key = _model_binding_target_key(binding, I)
        values = get!(grouped, key) do
            B[]
        end
        push!(values, binding)
    end
    return grouped
end

function _index_model_input_bindings(bindings::AbstractVector{B}, ::Type{I}) where {B<:CompiledModelInputBinding,I<:ObjectId}
    # Membership length is runtime data; the existing input family supplies B.
    return _group_model_bindings(bindings, I)
end

# Cardinality and binding types come from the actual resolved runtime plans.
# Authored declarations remain unchanged when Scope/potential callees resolve.
@generated function _index_model_call_bindings_for_application!(
    plans::Plans, index, application_id::Symbol, object_id::I, bindings,
    ::Type{J},
) where {Plans<:Tuple,I<:ObjectId,J<:ObjectId}
    Types = [CompiledModelCallBinding{Plan,I,J} for Plan in fieldtypes(Plans)]
    names = [gensym(:binding) for _ in Types]
    admissions = [quote
        $(names[position]) = bindings[$position]
        $(names[position]) isa $(Types[position]) &&
            getfield($(names[position]), :plan) === getfield(plans, $position) ||
            throw(ArgumentError(
                "A hard-call binding is outside its prepared application declaration.",
            ))
    end for position in eachindex(Types)]
    values = Expr(:tuple, [:( $(names[i])::$(Types[i]) ) for i in eachindex(Types)]...)
    return quote
        length(bindings) == $(length(Types)) || throw(ArgumentError(
            "Hard-call binding count differs from its prepared application declaration.",
        ))
        $(admissions...)
        index[(application_id, object_id)] = $values
        return index
    end
end

function _index_model_call_bindings!(index, bindings, plans_by_application, ::Type{I}) where {I<:ObjectId}
    for ((application_id, object_id), values) in _group_model_bindings(bindings, I)
        Base.@inline _with_metadata_entry(_index_model_call_bindings_for_application!,
            plans_by_application, application_id, index, application_id, object_id, values, I)
    end
    return index
end

function _index_model_call_bindings(bindings::AbstractVector{B}, plans_by_application, ::Type{I}) where {B,I<:ObjectId}
    index = _object_key_index(Tuple{Symbol,I}, Tuple{Vararg{B}})
    return _index_model_call_bindings!(index, bindings, plans_by_application, I)
end

"""
    compile_composite_model(model::CompositeModel)

Compile the applications configured on `model`, including selectors, value
bindings, hard calls, writer ordering and schedules. Configure applications
in the `CompositeModel` constructor. Most callers can use `run!` directly,
which uses the same prepared scenario.
"""
function compile_composite_model(model::CompositeModel; performance=nothing)
    timeline = _model_timeline(model)
    preparation = _scenario_preparation(model)
    plan, applications = _resolve_prepared_scenario(model, preparation, timeline; performance)
    return _compile_scene(model, plan, applications; performance)
end

function _model_timeline(model::CompositeModel)
    backend = environment_backend(_execution_environment(model))
    _validate_environment_duration(backend)
    return _timeline_context(backend)
end

function _compile_resolved_scenario_plan(
    model::CompositeModel, preparation::ScenarioPreparation, applications, timeline,
)
    distributed_output_plans =
        _resolve_model_output_destination_plans(model, preparation, applications)
    input_plans = _resolve_model_input_plans(model, preparation,
        applications, distributed_output_plans)
    call_plans = _compile_model_call_plans(model, applications)
    return _compiled_scenario_plan(
        model,
        preparation,
        applications,
        input_plans,
        call_plans,
        distributed_output_plans,
        timeline,
    )
end

function _resolve_prepared_scenario(
    model::CompositeModel, preparation::ScenarioPreparation, timeline;
    performance=nothing,
)
    recipes = _authored_application_recipes(preparation)
    started_at = _runtime_performance_start(performance)
    applications = _resolve_application_recipes(model, recipes, timeline)
    _runtime_performance_finish!(
        performance,
        :application_target_compile,
        started_at,
    )
    started_at = _runtime_performance_start(performance)
    scenario_plan = _compile_resolved_scenario_plan(model, preparation, applications, timeline)
    _validate_model_call_plan_cadences!(applications, scenario_plan.call_plans, timeline)
    _validate_manual_model_output_destination_plans!(
        scenario_plan.distributed_output_plans,
        scenario_plan.manual_application_ids,
    )
    _runtime_performance_finish!(
        performance,
        :scenario_plan_compile,
        started_at,
    )
    return scenario_plan, applications
end

function _prepare_scenario_plan(model::CompositeModel; force::Bool=false, performance=nothing)
    return _prepare_scenario_plan(model, _model_timeline(model); force, performance)
end

function _prepare_scenario_plan(
    model::CompositeModel, timeline;
    force::Bool=false, performance=nothing,
)
    # Snapshot forcing resolves membership and cadence again. Explicit
    # refresh_bindings!(force=true) owns the separate authored-metadata refresh.
    preparation = _scenario_preparation(model)
    _validate_authored_scenario(preparation)
    if !force
        prepared = preparation.resolved
        if !isnothing(prepared) && prepared.plan.timeline.base_step_seconds == timeline.base_step_seconds
            return prepared
        end
        compiled = compiled_bindings(model)
        if !isnothing(compiled) &&
           compiled.scenario_plan.authoring.preparation === preparation &&
           compiled.scenario_plan.timeline.base_step_seconds == timeline.base_step_seconds
            prepared = PreparedScenario(compiled.scenario_plan,
                _prepared_application_targets(model, compiled.applications; copy_targets=true))
            preparation.resolved = prepared
            return prepared
        end
    end
    plan, applications = _resolve_prepared_scenario(model, preparation, timeline; performance)
    prepared = PreparedScenario(plan, _prepared_application_targets(model, applications))
    # A running simulation still needs its pending topology refresh. Give
    # an adapter the requested snapshot without replacing that live plan.
    if !force && model.bindings_dirty && !isnothing(model.binding_cache)
        return prepared
    end
    preparation.resolved = prepared
    return prepared
end

function _compile_scene(model::CompositeModel, prepared::PreparedScenario; kwargs...)
    applications = _scenario_applications(prepared, keytype(model.registry.objects))
    return _compile_scene(model, prepared.plan, applications; kwargs...)
end

function _compile_scene(
    model::CompositeModel,
    scenario_plan,
    applications;
    validate_required_inputs::Bool=true,
    performance=nothing,
    input_binding_storage=nothing,
    status_view_schema=nothing,
)
    timeline = scenario_plan.timeline
    applications_by_id = _applications_by_id(applications)
    applications_by_object = _applications_by_object(applications, model.registry.objects)
    started_at = _runtime_performance_start(performance)
    call_bindings = _compile_model_call_bindings(
        model,
        applications;
        by_object=applications_by_object,
        applications_by_id=applications_by_id,
        plans_by_application=scenario_plan.call_plans_by_application,
    )
    _runtime_performance_finish!(
        performance,
        :call_binding_compile,
        started_at,
    )
    distributed_outputs = _compile_model_distributed_outputs(
        model,
        applications,
        applications_by_id,
        scenario_plan.manual_application_ids,
        scenario_plan.distributed_output_plans,
    )
    started_at = _runtime_performance_start(performance)
    input_bindings = _compile_model_input_bindings(
        model,
        applications,
        scenario_plan.manual_application_ids,
        scenario_plan.input_recipes_by_application,
        distributed_outputs;
        input_binding_storage,
        by_object=applications_by_object,
        by_id=applications_by_id,
    )
    many_input_binding_cache =
        _share_many_input_bindings!(model, input_bindings)
    # Materialize each final status once, rather than compiling a progressively
    # wider NamedTuple for every default and resolved input reference.
    _prepare_model_input_statuses_batched!(model, applications, applications_by_id, input_bindings)
    validate_required_inputs &&
        _validate_model_required_inputs!(model, applications, applications_by_id, input_bindings)
    _runtime_performance_finish!(
        performance,
        :input_binding_compile,
        started_at,
    )
    input_bindings_by_target = _index_model_input_bindings(
        input_bindings, keytype(model.registry.objects),
    )
    call_bindings_by_target = _index_model_call_bindings(
        call_bindings, scenario_plan.call_plans_by_application, keytype(model.registry.objects),
    )
    call_owners = scenario_plan.call_owners
    application_children = scenario_plan.application_children
    application_order = scenario_plan.application_order
    ordered_applications = Tuple(
        applications_by_id[application_id]
        for application_id in application_order
    )
    started_at = _runtime_performance_start(performance)
    status_views_by_target = _compile_model_status_views(
        model,
        applications,
        applications_by_id,
        input_bindings_by_target,
        input_bindings,
        application_order,
        distributed_outputs;
        status_view_schema,
    )
    _runtime_performance_finish!(
        performance,
        :status_view_compile,
        started_at,
    )
    return CompiledCompositeModel(
        model,
        scenario_plan,
        applications,
        applications_by_id,
        ordered_applications,
        applications_by_object,
        input_bindings,
        call_bindings,
        input_bindings_by_target,
        call_bindings_by_target,
        _index_dynamic_input_bindings(
            model,
            input_bindings,
            many_input_binding_cache,
        ),
        _index_dynamic_call_bindings(model, call_bindings),
        _index_observed_manual_call_bindings_by_callee_target(
            call_bindings,
            applications_by_id,
            model.registry.objects,
        ),
        many_input_binding_cache,
        distributed_outputs,
        call_owners,
        application_children,
        status_views_by_target,
        status_view_schema,
        Set{Symbol}(application.id for application in applications),
        _object_key_set(keytype(status_views_by_target), keys(status_views_by_target)),
        false,
        application_order,
        model.revision,
        UInt64(0),
    )
end

function _application_target_template_label(
    index::SelectorCandidateIndex,
    label::Symbol,
    value,
)
    selected_values = get(index.template_label_values, label, nothing)
    isnothing(selected_values) && return nothing
    return value in selected_values ? value : nothing
end

function _application_target_template_key(
    index::SelectorCandidateIndex,
    model::CompositeModel,
    object_id::ObjectId,
)
    object = _model_object(model, object_id)
    id = _index_object_id(model.registry.objects, object_id)
    I = keytype(model.registry.objects)
    scope_roots = nothing
    if !isempty(index.scope_roots)
        ancestors = _object_ancestor_ids(model.registry, id)
        for raw_ancestor in ancestors
            ancestor = _index_object_id(model.registry.objects, raw_ancestor)
            ancestor in index.scope_roots || continue
            if isnothing(scope_roots)
                scope_roots = I[ancestor]
            else
                push!(scope_roots, ancestor)
            end
        end
    end
    # This vector is owned by the immutable key and is never changed afterwards.
    return _ApplicationTargetTemplateKey{I}(
        _application_target_template_label(index, :scale, object.scale),
        _application_target_template_label(index, :kind, object.kind),
        _application_target_template_label(index, :species, object.species),
        _application_target_template_label(index, :id, id),
        scope_roots,
    )
end

function _application_target_template(
    model::CompositeModel,
    compiled::CompiledCompositeModel,
    object_id::ObjectId,
    performance=nothing,
)
    index = compiled.scenario_plan.application_target_candidates
    key = _application_target_template_key(index, model, object_id)
    cached = get(index.application_target_templates, key, nothing)
    if !isnothing(cached)
        _runtime_performance_count!(
            performance,
            :lifecycle_application_target_template_cache_hits,
        )
        return cached
    end
    candidate_slots = Set{Int}()
    _union_selector_candidates!(
        candidate_slots,
        index,
        model,
        object_id,
    )
    sorted_candidates = sort!(collect(candidate_slots))
    matched_slots = Int[]
    for slot in sorted_candidates
        matches = Base.@inline _with_metadata_entry(compiled.applications_by_id, slot) do application
            _selector_matches_object_id(model, application.target_matcher, object_id,
                nothing, false, nothing, false)
        end
        matches && push!(matched_slots, slot)
    end
    template = _ApplicationTargetTemplate(
        sorted_candidates,
        matched_slots,
    )
    index.application_target_templates[key] = template
    _runtime_performance_count!(
        performance,
        :lifecycle_application_target_template_cache_misses,
    )
    return template
end

function _new_application_targets(
    model::CompositeModel,
    compiled::CompiledCompositeModel,
    added_ids,
    performance=nothing,
)
    candidate_slots = Set{Int}()
    I = keytype(model.registry.objects)
    targets = Dict{Symbol,Vector{I}}()
    for raw_id in added_ids
        object_id = _index_object_id(model.registry.objects, raw_id)
        template = _application_target_template(
            model,
            compiled,
            object_id,
            performance,
        )
        union!(candidate_slots, template.candidate_slots)
        for slot in template.matched_slots
            application_id = Base.@inline _with_metadata_entry(
                application -> application.id, compiled.applications_by_id, slot)
            application_targets = get!(targets, application_id) do
                I[]
            end
            push!(application_targets, object_id)
        end
    end
    _runtime_performance_count!(
        performance,
        :selector_application_candidates,
        length(candidate_slots),
    )
    for (application_id, matched) in targets
        Base.@inline _with_metadata_entry(compiled.applications_by_id, application_id) do application
            new_count = length(application.target_ids) + length(matched)
            if (application.applies_to isa One && new_count != 1) ||
               (application.applies_to isa OptionalOne && new_count > 1)
                # Reuse canonical selector diagnostics without replaying authored
                # model declarations or preparing any new status/default values.
                _resolve_object_ids(model, application.applies_to, application.target_matcher)
                error("Inconsistent lifecycle target cardinality for application `$(application.id)`.")
            end
            return nothing
        end
    end
    return targets
end

function _sorted_object_id_position(ids, object_id::ObjectId)
    lower = firstindex(ids)
    upper = lastindex(ids)
    while lower <= upper
        middle = (lower + upper) >>> 1
        candidate = @inbounds ids[middle]
        candidate == object_id && return (true, middle)
        if _object_id_isless(candidate, object_id)
            lower = middle + 1
        else
            upper = middle - 1
        end
    end
    return _object_id_in_sorted_tie(ids, object_id, lower)
end

# The caller has found the lower bound. Only the equal-order keys can match.
function _object_id_in_sorted_tie(ids, object_id, lower)
    for index in lower:lastindex(ids)
        candidate = @inbounds ids[index]
        isequal(candidate, object_id) && return (true, index)
        _object_id_isless_in(eltype(ids), object_id, candidate) && break
    end
    return (false, lower)
end

function _insert_with_spare_capacity!(values::Vector, position::Integer, value)
    old_length = length(values)
    1 <= position <= old_length + 1 ||
        throw(BoundsError(values, position))
    push!(values, value)
    position == old_length + 1 && return values
    copyto!(
        values,
        position + 1,
        values,
        position,
        old_length - position + 1,
    )
    values[position] = value
    return values
end

function _insert_sorted_object_ids!(ids, added_ids)
    isempty(added_ids) && return ids
    # Keep the vector's amortized reserve; an exact hint can shrink and copy it
    # at every lifecycle barrier. push! grows storage only when necessary.
    for object_id in added_ids
        found, position = _sorted_object_id_position(ids, object_id)
        found || _insert_with_spare_capacity!(ids, position, object_id)
    end
    return ids
end

# One coarse application boundary recovers the authored recipe before walking
# real consumers. Initial binding, normal growth and targeted newborns share
# this loop and the same per-consumer resolver/materializer below.
function _compile_application_consumer_bindings!(
    bindings, model, application_id::Symbol, application_process::Symbol, target_ids,
    recipe::CompiledApplicationInputRecipe,
    manual_application_ids, applications_by_object, applications_by_id,
    distributed_outputs=NoCompiledDistributedOutputs(), many_binding_cache=nothing,
    performance=nothing, recorder=nothing,
)
    for consumer_id in target_ids
        first_new_binding = length(bindings) + 1
        _compile_consumer_input_recipe!(
            bindings, model, application_id, application_process, consumer_id, recipe,
            manual_application_ids, applications_by_object, applications_by_id,
            distributed_outputs, many_binding_cache, performance,
        )
        _record_consumer_input_bindings!(
            recorder, bindings, application_id, consumer_id,
            first_new_binding, length(bindings),
        )
    end
    return bindings
end

_record_consumer_input_bindings!(::Nothing, args...) = nothing

# Read a proposal over an existing index without touching the committed
# entries. Used for application membership, source writers and conversions.
struct _LookupOverlay{B,O}
    base::B
    overlay::O
end

@inline function Base.get(
    table::_LookupOverlay,
    key,
    default,
)
    overlay = get(table.overlay, key, nothing)
    isnothing(overlay) || return overlay
    return get(table.base, key, default)
end

@inline Base.setindex!(table::_LookupOverlay, value, key) = setindex!(table.overlay, value, key)

include("lifecycle_input_changes.jl")

struct _AddedConsumerInputBindings{M,C,B,I}
    model::M
    many_binding_cache::C
    changed_bindings::B
    input_bindings_by_target::I
end

function _record_consumer_input_bindings!(
    recorder::_AddedConsumerInputBindings, bindings::AbstractVector{B}, application_id::Symbol, consumer_id,
    first_new_binding, last_new_binding,
) where {B}
    first_new_binding <= last_new_binding || return nothing
    new_bindings = B[]
    sizehint!(new_bindings, last_new_binding - first_new_binding + 1)
    for binding_index in first_new_binding:last_new_binding
        _store_shared_many_input_binding!(recorder.many_binding_cache, recorder.model,
            bindings, binding_index)
        push!(new_bindings, bindings[binding_index])
    end
    append!(recorder.changed_bindings, new_bindings)
    recorder.input_bindings_by_target[(application_id, consumer_id)] = new_bindings
    return nothing
end

# Admit one existing recipe entry before resolving/materializing that route.
function _compile_consumer_input_plan!(
    plan, query_slot, bindings, model, application_id, application_process,
    consumer_id, applications_by_object, applications_by_id, distributed_outputs,
    many_binding_cache, performance, query_cache,
)
    if !isnothing(many_binding_cache) &&
       _try_push_shared_many_input!(bindings, many_binding_cache, model, plan, consumer_id)
        _runtime_performance_count!(performance, :many_input_binding_precompile_reuses)
        return nothing
    end
    _resolve_materialize_input_route!(
        bindings, model, application_id, application_process, consumer_id, plan,
        applications_by_object, applications_by_id, nothing, distributed_outputs;
        query_cache, query_slot,
    )
end

function _append_inferred_input_route!(plan, bindings, model, application_id,
    application_process, consumer_id, sources, applications_by_id,
)
    push!(bindings, _materialize_input_route(
        model, application_id, application_process, consumer_id, plan,
        sources, applications_by_id, _route_cells(bindings),
    ))
    return nothing
end

function _compile_consumer_input_recipe!(
    bindings,
    model,
    application_id::Symbol,
    application_process::Symbol,
    consumer_id,
    recipe::CompiledApplicationInputRecipe,
    manual_application_ids,
    applications_by_object,
    applications_by_id,
    distributed_outputs=NoCompiledDistributedOutputs(),
    many_binding_cache=nothing,
    performance=nothing,
)
    query_cache = _input_query_cache(model.registry.objects, recipe.query_count)
    # Keep the same positional zip while admitting each heterogeneous plan.
    for (slot, query_slot) in zip(eachindex(recipe.explicit), recipe.query_slots)
        _with_metadata_entry(_compile_consumer_input_plan!, recipe.explicit, slot,
            query_slot, bindings, model, application_id, application_process,
            consumer_id, applications_by_object, applications_by_id,
            distributed_outputs, many_binding_cache, performance, query_cache)
    end
    application_id in manual_application_ids && return bindings
    foreach(recipe.inferred) do group
        plan = first(group)
        matches = CompiledModelInputPlan[
            candidate for candidate in group
            if Base.@inline _with_metadata_entry(
                _application_writes_source_variable, applications_by_id,
                candidate.application::Symbol, distributed_outputs,
                consumer_id, candidate.source_var,
            )
        ]
        matches = _final_inferred_output_plans(
            distributed_outputs, consumer_id, plan.source_var, matches,
        )
        isempty(matches) && return nothing
        length(matches) > 1 && _ambiguous_input_producers(plan.input, application_id, consumer_id, matches)
        selected = only(matches)
        sources = ResolvedInputSources(
            _input_binding_source_ids(model.registry.objects, [consumer_id]),
            Symbol[selected.application],
        )
        # Filtering preserves members of the authored tuple; admit that same
        # selected plan before materialization instead of its abstract vector slot.
        slot = something(findfirst(candidate -> candidate === selected, group))
        _with_metadata_entry(_append_inferred_input_route!, group, slot,
            bindings, model, application_id, application_process, consumer_id,
            sources, applications_by_id)
    end
    return bindings
end

_final_inferred_output_plans(
    ::NoCompiledDistributedOutputs,
    object_id,
    variable,
    matches,
) = matches

function _ambiguous_input_producers(input::Symbol, application::Symbol, object::ObjectId, matches)
    io = IOBuffer()
    print(io, "Input `", String(input), "` on application `", String(application), "` for object `",
        _object_id_text(object), "` has ambiguous same-object producers: ")
    for (i, candidate) in enumerate(matches)
        i == 1 || print(io, ", ")
        print(io, "`", String(candidate.application::Symbol), "`")
    end
    print(io, ". Add `inputs=(:", String(input), " => One(...),)` to disambiguate.")
    error(String(take!(io)))
end

function _final_inferred_output_plans(
    distributed_outputs::CompiledDistributedOutputs,
    object_id::ObjectId,
    variable::Symbol,
    matches,
)
    owners = get(
        distributed_outputs.writer_ownership,
        (object_id, variable),
        (),
    )
    isempty(owners) && return matches
    final_application_id = last(owners).application_id
    final_matches = CompiledModelInputPlan[
        match for match in matches
        if match.application == final_application_id
    ]
    return isempty(final_matches) ? matches : final_matches
end

# Runtime scope identity has one layout; membership and IDs remain ordinary data.
struct _ManyBindingScopeAnchor{I<:ObjectId}
    kind::Symbol
    id::Union{Nothing,I}

    _ManyBindingScopeAnchor{I}(kind::Symbol, id::Union{Nothing,I}) where {I<:ObjectId} =
        new{I}(kind, id)
end
Base.isequal(left::_ManyBindingScopeAnchor, right::_ManyBindingScopeAnchor) =
    left.kind === right.kind && isequal(left.id, right.id)
function Base.hash(anchor::_ManyBindingScopeAnchor, seed::UInt)
    # Keep the tuple key's hash when the ID can belong to several families.
    tail = hash((), seed)
    anchor.kind === :scene || (tail = hash(anchor.id, tail))
    return hash(anchor.kind, tail)
end

struct _ManyBindingQueryKey{S,I<:ObjectId}
    selector::S
    anchor::_ManyBindingScopeAnchor{I}
    source_var::Symbol
    process::Union{Nothing,Symbol}
    application::Union{Nothing,Symbol}
    carrier_hint::Symbol
    carrier_type::DataType
end

# Selectors compare by value within a single concrete type. Dispatch once
# per family so JuliaC need not resolve every pair in a large union.
@generated function _same_many_selector(left::_ManyBindingQueryKey{S},
    right::_ManyBindingQueryKey,
) where {S}
    S isa Union || return :(isequal(left.selector, right.selector))
    checks = [:(a isa $T && return b isa $T && isequal(a::$T, b::$T)) for T in Base.uniontypes(S)]
    return quote
        a, b = left.selector, right.selector
        $(checks...)
        return false
    end
end

Base.isequal(left::_ManyBindingQueryKey, right::_ManyBindingQueryKey) =
    _same_many_selector(left, right) && isequal(left.anchor, right.anchor) &&
    left.source_var === right.source_var && isequal(left.process, right.process) &&
    isequal(left.application, right.application) && left.carrier_hint === right.carrier_hint &&
    left.carrier_type === right.carrier_type
function Base.hash(key::_ManyBindingQueryKey, seed::UInt)
    seed = hash(key.selector, seed)
    seed = hash(key.anchor, seed)
    seed = hash(key.source_var, seed)
    seed = hash(key.process, seed)
    seed = hash(key.application, seed)
    seed = hash(key.carrier_hint, seed)
    return hash(key.carrier_type, seed)
end

struct _ManyBindingPlanKey{I<:ObjectId}
    slot::Int
    anchor::_ManyBindingScopeAnchor{I}
end
Base.isequal(left::_ManyBindingPlanKey, right::_ManyBindingPlanKey) =
    left.slot == right.slot && isequal(left.anchor, right.anchor)
Base.hash(key::_ManyBindingPlanKey, seed::UInt) =
    hash((:compiled_many_input_plan, key.slot, key.anchor), seed)

# Both indexes use exactly the family of the existing global input storage.
# The binding vector is an alias used by its existing admission gate, not a copy.
struct _ManyInputBindingCache{I<:ObjectId,S,B,IB<:AbstractVector{B}}
    by_query::Dict{_ManyBindingQueryKey{S,I},B}
    by_plan::Dict{_ManyBindingPlanKey{I},B}
    bindings::IB
end

function _many_binding_selector_type(::Type{IB}) where {B,IB<:AbstractVector{B}}
    # Multi-family storage has an open eltype, but its slot witnesses also
    # cover future consumers and survive an empty lifecycle staging buffer.
    families = if IB <: PreparedInputBindings
        (only(witness.parameters) for chunk in fieldtypes(fieldtype(IB, :families))
            for witness in fieldtypes(chunk))
    elseif B === CompiledModelInputBinding
        return Many
    else
        (B,)
    end
    selectors = Any[]
    for family in families, Binding in _model_input_binding_family_types(family)
        Selector = fieldtype(fieldtype(Binding, :plan), :selector)
        Selector <: Many || continue
        isconcretetype(Selector) || throw(ArgumentError(
            "Many sharing requires exact prepared selector types."))
        Selector in selectors || push!(selectors, Selector)
    end
    return Union{selectors...}
end

@generated function _empty_many_input_binding_cache(::Type{I}, bindings::AbstractVector{B},
) where {I<:ObjectId,B}
    IB = bindings
    S = _many_binding_selector_type(IB)
    Cache = _ManyInputBindingCache{I,S,B,IB}
    Query = _ManyBindingQueryKey{S,I}
    Plan = _ManyBindingPlanKey{I}
    return :($Cache(Dict{$Query,$B}(), Dict{$Plan,$B}(), bindings))
end

function _many_scope_anchor(model, kind::Symbol, raw_id)
    I = keytype(model.registry.objects)
    id = isnothing(raw_id) ? nothing : _index_object_id(model.registry.objects, raw_id)
    return _ManyBindingScopeAnchor{I}(kind, id)
end

function _many_binding_scope_anchor(
    model::CompositeModel,
    selector,
    consumer_id::ObjectId,
)
    selector_criteria = criteria(selector)
    !isnothing(_criteria_value(selector_criteria, :relation, Relation)) &&
        return _many_scope_anchor(model, :consumer, consumer_id)
    explicit_scope = _criteria_scope(selector_criteria)
    scope = isnothing(explicit_scope) ?
            _default_dependency_scope(model, consumer_id) : explicit_scope
    if isnothing(scope) || scope isa SceneScope
        return _many_scope_anchor(model, :scene, nothing)
    elseif scope isa SelfPlant
        return _many_scope_anchor(model, :plant,
            _scope_anchor(model, scope, consumer_id))
    elseif scope isa Scope
        return _many_scope_anchor(model, :scope, _named_scope_root_id(model, scope))
    elseif scope isa Ancestor
        return _many_scope_anchor(model, :ancestor,
            _scope_anchor(model, scope, consumer_id))
    end
    return _many_scope_anchor(model, :consumer, consumer_id)
end

_many_binding_scope_anchor(model::CompositeModel, binding::CompiledModelInputBinding) =
    _many_binding_scope_anchor(model, binding.selector, binding.consumer_id)

function _many_binding_plan_share_key(model::CompositeModel,
    plan::CompiledModelInputPlan, consumer_id::ObjectId,
)
    plan.multiplicity == :many || return nothing
    anchor = _many_binding_scope_anchor(model, plan.selector, consumer_id)
    anchor.kind === :consumer && return nothing
    anchor.kind !== :scene && isnothing(anchor.id) && return nothing
    return _ManyBindingPlanKey(plan.slot, anchor)
end

_many_binding_plan_share_key(model::CompositeModel, binding::CompiledModelInputBinding) =
    _many_binding_plan_share_key(model, binding.plan, binding.consumer_id)

function _many_binding_share_key(cache::_ManyInputBindingCache{I,S},
    model::CompositeModel, binding::CompiledModelInputBinding,
) where {I,S}
    binding.multiplicity == :many || return nothing
    isnothing(binding.carrier) && return nothing
    return _ManyBindingQueryKey{S,I}(binding.selector,
        _many_binding_scope_anchor(model, binding), binding.source_var,
        binding.process, binding.application, binding.carrier_hint, typeof(binding.carrier))
end

function _binding_with_shared_many_sources(
    binding::CompiledModelInputBinding, canonical::CompiledModelInputBinding,
)
    return CompiledModelInputBinding(binding.plan, binding.consumer_id,
        canonical.source_ids, canonical.source_application_ids, binding.policy,
        binding.carrier_hint, canonical.carrier)
end

function _try_push_shared_many_input!(destination, cache::_ManyInputBindingCache,
    model::CompositeModel, plan::CompiledModelInputPlan, consumer_id::ObjectId, additions=nothing,
)
    key = _many_binding_plan_share_key(model, plan, consumer_id)
    isnothing(key) && return false
    canonical = get(cache.by_plan, key, nothing)
    isnothing(canonical) && return false
    return Base.@inline _with_model_input_binding(_push_admitted_shared_many_input!,
        cache.bindings, canonical, destination, model, plan, consumer_id, additions)
end

function _push_admitted_shared_many_input!(canonical, destination, model, plan, consumer_id, additions)
    canonical.plan.slot == plan.slot || return false
    canonical.multiplicity == :many || return false
    isnothing(canonical.carrier) && return false
    _accept_shared_many_sources(additions, canonical, model, plan, consumer_id) || return false
    shared = CompiledModelInputBinding(plan, consumer_id, canonical.source_ids,
        canonical.source_application_ids, canonical.policy, canonical.carrier_hint,
        canonical.carrier)
    _push_shared_many_input!(destination, shared)
    return true
end

function _cache_many_binding_plan!(binding, cache::_ManyInputBindingCache,
    model::CompositeModel,
)
    key = _many_binding_plan_share_key(model, binding)
    isnothing(key) || (cache.by_plan[key] = binding)
    return binding
end

# Store before leaving the slot admission. Different slots can return different
# concrete bindings while the recording and refresh callers require only the write.
@inline function _store_shared_many_input_binding!(cache::_ManyInputBindingCache,
    model::CompositeModel, bindings, index, binding=bindings[index],
)
    return _with_model_input_binding(_store_admitted_many_input_binding!,
        cache.bindings, binding, cache, model, bindings, index)
end

function _store_admitted_many_input_binding!(binding, cache, model, bindings, index)
    bindings[index] = _share_admitted_many_input_binding!(binding, cache, model)
    return nothing
end

function _share_admitted_many_input_binding!(binding, cache, model)
    key = _many_binding_share_key(cache, model, binding)
    isnothing(key) && return binding
    canonical = get(cache.by_query, key, nothing)
    if isnothing(canonical)
        cache.by_query[key] = binding
        return _cache_many_binding_plan!(binding, cache, model)
    end
    return Base.@inline _with_model_input_binding(_share_many_binding_sources!,
        cache.bindings, canonical, binding, cache, model)
end

function _share_many_binding_sources!(canonical, binding, cache, model)
    if canonical.source_ids != binding.source_ids ||
       canonical.source_application_ids != binding.source_application_ids
        # The former (query, consumer) entry had no reader. The real binding
        # remains in global input storage and is returned without sharing.
        return binding
    end
    shared = _binding_with_shared_many_sources(binding, canonical)
    _cache_many_binding_plan!(canonical, cache, model)
    return shared
end

function _share_many_input_bindings!(model::CompositeModel, bindings)
    cache = _empty_many_input_binding_cache(keytype(model.registry.objects), bindings)
    for index in eachindex(bindings)
        _store_shared_many_input_binding!(cache, model, bindings, index)
    end
    return cache
end

function _many_input_binding_cache(model::CompositeModel, bindings)
    cache = _empty_many_input_binding_cache(keytype(model.registry.objects), bindings)
    for binding in bindings
        Base.@inline _with_model_input_binding(_seed_many_input_binding_cache!,
            bindings, binding, cache, model)
    end
    return cache
end

function _seed_many_input_binding_cache!(binding, cache, model)
    key = _many_binding_share_key(cache, model, binding)
    isnothing(key) && return nothing
    haskey(cache.by_query, key) || (cache.by_query[key] = binding)
    return Base.@inline _with_model_input_binding(_cache_many_binding_plan!,
        cache.bindings, cache.by_query[key], cache, model)
end

function _shares_input_source_storage(binding, canonical)
    return binding.source_ids === canonical.source_ids &&
           binding.source_application_ids === canonical.source_application_ids &&
           binding.carrier === canonical.carrier
end

function _shared_same_rate_many_storage(
    binding::CompiledModelInputBinding,
    canonical::CompiledModelInputBinding,
)
    binding.multiplicity == :many || return false
    binding.carrier_hint === :ref_vector || return false
    canonical.multiplicity == :many || return false
    canonical.carrier_hint === :ref_vector || return false
    return _shares_input_source_storage(binding, canonical)
end

function _input_binding_shares_canonical_sources(binding, model, cache)
    binding.multiplicity == :many || return false
    binding.carrier_hint === :ref_vector || return false
    key = _many_binding_share_key(cache, model, binding)
    isnothing(key) && return false
    canonical = get(cache.by_query, key, nothing)
    isnothing(canonical) && return false
    _with_model_input_binding(Returns(nothing), cache.bindings, canonical)
    return _shares_input_source_storage(binding, canonical) &&
           (binding.slot != canonical.slot || binding.consumer_id != canonical.consumer_id)
end

function _shared_same_rate_many_binding_indices(bindings, binding)
    binding.multiplicity == :many || return Int[]
    binding.carrier_hint === :ref_vector || return Int[]
    return Int[
        index for (index, candidate) in pairs(bindings)
        if _shared_same_rate_many_storage(candidate, binding)
    ]
end

function _can_append_stable_many_sources(binding::CompiledModelInputBinding)
    binding.multiplicity == :many || return false
    binding.carrier_hint === :ref_vector || return false
    binding.carrier isa Union{RefVector,ObjectRefVector} || return false
    potential_application_ids = binding.potential_source_application_ids
    source_application_ids = binding.source_application_ids
    length(source_application_ids) == length(potential_application_ids) ||
        return false
    return all(
        application_id -> application_id in source_application_ids,
        potential_application_ids,
    )
end

# Resolve one real registered reference within its Status family, and retain
# only the actual carrier's admitted Ref family. Absence/incompatibility asks
# the caller to use its existing fallback before any shared storage changes.
@inline function _registered_source_reference(catalog, status, ::Val{VARIABLE},
    ::Type{R},
) where {VARIABLE,R}
    status isa Status || return nothing
    return Base.@inline _with_registered_status(catalog, status) do admitted
        reference = _status_ref_or_nothing(admitted, Val{VARIABLE}())
        return reference isa R ? reference::R : nothing
    end
end

@inline function _staged_stable_source_reference(::Nothing, model, id, variable, ::Type{R}) where {R}
    return _registered_source_reference(model.registry.objects.catalog, _model_object(model, id).status, variable, R)
end
@inline function _staged_stable_source_reference(statuses, model, id, variable, ::Type{R}) where {R}
    reference = _input_source_cell(statuses, model.registry.objects, id, variable)
    return reference isa R ? reference::R : nothing
end

function _prepare_stable_many_source_references(
    model::CompositeModel,
    binding::CompiledModelInputBinding,
    new_source_ids,
    statuses,
)
    _can_append_stable_many_sources(binding) || return nothing
    existing_references = parent(binding.carrier)
    added_references = eltype(existing_references)[]
    sizehint!(added_references, length(new_source_ids))
    for object_id in new_source_ids
        reference = _staged_stable_source_reference(statuses, model, object_id,
            _input_route_source(binding.plan.route), eltype(existing_references))
        isnothing(reference) && return nothing
        push!(added_references, reference)
    end

    return CompiledModelInputBinding(binding.plan, binding.consumer_id, new_source_ids,
        binding.source_application_ids, binding.policy, binding.carrier_hint,
        typeof(binding.carrier)(added_references))
end

struct _UnchangedManyInput end

function _prepare_added_many_sources(
    model::CompositeModel,
    binding::CompiledModelInputBinding,
    added_ids,
    applications_by_object,
    applications_by_id,
    distributed_outputs,
    ;
    statuses=nothing,
)
    binding.multiplicity == :many || return nothing
    matcher = binding.matcher
    default_scope = isnothing(matcher.scope) && isnothing(matcher.relation) ?
        _default_dependency_scope(model, binding.consumer_id) : nothing
    matching_matcher = matcher
    query_prepared = false
    source_ids = _input_binding_source_ids(model.registry.objects, binding.source_ids)
    new_source_ids = empty(source_ids)
    for raw_id in added_ids
        object_id = _index_object_id(model.registry.objects, raw_id)
        if matcher.defaults_to_context
            object_id == binding.consumer_id || continue
        else
            _selector_matches_object_labels(model, matcher, object_id) || continue
            # Preserve point-predicate error order: no topology work until a
            # candidate passes labels, then resolve its scope only once.
            if !query_prepared
                matching_matcher = _query_scope_matcher(model, matcher,
                    binding.consumer_id, default_scope)
                query_prepared = true
            end
            _selector_matches_object_topology(model, matching_matcher, object_id,
                binding.consumer_id, default_scope, false) || continue
        end
        first(_sorted_object_id_position(source_ids, object_id)) ||
            push!(new_source_ids, object_id)
    end
    isempty(new_source_ids) && return _UnchangedManyInput()
    _sort_object_ids!(new_source_ids)
    _filter_many_input_sources_by_writer!(
        new_source_ids,
        binding.selector,
        binding.source_var,
        binding.process,
        binding.application,
        applications_by_id,
        distributed_outputs,
        applications_by_object,
    )
    isempty(new_source_ids) && return _UnchangedManyInput()

    # The growth path allocates monotonically increasing IDs. Appending preserves the
    # selector's stable order and, critically, keeps the carrier already installed in
    # the consumer status. Non-monotonic explicit IDs use the general rebuild path.
    if !isempty(binding.source_ids) &&
       !_object_id_isless_in(eltype(new_source_ids), last(binding.source_ids), first(new_source_ids))
        return nothing
    end

    direct = _prepare_stable_many_source_references(model, binding, new_source_ids, statuses)
    isnothing(direct) || return direct

    new_carrier = _input_carrier(model, binding.selector, new_source_ids, _input_route_source(binding.plan.route), binding.plan.reference_types, statuses)
    isnothing(new_carrier) && return nothing
    existing_refs = parent(binding.carrier)
    new_refs = parent(new_carrier)
    eltype(new_refs) <: eltype(existing_refs) || return nothing

    source_application_ids = if _selector_from_status(binding.selector)
        Symbol[]
    else
        new_application_ids = _matching_input_source_applications(
            applications_by_object,
            new_source_ids,
            binding.source_var,
            binding.process,
            binding.application,
            distributed_outputs,
            binding.potential_source_application_ids,
            _planned_local_source_ids(binding.plan);
            applications_by_id=applications_by_id,
            allow_empty=true,
        )
        if !isempty(binding.source_application_ids) && all(
            application_id ->
                application_id in binding.source_application_ids,
            new_application_ids,
        )
            copy(binding.source_application_ids)
        else
            combined_source_ids = [binding.source_ids; new_source_ids]
            resolved = _matching_input_source_applications(
                applications_by_object,
                combined_source_ids,
                binding.source_var,
                binding.process,
                binding.application,
                distributed_outputs,
                binding.potential_source_application_ids,
                _planned_local_source_ids(binding.plan);
                applications_by_id=applications_by_id,
                allow_empty=false,
            )
            if length(resolved) > 1
                _final_many_source_applications(
                    combined_source_ids,
                    resolved,
                    binding.source_var,
                    applications_by_id,
                    distributed_outputs,
                )
            else
                resolved
            end
        end
    end

    return CompiledModelInputBinding(binding.plan, binding.consumer_id, new_source_ids,
        source_application_ids, binding.policy, binding.carrier_hint, new_carrier)
end

function _apply_added_many_sources!(binding, delta, performance)
    append!(parent(binding.carrier), parent(delta.carrier))
    append!(binding.source_ids, delta.source_ids)
    if delta.source_application_ids === binding.source_application_ids
        _runtime_performance_count!(performance, :lifecycle_many_input_binding_direct_appends)
        _runtime_performance_count!(performance, :lifecycle_many_input_binding_direct_sources_appended,
            length(delta.source_ids))
    else
        empty!(binding.source_application_ids)
        append!(binding.source_application_ids, delta.source_application_ids)
    end
    return true
end

function _append_added_many_sources!(model, binding, added, by_object, by_id, outputs; performance=nothing)
    delta = _prepare_added_many_sources(model, binding, added, by_object, by_id, outputs)
    isnothing(delta) && return false
    delta isa _UnchangedManyInput && return true
    return _apply_added_many_sources!(binding, delta, performance)
end

function _update_structural_many_sources!(
    model::CompositeModel,
    binding::CompiledModelInputBinding,
    dirty_ids,
    applications_by_object,
    applications_by_id,
    distributed_outputs,
)
    binding.multiplicity == :many || return :fallback
    binding.carrier_hint == :ref_vector || return :fallback
    application_filter = binding.application
    isnothing(application_filter) && return :fallback
    carrier_references = parent(binding.carrier)
    default_scope = _default_dependency_scope(model, binding.consumer_id)
    I = keytype(model.registry.objects)
    R = eltype(carrier_references)
    changes = Tuple{I,Bool,Union{Nothing,R}}[]
    for raw_id in dirty_ids
        object_id = _index_object_id(model.registry.objects, raw_id)
        was_source, _ =
            _sorted_object_id_position(binding.source_ids, object_id)
        is_source = haskey(model.registry.objects, object_id) &&
                    _selector_matches_object_id(
            model,
            binding.matcher,
            object_id,
            binding.consumer_id,
            true,
            default_scope,
            false,
        ) && _matches_input_source_writer(
            object_id,
            binding.source_var,
            binding.process,
            application_filter,
            applications_by_id,
            distributed_outputs,
            applications_by_object,
        )
        was_source == is_source && continue
        source_reference = nothing
        if is_source
            source = _model_object(model, object_id)
            source_reference = _registered_source_reference(
                model.registry.objects.catalog, source.status,
                _input_route_source(binding.plan.route), R,
            )
            isnothing(source_reference) && return :fallback
        end
        push!(changes, (object_id, is_source, source_reference))
    end
    for (object_id, is_source, source_reference) in changes
        was_source, position =
            _sorted_object_id_position(binding.source_ids, object_id)
        if was_source
            deleteat!(binding.source_ids, position)
            deleteat!(carrier_references, position)
        elseif is_source
            _insert_with_spare_capacity!(
                binding.source_ids,
                position,
                object_id,
            )
            _insert_with_spare_capacity!(
                carrier_references,
                position,
                source_reference::R,
            )
        end
    end
    return isempty(changes) ? :unchanged : :updated
end

function _preserve_temporal_input_state!(
    current::CompiledTemporalInput,
    previous::CompiledTemporalInput,
    previous_source_ids,
)
    if !(current.binding.selector isa Many && previous.binding.selector isa Many)
        current.reference[] = _private_temporal_value(previous.reference[])
        return CompiledTemporalInput(
            current.binding,
            current.source_applications,
            previous.initial,
            current.reference,
        )
    end

    current_initial = current.initial
    current_storage = current.reference[]
    previous_initial = previous.initial
    previous_storage = previous.reference[]
    previous_indices = Dict(
        object_id => index
        for (index, object_id) in pairs(previous_source_ids)
    )
    for (current_index, object_id) in pairs(current.binding.source_ids)
        previous_index = get(previous_indices, object_id, nothing)
        isnothing(previous_index) && continue
        preserved_initial =
            _private_temporal_value(previous_initial[previous_index])
        if !(preserved_initial isa eltype(current_initial))
            # A rebuilt binding's current source values need not have the
            # schema of its saved initial values. Preserve those snapshots
            # exactly rather than converting them into the fresh schema.
            current_initial = Any[current_initial...]
        end
        current_initial[current_index] = preserved_initial
        current_storage[current_index] =
            _private_temporal_value(previous_storage[previous_index])
    end
    return CompiledTemporalInput(
        current.binding,
        current.source_applications,
        current_initial,
        current.reference,
    )
end

# Current and previous views have already crossed their application-family
# admission. Their names/positions are metadata; values still use one worker.
@generated function _preserve_model_status_view_temporal_state!(
    current::CV, previous::PV, previous_temporal_sources, key,
) where {CV<:CompiledModelStatusView,PV<:CompiledModelStatusView}
    CT, PT = fieldtype(CV, :temporal_inputs), fieldtype(PV, :temporal_inputs)
    CP, PP = fieldtype(CV, :private_outputs), fieldtype(PV, :private_outputs)
    input_name(TI) = fieldtype(fieldtype(fieldtype(TI, :binding), :plan), :route).parameters[1]
    current_names = map(input_name, fieldtypes(CT))
    previous_names = map(input_name, fieldtypes(PT))
    temporal = Expr(:tuple)
    for (index, name) in enumerate(current_names)
        previous_index = findlast(isequal(name), previous_names)
        current_input = :(getfield(current.temporal_inputs, $index))
        if isnothing(previous_index)
            push!(temporal.args, current_input)
        else
            previous_input = :(getfield(previous.temporal_inputs, $previous_index))
            previous_ids = :(get(previous_temporal_sources, (key..., $(QuoteNode(name))),
                getfield(getfield($previous_input, :binding), :source_ids)))
            push!(temporal.args, :(_preserve_temporal_input_state!(
                $current_input, $previous_input, $previous_ids)))
        end
    end
    private_names = fieldnames(CP)
    private_types = map(private_names) do name
        fieldtype(name in fieldnames(PP) ? PP : CP, name)
    end
    private = Expr(:tuple, [name in fieldnames(PP) ?
        :(getfield(previous.private_outputs, $(QuoteNode(name)))) :
        :(getfield(current.private_outputs, $(QuoteNode(name)))) for name in private_names]...)
    Private = NamedTuple{private_names,Tuple{private_types...}}
    C = fieldtype(CV, :canonical_status)
    edited_types = Tuple{private_types..., (fieldtype(TI, :reference) for TI in fieldtypes(CT))...}
    edited_names = (private_names..., current_names...)
    CurrentStatus = fieldtype(CV, :status)
    Hot = fieldtype(fieldtype(CurrentStatus, :vars), :hot)
    hot_names = fieldnames(Hot)
    hot_types = map(hot_names) do name
        index = findlast(isequal(name), edited_names)
        isnothing(index) ? fieldtype(Hot,name) : fieldtype(edited_types,index)
    end
    Result = _projected_status_type(C, hot_names, Tuple{hot_types...})
    factory = ExactReferenceFactory(C, edited_types, Result, edited_names)
    edited = Expr(:tuple,
        [:(getfield(private_outputs, $index)) for index in eachindex(private_names)]...,
        [:(getfield(getfield(temporal_inputs, $index), :reference)) for index in 1:fieldcount(CT)]...)
    BI = fieldtype(CV, :bound_inputs)
    bound_names = fieldnames(BI)
    bound = Expr(:tuple, [:(_compiled_bound_many(
        getfield(current.bound_inputs, $(QuoteNode(name))).ids.ids,
        getproperty(status, $(QuoteNode(name))))) for name in bound_names]...)
    return quote
        temporal_inputs = $temporal
        private_outputs = $Private($private)
        status = _construct_status($(QuoteNode(factory)), current.canonical_status, $edited)
        bound_inputs = NamedTuple{$(QuoteNode(bound_names))}($bound)
        return CompiledModelStatusView(previous.execution_stamp, status,
            current.canonical_status, temporal_inputs, private_outputs, bound_inputs)
    end
end

@inline function _preserve_model_status_view_with_previous!(previous, schema, application_id,
    current, previous_temporal_sources, key,
)
    return Base.@inline _with_model_status_view(_preserve_model_status_view_temporal_state!,
        schema, application_id, current, previous, previous_temporal_sources, key)
end

function _preserve_model_status_view_temporal_state!(schema, application_id::Symbol,
    current, previous, previous_temporal_sources, key,
)
    view = Base.@inline _with_model_status_view(_preserve_model_status_view_with_previous!,
        schema, application_id, previous, schema, application_id,
        current, previous_temporal_sources, key)
    return _admit_model_status_view!(schema, application_id, view)
end

# The two views belong to the same application. Selecting it once prevents
# specializations for pairs of models that can never share this target.
@generated function _preserve_model_status_view_temporal_state!(
    schema::CompiledMetadataTable{T}, application_id::Symbol, current, previous,
    previous_temporal_sources, key,
) where {T}
    return _model_status_view_dispatch(T) do families
        family = Union{families...}
        [quote
            if current isa $C && previous isa $P
                view = _preserve_model_status_view_temporal_state!(
                    current::$C, previous::$P, previous_temporal_sources, key,
                )
                view isa $family && return view
            end
        end for C in families for P in families]
    end
end

function _record_previous_temporal_source!(input::CompiledTemporalInput, sources, key)
    binding = input.binding
    source_key = (key..., binding.input)
    haskey(sources, source_key) || (sources[source_key] = copy(binding.source_ids))
    return nothing
end

function _previous_temporal_source_storage(model::CompositeModel)
    I = keytype(model.registry.objects)
    return _object_key_index(Tuple{Symbol,I,Symbol}, Vector{I})
end

function _record_previous_temporal_sources!(view::CompiledModelStatusView, sources, key)
    for index in eachindex(view.temporal_inputs)
        Base.@inline _with_metadata_entry(_record_previous_temporal_source!,
            view.temporal_inputs, index, sources, key)
    end
    return nothing
end

function _preserve_recompiled_model_status_views!(
    current::CompiledCompositeModel,
    previous::CompiledCompositeModel,
)
    previous_temporal_sources = _previous_temporal_source_storage(current.model)
    for ((application_id, raw_id), current_view) in current.status_views_by_target
        object_id = _index_object_id(current.model.registry.objects, raw_id)
        key = (application_id, object_id)
        previous_view = get(previous.status_views_by_target, key, nothing)
        isnothing(previous_view) && continue
        current.status_views_by_target[key] =
            Base.@inline _preserve_model_status_view_temporal_state!(
                current.status_view_schema, first(key), current_view,
                previous_view,
                previous_temporal_sources,
                key,
            )
    end
    return current
end

function _stage_temporal_many_extension(
    model::CompositeModel,
    temporal_input::CompiledTemporalInput,
    previous_source_ids,
    applications_by_id,
    application_positions,
    distributed_outputs,
    status_view_schema,
    canonical_status,
)
    binding = temporal_input.binding
    binding.multiplicity == :many || return nothing
    binding.policy isa PreviousTimeStep || return nothing
    previous_count = length(previous_source_ids)
    previous_count > 0 || return nothing
    source_ids = binding.source_ids
    length(source_ids) > previous_count || return nothing
    @views source_ids[1:previous_count] == previous_source_ids || return nothing

    initial = temporal_input.initial
    storage = temporal_input.reference[]
    source_applications = temporal_input.source_applications
    initial isa Vector || return nothing
    storage isa Union{RefVector,ObjectRefVector} || return nothing
    source_applications isa Vector || return nothing
    length(initial) == previous_count || return nothing
    length(storage) == previous_count || return nothing
    length(source_applications) == previous_count || return nothing

    source_values = _input_value(binding.carrier)
    source_values isa AbstractVector || return nothing
    length(source_values) == length(source_ids) || return nothing
    new_indices = (previous_count + 1):length(source_ids)
    return Base.@inline _with_temporal_copy_payloads(_stage_temporal_many_extension_payloads,
        status_view_schema, binding, canonical_status, initial, storage,
        source_applications, source_values, new_indices, applications_by_id,
        application_positions, distributed_outputs)
end

_private_temporal_reference(value) = Ref(_private_temporal_value(value))

function _stage_temporal_many_extension_payloads(payloads, binding, canonical_status,
    initial, storage, source_applications, source_values, new_indices,
    applications_by_id, application_positions, distributed_outputs,
)
    new_initial = Any[
        (Base.@inline _copy_temporal_status_value(payloads, source_values[index], _private_temporal_value))
        for index in new_indices
    ]
    # A newly selected schema may require rebuilding the private carrier. Do
    # not let append! silently convert an initial value into the old schema.
    all(value -> value isa eltype(initial), new_initial) || return nothing
    new_source_applications = Union{Nothing,Symbol}[
        _temporal_source_application(
            binding,
            binding.source_ids[index],
            applications_by_id,
            application_positions,
            distributed_outputs,
        )
        for index in new_indices
    ]
    storage_references = parent(storage)
    new_storage_references = Base.RefValue[
        (Base.@inline _copy_temporal_status_value(payloads, value, _private_temporal_reference))
        for value in new_initial
    ]
    all(reference -> reference isa eltype(storage_references), new_storage_references) ||
        return nothing
    all(application -> application isa eltype(source_applications), new_source_applications) ||
        return nothing
    return (
        initial,
        storage_references,
        source_applications,
        new_initial,
        new_storage_references,
        new_source_applications,
    )
end

_stage_temporal_many_extensions(::Tuple{}, model, key, sources, applications, positions, distributed, schema, canonical_status) = ()

function _stage_temporal_many_extensions(inputs::Tuple, model, key, sources,
    applications, positions, distributed, schema, canonical_status,
)
    temporal_input = first(inputs)
    previous_source_ids = get(sources, (key..., temporal_input.binding.input), nothing)
    extension = if isnothing(previous_source_ids)
        nothing
    else
        extension = _stage_temporal_many_extension(
            model, temporal_input, previous_source_ids, applications, positions, distributed,
            schema, canonical_status,
        )
        isnothing(extension) && return nothing
        extension
    end
    following = _stage_temporal_many_extensions(Base.tail(inputs), model, key,
        sources, applications, positions, distributed, schema, canonical_status)
    isnothing(following) && return nothing
    return (extension, following...)
end

_apply_temporal_many_extensions!(::Tuple{}) = false
function _apply_temporal_many_extensions!(staged::Tuple)
    extension = first(staged)
    if !isnothing(extension)
        initial, storage_references, source_applications,
            new_initial, new_storage_references, new_source_applications = extension
        # Staging has already checked compatibility; keep those types visible
        # while appending without allocating another copy of the staged values.
        T, R, A = eltype(initial), eltype(storage_references), eltype(source_applications)
        append!(initial, (value::T for value in new_initial))
        append!(storage_references, (reference::R for reference in new_storage_references))
        append!(source_applications, (application::A for application in new_source_applications))
    end
    following_applied = _apply_temporal_many_extensions!(Base.tail(staged))
    return !isnothing(extension) || following_applied
end

function _extend_temporal_many_inputs_in_place!(view::CompiledModelStatusView, key, state)
    staged = _stage_temporal_many_extensions(view.temporal_inputs, state.model, key,
        state.previous_temporal_sources, state.applications_by_id, state.positions,
        state.distributed_outputs, state.compiled.status_view_schema, view.canonical_status)
    isnothing(staged) && return false
    return _apply_temporal_many_extensions!(staged)
end

@inline function _status_view_epoch_is_current(canonical_identity::Base.RefValue{Nothing},
    reference_epoch::UInt, model, object_id,
)
    canonical = model_status(model, object_id)
    return canonical isa Status && canonical_identity === _status_identity(canonical) &&
        reference_epoch == _status_reference_epoch(canonical)
end
@inline _status_view_epoch_is_current(view::CompiledModelStatusView, model, object_id) =
    _status_view_epoch_is_current(view.canonical_identity, view.reference_epoch, model, object_id)

@inline function _status_view_key_epoch_is_current(canonical_identity::Base.RefValue{Nothing},
    reference_epoch::UInt, model, key,
)
    objects = model.registry.objects
    object_id = _index_object_id(objects, getfield(key, 2))
    haskey(objects, object_id) || return true # removed objects were skipped by this scan
    return _status_view_epoch_is_current(canonical_identity, reference_epoch, model, object_id)
end
@inline _status_view_key_epoch_is_current(view::CompiledModelStatusView, model, key) =
    _status_view_key_epoch_is_current(view.canonical_identity, view.reference_epoch, model, key)

# Open preparation needs only these fixed scalar fields. Custom/closed schemas
# keep their existing admission callback, including rejection of stale foreign views.
@inline function _status_view_key_epoch_is_current(::Nothing, application_id, view, model, key)
    current = view::CompiledModelStatusView
    return _status_view_key_epoch_is_current(current.canonical_identity, current.reference_epoch, model, key)
end
@inline _status_view_key_epoch_is_current(schema, application_id, view, model, key) =
    Base.@inline _with_model_status_view(_status_view_key_epoch_is_current,
        schema, application_id, view, model, key)

# Keep the real application inside its finite metadata branch. Transient
# views are read only after admission, never captured by a metadata callback.
function _refresh_model_status_view_for_target!(application, object_id, state)
    (; model, compiled, views, previous_views, input_bindings_by_target,
        applications_by_id, positions, distributed_outputs, previous_temporal_sources) = state
    application_id = application.id
    key = (application_id, object_id)
    previous_view = get(previous_views, key, nothing)
    if !isnothing(previous_view)
        Base.@inline _with_model_status_view(_record_previous_temporal_sources!,
            compiled.status_view_schema, application_id, previous_view,
            previous_temporal_sources, key)
    end
    current_view = _compile_model_status_view(
        model,
        application,
        object_id,
        get(input_bindings_by_target, key, ()),
        applications_by_id,
        positions,
        distributed_outputs,
        Base.@inline(_status_view_execution_stamp(model, key, previous_view, compiled.status_view_schema)),
        compiled.status_view_schema,
        compiled.input_bindings,
    )
    views[key] = isnothing(previous_view) ?
                 current_view :
                 Base.@inline _preserve_model_status_view_temporal_state!(
        compiled.status_view_schema, application_id, current_view,
        previous_view,
        previous_temporal_sources,
        key,
    )
    return nothing
end

function _extend_model_status_views!(
    model::CompositeModel,
    compiled::CompiledCompositeModel,
    applications,
    applications_by_id,
    input_bindings_by_target,
    application_order,
    new_targets,
    rewired_consumer_ids,
    affected_temporal_keys,
    previous_temporal_sources,
    distributed_outputs,
    previous_views=compiled.status_views_by_target,
)
    views = compiled.status_views_by_target
    Key = Tuple{Symbol,keytype(model.registry.objects)}
    affected_keys = _object_key_set(Key)
    for (application_id, raw_id) in affected_temporal_keys
        object_id = _index_object_id(model.registry.objects, raw_id)
        push!(affected_keys, (application_id, object_id))
    end
    for application in applications
        for raw_id in get(new_targets, application.id, ObjectId[])
            object_id = _index_object_id(model.registry.objects, raw_id)
            push!(affected_keys, (application.id, object_id))
        end
    end
    for raw_id in rewired_consumer_ids
        object_id = _index_object_id(model.registry.objects, raw_id)
        slots = _application_membership_slots(compiled, object_id)
        for name in _application_membership_names(slots)
            push!(affected_keys, (name, object_id))
        end
    end

    # Values written through existing cells leave projections valid. Only a
    # registered object's reference edits or a replacement header affect them.
    objects = model.registry.objects
    for raw_id in objects.changed_status_ids
        object_id = _index_object_id(objects, raw_id)
        haskey(objects, object_id) || continue
        slots = _application_membership_slots(compiled, object_id)
        for name in _application_membership_names(slots)
            key = (name, object_id)
            previous_view = get(views, key, nothing)
            isnothing(previous_view) && continue
            current = Base.@inline _status_view_key_epoch_is_current(compiled.status_view_schema,
                name, previous_view, model, key::Key)
            current || push!(affected_keys, key)
        end
    end

    positions = Dict(
        application_id => index
        for (index, application_id) in pairs(application_order)
    )
    state = (; model, compiled, views, previous_views, input_bindings_by_target,
        applications_by_id, positions, distributed_outputs, previous_temporal_sources)
    for (application_id, raw_id) in affected_temporal_keys
        object_id = _index_object_id(model.registry.objects, raw_id)
        key = (application_id, object_id)
        view = get(views, key, nothing)
        isnothing(view) && continue
        extended = Base.@inline _with_model_status_view(_extend_temporal_many_inputs_in_place!,
            compiled.status_view_schema, application_id, view, key, state)
        if extended
            current = Base.@inline _with_model_status_view(_status_view_epoch_is_current,
                compiled.status_view_schema, application_id, view, model, object_id)
            current && delete!(affected_keys, key)
        end
    end
    for (application_id, object_id) in affected_keys
        Base.@inline _with_metadata_entry(_refresh_model_status_view_for_target!,
            applications_by_id, application_id, object_id, state)
    end
    return affected_keys
end

function _append_added_many_call_targets!(
    model::CompositeModel,
    binding::CompiledModelCallBinding,
    added_ids,
    applications_by_object,
)
    binding.multiplicity == :many || return nothing
    previous_object_count = length(binding.callee_object_ids)
    previous_application_count = length(binding.callee_application_ids)
    default_scope = _default_dependency_scope(model, binding.consumer_id)
    I = eltype(binding.callee_object_ids)
    new_target_ids = I[
        object_id for object_id in added_ids
        if _selector_matches_object_id(
            model,
            binding.matcher,
            object_id,
            binding.consumer_id,
            true,
            default_scope,
            false,
        ) && !first(
            _sorted_object_id_position(
                binding.callee_object_ids,
                object_id,
            ),
        )
    ]
    isempty(new_target_ids) && return (
        previous_object_count=previous_object_count,
        previous_application_count=previous_application_count,
    )
    _sort_object_ids!(new_target_ids)

    # Monotonically increasing lifecycle IDs preserve the selector's compiled
    # stable order. Explicit non-monotonic IDs use the general rebuild path.
    if !isempty(binding.callee_object_ids) &&
       !_object_id_isless_in(
        eltype(new_target_ids), last(binding.callee_object_ids),
        first(new_target_ids),
    )
        return nothing
    end

    append!(binding.callee_object_ids, new_target_ids)
    for object_id in new_target_ids
        for application_id in _matching_callee_applications(
            applications_by_object,
            object_id,
            binding.plan,
        )
            application_id in binding.callee_application_ids ||
                push!(binding.callee_application_ids, application_id)
        end
    end
    _mark_compiled_call_membership_changed!(binding, model.revision)
    return (
        previous_object_count=previous_object_count,
        previous_application_count=previous_application_count,
    )
end

function _propagate_changed_manual_call_owners!(
    objects::ObjectFamilyStore{I},
    changed_target_ids,
    changed_callee_target_ids,
    call_bindings,
    observed_manual_call_binding_indices_by_callee_target,
    performance=nothing,
) where {I<:ObjectId}
    Key = Tuple{Symbol,I}
    frontier = _object_key_set(Key)
    for (application_id, raw_id) in changed_callee_target_ids
        object_id = _index_object_id(objects, raw_id)
        push!(frontier, (application_id, object_id))
    end
    seen_owner_keys = copy(frontier)
    while !isempty(frontier)
        _runtime_performance_count!(
            performance,
            :lifecycle_manual_call_owner_frontier_waves,
        )
        candidate_binding_indices = Set{Int}()
        for callee_key in frontier
            binding_indices = get(
                observed_manual_call_binding_indices_by_callee_target,
                callee_key,
                nothing,
            )
            isnothing(binding_indices) ||
                union!(candidate_binding_indices, binding_indices)
        end
        isempty(candidate_binding_indices) && break
        next_frontier = _object_key_set(Key)
        for binding_index in candidate_binding_indices
            _runtime_performance_count!(
                performance,
                :lifecycle_manual_call_owner_binding_candidates,
            )
            binding = call_bindings[binding_index]
            consumer_id = _index_object_id(objects, binding.consumer_id)
            owner_key = (binding.application_id, consumer_id)
            owner_key in seen_owner_keys && continue
            push!(seen_owner_keys, owner_key)
            push!(changed_target_ids, owner_key)
            _runtime_performance_count!(
                performance,
                :lifecycle_manual_call_owner_targets_propagated,
            )
            push!(next_frontier, owner_key)
        end
        frontier = next_frontier
    end
    return changed_target_ids
end

@inline function _is_previous_time_step_binding(binding::CompiledModelInputBinding, input::Symbol)
    return binding.carrier_hint === :temporal_stream && binding.input === input &&
           binding.policy isa PreviousTimeStep
end

function _changed_previous_time_step_targets(
    objects::ObjectFamilyStore{I},
    previous_temporal_sources,
    status_views_by_target,
    input_bindings,
    input_bindings_by_target,
) where {I<:ObjectId}
    changed_target_ids = _object_key_set(Tuple{Symbol,I})
    for (application_id, raw_id, input) in keys(previous_temporal_sources)
        object_id = _index_object_id(objects, raw_id)
        target_key = (application_id, object_id)
        isnothing(get(status_views_by_target, target_key, nothing)) && continue
        for raw_binding in get(input_bindings_by_target, target_key, ())
            previous = Base.@inline _with_model_input_binding(
                _is_previous_time_step_binding, input_bindings, raw_binding, input)
            previous || continue
            push!(changed_target_ids, target_key)
            break
        end
    end
    return changed_target_ids
end

function _sorted_object_ids_intersect_set(sorted_ids, ids::AbstractSet)
    # A large lifecycle delta must not be scanned once for every singular
    # input/call binding. Probe the set from a shorter source list; otherwise
    # binary-search the sorted source list from the smaller dirty set.
    if length(sorted_ids) <= length(ids)
        for object_id in sorted_ids
            object_id in ids && return true
        end
    else
        for object_id in ids
            first(_sorted_object_id_position(sorted_ids, object_id)) && return true
        end
    end
    return false
end

# Rebind keys use the same prepared identity family as the registry index.
_input_binding_key_set(::AbstractDict{I}) where {I<:ObjectId} =
    _object_key_set(Tuple{Symbol,I,Symbol})

function _retain_structural_input_binding!(binding, retained, objects, dirty,
    forced_input_keys, previous_temporal_sources)
    consumer_id = _index_object_id(objects, binding.consumer_id)
    consumer_id in dirty && return nothing
    push!(retained, binding)
    _sorted_object_ids_intersect_set(binding.source_ids, dirty) || return nothing
    key = (binding.application_id, consumer_id, binding.input)
    push!(forced_input_keys, key)
    if binding.carrier_hint === :temporal_stream
        previous_temporal_sources[key] = copy(binding.source_ids)
    end
    return nothing
end

# A singular Self selector cannot lose a source while its consumer survives.
# It contributes neither dynamic selector candidates nor shared Many storage.
_local_binding_plan(plan) =
    plan.selector isa One && plan.matcher.scope isa Self && isnothing(plan.matcher.relation)

function _can_prune_local_bindings(model, plan, dirty)
    return plan.distributed_output_plans isa NoCompiledDistributedOutputPlans &&
           all(id -> !haskey(model.registry.objects, id), dirty) &&
           all(_local_binding_plan, plan.input_plans) &&
           all(_local_binding_plan, plan.call_plans)
end

function _prune_local_binding_rows!(bindings, by_target, removed_targets, dirty::Set{I}) where {I}
    count = 0
    for key in removed_targets
        count += length(pop!(by_target, key, ()))
    end
    # Growth appends rows. A recently added organ can often be removed
    # without reading the whole vector. Keep the order of the surviving rows.
    removed = Int[]
    count == 0 && return removed
    for i in lastindex(bindings):-1:1
        (getfield(bindings[i], :consumer_id)::I) in dirty || continue
        push!(removed, i)
        length(removed) == count && break
    end
    reverse!(removed)
    deleteat!(bindings, removed)
    return removed
end

function _prune_local_bindings!(compiled, removed_targets, dirty)
    _prune_local_binding_rows!(compiled.input_bindings, compiled.input_bindings_by_target,
        removed_targets, dirty)
    removed = _prune_local_binding_rows!(compiled.call_bindings, compiled.call_bindings_by_target,
        removed_targets, dirty)
    # Every caller of a removed callee was removed with it. Surviving
    # reverse edges only need their positions shifted after compaction.
    index = compiled.observed_manual_call_binding_indices_by_callee_target
    for key in removed_targets
        delete!(index, key)
    end
    if !isempty(removed) && first(removed) <= length(compiled.call_bindings)
        for positions in values(index), i in eachindex(positions)
            positions[i] -= searchsortedlast(removed, positions[i])
        end
    end
    return nothing
end

function _prepare_structural_compiled_delta(
    model::CompositeModel,
    compiled::CompiledCompositeModel,
    dirty_object_ids,
    performance=nothing,
)
    started_at = _runtime_performance_start(performance)
    I = keytype(model.registry.objects)
    dirty = Set{I}()
    for object_id in dirty_object_ids
        push!(dirty, _index_object_id(model.registry.objects, object_id))
    end
    removed_target_keys = _object_key_set(Tuple{Symbol,I})
    changed_application_ids = Set{Symbol}()
    applications_by_object = compiled.applications_by_object
    for object_id in dirty
        _foreach_object_application(compiled, object_id) do application, object_id
            found, position = _sorted_object_id_position(
                application.target_ids,
                object_id,
            )
            found || return nothing
            push!(removed_target_keys, (application.id, object_id))
            push!(changed_application_ids, application.id)
            deleteat!(application.target_ids, position)
            return nothing
        end
    end

    for object_id in dirty
        delete!(applications_by_object, object_id)
    end

    forced_input_binding_keys = _input_binding_key_set(model.registry.objects)
    forced_call_target_keys = _object_key_set(Tuple{Symbol,I})
    previous_temporal_sources = _previous_temporal_source_storage(model)
    if _can_prune_local_bindings(model, compiled.scenario_plan, dirty)
        _prune_local_bindings!(compiled, removed_target_keys, dirty)
        _runtime_performance_finish!(performance, :structural_delta_prepare, started_at)
        return (; compiled, forced_input_binding_keys, forced_call_target_keys,
            previous_temporal_sources, changed_application_ids,
            changed_target_ids=removed_target_keys, local_removal=true)
    end

    input_bindings = similar(compiled.input_bindings, 0)
    sizehint!(input_bindings, length(compiled.input_bindings))
    for binding in compiled.input_bindings
        _with_model_input_binding(_retain_structural_input_binding!, compiled.input_bindings,
            binding, input_bindings, model.registry.objects, dirty, forced_input_binding_keys,
            previous_temporal_sources)
    end
    input_bindings_by_target = _index_model_input_bindings(
        input_bindings, keytype(model.registry.objects),
    )

    call_bindings = similar(compiled.call_bindings, 0)
    sizehint!(call_bindings, length(compiled.call_bindings))
    for binding in compiled.call_bindings
        consumer_id = _index_object_id(model.registry.objects, binding.consumer_id)
        if consumer_id in dirty
            continue
        end
        push!(call_bindings, binding)
    end
    for binding in call_bindings
        _compiled_call_membership_is_observed(binding) || continue
        _sorted_object_ids_intersect_set(binding.callee_object_ids, dirty) ||
            continue
        push!(
            forced_call_target_keys,
            (binding.application_id, binding.consumer_id),
        )
    end
    call_bindings_by_target = _index_model_call_bindings(
        call_bindings, compiled.scenario_plan.call_plans_by_application, keytype(model.registry.objects),
    )
    many_input_binding_cache =
        _many_input_binding_cache(model, input_bindings)

    stripped = CompiledCompositeModel(
        model,
        compiled.scenario_plan,
        compiled.applications,
        compiled.applications_by_id,
        compiled.ordered_applications,
        applications_by_object,
        input_bindings,
        call_bindings,
        input_bindings_by_target,
        call_bindings_by_target,
        _index_dynamic_input_bindings(
            model,
            input_bindings,
            many_input_binding_cache,
        ),
        _index_dynamic_call_bindings(model, call_bindings),
        _index_observed_manual_call_bindings_by_callee_target(
            call_bindings,
            compiled.applications_by_id,
            model.registry.objects,
        ),
        many_input_binding_cache,
        compiled.distributed_outputs,
        compiled.call_owners,
        compiled.application_children,
        compiled.status_views_by_target,
        compiled.status_view_schema,
        changed_application_ids,
        removed_target_keys,
        false,
        compiled.application_order,
        model.revision,
        compiled.execution_generation,
    )
    result = (
        compiled=stripped,
        forced_input_binding_keys=forced_input_binding_keys,
        forced_call_target_keys=forced_call_target_keys,
        previous_temporal_sources=previous_temporal_sources,
        changed_application_ids=changed_application_ids,
        changed_target_ids=removed_target_keys,
        local_removal=false,
    )
    _runtime_performance_finish!(
        performance,
        :structural_delta_prepare,
        started_at,
    )
    return result
end

function _remove_stale_status_views!(
    compiled::CompiledCompositeModel,
    candidate_keys,
)
    for key in candidate_keys
        application_id, target_id = key
        object_id = _index_object_id(compiled.model.registry.objects, target_id)
        application = compiled.applications_by_id[application_id]
        first(
            _sorted_object_id_position(
                application.target_ids,
                object_id,
            ),
        ) && continue
        delete!(compiled.status_views_by_target, (application_id, object_id))
    end
    return compiled
end

function _refresh_scene_call_bindings!(
    model::CompositeModel,
    compiled::CompiledCompositeModel,
    added_applications,
    added_ids,
    forced_call_target_keys,
    reuse_call_index::Bool,
    performance,
)
    applications = compiled.applications
    applications_by_id = compiled.applications_by_id
    applications_by_object = compiled.applications_by_object
    has_calls = !isempty(compiled.scenario_plan.call_plans)
    I = keytype(model.registry.objects)
    K = Tuple{Symbol,I}
    rebuilt_existing_call_targets = _object_key_set(K)
    changed_call_target_keys = _object_key_set(K)
    for (application_id, raw_id) in forced_call_target_keys
        key = (application_id, _index_object_id(model.registry.objects, raw_id))
        push!(rebuilt_existing_call_targets, key)
        push!(changed_call_target_keys, key)
    end
    observed_manual_call_binding_indices_by_callee_target =
        compiled.observed_manual_call_binding_indices_by_callee_target
    if has_calls
        candidate_call_binding_indices = Set{Int}()
        for object_id in added_ids
            _union_selector_candidates!(
                candidate_call_binding_indices,
                compiled.dynamic_call_binding_indices,
                model,
                object_id,
            )
        end
        _runtime_performance_count!(
            performance,
            :selector_call_binding_candidates,
            length(candidate_call_binding_indices),
        )
        for binding_index in candidate_call_binding_indices
            binding = compiled.call_bindings[binding_index]
            _selector_matches_any_object_id(
                model,
                binding.matcher,
                added_ids,
                binding.consumer_id,
                true,
                _default_dependency_scope(model, binding.consumer_id),
            ) || continue
            key = (binding.application_id,
                _index_object_id(model.registry.objects, binding.consumer_id))
            push!(changed_call_target_keys, key)
            extension = key in forced_call_target_keys ?
                        nothing :
                        _append_added_many_call_targets!(
                model,
                binding,
                added_ids,
                applications_by_object,
            )
            if isnothing(extension)
                push!(rebuilt_existing_call_targets, key)
            elseif reuse_call_index
                _extend_observed_manual_call_binding_callee_target_index!(
                    observed_manual_call_binding_indices_by_callee_target,
                    binding,
                    binding_index,
                    extension.previous_object_count,
                    extension.previous_application_count,
                    applications_by_id,
                    applications_by_object,
                )
            end
        end
    end
    new_call_bindings = has_calls ?
                        _compile_model_call_bindings(
        model,
        added_applications,
        ;
        by_object=applications_by_object,
        applications_by_id=applications_by_id,
        plans_by_application=compiled.scenario_plan.call_plans_by_application,
    ) : similar(compiled.call_bindings, 0)
    affected_call_applications = similar(applications, 0)
    if !isempty(rebuilt_existing_call_targets)
        target_ids_by_application = Dict{Symbol,Vector{I}}()
        for (application_id, object_id) in rebuilt_existing_call_targets
            push!(
                get!(
                    target_ids_by_application,
                    application_id,
                    I[],
                ),
                object_id,
            )
        end
        for application_id in sort!(
            collect(keys(target_ids_by_application));
            by=id -> begin
                Base.@inline _with_metadata_entry(
                    application -> application.slot, applications_by_id, id)
            end,
        )
            target_ids = target_ids_by_application[application_id]
            _sort_object_ids!(target_ids)
            Base.@inline _with_metadata_entry(applications_by_id, application_id, target_ids) do application, ids
                push!(affected_call_applications, _partial_model_application(application, ids))
                return nothing
            end
        end
    end
    replacement_call_bindings = isempty(affected_call_applications) ?
                                similar(compiled.call_bindings, 0) :
        _compile_model_call_bindings(
            model,
            affected_call_applications;
            by_object=applications_by_object,
            applications_by_id=applications_by_id,
            plans_by_application=compiled.scenario_plan.call_plans_by_application,
        )
    replacement_call_bindings_by_target = _index_model_call_bindings(
        replacement_call_bindings, compiled.scenario_plan.call_plans_by_application,
        keytype(model.registry.objects),
    )
    call_bindings = compiled.call_bindings
    for key in rebuilt_existing_call_targets
        existing = get(compiled.call_bindings_by_target, key, ())
        replacements = get(replacement_call_bindings_by_target, key, ())
        length(existing) == length(replacements) || error(
            "Incremental hard-call refresh changed the number of declared calls ",
            "for application `$(first(key))` on object `$(_object_id_text(last(key)))`.",
        )
        # Both tuples were indexed against the same ordered declarations by
        # _index_model_call_bindings_for_application!. Reuse that position.
        for slot in eachindex(existing)
            binding = existing[slot]::CompiledModelCallBinding
            replacement = replacements[slot]::CompiledModelCallBinding
            getfield(binding, :plan) === getfield(replacement, :plan) || error(
                "Incremental hard-call refresh changed the declaration at position ",
                slot, " for application `$(first(key))` on object `$(_object_id_text(last(key)))`.",
            )
            binding_index = findfirst(
                candidate -> candidate === binding,
                call_bindings,
            )
            isnothing(binding_index) && error(
                "Incremental hard-call refresh lost the existing compiled binding ",
                "for application `$(first(key))` on object `$(_object_id_text(last(key)))`.",
            )
            object_ids = getfield(binding, :callee_object_ids)::Vector{I}
            updated_ids = getfield(replacement, :callee_object_ids)::Vector{I}
            application_ids = getfield(binding, :callee_application_ids)
            updated_applications = getfield(replacement, :callee_application_ids)
            if object_ids != updated_ids || application_ids != updated_applications
                append!(empty!(object_ids), updated_ids)
                append!(empty!(application_ids), updated_applications)
                _mark_compiled_call_membership_changed!(
                    binding,
                    model.revision,
                )
                reuse_call_index &&
                    _index_observed_manual_call_binding_by_callee_target!(
                        observed_manual_call_binding_indices_by_callee_target,
                        call_bindings[binding_index],
                        binding_index,
                        applications_by_id,
                    )
            end
        end
    end
    append!(call_bindings, new_call_bindings)
    dynamic_call_binding_indices = compiled.dynamic_call_binding_indices
    if !reuse_call_index
        observed_manual_call_binding_indices_by_callee_target =
            _index_observed_manual_call_bindings_by_callee_target(
                call_bindings,
                applications_by_id,
                model.registry.objects,
            )
    end
    first_new_call_binding = length(call_bindings) - length(new_call_bindings) + 1
    for binding_index in first_new_call_binding:length(call_bindings)
        _index_dynamic_call_binding!(
            dynamic_call_binding_indices,
            model,
            call_bindings[binding_index],
            binding_index,
        )
        reuse_call_index &&
            _index_observed_manual_call_binding_by_callee_target!(
                observed_manual_call_binding_indices_by_callee_target,
                call_bindings[binding_index],
                binding_index,
                applications_by_id,
            )
    end
    return new_call_bindings, changed_call_target_keys,
           observed_manual_call_binding_indices_by_callee_target
end

# A replacement can belong to any of the prepared input binding types.
# Keep the admission and store independent of the binding being replaced.
Base.@noinline function _store_rebuilt_input_binding!(
    bindings, changed_bindings, index, replacement, cache, model,
)
    _store_shared_many_input_binding!(cache, model, replacement, 1, only(replacement))
    copyto!(bindings, index, replacement, 1, 1)
    append!(changed_bindings, replacement)
    return nothing
end

# One existing-binding lifecycle operation; admission precedes this worker.
function _refresh_existing_scene_input_binding!(binding::B, index::Int, state::S, admissions) where {B<:CompiledModelInputBinding,S}
    (;
        model, input_bindings, input_bindings_by_target, many_binding_cache,
        changed_bindings, rewired_consumer_ids, affected_temporal_keys, previous_temporal_sources,
        processed_many_sources, previous_shared_many_sources, forced_input_binding_keys, pure_addition,
        writer_rebind_keys, has_writer_rebinds, structural_dirty_ids, applications_by_object, applications_by_id,
        distributed_outputs, added_ids, performance, queued_binding_indices,
        pending_binding_indices,
    ) = state
    consumer_id = _index_object_id(model.registry.objects, binding.consumer_id)
    source_ids = _input_binding_source_ids(model.registry.objects, binding.source_ids)
    binding_key = (binding.application_id, consumer_id, binding.input)
    force_rebuild = !isempty(forced_input_binding_keys) &&
                    binding_key in forced_input_binding_keys
    if !force_rebuild &&
       binding.multiplicity == :many &&
       haskey(processed_many_sources, binding.source_ids)
        if binding.carrier_hint == :temporal_stream
            key = (binding.application_id, consumer_id)
            push!(affected_temporal_keys, key)
            previous_temporal_sources[(
                key...,
                binding.input,
            )] = previous_shared_many_sources[binding.source_ids]
        end
        return false
    end
    previous_source_ids = binding.carrier_hint == :temporal_stream ?
                          copy(source_ids) :
                          empty(source_ids)
    binding.multiplicity == :many &&
        binding.carrier_hint == :temporal_stream &&
        (previous_shared_many_sources[binding.source_ids] = copy(source_ids))
    default_scope = _default_dependency_scope(model, consumer_id)
    if !pure_addition &&
       (!has_writer_rebinds || !(binding_key in writer_rebind_keys))
        structural_update = _update_structural_many_sources!(
            model,
            binding,
            structural_dirty_ids,
            applications_by_object,
            applications_by_id,
            distributed_outputs,
        )
        if structural_update != :fallback
            processed_many_sources[binding.source_ids] = nothing
            return false
        end
    end
    if !force_rebuild && binding.multiplicity != :many
        _selector_matches_any_object_id(
            model,
            binding.matcher,
            added_ids,
            consumer_id,
            true,
            default_scope,
        ) || return false
    end
    prepared = _pending_input_update(admissions, index)
    appended_sources = if !isnothing(prepared) && first(prepared) === :append && !force_rebuild
        delta = admissions.bindings[last(prepared)]
        Base.@inline _with_model_input_binding(admissions.bindings, delta) do admitted
            _apply_added_many_sources!(binding, admitted, performance)
        end
    elseif !isnothing(prepared) && first(prepared) === :unchanged && !force_rebuild
        true
    elseif !isnothing(prepared) || force_rebuild
        false
    else
        _append_added_many_sources!(
            model,
            binding,
            added_ids,
            applications_by_object,
            applications_by_id,
            distributed_outputs,
            ;
            performance=performance,
        )
    end
    if appended_sources
        if binding.carrier_hint == :temporal_stream &&
           previous_source_ids != binding.source_ids
            key = (binding.application_id, consumer_id)
            push!(affected_temporal_keys, key)
            previous_temporal_sources[(
                key...,
                binding.input,
            )] = previous_source_ids
        end
        processed_many_sources[binding.source_ids] = nothing
        return false
    end
    # The reverse selector index keeps only one representative for a
    # same-rate `Many(...)` group whose mutable source storage is shared.
    # Appending updates every consumer at once. A rebuild replaces the
    # carrier, however, so enqueue every member of that exact identity
    # group and rewire them through the existing general path.
    for shared_index in _shared_same_rate_many_binding_indices(
        input_bindings,
        binding,
    )
        shared_index in queued_binding_indices && continue
        push!(queued_binding_indices, shared_index)
        push!(pending_binding_indices, shared_index)
    end
    application = applications_by_id[binding.application_id]
    replacement = similar(input_bindings, 0)
    if !isnothing(prepared) && first(prepared) === :replace
        push!(replacement, admissions.bindings[last(prepared)])
    else
        _resolve_materialize_input_route!(
            replacement,
            model,
            application.id,
            application.process,
            consumer_id,
            binding.plan,
            applications_by_object,
            applications_by_id,
            nothing,
            distributed_outputs,
        )
    end
    old_cache_key = _many_binding_share_key(many_binding_cache, model, binding)
    if !isnothing(old_cache_key) &&
       get(many_binding_cache.by_query, old_cache_key, nothing) === binding
        delete!(many_binding_cache.by_query, old_cache_key)
    end
    _store_rebuilt_input_binding!(
        input_bindings, changed_bindings, index, replacement, many_binding_cache, model,
    )
    push!(rewired_consumer_ids, consumer_id)
    if binding.carrier_hint == :temporal_stream
        key = (binding.application_id, consumer_id)
        push!(affected_temporal_keys, key)
        previous_temporal_sources[(
            key...,
            binding.input,
        )] = previous_source_ids
    end
    target = (binding.application_id, consumer_id)
    # Replace the membership container so shallow diagnostic snapshots retain
    # the previous bindings, while all unmodified binding/carrier objects stay shared.
    members = get(input_bindings_by_target, target) do
        valtype(typeof(input_bindings_by_target))()
    end
    updated = copy(members)
    for i in eachindex(members)
        members[i] === binding && copyto!(updated, i, input_bindings, index, 1)
    end
    input_bindings_by_target[target] = updated
    return true
end

Base.@noinline function _lifecycle_target_count_error(application_id::Symbol,
    target_count::Int, selector::String,
)
    throw(ErrorException("Lifecycle refresh left application `" * String(application_id) *
        "` with " * string(target_count) * " targets for " * selector * " selector."))
end

function _extend_compiled_scene(
    model::CompositeModel,
    compiled::CompiledCompositeModel,
    added_objects;
    forced_input_binding_keys=_input_binding_key_set(model.registry.objects),
    forced_call_target_keys=_object_key_set(Tuple{Symbol,keytype(model.registry.objects)}),
    previous_views=compiled.status_views_by_target,
    previous_temporal_sources_seed=_previous_temporal_source_storage(model),
    changed_application_ids_seed=Set{Symbol}(),
    changed_target_ids_seed=_object_key_set(Tuple{Symbol,keytype(model.registry.objects)}),
    pure_addition::Bool=true,
    local_removal::Bool=false,
    structural_dirty_ids=ObjectId[],
    performance=nothing,
)
    I = keytype(model.registry.objects)
    added_ids = I[]
    for raw_id in added_objects
        object_id = _index_object_id(model.registry.objects, raw_id)
        haskey(model.registry.objects, object_id) || continue
        push!(added_ids, object_id)
    end
    started_at = _runtime_performance_start(performance)
    new_targets = _new_application_targets(
        model,
        compiled,
        added_ids,
        performance,
    )
    applications = compiled.applications
    applications_by_id = compiled.applications_by_id
    new_target_application_ids = sort!(
        collect(keys(new_targets));
        by=application_id -> begin
            Base.@inline _with_metadata_entry(applications_by_id, application_id) do application
                application.slot
            end
        end,
    )
    for application_id in new_target_application_ids
        Base.@inline _with_metadata_entry(applications_by_id, application_id) do application
            _insert_sorted_object_ids!(
                application.target_ids,
                new_targets[application.id],
            )
            return nothing
        end
    end
    changed_application_ids = union(
        Set(new_target_application_ids),
        changed_application_ids_seed,
    )
    for application_id in changed_application_ids
        Base.@inline _with_metadata_entry(applications_by_id, application_id) do application
            if application.id in changed_application_ids_seed
                target_count = length(application.target_ids)
                if application.applies_to isa One && target_count != 1
                    _lifecycle_target_count_error(application.id, target_count, "a `One`")
                elseif application.applies_to isa OptionalOne && target_count > 1
                    _lifecycle_target_count_error(application.id, target_count, "an `OptionalOne`")
                end
            end
            return nothing
        end
    end
    applications_by_object = compiled.applications_by_object
    for application_id in new_target_application_ids
        Base.@inline _with_metadata_entry(applications_by_id, application_id) do application
            for object_id in new_targets[application.id]
                push!(get!(applications_by_object, object_id, Any[]), application)
            end
            return nothing
        end
    end
    added_applications = CompiledModelApplication[]
    for application_id in new_target_application_ids
        Base.@inline _with_metadata_entry(applications_by_id, application_id) do application
            push!(added_applications,
                _partial_model_application(application, new_targets[application.id]))
            return nothing
        end
    end
    candidate_binding_indices = Set{Int}()
    for target_id in added_ids
        object_id = _index_object_id(model.registry.objects, target_id)
        _union_selector_candidates!(
            candidate_binding_indices,
            compiled.dynamic_input_binding_indices,
            model,
            object_id,
        )
    end
    staged = _new_consumer_input_storage(compiled, model, added_applications, added_ids, pure_addition, candidate_binding_indices)
    before_publish!(outputs, destinations, output_applications=added_applications) =
        _stage_added_scene_inputs!(compiled, model, added_applications, output_applications,
            outputs, destinations, staged, performance)
    manual_application_ids = compiled.scenario_plan.manual_application_ids
    distributed_outputs, changed_distributed_output_target_ids, changed_writers_by_variable = try
        _validate_model_writers_for_objects!(compiled, added_ids)
        _refresh_model_distributed_outputs(
            model,
            compiled.distributed_outputs,
            applications,
            applications_by_id,
            manual_application_ids,
            compiled.scenario_plan.distributed_output_plans,
            added_ids,
            new_targets,
            pure_addition, before_publish!,
        )
    catch
        _discard_added_memberships!(compiled, new_targets)
        rethrow()
    end
    for (application_id, raw_id) in changed_distributed_output_target_ids
        object_id = _index_object_id(model.registry.objects, raw_id)
        push!(changed_target_ids_seed, (application_id, object_id))
        push!(changed_application_ids_seed, application_id)
    end
    _runtime_performance_finish!(
        performance,
        :application_target_refresh,
        started_at,
    )

    started_at = _runtime_performance_start(performance)
    new_call_bindings, changed_call_target_keys, observed_manual_call_binding_indices_by_callee_target =
        _refresh_scene_call_bindings!(
            model,
            compiled,
            added_applications,
            added_ids,
            forced_call_target_keys,
            pure_addition || local_removal,
            performance,
        )
    call_bindings = compiled.call_bindings
    dynamic_call_binding_indices = compiled.dynamic_call_binding_indices
    _runtime_performance_finish!(
        performance,
        :call_binding_refresh,
        started_at,
    )

    started_at = _runtime_performance_start(performance)
    # Preserve the vector's amortized reserve across lifecycle barriers.
    # An exact size hint can shrink and copy unchanged existing bindings.
    input_bindings = compiled.input_bindings
    input_bindings_by_target = compiled.input_bindings_by_target
    many_binding_cache = compiled.many_input_binding_cache
    changed_bindings = similar(input_bindings, 0)
    rewired_consumer_ids = Set{ObjectId}()
    affected_temporal_keys = _object_key_set(Tuple{Symbol,I})
    previous_temporal_sources = copy(previous_temporal_sources_seed)
    processed_many_sources = IdDict{Any,Nothing}()
    previous_shared_many_sources = IdDict{Any,Vector{I}}()
    rebuild_dynamic_input_index = !pure_addition && !local_removal
    # Keep one key schema; the inactive alias is never queried as writer evidence.
    writer_rebind_keys = forced_input_binding_keys
    has_writer_rebinds = false
    if !isnothing(changed_writers_by_variable)
        rebinds = pure_addition ? forced_input_binding_keys : empty(forced_input_binding_keys)
        _force_distributed_producer_rebinds!(
            rebinds,
            model,
            input_bindings,
            changed_writers_by_variable,
        )
        if !pure_addition
            union!(forced_input_binding_keys, rebinds)
            writer_rebind_keys = rebinds
            has_writer_rebinds = true
        end
    end
    if !isempty(forced_input_binding_keys)
        for (binding_index, binding) in pairs(input_bindings)
            consumer_id = _index_object_id(model.registry.objects, binding.consumer_id)
            key = (binding.application_id, consumer_id, binding.input)
            key in forced_input_binding_keys &&
                push!(candidate_binding_indices, binding_index)
        end
    end
    _runtime_performance_count!(
        performance,
        :selector_input_binding_candidates,
        length(candidate_binding_indices),
    )
    queued_binding_indices = copy(candidate_binding_indices)
    pending_binding_indices = sort!(collect(candidate_binding_indices))
    pending_binding_position = 1
    admissions = isnothing(staged) ? nothing : staged.existing
    binding_refresh = (;
        model, input_bindings, input_bindings_by_target, many_binding_cache,
        changed_bindings, rewired_consumer_ids, affected_temporal_keys, previous_temporal_sources,
        processed_many_sources, previous_shared_many_sources, forced_input_binding_keys, pure_addition,
        writer_rebind_keys, has_writer_rebinds, structural_dirty_ids, applications_by_object, applications_by_id,
        distributed_outputs, added_ids, performance, queued_binding_indices,
        pending_binding_indices,
    )
    while pending_binding_position <= length(pending_binding_indices)
        index = pending_binding_indices[pending_binding_position]
        pending_binding_position += 1
        raw_binding = input_bindings[index]
        rebuilt = Base.@inline _with_model_input_binding(
            _refresh_existing_scene_input_binding!, input_bindings,
            raw_binding, index, binding_refresh, admissions,
        )
        rebuild_dynamic_input_index |= rebuilt
    end
    previous_binding_count = length(input_bindings)
    recorder = _AddedConsumerInputBindings(
        model, many_binding_cache, changed_bindings, input_bindings_by_target,
    )
    _publish_added_consumer_bindings!(recorder, input_bindings, staged, model,
        many_binding_cache, previous_binding_count)
    dynamic_input_binding_indices = if rebuild_dynamic_input_index
        many_binding_cache =
            _many_input_binding_cache(model, input_bindings)
        _index_dynamic_input_bindings(
            model,
            input_bindings,
            many_binding_cache,
        )
    else
        index = compiled.dynamic_input_binding_indices
        for binding_index in (previous_binding_count + 1):length(input_bindings)
            _with_model_input_binding(
                _index_dynamic_input_binding!, input_bindings, input_bindings[binding_index],
                index, model, binding_index,
                many_binding_cache,
            )
        end
        index
    end

    affected_input_applications = if pure_addition ||
                                     isempty(rewired_consumer_ids)
        added_applications
    else
        rewired_applications = copy(added_applications)
        targets_by_application = Dict{Symbol,Vector{I}}()
        for raw_id in rewired_consumer_ids
            object_id = _index_object_id(model.registry.objects, raw_id)
            slots = _application_membership_slots(compiled, object_id)
            for name in _application_membership_names(slots)
                push!(get!(targets_by_application, name, I[]), object_id)
            end
        end
        for application_id in sort!(
            collect(keys(targets_by_application));
            by=id -> begin
                Base.@inline _with_metadata_entry(applications_by_id, id) do application
                    application.slot
                end
            end,
        )
            Base.@inline _with_metadata_entry(applications_by_id, application_id) do application
                target_ids = targets_by_application[application_id]
                _sort_object_ids!(target_ids)
                push!(
                    rewired_applications,
                    _partial_model_application(application, target_ids),
                )
                return nothing
            end
        end
        rewired_applications
    end
    final_input_references = _model_input_status_references(
        model.registry.objects, changed_bindings)
    _prepare_model_input_statuses_batched!(
        model,
        affected_input_applications,
        applications_by_id,
        changed_bindings;
        final_references=final_input_references,
        performance=performance,
    )
    _validate_model_required_inputs!(
        model,
        affected_input_applications,
        applications_by_id,
        changed_bindings,
    )
    _runtime_performance_finish!(
        performance,
        :input_binding_refresh,
        started_at,
    )
    call_bindings_by_target = compiled.call_bindings_by_target
    isempty(new_call_bindings) || _index_model_call_bindings!(
        call_bindings_by_target, new_call_bindings, compiled.scenario_plan.call_plans_by_application,
        keytype(model.registry.objects),
    )
    call_owners = compiled.scenario_plan.call_owners
    application_children = compiled.scenario_plan.application_children
    application_order = compiled.scenario_plan.application_order
    started_at = _runtime_performance_start(performance)
    rebuilt_views = _extend_model_status_views!(
        model,
        compiled,
        applications,
        applications_by_id,
        input_bindings_by_target,
        application_order,
        new_targets,
        rewired_consumer_ids,
        affected_temporal_keys,
        previous_temporal_sources,
        distributed_outputs,
        previous_views,
    )
    status_views_by_target = compiled.status_views_by_target
    _runtime_performance_finish!(
        performance,
        :status_view_refresh,
        started_at,
    )
    # Keep the published owner's storage type, while admitting each incoming
    # identity before constructing the key consumed by its Set operations.
    changed_execution_target_ids = _object_key_set(Tuple{Symbol,I})
    # A reference can be replaced on an existing organ during growth. An
    # execution target must use the same view that was just rebuilt for it.
    for incoming in (rebuilt_views, affected_temporal_keys, changed_target_ids_seed, changed_call_target_keys)
        for (application_id, raw_id) in incoming
            object_id = _index_object_id(model.registry.objects, raw_id)
            push!(changed_execution_target_ids, (application_id, object_id))
        end
    end
    Key = Tuple{Symbol,I}
    changed_manual_target_ids = _object_key_set(Key)
    for (application_id, raw_id) in changed_execution_target_ids
        application_id in manual_application_ids || continue
        object_id = _index_object_id(model.registry.objects, raw_id)
        push!(changed_manual_target_ids, (application_id, object_id))
    end
    union!(
        changed_manual_target_ids,
        _changed_previous_time_step_targets(
            model.registry.objects,
            previous_temporal_sources,
            status_views_by_target,
            input_bindings,
            input_bindings_by_target,
        ),
    )
    _propagate_changed_manual_call_owners!(
        model.registry.objects,
        changed_execution_target_ids,
        changed_manual_target_ids,
        call_bindings,
        observed_manual_call_binding_indices_by_callee_target,
        performance,
    )
    changed_execution_application_ids = Set(
        first(key) for key in changed_execution_target_ids
    )
    union!(
        changed_execution_application_ids,
        changed_application_ids_seed,
    )
    status_view_refresh_is_pure_addition = pure_addition
    return CompiledCompositeModel(
        model,
        compiled.scenario_plan,
        applications,
        applications_by_id,
        compiled.ordered_applications,
        applications_by_object,
        input_bindings,
        call_bindings,
        input_bindings_by_target,
        call_bindings_by_target,
        dynamic_input_binding_indices,
        dynamic_call_binding_indices,
        observed_manual_call_binding_indices_by_callee_target,
        many_binding_cache,
        distributed_outputs,
        call_owners,
        application_children,
        status_views_by_target,
        compiled.status_view_schema,
        changed_execution_application_ids,
        changed_execution_target_ids,
        status_view_refresh_is_pure_addition,
        application_order,
        model.revision,
        compiled.execution_generation,
    )
end

function _validate_model_call_cadence!(
    caller,
    callee,
    call,
    timeline,
    mode::Symbol=:manual,
)
    # A call-only target with no model/scenario cadence declaration inherits
    # the cadence of its parent call. An explicit target cadence is a
    # scientific contract and must match the caller.
    mode === :manual &&
        _runtime_clock_source_for_spec(callee.spec) == :environment_base_step &&
        return nothing
    same_dt = isapprox(
        float(caller.clock.dt),
        float(callee.clock.dt);
        atol=1.0e-9,
        rtol=0.0,
    )
    same_phase = isapprox(
        float(caller.clock.phase),
        float(callee.clock.phase);
        atol=1.0e-9,
        rtol=0.0,
    )
    same_dt && same_phase && return nothing
    caller_seconds = float(caller.clock.dt) * timeline.base_step_seconds
    callee_seconds = float(callee.clock.dt) * timeline.base_step_seconds
    error(
        "Hard call `$(call)` from application `$(caller.id)` to ",
        "application `$(callee.id)` has incompatible cadence: caller=",
        "$(caller_seconds) seconds (phase=$(caller.clock.phase)), target=",
        "$(callee_seconds) seconds (phase=$(callee.clock.phase)). ",
        mode === :initializer ?
        "Initializer callers and their normally scheduled targets require exactly " *
        "matching cadence and phase." :
        "Use matching `ModelSpec(...; every=...)` declarations or omit `every` on the " *
        "manual-call-only target so it inherits the parent call cadence."
    )
end

function _validate_model_call_plan_cadences!(applications, call_plans, timeline)
    applications_by_id = _applications_by_id(applications)
    for plan in call_plans
        caller = applications_by_id[plan.application_id]
        for callee_id in plan.potential_callee_application_ids
            callee = applications_by_id[callee_id]
            _validate_model_call_cadence!(
                caller,
                callee,
                _compiled_call_name(plan),
                timeline,
                _compiled_call_mode(plan),
            )
        end
    end
    return nothing
end

function _initialization_effective_value(
    model::CompositeModel,
    status_views,
    application_id::Symbol,
    object_id::ObjectId,
    variable::Symbol,
)
    view = get(
        status_views,
        (application_id, object_id),
        nothing,
    )
    if !isnothing(view) && hasproperty(view.status, variable)
        return true, view.status[variable]
    end
    status = _model_object(model, object_id).status
    if status isa Status && hasproperty(status, variable)
        return true, status[variable]
    end
    return false, nothing
end

function _initialization_conversion_record(
    model::CompositeModel,
    application_id,
    object_id::ObjectId,
    variable::Symbol,
    origins,
)
    for origin in origins
        record = get(
            model.status_conversion_records,
            _status_conversion_record_key(
                variable;
                object_id=object_id,
                application_id=application_id,
                origin=origin,
            ),
            nothing,
        )
        record isa StatusConversionRecord && return record
    end
    record = get(
        model.status_conversion_records,
        _status_conversion_record_key(
            variable;
            object_id=object_id,
            origin=:supplied_status,
        ),
        nothing,
    )
    return record isa StatusConversionRecord ? record : nothing
end

function _initialization_conversion_fields(
    model::CompositeModel,
    status_views,
    application_id::Symbol,
    object_id::ObjectId,
    variable::Symbol;
    declared_type=nothing,
    origins=(),
)
    record = _initialization_conversion_record(
        model,
        application_id,
        object_id,
        variable,
        origins,
    )
    has_effective, effective = _initialization_effective_value(
        model,
        status_views,
        application_id,
        object_id,
        variable,
    )
    effective_type = has_effective ? typeof(effective) : nothing
    original_type = isnothing(record) ? effective_type : record.original_type
    return (
        declared_type=declared_type,
        original_type=original_type,
        transformed_type=isnothing(record) ? original_type : record.transformed_type,
        effective_type=effective_type,
        status_transform_applied=!isnothing(record) && record.transform_applied,
        status_transform_changed=!isnothing(record) && record.transform_changed,
        type_mapping_applied=!isnothing(record) && record.mapping_applied,
        type_mapping_changed=!isnothing(record) && record.mapping_changed,
        type_mapping_rule=isnothing(record) ? nothing : record.mapping_rule,
    )
end

_no_initialization_conversion_fields(; declared_type=nothing) = (
    declared_type=declared_type,
    original_type=nothing,
    transformed_type=nothing,
    effective_type=nothing,
    status_transform_applied=false,
    status_transform_changed=false,
    type_mapping_applied=false,
    type_mapping_changed=false,
    type_mapping_rule=nothing,
)

"""
    explain_initialization(model::CompositeModel)

Return structured rows describing how every application variable is
initialized. `disposition` is one of:

- `:supplied`: present on the object's status before compilation;
- `:generated`: created from a model output declaration;
- `:producer_bound`: connected through an explicit or inferred `inputs` binding;
- `:environment_bound`: provided by the selected environment backend;
- `:unresolved`: still requires user or scenario configuration.

Unlike [`compile_composite_model`](@ref), this report does not fail solely because a
required status or environment value is unresolved. Selector, writer, call,
and other invalid configuration errors remain errors.
"""
function explain_initialization(model::CompositeModel)
    # Read captured failures without refreshing/mutating the caller's caches.
    preparation = getfield(model, :scenario_plan_cache)
    if preparation isa ScenarioPreparation && _authored_specs_match(preparation, model)
        _validate_authored_scenario(preparation)
    end
    report = compile_model_report(model)
    _validate_authored_scenario(_scenario_preparation(report.model))
    for diagnostic in report.diagnostics
        diagnostic.code in (:unresolved_required_input, :unresolved_environment_input) && continue
        diagnostic.severity === :error && error(diagnostic.message)
    end
    return _explain_initialization(report)
end

# Required membership comes from the exact declaration-type witnesses; the
# literal tuple keeps declaration order at any width without replaying inputs_.
@generated function _required_input_names_from_types(::NamedTuple{Names,Types}) where {Names,Types}
    required = Tuple(name for (name, declaration) in zip(Names, fieldtypes(Types))
        if declaration <: Type{<:Required})
    return QuoteNode(required)
end

_required_input_names(ports) =
    _required_input_names_from_types(_authored_metadata_value(ports.input_declaration_types))

function _initialization_required_input_schema(application)
    ports = _application_ports(application)
    required = Dict{Symbol,Required}()
    for name in _required_input_names(ports)
        required[name] = Required(getproperty(ports.input_types, name))
    end
    return required
end

# One row algorithm serves full public explanations and the captured Required
# preflight. The latter reads names/types/bindings only, never declaration values.
function _explain_initialization(model, applications, input_bindings,
    status_views, supplied, environment_binding_records; required_only::Bool=false)
    bindings = Dict(
        (binding.application_id, binding.consumer_id, binding.input) => binding
        for binding in input_bindings
    )

    environment_bindings = Dict(
        (binding.application_id, binding.object_id) => binding
        for binding in environment_binding_records
    )

    rows = NamedTuple[]
    for application in applications
        model_outputs = required_only ? NamedTuple() : _local_output_schema(application.spec)
        environment_model_outputs = required_only ? NamedTuple() : _model_environment_output_schema(application)
        model_inputs = required_only ? _initialization_required_input_schema(application) :
                       _model_input_schema(application)
        environment_inputs = required_only ? NamedTuple() : _model_environment_input_schema(application)
        generated = Set(Symbol.(keys(model_outputs)))
        for object_id in application.target_ids
            for variable in sort!(collect(generated); by=string)
                default_value = getproperty(model_outputs, variable)
                conversion = _initialization_conversion_fields(
                    model,
                    status_views,
                    application.id,
                    object_id,
                    variable;
                    declared_type=typeof(default_value),
                    origins=(
                        :model_output_default,
                        :stream_only_private_default,
                    ),
                )
                push!(rows, (
                    application_id=application.id,
                    object_id=object_id.value,
                    variable=variable,
                    role=:output,
                    disposition=:generated,
                    source_application_ids=Symbol[],
                    source_object_ids=Any[],
                    source_variable=nothing,
                    origin=:model_output,
                    expected_type=typeof(default_value),
                    default_value=default_value,
                    provided_type=nothing,
                    conversion...,
                    detail=nothing,
                ))
            end
            for variable in sort!(Symbol.(collect(keys(environment_model_outputs))); by=string)
                default_value = getproperty(environment_model_outputs, variable)
                conversion = _no_initialization_conversion_fields(
                    ; declared_type=typeof(default_value),
                )
                push!(rows, (
                    application_id=application.id,
                    object_id=object_id.value,
                    variable=variable,
                    role=:environment_output,
                    disposition=:declared,
                    source_application_ids=Symbol[],
                    source_object_ids=Any[],
                    source_variable=nothing,
                    origin=:environment_commit,
                    expected_type=typeof(default_value),
                    default_value=default_value,
                    provided_type=nothing,
                    conversion...,
                    detail=nothing,
                ))
            end
            for variable in sort!(Symbol.(collect(keys(model_inputs))); by=string)
                key = (application.id, object_id, variable)
                binding = get(bindings, key, nothing)
                declaration = model_inputs[variable]
                binding_resolved =
                    !isnothing(binding) &&
                    !(binding.carrier_hint == :optional_default &&
                      isnothing(binding.carrier))
                missing_previous_initial =
                    binding_resolved &&
                    binding.policy isa PreviousTimeStep &&
                    declaration isa Required &&
                    !(variable in get(supplied, object_id, Set{Symbol}()))
                disposition = if missing_previous_initial
                    :required
                elseif binding_resolved
                    :producer_bound
                elseif variable in get(supplied, object_id, Set{Symbol}())
                    :supplied
                elseif declaration isa Default
                    :defaulted
                else
                    :required
                end
                default_value =
                    declaration isa Default ? declaration.value : nothing
                object = _model_object(model, object_id)
                provided_type = if disposition == :supplied
                    typeof(getproperty(object.status, variable))
                else
                    nothing
                end
                conversion = _initialization_conversion_fields(
                    model,
                    status_views,
                    application.id,
                    object_id,
                    variable;
                    declared_type=declaration isa Default ?
                                  typeof(default_value) :
                                  _input_expected_type(declaration),
                    origins=(:model_input_default,),
                )
                push!(rows, (
                    application_id=application.id,
                    object_id=object_id.value,
                    variable=variable,
                    role=:input,
                    disposition=disposition,
                    source_application_ids=binding_resolved ?
                                           copy(binding.source_application_ids) :
                                           Symbol[],
                    source_object_ids=binding_resolved ?
                                      [id.value for id in binding.source_ids] :
                                      Any[],
                    source_variable=binding_resolved ? binding.source_var : nothing,
                    origin=binding_resolved ?
                           binding.origin :
                           (disposition == :supplied ? :status :
                            disposition == :defaulted ? :model_default : :missing),
                    declaration=declaration isa Required ? :required : :defaulted,
                    expected_type=_input_expected_type(declaration),
                    default_value=default_value,
                    provided_type=provided_type,
                    conversion...,
                    detail=disposition == :required ?
                           "Provide `$(variable)` on object `$(_object_id_text(object_id))` Status or add `inputs=(:$(variable) => ..., )` to application `$(application.id)`." :
                           nothing,
                ))
            end
            for variable in sort!(collect(_model_environment_input_names(application)); by=string)
                environment_binding = get(
                    environment_bindings,
                    (application.id, object_id),
                    nothing,
                )
                source = get(
                    _environment_source_overrides(application.spec),
                    variable,
                    variable,
                )
                available = isnothing(environment_binding) ?
                            Set{Symbol}() :
                            environment_variables(environment_binding.backend)
                bound = isnothing(available) || Symbol(source) in available
                default_value = required_only ? nothing : getproperty(environment_inputs, variable)
                conversion = _no_initialization_conversion_fields(
                    ; declared_type=required_only ? nothing : typeof(default_value),
                )
                push!(rows, (
                    application_id=application.id,
                    object_id=object_id.value,
                    variable=variable,
                    role=:environment_input,
                    disposition=bound ? :environment_bound : :unresolved,
                    source_application_ids=Symbol[],
                    source_object_ids=Any[],
                    source_variable=Symbol(source),
                    origin=:environment,
                    expected_type=required_only ? nothing : typeof(default_value),
                    default_value=default_value,
                    provided_type=nothing,
                    conversion...,
                    detail=bound ? nothing :
                           "Environment source `$(source)` is not available for this application/object.",
                ))
            end
        end
    end
    sort!(rows; by=row -> (
        string(row.application_id),
        string(row.object_id),
        string(row.role),
        string(row.variable),
    ))
    return rows
end

function _compile_model_applications(model::CompositeModel, timeline)
    recipes = _authored_application_recipes(_scenario_preparation(model))
    return _resolve_application_recipes(model, recipes, timeline)
end

function _resolve_application_recipes(
    model::CompositeModel, recipes::Tuple, timeline; on_environment_error=nothing,
)
    I = keytype(model.registry.objects)
    applications = CompiledModelApplication{<:CompiledApplicationPlan,I}[]
    for recipe in recipes
        target_matcher = _resolve_selector_matcher(model, recipe.target_matcher)
        selector = applies_to(recipe.spec)
        target_ids = _application_target_ids(model, _resolve_object_ids(model, selector, target_matcher))
        sizehint!(target_ids, length(target_ids) + 1)
        spec = _model_spec_with_environment_hints(
            model, recipe.spec, _model_application_hint_scale(model, target_ids),
            recipe.environment_hint, recipe.ports.environment_inputs;
            on_error=on_environment_error,
        )
        _validate_compiled_object_overrides!(spec, target_ids, recipe.id)
        push!(applications, CompiledModelApplication(
            CompiledApplicationPlan(
                recipe.slot, recipe.id, spec, recipe.process, recipe.name,
                selector, target_matcher, timestep(spec),
                _model_application_clock(model, spec, target_ids, timeline),
                recipe.ports, recipe.call_plans,
            ),
            target_ids,
        ))
    end
    return applications
end

function _model_spec_with_environment_hints(
    model::CompositeModel, spec, scale::Symbol, authored_hint, environment_input_names;
    on_error=nothing,
)
    hint = _normalize_environment_hint(scale, process(spec), authored_hint)

    current_bindings = environment_bindings(spec)
    has_explicit_bindings = !(current_bindings isa NamedTuple && isempty(keys(current_bindings)))
    new_bindings = has_explicit_bindings || isnothing(hint.bindings) ? current_bindings : hint.bindings
    new_bindings = _model_environment_bindings_with_environment_sources(
        spec, new_bindings, environment_input_names; on_error,
    )
    # Only the diagnostic consumer records a rejected configuration and keeps
    # its actual authored spec visible. Strict compilation throws below.
    isnothing(new_bindings) && return spec

    current_window = environment_window(spec)
    new_window = isnothing(current_window) && !isnothing(hint.window) ? hint.window : current_window

    (new_bindings === current_bindings && new_window === current_window) && return spec
    return _model_spec_with_environment_settings(
        spec;
        environment_bindings=new_bindings,
        environment_window=new_window,
    )
end

function _model_environment_bindings_with_environment_sources(
    spec, bindings, environment_input_names; on_error=nothing,
)
    sources = _environment_source_overrides(spec)
    isempty(keys(sources)) && return bindings

    bindings = bindings isa NamedTuple ? bindings : NamedTuple()
    model_inputs = Set(_authored_port_names(environment_input_names))
    unknown = Symbol[target for target in keys(sources) if !(Symbol(target) in model_inputs)]
    if !isempty(unknown)
        message = string(
            "`Environment(; sources=...)` for process `$(process(spec))` contains ",
            "unknown model-facing environment input(s) `$(Tuple(unknown))`. Declared ",
            "`environment_inputs_` are `$(Tuple(sort!(collect(model_inputs); by=string)))`."
        )
        isnothing(on_error) && error(message)
        on_error(ErrorException(message))
        return nothing
    end

    targets = Symbol[Symbol(target) for target in keys(bindings)]
    for target in keys(sources)
        target = Symbol(target)
        target in targets || push!(targets, target)
    end

    resolved = Pair{Symbol,Any}[]
    for target in targets
        rule = haskey(bindings, target) ?
               _normalize_environment_binding_rule(target, bindings[target], _normalize_environment_reducer) :
               (source=target, reducer=PlantMeteo.MeanWeighted())
        source = haskey(sources, target) ? Symbol(sources[target]) : rule.source
        push!(resolved, target => (source=source, reducer=rule.reducer))
    end
    return (; resolved...)
end

function _validate_compiled_object_overrides!(spec, target_ids, application_id::Symbol)
    model = model_(spec)
    model isa ObjectModelOverrides || return nothing
    target_set = Set(target_ids)
    unmatched = ObjectId[id for id in keys(model.variants) if !(id in target_set)]
    isempty(unmatched) || error(
        "Object override(s) `$([id.value for id in unmatched])` for application ",
        "`$(application_id)` do not match its `on=...` target set."
    )
    return nothing
end

_application_model_overrides(application) =
    model_(application.spec) isa ObjectModelOverrides ? model_(application.spec).variants : nothing

function _application_default_model(application)
    model = model_(application.spec)
    return model isa ObjectModelOverrides ? _object_override_base(model) : model
end

function _application_model(application, object_id::ObjectId)
    return _with_application_variant((model, ports) -> model, application, object_id)
end

@inline function _with_application_variant(f::F, application, object_id::ObjectId,
    args::Vararg{Any,N},
) where {F,N}
    model = model_(application.spec)
    if model isa ObjectModelOverrides
        owner = model.variants
        slot = get(owner.object_slots, object_id, 1)
        return Base.@inline _with_metadata_entry(_call_application_variant,
            owner.entries, slot, f, args...)
    end
    return f(model, _application_ports(application), args...)
end

@inline _call_application_variant(entry, f::F, args::Vararg{Any,N}) where {F,N} =
    f(entry.model, entry.ports, args...)

@inline function _foreach_application_variant(f::F, application,
    args::Vararg{Any,N},
) where {F,N}
    model = model_(application.spec)
    if model isa ObjectModelOverrides
        return _foreach_configured_variant(f, model.variants.entries, args...)
    end
    f(model, _application_ports(application), args...)
    return nothing
end
_foreach_configured_variant(f, ::Tuple{}, args::Vararg{Any,N}) where {N} = nothing
function _foreach_configured_variant(f::F, entries::Tuple, args::Vararg{Any,N}) where {F,N}
    entry = first(entries)
    f(entry.model, entry.ports, args...)
    return _foreach_configured_variant(f, Base.tail(entries), args...)
end

function _read_application_defaults(model, kind::Val{:inputs}, ports)
    schema = Base.@inline _admit_authored_port_schema(inputs_(model),
        _authored_metadata_value(ports.input_declaration_types), kind)
    return _input_default_values(schema)
end
function _read_application_defaults(model, kind::Val{:outputs}, ports)
    schema = Base.@inline _admit_authored_port_schema(outputs_(model),
        _authored_metadata_value(ports.output_declaration_types), kind)
    return NamedTuple{_prepared_local_output_names(ports)}(schema)
end
_prepared_local_output_names(ports::AuthoredPortInventory) = ports.outputs.local_names
_prepared_local_output_names(ports::NamedTuple) = fieldnames(ports.defaults_types.outputs)
_variant_defaults_type(ports, ::Val{:outputs}) = ports.defaults_types.outputs
_variant_defaults_type(ports, ::Val{:inputs}) = ports.defaults_types.inputs

function _application_default_schemas(application, kind)
    model = model_(application.spec)
    return model isa ObjectModelOverrides ? IdDict{AbstractModel,NamedTuple}() :
        _read_application_defaults(model, kind, _application_ports(application))
end
@inline _with_application_defaults(f::F, application, object_id, defaults::NamedTuple,
    kind) where {F} = f(defaults, object_id)
@inline function _with_application_defaults(f::F, application, object_id,
    cache::IdDict{AbstractModel,NamedTuple}, kind,
) where {F}
    return Base.@inline _with_application_variant(_call_configured_defaults,
        application, object_id, f, cache, kind, object_id)
end
@inline function _call_configured_defaults(model, ports, f::F, cache, kind, object_id) where {F}
    return _with_configured_defaults(f, model, ports, cache, kind,
        _variant_defaults_type(ports, kind), object_id)
end
@inline function _with_configured_defaults(f::F, model, ports, cache, kind, ::Type{S},
    object_id,
) where {F,S<:NamedTuple}
    schema = get!(cache, model) do
        _read_application_defaults(model, kind, ports)
    end
    schema isa S || throw(ArgumentError("A model default schema changed after preparation."))
    return f(schema::S, object_id)
end

_application_ports(application::CompiledModelApplication) = getfield(application, :plan).ports
_application_ports(application::AuthoredApplicationRecipe) = getfield(application, :ports)
_model_output_names(application) = _application_ports(application).outputs.local_names
_model_canonical_output_names(application) = _application_ports(application).outputs.canonical_names
_model_distributed_output_names(application) = _application_ports(application).outputs.distributed_names
_model_environment_input_names(application) = _application_ports(application).environment_input_names
_model_environment_output_names(application) = _application_ports(application).environment_output_names

# Real-value initialization/inspection stays fresh; a hook already rejected at
# authoring must instead rethrow its captured failure without being replayed.
function _model_input_schema(application::CompiledModelApplication)
    _model_input_names(application)
    return _input_schema(application.spec)
end
function _model_environment_input_schema(application::CompiledModelApplication)
    _model_environment_input_names(application)
    return environment_inputs_(application.spec)
end
function _model_environment_output_schema(application::CompiledModelApplication)
    _model_environment_output_names(application)
    return environment_outputs_(application.spec)
end

function _model_writer_groups(
    applications, applications_by_id, ::Type{I}, skipped_application_ids=(),
) where {I<:ObjectId}
    groups = _object_key_index(Tuple{I,Symbol}, Vector{Tuple{Int,Symbol}})
    for application in applications
        Base.@inline _with_model_application(applications_by_id, application) do current
            current.id in skipped_application_ids && return nothing
            for object_id in current.target_ids
                for variable in _model_canonical_output_names(current)
                    push!(get!(groups, (object_id, variable), Tuple{Int,Symbol}[]),
                        (current.slot, current.id))
                end
            end
            return nothing
        end
    end
    return groups
end

function _application_match_labels(application::CompiledModelApplication)
    labels = Set{Symbol}([application.id])
    isnothing(application.name) || push!(labels, application.name)
    return labels
end

_update_matches_application(label::Symbol, application) =
    label == application.id

_update_symbols(values::Tuple{Vararg{Symbol}}) = values
_update_symbols(values) = Tuple(Symbol(value) for value in values)
_update_variables(update) = _update_symbols(update.variables)
_update_after(update) = _update_symbols(update.after)

_matching_updates(spec, variable::Symbol) =
    Iterators.filter(update -> variable in _update_variables(update), updates(spec))

function _update_after_labels(spec, variable::Symbol)
    labels = Symbol[]
    for update in _matching_updates(spec, variable)
        append!(labels, _update_after(update))
    end
    unique!(labels)
    return labels
end

function _updates_after_previous_writer(spec, variable::Symbol, previous_application_ids)
    for update in _matching_updates(spec, variable)
        after = _update_after(update)
        any(label -> label in previous_application_ids, after) && return true
    end
    return false
end

function _declares_update_without_previous_writer(spec, variable::Symbol, previous_applications)
    isempty(previous_applications) || return false
    for update in _matching_updates(spec, variable)
        isempty(_update_after(update)) || return true
    end
    return false
end

function _manual_call_application_ids(call_bindings)
    ids = Set{Symbol}()
    for binding in call_bindings
        _compiled_call_mode(binding) === :manual || continue
        union!(ids, binding.callee_application_ids)
        isnothing(binding.application) || push!(ids, binding.application)
    end
    return ids
end

function _validate_model_writer_groups!(writer_groups, applications_by_id)
    for ((object_id, variable), indexed_writers) in writer_groups
        length(indexed_writers) <= 1 && continue
        sort!(indexed_writers; by=first)
        previous = Symbol[]
        for (_, application_id) in indexed_writers
            Base.@inline _with_metadata_entry(applications_by_id, application_id) do application
                if _declares_update_without_previous_writer(application.spec, variable, previous)
                    error(
                        "Application `$(application.id)` declares `Updates($(variable))` for object ",
                        "`$(_object_id_text(object_id))`, but no previous writer for `$(variable)` exists. ",
                        "Move it after the producer named in `after=...`."
                    )
                end
                if !isempty(previous) && isempty(_matching_updates(application.spec, variable))
                    labels = Set{Symbol}()
                    for previous_id in previous
                        union!(labels, Base.@inline _with_metadata_entry(
                            _application_match_labels, applications_by_id, previous_id))
                    end
                    io = IOBuffer()
                    print(io, "Ambiguous canonical writers for variable `", String(variable),
                        "` on object `", _object_id_text(object_id), "`. Application `",
                        String(application.id), "` must declare `Updates(:", String(variable),
                        "; after=...)` matching one of the previous writers `")
                    join(io, sort!([String(label) for label in labels]), ", ")
                    print(io, "`.")
                    error(String(take!(io)))
                end
                if !isempty(previous) &&
                   !_updates_after_previous_writer(application.spec, variable, (last(previous),))
                    previous_writer = last(previous)
                    error(
                        "Application `$(application.id)` updates `$(variable)` on object ",
                        "`$(_object_id_text(object_id))` without an ordering relation to the immediately ",
                        "previous writer `$(previous_writer)`. Add that application identifier ",
                        "to `Updates(:$(variable); after=...)`."
                    )
                end
                push!(previous, application.id)
                return nothing
            end
        end
    end
    return nothing
end

_resolve_model_output_destinations(
    ::CompositeModel,
    applications_by_id,
    ::NoCompiledDistributedOutputPlans,
) = ()

# Port names are authored metadata; defaults belong to the actual initial or
# newborn destination event, never a previous binding's cached declaration.
function _read_model_output_destination_declarations(producer, ports,
    ::CompiledModelOutputDestinationPlan{GROUP,NAMES},
) where {GROUP,NAMES}
    outputs = NamedTuple{NAMES}(_output_schema(producer))
    types = NamedTuple{NAMES}(ports.output_declaration_types)
    return map(outputs, types) do output, declared_type
        typeof(output) === declared_type || throw(ArgumentError(
            "A distributed output declaration schema changed after preparation."))
        output.declaration
    end
end

# Allocate one row family for the routes and object overrides in this scenario.
# The type inventory is fixed by CompositeModel; default values are still read
# from the effective producer when each destination event is resolved.
@generated function _model_output_destination_rows(
    ::Type{I}, ::CompiledMetadataTable{A}, ::CompiledDistributedOutputPlans{P,G},
) where {I<:ObjectId,A,P,G}
    rows = Union{}
    for id in fieldnames(G)
        routes = fieldtypes(fieldtype(G, id))
        isempty(routes) && continue
        application = fieldtype(fieldtype(A, id), :plan)
        model = fieldtype(fieldtype(application, :spec), :model)
        ports = if model <: ObjectModelOverrides
            entries = fieldtype(fieldtype(model, :variants), :entries)
            map(entry -> fieldtype(entry, :ports), fieldtypes(entries))
        else
            (fieldtype(application, :ports),)
        end
        for route in routes, port in ports
            names = route.parameters[2]
            types = fieldtype(port, :output_declaration_types)
            types <: NamedTuple || continue
            all(name -> name in fieldnames(types) &&
                fieldtype(types, name) <: Type{<:Distributed}, names) || continue
            declarations = map(names) do name
                wrapper = only(fieldtype(types, name).parameters)
                fieldtype(wrapper, :declaration)
            end
            record = ResolvedModelOutputDestination{route,NamedTuple{names,Tuple{declarations...}},I}
            rows = Union{rows,record}
        end
    end
    return :(Vector{$rows}())
end

function _record_model_output_destination!(rows::Vector{R}, plan, declarations,
    execution_id, destination_ids::Vector{I},
) where {R,I}
    record = ResolvedModelOutputDestination{typeof(plan),typeof(declarations),I}(
        plan, declarations, execution_id, destination_ids)
    record isa R || throw(ArgumentError(
        "A distributed output declaration schema changed after preparation."))
    push!(rows, record)
    return nothing
end

function _resolve_model_output_destinations(
    model::CompositeModel, applications_by_id, plans::CompiledDistributedOutputPlans,
)
    rows = _model_output_destination_rows(keytype(model.registry.objects), applications_by_id, plans)
    _visit_model_output_routes(_resolve_producer_destinations!, applications_by_id,
        plans.by_application, nothing, model, rows, nothing, nothing)
    return rows
end

# Grouped routes and applications have the same authored keys. Visit each route
# with its owning producer so unrelated model schemas never enter inference.
# Growth supplies the slot of the one route whose membership just changed.
@generated function _visit_model_output_routes(f::F, applications::CompiledMetadataTable,
    groups::G, slot::S, args::Vararg{Any,N},
) where {F,G<:NamedTuple,S<:Union{Int,Nothing},N}
    visits = Expr[]
    for owner in fieldnames(G), i in 1:fieldcount(fieldtype(G, owner))
        route = :(getfield(getfield(groups, $(QuoteNode(owner))), $i))
        application = :(getfield(getfield(applications, :entries), $(QuoteNode(owner))))
        visit = :(f($application, $route, args...))
        push!(visits, S === Nothing ? visit : :(getfield($route, :slot) == slot && return $visit))
    end
    return quote
        $(visits...)
        $(S === Nothing ? :(return nothing) : :(throw(BoundsError(groups, slot))))
    end
end

function _resolve_producer_destinations!(application, plan, model, rows, execution_id, destination_ids)
    origins = isnothing(execution_id) ? application.target_ids : (execution_id,)
    for origin in origins
        _with_application_variant(_capture_model_output_destination!, application,
            origin, plan, model, rows, origin, destination_ids)
    end
    return nothing
end

# Read defaults from the effective producer before resolving the initial
# destination query. On growth the caller already knows the additional IDs.
function _capture_model_output_destination!(producer, ports, plan, model, rows,
    execution_id, destination_ids,
)
    declarations = _read_model_output_destination_declarations(producer, ports, plan)
    if isnothing(destination_ids)
        destination_ids = _application_target_ids(model,
            _dependency_object_ids(model, plan.selector, plan.matcher, execution_id))
        sizehint!(destination_ids, length(destination_ids) + 1)
    end
    return _record_model_output_destination!(rows, plan, declarations, execution_id, destination_ids)
end

# During growth only touched keys are copied. Validation can therefore reject
# the whole edit without changing any existing writer list.
function _record_writer_owner!(ownership, previous, object_id, variable, owner)
    key = (object_id, variable)
    owners = get!(ownership, key) do
        isnothing(previous) && return CompiledWriterOwner[]
        existing = get(previous.writer_ownership, key, nothing)
        return isnothing(existing) ? CompiledWriterOwner[] : copy(existing)
    end
    push!(owners, owner)
    return nothing
end

function _record_application_writers!(application, ownership, previous, object_ids)
    for object_id in object_ids, variable in _model_canonical_output_names(application)
        owner = CompiledWriterOwner(application.slot, application.id, object_id, nothing,
            :application_target)
        _record_writer_owner!(ownership, previous, object_id, variable, owner)
    end
    return nothing
end

function _record_destination_writers!(ownership, previous, resolved_destinations)
    for record in resolved_destinations
        plan = record.plan
        owner = CompiledWriterOwner(plan.application_slot, plan.application_id,
            record.execution_object_id, plan.group, :output_destination)
        for destination_id in record.destination_ids, variable in plan.variable_names
            _record_writer_owner!(ownership, previous, destination_id, variable, owner)
        end
    end
    return nothing
end

function _validate_compiled_writer_ownership!(ownership, applications_by_id)
    groups = _object_key_index(keytype(ownership), Vector{Tuple{Int,Symbol}})
    for ((object_id, variable), owners) in ownership
        length(owners) > 1 || continue
        sort!(owners; by=owner -> owner.application_slot)
        for index in 2:length(owners)
            owner = owners[index]
            if owner.application_slot == owners[index - 1].application_slot
                error(
                    "Application `$(owner.application_id)` declares more than one canonical " *
                    "writer for `$(variable)` on object `$(_object_id_text(object_id))`. Ensure its " *
                    "`on=...` targets and `outputs_to` destinations do not overlap.",
                )
            end
        end
        groups[(object_id, variable)] = [(owner.application_slot, owner.application_id) for owner in owners]
    end
    _validate_model_writer_groups!(groups, applications_by_id)
    return ownership
end

function _compile_model_writer_ownership(
    ::Type{I},
    applications,
    applications_by_id,
    manual_application_ids,
    resolved_destinations,
) where {I<:ObjectId}
    ownership = _object_key_index(Tuple{I,Symbol}, Vector{CompiledWriterOwner})
    for partial in applications
        getfield(getfield(partial, :plan), :id) in manual_application_ids && continue
        Base.@inline _with_model_application(_record_application_writers!, applications_by_id, partial,
            ownership, nothing, partial.target_ids)
    end
    _record_destination_writers!(ownership, nothing, resolved_destinations)
    return _validate_compiled_writer_ownership!(ownership, applications_by_id)
end

_validate_manual_model_output_destination_plans!(::NoCompiledDistributedOutputPlans, _) = nothing

function _validate_manual_model_output_destination_plans!(
    plans::CompiledDistributedOutputPlans,
    manual_application_ids,
)
    for plan in plans.plans
        plan.application_id in manual_application_ids || continue
        error(
            "Application `$(plan.application_id)` declares distributed outputs but is " *
            "manual-call-only. Distributed outputs on hard-called applications are not " *
            "supported yet; declare the application as root-scheduled instead.",
        )
    end
    return nothing
end

function _validate_model_writers_for_objects!(
    compiled::CompiledCompositeModel, object_ids,
)
    isempty(object_ids) && return nothing
    objects = compiled.model.registry.objects
    I = keytype(objects)
    groups = _object_key_index(Tuple{I,Symbol}, Vector{Tuple{Int,Symbol}})
    manual_application_ids = compiled.scenario_plan.manual_application_ids
    for raw_id in object_ids
        object_id = _index_object_id(objects, raw_id)
        _foreach_object_application(compiled, object_id) do application, object_id
            application.id in manual_application_ids && return nothing
            for variable in _model_canonical_output_names(application)
                push!(get!(groups, (object_id, variable), Tuple{Int,Symbol}[]),
                    (application.slot, application.id))
            end
            return nothing
        end
    end
    return _validate_model_writer_groups!(groups, compiled.applications_by_id)
end

function _model_application_hint_scale(model::CompositeModel, target_ids::AbstractVector{<:ObjectId})
    isempty(target_ids) && return :Scene
    scales = unique!([_model_object(model, object_id).scale for object_id in target_ids])
    length(scales) == 1 && return something(only(scales), :Default)
    return :Mixed
end

function _model_application_clock(model::CompositeModel, spec, target_ids::AbstractVector{<:ObjectId}, timeline)
    process_model = model_(spec)
    source = _runtime_clock_source_for_spec(spec)
    source == :environment_base_step || return _model_clock(spec, process_model, timeline)
    scale = _model_application_hint_scale(model, target_ids)
    clock, hint_reason =
        _resolve_environment_hint_clock(scale, process(spec), process_model, timeline)
    isnothing(hint_reason) || error(hint_reason)
    return clock
end

function _criteria_get(criteria, key::Symbol, default=nothing)
    return haskey(criteria, key) ? getproperty(criteria, key) : default
end

function _selector_policy(selector::AbstractObjectMultiplicity)
    return _criteria_get(criteria(selector), :policy, HoldLast())
end

_selector_has_policy(selector::AbstractObjectMultiplicity) =
    haskey(criteria(selector), :policy)

_model_policy_from_admitted_application(application, source_tag) =
    _policy_for_output(_application_default_model(application), _input_reference_name(source_tag))

function _model_policy_from_source_application(applications_by_id, application_id::Symbol, source_tag)
    haskey(applications_by_id, application_id) || error(
        "No compiled model application with id `$(application_id)` while resolving ",
        "default output policy for `$(_input_reference_name(source_tag))`."
    )
    return Base.@inline _with_metadata_entry(_model_policy_from_admitted_application,
        applications_by_id, application_id, source_tag)
end

function _model_selector_policy(selector::AbstractObjectMultiplicity, applications_by_id, source_application_ids, source_tag)
    if _selector_has_policy(selector)
        policy = _selector_policy(selector)
        policy isa PreviousTimeStep && return policy
        return _as_schedule_policy(
            policy;
            context="model input policy for `$(_input_reference_name(source_tag))`",
        )
    end
    isempty(source_application_ids) && return HoldLast()
    first_policy = _model_policy_from_source_application(
        applications_by_id, first(source_application_ids), source_tag)
    for application_id in Iterators.drop(source_application_ids, 1)
        policy = _model_policy_from_source_application(applications_by_id, application_id, source_tag)
        policy == first_policy || error(
            "Cannot infer default policy for model input from `$(_input_reference_name(source_tag))` because ",
            "selector resolves several source applications `", _selector_diagnostic_text(source_application_ids), "` with ",
            "different output policies. Add `policy=...` to the `inputs=...` selector."
        )
    end
    return first_policy
end

function _selector_window(selector::AbstractObjectMultiplicity)
    return _criteria_get(criteria(selector), :window, nothing)
end

function _selector_var(selector::AbstractObjectMultiplicity, fallback::Symbol)
    return _criteria_get(criteria(selector), :var, fallback)
end

function _selector_application(selector::AbstractObjectMultiplicity)
    return _criteria_get(criteria(selector), :application, nothing)
end

function _selector_from_status(selector::AbstractObjectMultiplicity)
    from_status = _criteria_get(criteria(selector), :from_status, false)
    from_status isa Bool || error(
        "Selector keyword `from_status` must be `true` or `false`, got `$(repr(from_status))`."
    )
    return from_status
end

function _selector_order_after(selector::AbstractObjectMultiplicity)
    after = _criteria_get(criteria(selector), :after, nothing)
    isnothing(after) && return Symbol[]
    values = after isa Union{Tuple,AbstractVector} ? after : (after,)
    applications = Symbol[Symbol(value) for value in values]
    isempty(applications) && error("Selector keyword `after` cannot be empty.")
    return unique!(applications)
end

function _validate_from_status_selector!(
    selector::AbstractObjectMultiplicity,
    process_filter,
    application_filter,
    applications_by_id,
    consumer_application_id,
)
    order_after = _selector_order_after(selector)
    if !_selector_from_status(selector)
        isempty(order_after) || error(
            "Selector keyword `after` is only supported with `from_status=true`. ",
            "Producer-bound inputs already derive their order from the selected application."
        )
        return order_after
    end
    isnothing(process_filter) || error(
        "`from_status=true` cannot be combined with `process=` because it deliberately ",
        "reads the selected objects' current Status without choosing a producer application."
    )
    isnothing(application_filter) || error(
        "`from_status=true` cannot be combined with `application=` because it deliberately ",
        "reads the selected objects' current Status without choosing a producer application."
    )
    _selector_has_policy(selector) && error(
        "`from_status=true` cannot be combined with a temporal `policy=`. Remove ",
        "`from_status=true` when reading a producer stream."
    )
    isnothing(_selector_window(selector)) || error(
        "`from_status=true` cannot be combined with `window=`. Status bindings are ",
        "same-step live references, not temporal streams."
    )
    for application_id in order_after
        application_id == consumer_application_id && error(
            "Status input on application `$(consumer_application_id)` cannot be ordered after itself."
        )
        haskey(applications_by_id, application_id) || error(
            "Status input on application `$(consumer_application_id)` requested ",
            "`after=$(repr(application_id))`, but no application with that id exists."
        )
    end
    return order_after
end

function _dependency_object_ids(
    model::CompositeModel,
    selector::AbstractObjectMultiplicity,
    matcher::CompiledSelectorMatcher,
    context::ObjectId,
)
    return _resolve_object_ids(
        model,
        selector,
        matcher,
        context,
        true,
        _default_dependency_scope(model, context),
    )
end

_input_binding_source_ids(::ObjectFamilyStore, source_ids) = source_ids

function _input_binding_source_ids(::ObjectFamilyStore{I,<:ClosedObjectFamilyCatalog}, source_ids) where {I<:ObjectId}
    source_ids isa Vector{I} && return source_ids
    narrowed = Vector{I}(undef, length(source_ids))
    for index in eachindex(source_ids)
        source_id = source_ids[index]
        source_id isa I || throw(ArgumentError("Input source identity is outside the prepared object schema."))
        narrowed[index] = source_id::I
    end
    return narrowed
end

function _input_query_cache(store::ObjectFamilyStore{I}, count::Int) where {I}
    iszero(count) && return nothing
    return fill!(Vector{Union{Nothing,Vector{I}}}(undef, count), nothing)
end

function _input_route_source_ids(cache, query_slot, model, plan, consumer_id)
    if !isnothing(cache) && !iszero(query_slot)
        cached_ids = cache[query_slot]
        isnothing(cached_ids) || return copy(cached_ids)
    end
    source_ids = _input_binding_source_ids(model.registry.objects,
        _dependency_object_ids(model, plan.selector, plan.matcher, consumer_id))
    # Each binding still owns mutable IDs; cached queries remain unfiltered.
    if !isnothing(cache) && !iszero(query_slot)
        cache[query_slot] = copy(source_ids)
    end
    return source_ids
end

function _carrier_hint(selector::AbstractObjectMultiplicity, policy, window)
    !isnothing(window) && return :temporal_stream
    policy isa HoldLast || return :temporal_stream
    selector isa Many && return :ref_vector
    return :shared_ref
end

_input_reference_name(variable::Symbol) = variable
_input_reference_name(::Val{VARIABLE}) where {VARIABLE} = VARIABLE

function _status_ref_or_nothing(status::S, variable) where {S}
    status isa Status || return nothing
    name = _input_reference_name(variable)
    hasproperty(status, name) || return nothing
    return refvalue(status, name)
end

@inline function _checked_reference(reference)
    isnothing(reference) && return nothing
    reference isa Ref || throw(ArgumentError(
        "Reference carriers require Ref storage; got `$(typeof(reference))`.",
    ))
    return reference
end

# Type-only projection shared by the canonical Many constructor and manifest.
function _many_input_carrier_type(::Type{RT}) where {RT<:Tuple}
    types = fieldtypes(RT)
    isempty(types) && return RefVector{Union{}}
    all(R -> R <: Ref && isconcretetype(R), types) ||
        throw(ArgumentError("A Many input requires exact prepared reference types."))
    R = Union{types...}
    return length(types) == 1 && only(types) <: Base.RefValue &&
        isconcretetype(eltype(only(types))) ?
        RefVector{eltype(only(types))} : ObjectRefVector{Vector{R}}
end

@generated function _input_reference_carrier(
    ::Union{One,OptionalOne}, source_ids, reference_for::F, ::Type{RT},
) where {F,RT<:Tuple}
    types = fieldtypes(RT)
    isempty(types) && return quote
        isempty(source_ids) && return nothing
        throw(ArgumentError("An input source is outside its empty prepared reference family."))
    end
    all(R -> R <: Ref && isconcretetype(R), types) ||
        return :(throw(ArgumentError("An input requires exact prepared reference classes.")))
    R = Union{types...}
    return quote
        isempty(source_ids) && return nothing
        reference = _checked_reference(reference_for(only(source_ids)))
        isnothing(reference) && return nothing
        reference isa $R || throw(ArgumentError("An input source reference is outside its prepared family."))
        return reference::$R
    end
end

# Input and output preparation collect the same exact Ref family. Carrier
# selection remains the policy of the caller; no cell is converted or copied.
@generated function _collect_reference_family(source_ids, reference_for::F,
    ::Type{RT},
) where {F,RT<:Tuple}
    R = Union{fieldtypes(RT)...}
    return quote
        references = $R[]
        sizehint!(references, length(source_ids) + 1)
        for source_id in source_ids
            reference = _checked_reference(reference_for(source_id))
            isnothing(reference) && return nothing
            reference isa $R || throw(ArgumentError(
                "A reference is outside its prepared collection family."))
            push!(references, reference::$R)
        end
        return references
    end
end

@generated function _input_reference_carrier(
    ::Many, source_ids, reference_for::F, ::Type{RT},
) where {F,RT<:Tuple}
    types = fieldtypes(RT)
    all(R -> R <: Ref && isconcretetype(R), types) ||
        return :(throw(ArgumentError("A Many input requires exact prepared reference types.")))
    C = _many_input_carrier_type(RT)
    isempty(types) && return quote
        isempty(source_ids) || throw(ArgumentError("A Many input selected a source outside its empty prepared reference family."))
        return $C()
    end
    return quote
        references = _collect_reference_family(source_ids, reference_for, $RT)
        isnothing(references) && return nothing
        return $C(references)
    end
end

_route_cells(::Any) = nothing
_route_cells(bindings::_StagedConsumerBindings) = bindings.statuses

_input_source_cell(::Nothing, objects, id, variable) =
    _status_ref_or_nothing(_registered_object_status(objects, id), variable)
function _input_source_cell(statuses, objects, id, variable)
    recipe = get(statuses.recipes, id, nothing)
    isnothing(recipe) && return _input_source_cell(nothing, objects, id, variable)
    name = _input_reference_name(variable)
    return _status_recipe_has_variable(recipe, name) ? _status_recipe_reference(recipe, name) : nothing
end

function _input_carrier(
    model::CompositeModel, selector::AbstractObjectMultiplicity,
    source_ids::AbstractVector{<:ObjectId}, source_var, reference_types::Type{<:Tuple}, statuses=nothing,
)
    objects = model.registry.objects
    reference_for = source_id ->
        _input_source_cell(statuses, objects, source_id, source_var)
    return _input_reference_carrier(selector, source_ids, reference_for, reference_types)
end

_has_stream_only_output(application, source_var::Symbol) =
    _publish_mode_for_output(application.spec, source_var) == :stream_only

_source_application_targets_object(application, source_id::ObjectId) =
    source_id in application.target_ids

function _has_stream_only_input_source(
    source_application_ids,
    source_var::Symbol,
    applications_by_id,
)
    return any(source_application_ids) do application_id
        Base.@inline _with_metadata_entry(_has_stream_only_output,
            applications_by_id, application_id, source_var)
    end
end

function _stream_only_initial_reference(
    application::CompiledModelApplication,
    model::CompositeModel,
    source_id::ObjectId,
    source_var::Symbol, conversions=model.status_conversion_records,
)
    _has_stream_only_output(application, source_var) || return nothing
    return Base.@inline _with_application_variant(application, source_id) do effective_model, ports
        initial, _, _ = _materialize_status_value(
            model,
            source_var,
            getproperty(_local_output_schema(effective_model), source_var);
            object_id=source_id,
            application_id=application.id,
            origin=:stream_only_source_default,
            private_copy=true,
            reuse=true, conversion_records=conversions,
        )
        return Ref(initial)
    end
end

function _stream_only_initial_reference(
    model::CompositeModel,
    source_id::ObjectId,
    source_application_ids,
    source_var::Symbol,
    applications_by_id, statuses=nothing,
)
    matching_application_ids = Symbol[
        application_id for application_id in source_application_ids
        if Base.@inline _with_metadata_entry(_source_application_targets_object,
            applications_by_id, application_id, source_id)
    ]
    if length(matching_application_ids) == 1
        reference = Base.@inline _with_metadata_entry(_stream_only_initial_reference,
            applications_by_id, only(matching_application_ids), model, source_id, source_var,
            isnothing(statuses) ? model.status_conversion_records : statuses.conversion_records)
        isnothing(reference) || return reference
    end
    return _input_source_cell(statuses, model.registry.objects, source_id, source_var)
end

function _stream_only_initial_carrier(
    model::CompositeModel,
    selector::AbstractObjectMultiplicity,
    source_ids,
    source_application_ids,
    source_var::Symbol,
    applications_by_id,
    reference_types::Type{<:Tuple}, statuses=nothing,
)
    reference_for = source_id -> _stream_only_initial_reference(
        model, source_id, source_application_ids, source_var, applications_by_id, statuses,
    )
    return _input_reference_carrier(selector, source_ids, reference_for, reference_types)
end

_ref_vector_carrier(refs) = _ref_vector_carrier(first(refs), refs)

function _ref_vector_carrier(first_ref::Ref, refs)
    first_ref[]
    return ObjectRefVector(refs)
end

function _ref_vector_carrier(first_ref::Base.RefValue{T}, refs) where {T}
    # Retain the original first-value read, including uninitialized-Ref errors.
    first_ref[]
    isconcretetype(T) || return ObjectRefVector(refs)
    typed_refs = Base.RefValue{T}[]
    sizehint!(typed_refs, length(refs) + 1)
    for source_ref in refs
        source_ref isa Base.RefValue{T} || return ObjectRefVector(refs)
        push!(typed_refs, source_ref)
    end
    return RefVector(typed_refs)
end

"""
Sparse reference edits staged before committing one canonical object status.

Unchanged fields remain in the original status. A model-owned construction
recipe supplies their order when the staged edits are committed.
"""
mutable struct _CanonicalStatusRecipe{S<:Status}
    original::S
    fresh::Bool
    edit_names::Vector{Symbol}
    edit_references::Vector{Ref}
    changed::Bool
    field_changes::Int
end

function _CanonicalStatusRecipe(status::S, fresh::Bool) where {N,T,S<:Status{N,T}}
    T <: _FixedStatusStorage || throw(ArgumentError("Canonical preparation requires its prepared fixed backing."))
    return _CanonicalStatusRecipe{S}(status, fresh, Symbol[], Ref[], fresh, 0)
end

# Both registry modes use the SAME prepared physical status schema. The registry
# may remain open to identity values; canonical layouts never reopen at runtime.
@inline function _canonical_status_recipe_storage(model::CompositeModel, ::Type{I}) where {I<:ObjectId}
    return Base.@inline _with_prepared_canonical_status_type(
        _canonical_status_recipe_storage_for_schema, model, I)
end
_canonical_status_recipe_storage_for_schema(::Type{S}, ::Type{I}) where {S<:Status,I<:ObjectId} =
    Dict{I,_CanonicalStatusRecipe{S}}()

@generated function _with_canonical_status_recipe(f::F, ::AbstractDict{I,R},
    recipe, args::Vararg{Any,N},
) where {F,I,R,N}
    families = Base.uniontypes(R)
    all(T -> isconcretetype(T) && T <: _CanonicalStatusRecipe, families) ||
        throw(ArgumentError("Canonical recipe storage requires concrete recipe families."))
    branches = [:(recipe isa $T && return f(recipe::$T, args...)) for T in families]
    return quote
        $(Expr(:meta, :inline))
        $(branches...)
        throw(ArgumentError("The canonical status recipe is outside its storage family."))
    end
end

@inline function _with_canonical_status_preparation(f::F, recipes, catalog,
    preparation, args::Vararg{Any,N},
) where {F,N}
    if preparation isa _CanonicalStatusRecipe
        return _with_canonical_status_recipe(f, recipes, preparation, args...)
    end
    return Base.@inline _with_registered_status(f, catalog, preparation, args...)
end

@inline function _status_recipe_has_variable(recipe::_CanonicalStatusRecipe, variable::Symbol)
    variable in recipe.edit_names && return true
    return _initial_status_reference(recipe.original, variable) !== nothing
end

function _status_recipe_reference(
    recipe::_CanonicalStatusRecipe,
    variable::Symbol,
)
    return _status_recipe_reference(recipe.original, recipe.edit_names, recipe.edit_references, variable)
end

function _status_recipe_reference(original, edit_names, edit_references, variable::Symbol)
    position = findfirst(isequal(variable), edit_names)
    isnothing(position) || return edit_references[position]
    reference = _initial_status_reference(original, variable)
    reference === nothing && throw(KeyError(variable))
    return reference
end

Base.@nospecializeinfer function _status_recipe_set_reference!(
    recipe::_CanonicalStatusRecipe,
    variable::Symbol,
    @nospecialize(reference::Ref),
)
    _validate_status_reference(recipe.original, variable, reference)
    position = findfirst(isequal(variable), recipe.edit_names)
    if isnothing(position)
        original = recipe.original
        if hasproperty(original, variable) &&
           refvalue(original, variable) === reference
            return false
        end
        push!(recipe.edit_names, variable)
        push!(recipe.edit_references, reference)
    else
        recipe.edit_references[position] === reference && return false
        recipe.edit_references[position] = reference
    end
    recipe.changed = true
    recipe.field_changes += 1
    return true
end

function _status_recipe_add_default!(
    model::CompositeModel,
    recipe::_CanonicalStatusRecipe,
    object_id::ObjectId,
    variable::Symbol,
    value;
    application_id=nothing,
    origin=:model_default,
    conversion_records=model.status_conversion_records,
)
    _status_recipe_has_variable(recipe, variable) && return false
    initial, _, _ = _materialize_status_value(
        model,
        variable,
        value;
        object_id=object_id,
        application_id=application_id,
        origin=origin,
        private_copy=true,
        conversion_records=conversion_records,
    )
    return _status_recipe_set_reference!(recipe, variable, Ref(initial))
end

# Slots with no admitted reference family have type Nothing. These interrupt
# the array of references, so dynamic indexing can box the entire directory
# once per field. Resolve offsets at compile time only for those layouts.
@generated function _copy_status_reference_cells!(cells::Vector, directory::NamedTuple)
    if Nothing in fieldtypes(directory)
        assignments = [:(cells[$i] = getfield(directory, $i)) for i in 1:fieldcount(directory)]
        return quote
            Base.@noinline
            length(cells) == nfields(directory) || throw(DimensionMismatch("Status directory length mismatch"))
            @inbounds begin
                $(assignments...)
            end
            return cells
        end
    end
    return quote
        Base.@noinline
        for slot in eachindex(cells)
            cells[slot] = getfield(directory, slot)
        end
        return cells
    end
end

# Stage one reference directory. Committing it once keeps every existing status
# projection on its original cells if any edit fails admission.
function _finish_canonical_status_recipe!(recipe::_CanonicalStatusRecipe)
    original = recipe.original
    isempty(recipe.edit_names) && return original
    storage = _status_vars(original)
    current = storage.refs
    slots = typeof(current)
    cells = Vector{Union{Nothing,Ref}}(undef, nfields(current))
    _copy_status_reference_cells!(cells, current)
    changed = false
    for (name, reference) in zip(recipe.edit_names, recipe.edit_references)
        slot = Base.fieldindex(slots, name, false)
        iszero(slot) && throw(KeyError(name))
        reference isa fieldtype(slots, slot) ||
            throw(ArgumentError("Staged reference is outside its prepared slot family."))
        changed |= cells[slot] !== reference
        cells[slot] = reference
    end
    if changed
        storage.refs = _status_reference_directory(slots, cells)
        _advance_status_reference_epoch!(storage)
    end
    return original
end

# Every cell already belongs to its prepared field. Use Julia's constructor for
# exact NamedTuple fields to retain those references without per-field conversion.
Base.@noinline function _status_reference_directory(::Type{T}, cells::Vector{Union{Nothing,Ref}}) where {T<:NamedTuple}
    return Base._new_NamedTuple(T, Tuple(cells))
end

function _invalid_object_status(id::ObjectId, type_name::Symbol)
    error("Model object `", _object_id_text(id), "` uses model applications but its status has type `",
        String(type_name), "`. Use `Status(...)` or leave status as `nothing`.")
end

function _model_object_status_for_preparation(
    model::CompositeModel,
    object_id::ObjectId,
)
    status = model_status(model, object_id)
    (isnothing(status) || status isa Status) || _invalid_object_status(object_id, nameof(typeof(status)))
    return status
end

function _status_recipe_for_object!(
    recipes::AbstractDict{I,R}, recipe_order::AbstractVector{I},
    model::CompositeModel, raw_id::ObjectId,
) where {I<:ObjectId,R<:_CanonicalStatusRecipe}
    object_id = _index_object_id(recipes, raw_id)
    existing = get(recipes, object_id, nothing)
    isnothing(existing) || return existing
    original = _model_object_status_for_preparation(model, object_id)
    return Base.@inline _with_prepared_canonical_status_type(
        _create_status_recipe_for_object!, model, original, recipes, recipe_order, object_id)
end

function _create_status_recipe_for_object!(::Type{S}, original, recipes, order, object_id) where {S<:Status}
    fresh = isnothing(original)
    if fresh
        original = Base.@inline _new_prepared_status(S, nothing)
    else
        original isa S || throw(ArgumentError("Register canonical data in the prepared status schema before execution."))
    end
    recipe = _CanonicalStatusRecipe(original::S, fresh)
    push!(order, object_id)
    recipes[object_id] = recipe
    return recipe
end

function _status_preparation_for_object!(
    recipes::AbstractDict{I,R},
    recipe_order::AbstractVector{I},
    model::CompositeModel,
    object_id::ObjectId,
) where {I<:ObjectId,R<:_CanonicalStatusRecipe}
    object_id = _index_object_id(recipes, object_id)
    recipe = get(recipes, object_id, nothing)
    isnothing(recipe) || return recipe
    status = _model_object_status_for_preparation(model, object_id)
    # Existing fields can be checked without copying their names and references.
    # A missing status still needs a staged, distinct Status even with no ports.
    isnothing(status) || return status
    return _status_recipe_for_object!(recipes, recipe_order, model, object_id)
end

function _apply_status_recipes!(
    model::CompositeModel,
    recipes::AbstractDict{I,R},
    recipe_order::AbstractVector{I};
    performance=nothing,
) where {I<:ObjectId,R<:_CanonicalStatusRecipe}
    # Admission of the whole transaction precedes publication of any owner.
    for object_id in recipe_order
        recipe = recipes[object_id]
        recipe.changed || continue
        Base.@inline _with_canonical_status_recipe(_validate_status_recipe_configuration!,
            recipes, recipe, model, object_id)
    end
    for object_id in recipe_order
        recipe = recipes[object_id]
        recipe.changed || continue
        status = _finish_canonical_status_recipe!(recipe)
        # The first loop admitted the staged cells before any recipe was committed.
        _replace_model_object_status!(model, _model_object(model, object_id), status, Val(true))
        _runtime_performance_count!(
            performance,
            :lifecycle_binding_refresh_status_recipe_materializations,
        )
        _runtime_performance_count!(
            performance,
            :lifecycle_binding_refresh_status_recipe_fields_applied,
            recipe.field_changes,
        )
        _runtime_performance_count!(
            performance,
            :lifecycle_binding_refresh_status_recipe_materializations_avoided,
            max(
                recipe.field_changes - (recipe.fresh ? 0 : 1),
                0,
            ),
        )
    end
    return model
end

@inline function _validate_status_recipe_configuration!(recipe, model, object_id)
    return _validate_prepared_status_recipe(model, object_id, recipe)
end

function _ensure_model_object_status!(model::CompositeModel, object_id::ObjectId)
    object = _model_object(model, object_id)
    return Base.@inline _with_prepared_canonical_status_type(
        _ensure_prepared_model_object_status!, model, model, object, object_id)
end

@inline function _ensure_prepared_model_object_status!(::Type{S}, model, object,
    object_id,
) where {S<:Status}
    status = getfield(object, :status)
    if isnothing(status)
        replacement = Base.@inline _new_prepared_status(S, nothing)
        # This freshly allocated header contains no initial references.
        status = _replace_model_object_status!(model, object, replacement, Val(true))
    end
    status isa Status || _invalid_object_status(object_id, nameof(typeof(status)))
    status isa S || throw(ArgumentError(
        "The status schema is outside the prepared object family catalog.",
    ))
    return status::S
end

# Stage only missing defaults. Dispatch on each value in its complete declaration
# so wide model schemas share workers instead of compiling every tuple suffix.
function _stage_model_status_defaults!(preparation, defaults::NamedTuple, variables,
    stage_default!::F, context,
) where {F}
    for variable in variables
        if preparation isa Status
            hasproperty(preparation, variable) && continue
            preparation = _status_recipe_for_object!(context.recipes, context.recipe_order,
                context.model, context.object_id)
        elseif _status_recipe_has_variable(preparation, variable)
            continue
        end
        _with_metadata_entry(stage_default!, defaults, variable,
            preparation, variable, context)
    end
    return nothing
end

Base.@noinline function _stage_model_output_default!(value, recipe, variable, context)
    _status_recipe_add_default!(context.model, recipe, context.object_id, variable, value;
        application_id=context.application_id, origin=:model_output_default,
        conversion_records=context.conversion_records)
    return nothing
end

function _output_status_preparation(model)
    I = keytype(model.registry.objects)
    recipes = _canonical_status_recipe_storage(model, I)
    records = _no_status_conversion(model.status_conversion) ? model.status_conversion_records :
              _LookupOverlay(model.status_conversion_records, empty(model.status_conversion_records))
    return (; recipes, recipe_order=I[], conversion_records=records)
end

function _stage_model_output_statuses!(statuses, model, applications, applications_by_id)
    (; recipes, recipe_order, conversion_records) = statuses
    for partial in applications
        Base.@inline _with_model_application(applications_by_id, partial) do application
            schemas = _application_default_schemas(application, Val(:outputs))
            routing = output_routing(application.spec)
            for id in application.target_ids
                Base.@inline _with_application_defaults(application, id, schemas, Val(:outputs)) do defaults, object_id
                    preparation = _status_preparation_for_object!(
                        recipes,
                        recipe_order,
                        model,
                        object_id,
                    )
                    variables = Iterators.filter(keys(defaults)) do variable
                        _publish_mode_for_output(routing, variable) === :canonical
                    end
                    context = (; model, application_id=application.id, object_id,
                        recipes, recipe_order, conversion_records)
                    Base.@inline _with_canonical_status_preparation(
                        _stage_model_status_defaults!, recipes, model.registry.objects.catalog,
                        preparation, defaults, variables,
                        _stage_model_output_default!, context,
                    )
                end
            end
        end
    end
    return statuses
end

function _commit_model_output_statuses!(model, statuses; performance=nothing)
    _apply_status_recipes!(model, statuses.recipes, statuses.recipe_order; performance)
    records = statuses.conversion_records
    _no_status_conversion(model.status_conversion) || merge!(model.status_conversion_records, records.overlay)
    return model
end

function _prepare_model_output_statuses!(model::CompositeModel, applications, applications_by_id; performance=nothing)
    isempty(applications) && return model
    statuses = _output_status_preparation(model)
    _stage_model_output_statuses!(statuses, model, applications, applications_by_id)
    return _commit_model_output_statuses!(model, statuses; performance)
end

function _validate_required_model_output_destinations!(
    model::CompositeModel,
    resolved_destinations,
)
    details = nothing
    for resolved in resolved_destinations
        for destination_id in resolved.destination_ids
            for (variable_, declaration) in pairs(resolved.declarations)
                declaration isa Required || continue
                variable = Symbol(variable_)
                status = model_status(model, destination_id)
                if status isa Status && hasproperty(status, variable)
                    value = status[variable]
                    expected_type = _input_expected_type(declaration)
                    value isa expected_type || throw(ArgumentError(
                        "Distributed output `$(variable)` on application " *
                        "`$(resolved.plan.application_id)` requires `$(expected_type)` " *
                        "on destination `$(_object_id_text(destination_id))`; got `$(typeof(value))`.",
                    ))
                    continue
                end
                if isnothing(details)
                    details = IOBuffer()
                    print(details, "Missing required distributed-output destination variable(s): ")
                else
                    print(details, "; ")
                end
                print(details, '`', String(resolved.plan.application_id), '.', String(resolved.plan.group),
                    "` requires `", String(variable), "` on destination object `", _object_id_text(destination_id), '`')
            end
        end
    end
    isnothing(details) && return nothing
    print(details, ". Add the variable to each destination `Status` or declare it with ",
        "`Distributed(Default(value))` in the model's `outputs_`.")
    error(String(take!(details)))
end

function _validate_model_output_destination_statuses!(
    model::CompositeModel,
    resolved_destinations,
)
    for resolved in resolved_destinations
        for destination_id in resolved.destination_ids
            status = _model_object(model, destination_id).status
            (isnothing(status) || status isa Status) && continue
            error("Output destination `", String(resolved.plan.application_id), ".",
                String(resolved.plan.group), "` selected object `", _object_id_text(destination_id),
                "` with status type `", String(nameof(typeof(status))),
                "`. Use `Status(...)` or leave status as `nothing`.")
        end
    end
    return nothing
end

function _stage_model_output_destination_statuses!(model, record, recipes, recipe_order, conversion_records=model.status_conversion_records)
    for destination_id in record.destination_ids
        preparation = _status_preparation_for_object!(
            recipes,
            recipe_order,
            model,
            destination_id,
        )
        for (variable_, declaration) in pairs(record.declarations)
            declaration isa Default || continue
            variable = Symbol(variable_)
            if preparation isa Status
                hasproperty(preparation, variable) && continue
                preparation = _status_recipe_for_object!(
                    recipes,
                    recipe_order,
                    model,
                    destination_id,
                )
            end
            _status_recipe_add_default!(
                model,
                preparation,
                destination_id,
                variable,
                _input_default(declaration);
                application_id=record.plan.application_id,
                origin=:distributed_output_default, conversion_records,
            )
        end
    end
    return nothing
end

function _prepare_model_output_destination_statuses!(
    model::CompositeModel, resolved_destinations,
)
    I = keytype(model.registry.objects)
    recipes = _canonical_status_recipe_storage(model, I)
    recipe_order = I[]
    record_conversions = !_no_status_conversion(model.status_conversion)
    records_before = record_conversions ? copy(model.status_conversion_records) : nothing
    try
        for record in resolved_destinations
            _stage_model_output_destination_statuses!(model, record, recipes, recipe_order)
        end
        return _apply_status_recipes!(model, recipes, recipe_order)
    catch
        if record_conversions
            empty!(model.status_conversion_records)
            merge!(model.status_conversion_records, records_before)
        end
        rethrow()
    end
end

function _model_output_destination_column(model, destination_ids, ::Val{VARIABLE},
    ::Type{RT},
) where {VARIABLE,RT<:Tuple}
    reference_for = id -> refvalue(model_status(model, id), VARIABLE)
    refs = _collect_reference_family(destination_ids, reference_for, RT)
    isnothing(refs) && throw(ArgumentError("A distributed output lost its prepared reference."))
    return _ref_vector_carrier(refs)
end

# Physical bounds come from the sole canonical Status manifest. Public carrier
# kinds stay exact; this union fixes only the preparation header representation.
function _output_column_carrier_type(::Type{RT}) where {RT<:Tuple}
    references = fieldtypes(RT)
    R = Union{references...}
    if length(references) == 1 && R <: Base.RefValue && isconcretetype(eltype(R))
        return RefVector{eltype(R)}
    end
    carriers = Type[RefVector{Any}, ObjectRefVector{Vector{R}}]
    for T in references
        T <: Base.RefValue && isconcretetype(eltype(T)) || continue
        push!(carriers, RefVector{eltype(T)})
    end
    return Union{carriers...}
end

# Use the same physical column layout for the binding and for the collection
# that owns it. Empty target sets can acquire their first members during growth.
function _model_output_column_schema(S, names)
    fields, references = _status_schema_names(S), _status_schema_references(S)
    families = map(names) do name
        field = findfirst(isequal(name), fields)
        Tuple{Base.uniontypes(fieldtype(references, field))...}
    end
    C = NamedTuple{names,Tuple{map(_output_column_carrier_type, families)...}}
    return families, C
end

_model_output_destination_columns(model::CompositeModel, plan, destination_ids) =
    _with_prepared_canonical_status_type(_model_output_destination_columns,
        model, model, plan, destination_ids)
@generated function _model_output_destination_columns(::Type{S}, model,
    ::CompiledModelOutputDestinationPlan{GROUP,NAMES}, destination_ids,
) where {S<:Status,GROUP,NAMES}
    families, C = _model_output_column_schema(S, NAMES)
    all(R -> all(T -> T <: Ref && isconcretetype(T), fieldtypes(R)), families) ||
        return :(throw(ArgumentError("An output column requires exact prepared reference classes.")))
    columns = Expr(:tuple, [:(
        _model_output_destination_column(model, destination_ids,
            Val{$(QuoteNode(name))}(), $(families[index]))
    ) for (index,name) in enumerate(NAMES)]...)
    # A unique physical carrier stays the same when the first target appears.
    empty_columns = Expr(:tuple, [:($(isconcretetype(T) ? T : RefVector{Any})())
        for T in fieldtypes(C)]...)
    return quote
        isempty(destination_ids) && return $C($empty_columns)
        return $C($columns)
    end
end

function _model_output_destination_index(destination_ids::AbstractVector{I}) where {I<:ObjectId}
    index = Dict{I,Int}()
    sizehint!(index, length(destination_ids))
    for (position, object_id) in pairs(destination_ids)
        haskey(index, object_id) && error(
            "Compiled output destination membership contains duplicate object " *
            "ID `$(_object_id_text(object_id))`.",
        )
        index[object_id] = position
    end
    return index
end

function _append_model_output_destination_binding!(
    plan, model, execution_object_id::I, destination_ids::Vector{I}, bindings,
) where {I<:ObjectId}
    binding = CompiledModelOutputDestinationBinding(
        plan,
        execution_object_id,
        destination_ids,
        _model_output_destination_columns(model, plan, destination_ids),
        _model_output_destination_index(destination_ids),
        UInt64(model.revision),
    )
    push!(bindings, binding)
    return binding
end

function _model_output_plan_binding_rows(plan, model, resolved_by_plan, bindings)
    membership = get!(valtype(resolved_by_plan), resolved_by_plan, plan.slot)
    # The shared vector spans all plans. Rows here belong to this plan alone.
    row_type = typeintersect(eltype(bindings), CompiledModelOutputDestinationBinding{typeof(plan)})
    rows = Vector{row_type}(undef, length(membership))
    for (slot, (execution_object_id, destination_ids)) in pairs(membership)
        rows[slot] = _append_model_output_destination_binding!(
            plan, model, execution_object_id, destination_ids, bindings,
        )
    end
    return rows
end

# The tuple follows authored groups; only the vectors' lengths depend on organs.
# Every row reuses the exact binding already appended in plan/origin order.
@generated function _publish_model_output_binding_groups!(
    plans::P, rows, objects::AbstractDict{I}, by_execution_target,
) where {P<:Tuple,I<:ObjectId}
    isempty(fieldtypes(P)) && return :(nothing)
    names = Tuple(Plan.parameters[1] for Plan in fieldtypes(P))
    values = Expr(:tuple, [:(getfield(rows, $slot)[row])
        for slot in 1:fieldcount(P)]...)
    return quote
        first_rows = getfield(rows, 1)
        for row in eachindex(first_rows)
            execution_object_id = _index_object_id(
                objects, getfield(first_rows[row], :execution_object_id),
            )
            groups = NamedTuple{$(QuoteNode(names))}($values)
            by_execution_target[(getfield(getfield(plans, 1), :application_id),
                execution_object_id)] = groups
        end
        return nothing
    end
end

function _compile_model_output_application_bindings!(
    plans, model, resolved_by_plan, bindings, by_execution_target,
)
    rows = map(plans) do plan
        _model_output_plan_binding_rows(plan, model, resolved_by_plan, bindings)
    end
    return _publish_model_output_binding_groups!(
        plans, rows, model.registry.objects, by_execution_target,
    )
end

@generated function _model_output_binding_storage(::Type{S}, ::Type{I},
    plans::CompiledDistributedOutputPlans{P,G},
) where {S<:Status,I<:ObjectId,P,G}
    bindings = Union{}
    groups = Union{}
    for routes in fieldtypes(G)
        isempty(fieldtypes(routes)) && continue
        row_types = map(fieldtypes(routes)) do route
            _, columns = _model_output_column_schema(S, route.parameters[2])
            CompiledModelOutputDestinationBinding{route,columns,Dict{I,Int},I}
        end
        names = Tuple(route.parameters[1] for route in fieldtypes(routes))
        bindings = Union{bindings,row_types...}
        groups = Union{groups,NamedTuple{names,Tuple{row_types...}}}
    end
    return :(Vector{$bindings}(), _object_key_index(Tuple{Symbol,$I}, $groups))
end

function _compile_model_output_destination_bindings(
    model::CompositeModel,
    resolved_destinations,
    plans::CompiledDistributedOutputPlans,
)
    I = keytype(model.registry.objects)
    bindings, by_execution_target = _with_prepared_canonical_status_type(
        _model_output_binding_storage, model, I, plans)
    sizehint!(bindings, length(resolved_destinations))
    resolved_by_plan = Dict{Int,Vector{Tuple{I,Vector{I}}}}()
    for resolved in resolved_destinations
        plan = getfield(resolved, :plan)::CompiledModelOutputDestinationPlan
        execution_object_id = _index_object_id(
            model.registry.objects, getfield(resolved, :execution_object_id),
        )
        destination_ids = getfield(resolved, :destination_ids)::Vector{I}
        push!(get!(valtype(resolved_by_plan), resolved_by_plan,
            getfield(plan, :slot)), (execution_object_id, destination_ids))
    end
    for application_id in keys(plans.by_application)
        _with_metadata_entry(
            _compile_model_output_application_bindings!, plans.by_application,
            application_id, model, resolved_by_plan, bindings, by_execution_target,
        )
    end
    return bindings, by_execution_target
end

function _index_model_output_destination_membership!(
    plan, binding_ids, index, merged_keys,
)
    for variable_ in plan.variable_names
        variable = Symbol(variable_)
        key = (plan.application_id, variable)
        destination_ids = get(index, key, nothing)
        if isnothing(destination_ids)
            # Destination IDs are already sorted by the compiled selector.
            # Share that immutable membership in the common one-binding case.
            index[key] = binding_ids
            continue
        end
        if !(key in merged_keys)
            destination_ids = copy(destination_ids)
            index[key] = destination_ids
            push!(merged_keys, key)
        end
        append!(destination_ids, binding_ids)
    end
    return nothing
end

function _index_model_output_destination_ids(
    objects::AbstractDict{I}, bindings, plans::CompiledDistributedOutputPlans,
) where {I<:ObjectId}
    index = Dict{Tuple{Symbol,Symbol},Vector{I}}()
    merged_keys = Set{Tuple{Symbol,Symbol}}()
    for raw_binding in bindings
        binding = raw_binding::CompiledModelOutputDestinationBinding
        plan = getfield(binding, :plan)::CompiledModelOutputDestinationPlan
        destination_ids = getfield(binding, :destination_ids)::Vector{I}
        _with_metadata_entry(
            _index_model_output_destination_membership!, plans.plans,
            getfield(plan, :slot), destination_ids, index, merged_keys,
        )
    end
    for key in merged_keys
        destination_ids = index[key]
        _sort_object_ids!(destination_ids)
        _unique_object_ids!(destination_ids)
    end
    return index
end

function _compile_model_distributed_outputs(
    model::CompositeModel,
    applications,
    applications_by_id,
    manual_application_ids,
    ::NoCompiledDistributedOutputPlans,
)
    _validate_model_writer_groups!(
        _model_writer_groups(applications, applications_by_id,
            keytype(model.registry.objects), manual_application_ids),
        applications_by_id,
    )
    _prepare_model_output_statuses!(model, applications, applications_by_id)
    return NoCompiledDistributedOutputs()
end

function _compile_model_distributed_outputs(
    model::CompositeModel,
    applications,
    applications_by_id,
    manual_application_ids,
    plans::CompiledDistributedOutputPlans, before_publish! = nothing,
)
    resolved = _resolve_model_output_destinations(
        model,
        applications_by_id,
        plans,
    )
    ownership = _compile_model_writer_ownership(
        keytype(model.registry.objects),
        applications,
        applications_by_id,
        manual_application_ids,
        resolved,
    )
    # All fallible ownership/required-state validation happens before any
    # status initialization, so an invalid declaration cannot leave partial
    # destination state behind.
    _validate_model_output_destination_statuses!(model, resolved)
    _validate_required_model_output_destinations!(model, resolved)
    if isnothing(before_publish!)
        _prepare_model_output_statuses!(model, applications, applications_by_id)
        _prepare_model_output_destination_statuses!(model, resolved)
    else
        # Input source resolution consults only the ordered writer ownership.
        prospective = CompiledDistributedOutputs((), nothing, ownership, nothing)
        before_publish!(prospective, resolved, applications)
    end
    bindings, by_execution_target =
        _compile_model_output_destination_bindings(model, resolved, plans)
    return CompiledDistributedOutputs(
        bindings,
        by_execution_target,
        ownership,
        _index_model_output_destination_ids(model.registry.objects, bindings, plans),
    )
end

# The origin index already holds every output group and its ordered destinations.
# Comparing it directly also distinguishes an absent group from an empty group.
function _model_output_membership_matches(before::NamedTuple, after::NamedTuple)
    length(before) == length(after) || return false
    return all(keys(before)) do name
        prior = getproperty(before, name)
        next = get(after, name, nothing)
        !isnothing(next) && getfield(prior, :destination_ids) == getfield(next, :destination_ids)
    end
end

function _changed_distributed_output_target_ids(previous, current)
    before = previous.by_execution_target
    after = current.by_execution_target
    changed = _object_key_set(keytype(after))
    for (target, groups) in after
        prior = get(before, target, nothing)
        if isnothing(prior) || !_model_output_membership_matches(prior, groups)
            push!(changed, target)
        end
    end
    for key in keys(before)
        haskey(after, key) || push!(changed, key)
    end
    return changed
end

function _refresh_model_distributed_outputs(
    model::CompositeModel,
    previous::NoCompiledDistributedOutputs,
    applications,
    applications_by_id,
    manual_application_ids,
    plans,
    added_ids,
    new_targets,
    pure_addition, before_publish!,
)
    before_publish!(previous, ())
    return previous, _object_key_set(Tuple{Symbol,keytype(model.registry.objects)}), nothing
end

# Admit the old route through the existing finite plan owner before selecting
# new destinations. A changed route family uses the complete refresh below.
function _resolve_incremental_model_output_addition!(
    application, plan::P, binding::CompiledModelOutputDestinationBinding,
    objects::AbstractDict{I}, model, resolved_additions, added_ids,
) where {P<:CompiledModelOutputDestinationPlan,I<:ObjectId}
    previous_plan = getfield(binding, :plan)::CompiledModelOutputDestinationPlan
    previous_plan isa P || return false
    execution_id = _index_object_id(objects, getfield(binding, :execution_object_id))
    previous_ids = getfield(binding, :destination_ids)::Vector{I}
    matcher = previous_plan.matcher
    default_scope = isnothing(matcher.scope) ? _default_dependency_scope(model, execution_id) : nothing
    destination_ids = I[]
    for object_id in added_ids
        Base.@inline _selector_matches_object_id(model, matcher, object_id, execution_id,
            true, default_scope, false) || continue
        first(_sorted_object_id_position(previous_ids, object_id)) || push!(destination_ids, object_id)
    end
    isempty(destination_ids) && return true
    _sort_object_ids!(destination_ids)
    if !isempty(previous_ids) &&
       !_object_id_isless_in(eltype(previous_ids), last(previous_ids), first(destination_ids))
        return false
    end
    _resolve_producer_destinations!(application, plan, model,
        resolved_additions, execution_id, destination_ids)
    return true
end

# Bindings and their new columns share the route's prepared column layout.
@generated function _model_output_column_additions(::Vector{B}) where {B}
    records = Union{}
    for binding in Base.uniontypes(B)
        C = fieldtype(binding, :columns)
        IDs = fieldtype(binding, :destination_ids)
        records = Union{records,NamedTuple{(:binding, :destination_ids, :columns, :replace_columns),Tuple{binding,IDs,C,Bool}}}
    end
    return :(Vector{$records}())
end

# The binding and its columns are one correlated alternative from the existing
# staging vector. Admit them together before constructing that exact record.
@generated function _append_model_output_column_addition!(
    additions::Vector{A}, binding, destination_ids, columns, replace_columns::Bool,
) where {A}
    branches = Expr[]
    for record in Base.uniontypes(A)
        B, IDs, C = fieldtype(record, :binding), fieldtype(record, :destination_ids),
            fieldtype(record, :columns)
        push!(branches, quote
            if binding isa $B && destination_ids isa $IDs && columns isa $C
                push!(additions, $record((binding::$B, destination_ids::$IDs, columns::$C, replace_columns)))
                return nothing
            end
        end)
    end
    return quote
        $(branches...)
        throw(ArgumentError("Distributed addition fields do not match their prepared binding."))
    end
end

function _can_append_model_output_columns(existing, additions)
    for name in keys(existing)
        references = parent(getproperty(additions, name))
        R = eltype(parent(getproperty(existing, name)))
        eltype(references) <: R || all(ref -> ref isa R, references) || return false
    end
    return true
end

function _incremental_distributed_output_addition!(
    model::CompositeModel,
    previous::CompiledDistributedOutputs,
    applications,
    applications_by_id,
    manual_application_ids,
    plans::CompiledDistributedOutputPlans,
    added_ids,
    new_targets, before_publish!,
)
    for (application_id, object_ids) in new_targets
        isempty(object_ids) && continue
        application = applications_by_id[application_id]
        isempty(_application_plans(plans.by_application, application.id)) ||
            return nothing
    end

    resolved_additions = _model_output_destination_rows(
        keytype(model.registry.objects), applications_by_id, plans)
    for raw_binding in previous.bindings
        binding = raw_binding::CompiledModelOutputDestinationBinding
        previous_plan = getfield(binding, :plan)::CompiledModelOutputDestinationPlan
        _visit_model_output_routes(_resolve_incremental_model_output_addition!,
            applications_by_id, plans.by_application, getfield(previous_plan, :slot),
            binding, model.registry.objects, model, resolved_additions, added_ids) || return nothing
    end

    _validate_model_output_destination_statuses!(model, resolved_additions)
    _validate_required_model_output_destinations!(model, resolved_additions)
    staged_ownership = empty(previous.writer_ownership)
    for (application_id, object_ids) in new_targets
        application_id in manual_application_ids && continue
        _with_metadata_entry(_record_application_writers!, applications_by_id, application_id,
            staged_ownership, previous, object_ids)
    end
    _record_destination_writers!(staged_ownership, previous, resolved_additions)
    _validate_compiled_writer_ownership!(staged_ownership, applications_by_id)
    prospective = CompiledDistributedOutputs(previous.bindings, previous.by_execution_target,
        _LookupOverlay(previous.writer_ownership, staged_ownership),
        previous.destination_ids_by_application_variable)
    before_publish!(prospective, resolved_additions)

    column_additions = _model_output_column_additions(previous.bindings)
    for resolved in resolved_additions
        key = (resolved.plan.application_id, resolved.execution_object_id)
        groups = previous.by_execution_target[key]
        binding = getproperty(groups, resolved.plan.group)
        columns = _model_output_destination_columns(
            model, resolved.plan, resolved.destination_ids,
        )
        replace_columns = !_can_append_model_output_columns(binding.columns, columns)
        if replace_columns && !isempty(binding.destination_ids)
            # Widen this group with the same status cells used at preparation.
            columns = _model_output_destination_columns(model, resolved.plan,
                [binding.destination_ids; resolved.destination_ids])
        end
        _append_model_output_column_addition!(column_additions, binding,
            resolved.destination_ids, columns, replace_columns)
    end

    for (key, owners) in staged_ownership
        previous.writer_ownership[key] = owners
    end
    for addition in column_additions
        binding = addition.binding
        destination_ids = addition.destination_ids
        addition.replace_columns && setfield!(binding, :columns, addition.columns)
        for variable_ in binding.plan.variable_names
            variable = Symbol(variable_)
            if !addition.replace_columns
                append!(parent(getproperty(binding.columns, variable)),
                    parent(getproperty(addition.columns, variable)))
            end
            indexed_ids = previous.destination_ids_by_application_variable[
                (binding.application_id, variable)
            ]
            indexed_ids === binding.destination_ids ||
                _insert_sorted_object_ids!(indexed_ids, destination_ids)
        end
        first_position = length(binding.destination_ids) + 1
        append!(binding.destination_ids, destination_ids)
        for (offset, object_id) in enumerate(destination_ids)
            binding.destination_index[object_id] = first_position + offset - 1
        end
        binding.membership_generation = UInt64(model.revision)
    end
    changed_targets = _object_key_set(keytype(previous.by_execution_target))
    for resolved in resolved_additions
        push!(changed_targets, (resolved.plan.application_id, resolved.execution_object_id))
    end
    return previous, changed_targets, nothing
end

function _refresh_model_distributed_outputs(
    model::CompositeModel,
    previous::CompiledDistributedOutputs,
    applications,
    applications_by_id,
    manual_application_ids,
    plans::CompiledDistributedOutputPlans,
    added_ids,
    new_targets,
    pure_addition, before_publish!,
)
    if pure_addition
        incremental = _incremental_distributed_output_addition!(
            model,
            previous,
            applications,
            applications_by_id,
            manual_application_ids,
            plans,
            added_ids,
            new_targets, before_publish!,
        )
        isnothing(incremental) || return incremental
    end
    current = _compile_model_distributed_outputs(
        model,
        applications,
        applications_by_id,
        manual_application_ids,
        plans, before_publish!,
    )
    changed_targets = _changed_distributed_output_target_ids(previous, current)
    changed_writers_by_variable = if pure_addition
        # A new origin may write to a destination already in the registry.
        _new_writers_on_existing_destinations(
            model, current, new_targets, added_ids, applications_by_id, plans,
        )
    else
        _changed_writers_on_surviving_destinations(
            model, previous, current, changed_targets, applications_by_id, plans,
        )
    end
    return current, changed_targets, changed_writers_by_variable
end

function _append_output_destination_writer!(plan, destination, by_variable)
    if isnothing(by_variable)
        by_variable = Dict{Symbol,Vector{Tuple{ObjectId,Symbol}}}()
    end
    for variable in plan.variable_names
        push!(get!(Vector{Tuple{ObjectId,Symbol}}, by_variable, variable),
            (destination, plan.application_id))
    end
    return by_variable
end

function _append_existing_destination_writers!(
    plan, destination_ids, added, by_variable,
)
    for destination in destination_ids
        destination in added && continue
        by_variable = _append_output_destination_writer!(plan, destination, by_variable)
    end
    return by_variable
end

function _new_output_plan_writers(
    plan, object_id, outputs, added, application, by_variable,
)
    key = (application.id, object_id)
    groups = get(outputs.by_execution_target, key, NamedTuple())::NamedTuple
    isdefined(groups, plan.group) || return by_variable
    return _with_model_output_destination_membership(
        _append_existing_destination_writers!, plan, groups, application,
        added, by_variable,
    )
end

function _new_output_application_writers(
    application_plans, object_id, outputs, added, application, by_variable,
)
    for slot in 1:length(application_plans)
        by_variable = _with_metadata_entry(
            _new_output_plan_writers, application_plans, slot,
            object_id, outputs, added, application, by_variable,
        )
    end
    return by_variable
end

function _new_output_application_writers(
    application::CompiledModelApplication, object_id, outputs, added,
    plans::CompiledDistributedOutputPlans, by_variable,
)
    return _with_metadata_entry(
        _new_output_application_writers, plans.by_application, application.id,
        object_id, outputs, added, application, by_variable,
    )
end

function _new_writers_on_existing_destinations(
    model, outputs, new_targets, added_ids, applications_by_id,
    plans::CompiledDistributedOutputPlans,
)
    added = Set(added_ids)
    by_variable = nothing
    for (application_id, origins) in new_targets, origin in origins
        object_id = _index_object_id(model.registry.objects, origin)
        by_variable = _with_metadata_entry(
            _new_output_application_writers, applications_by_id,
            application_id, object_id, outputs, added, plans, by_variable,
        )
    end
    return by_variable
end

function _append_changed_destination_writers!(
    plan, other_ids, model, destination_ids, by_variable,
)
    for destination in destination_ids
        haskey(model.registry.objects, destination) || continue
        first(_sorted_object_id_position(other_ids, destination)) && continue
        by_variable = _append_output_destination_writer!(plan, destination, by_variable)
    end
    return by_variable
end

function _compare_changed_destination_writers!(
    plan, destination_ids, model, other, application, by_variable,
)
    isdefined(other, plan.group) || return _append_changed_destination_writers!(
        plan, (), model, destination_ids, by_variable,
    )
    return _with_model_output_destination_membership(
        _append_changed_destination_writers!, plan, other, application,
        model, destination_ids, by_variable,
    )
end

function _changed_output_plan_writers(
    plan, object_id, model, outputs, other_outputs, application, by_variable,
)
    key = (application.id, object_id)
    groups = get(outputs.by_execution_target, key, NamedTuple())::NamedTuple
    isdefined(groups, plan.group) || return by_variable
    other = get(other_outputs.by_execution_target, key, NamedTuple())::NamedTuple
    return _with_model_output_destination_membership(
        _compare_changed_destination_writers!, plan, groups, application,
        model, other, application, by_variable,
    )
end

function _changed_output_application_writers(
    application_plans, object_id, model, previous, current, application,
    by_variable,
)
    for (outputs, other_outputs) in ((previous, current), (current, previous))
        for slot in 1:length(application_plans)
            by_variable = _with_metadata_entry(
                _changed_output_plan_writers, application_plans, slot,
                object_id, model, outputs, other_outputs, application, by_variable,
            )
        end
    end
    return by_variable
end

function _changed_output_application_writers(
    application::CompiledModelApplication, object_id, model, previous, current,
    plans::CompiledDistributedOutputPlans, by_variable,
)
    return _with_metadata_entry(
        _changed_output_application_writers, plans.by_application, application.id,
        object_id, model, previous, current, application, by_variable,
    )
end

function _changed_writers_on_surviving_destinations(
    model, previous, current, changed_targets, applications_by_id,
    plans::CompiledDistributedOutputPlans,
)
    by_variable = nothing
    for (application_id, raw_object_id) in changed_targets
        object_id = _index_object_id(model.registry.objects, raw_object_id)
        by_variable = _with_metadata_entry(
            _changed_output_application_writers, applications_by_id,
            application_id, object_id, model, previous, current, plans, by_variable,
        )
    end
    return by_variable
end

function _force_distributed_producer_rebinds!(forced, model, bindings, by_variable)
    for binding in bindings
        Base.@inline _with_model_input_binding(
            _force_distributed_producer_rebind!, bindings, binding,
            forced, model, by_variable,
        )
    end
    return nothing
end

function _force_distributed_producer_rebind!(binding, forced, model, by_variable)
    binding.origin === :inferred_same_object && return nothing
    (binding.carrier_hint === :temporal_stream ||
     !isnothing(binding.process) || !isnothing(binding.application)) ||
        return nothing
    candidates = get(by_variable, binding.source_var, ())
    isempty(candidates) && return nothing
    consumer_id = _index_object_id(model.registry.objects, binding.consumer_id)
    default_scope = _default_dependency_scope(model, consumer_id)
    for (raw_destination, producer) in candidates
        producer in binding.plan.potential_source_application_ids || continue
        destination = _index_object_id(model.registry.objects, raw_destination)
        Base.@inline _selector_matches_object_id(
            model,
            binding.matcher,
            destination,
            consumer_id,
            true,
            default_scope,
            false,
        ) || continue
        push!(forced, (binding.application_id, consumer_id, binding.input))
        break
    end
    return nothing
end

_model_input_status_reference(binding) =
    binding.carrier isa Ref ?
    binding.carrier : Ref(binding.carrier)

function _model_input_status_references(objects::AbstractDict{I}, bindings) where {I<:ObjectId}
    references = _object_key_index(Tuple{Symbol,I,Symbol}, Ref)
    for binding in bindings
        _with_model_input_binding(_index_model_input_reference!, bindings, binding,
            references, objects)
    end
    return references
end

function _index_model_input_reference!(binding, references, objects)
    binding.carrier_hint === :temporal_stream && return nothing
    isnothing(binding.carrier) && return nothing
    consumer_id = _index_object_id(objects, binding.consumer_id)
    references[(binding.application_id, consumer_id, binding.input)] =
        _model_input_status_reference(binding)
    return nothing
end

# Projection uses existing raw binding families; no references or values are made.
function _model_input_status_reference_types(B)
    references = Any[]
    for Binding in _model_input_binding_family_types(B)
        Carrier = fieldtype(Binding, :carrier)
        # Both the final-reference table and its consumers skip absent carriers.
        Carrier === Nothing && continue
        isconcretetype(Carrier) || throw(ArgumentError(
            "An input status reference requires an exact prepared carrier type."))
        Reference = Carrier <: Ref ? Carrier : Base.RefValue{Carrier}
        isconcretetype(Reference) || throw(ArgumentError(
            "An input status reference requires an exact prepared reference type."))
        Reference in references || push!(references, Reference)
    end
    return Tuple(references)
end

@generated function _with_model_input_status_reference(f::F,
    binding::B, reference, args::Vararg{Any,N},
) where {F,B<:CompiledModelInputBinding,N}
    references = _model_input_status_reference_types(B)
    branches = [:(reference isa $R && return f(reference::$R, args...)) for R in references]
    return quote
        $(branches...)
        throw(ArgumentError("The input status reference is outside its prepared binding family."))
    end
end

Base.@noinline function _stage_model_input_default!(value, recipe, variable, context)
    reference = isnothing(context.final_references) ? nothing :
        get(context.final_references, (context.application_id, context.object_id, variable), nothing)
    if isnothing(reference)
        _status_recipe_add_default!(context.model, recipe, context.object_id, variable, value;
            application_id=context.application_id, origin=:model_input_default,
            conversion_records=context.conversion_records)
        context.default_status_updates[(context.object_id, variable)] = true
        return nothing
    end
    reference isa Ref || throw(ArgumentError("An input status reference must be a Ref."))
    # Keep the existing conversion/validation even when the carrier owns storage.
    _no_status_conversion(context.model.status_conversion) ||
        _materialize_status_value(context.model, variable, value;
            object_id=context.object_id, application_id=context.application_id,
            origin=:model_input_default, private_copy=true,
            conversion_records=context.conversion_records)
    _status_recipe_set_reference!(recipe, variable, reference)
    counter = context.input_default_rewrites_avoided
    isnothing(counter) || (counter[] += 1)
    return nothing
end

function _stage_model_bound_input_reference!(binding, context)
    binding.carrier_hint == :temporal_stream && return nothing
    isnothing(binding.carrier) && return nothing
    preparation = get(context.recipes, binding.consumer_id, nothing)
    if isnothing(preparation)
        preparation = _model_object(context.model, binding.consumer_id).status
        preparation isa Status || return nothing
    end
    reference = isnothing(context.final_references) ?
        _model_input_status_reference(binding) :
        get(context.final_references,
            (binding.application_id, binding.consumer_id, binding.input), nothing)
    isnothing(reference) && (reference = _model_input_status_reference(binding))
    return Base.@inline _with_canonical_status_preparation(
        _stage_model_bound_input_reference_with_preparation!, context.recipes,
        context.model.registry.objects.catalog, preparation, reference, binding, context)
end

@inline function _stage_model_bound_input_reference_with_preparation!(preparation,
    reference, binding, context,
)
    return Base.@inline _with_model_input_status_reference(
        _stage_admitted_model_input_reference!, binding,
        reference, preparation, binding.consumer_id, binding.input, context)
end

# Once the binding has admitted its carrier, staging needs only its destination
# and cell. Bindings with different selectors or clocks can share this worker.
Base.@noinline function _stage_admitted_model_input_reference!(reference, preparation,
    object_id, variable, context,
)
    if preparation isa Status
        if !hasproperty(preparation, variable) || refvalue(preparation, variable) !== reference
            recipe = _status_recipe_for_object!(context.recipes, context.recipe_order,
                context.model, object_id)
            _with_canonical_status_recipe(_status_recipe_set_reference!, context.recipes,
                recipe, variable, reference)
        end
    elseif !_status_recipe_has_variable(preparation, variable) ||
           _status_recipe_reference(preparation, variable) !== reference
        _status_recipe_set_reference!(preparation, variable, reference)
    end
    context.default_status_updates[(object_id, variable)] = false
    return nothing
end

function _prepare_model_input_statuses_batched!(
    model::CompositeModel,
    applications,
    applications_by_id,
    bindings;
    final_references=nothing,
    performance=nothing,
)
    I = keytype(model.registry.objects)
    recipes = _canonical_status_recipe_storage(model, I)
    recipe_order = I[]
    record_conversions = !_no_status_conversion(model.status_conversion)
    conversion_records = record_conversions ? Dict{Any,Any}() : model.status_conversion_records
    default_status_updates = _object_key_index(Tuple{I,Symbol}, Bool)
    # Keep optional telemetry local until the staged status transaction succeeds.
    input_default_rewrites_avoided = isnothing(performance) ? nothing : Ref(0)
    context = (; model, recipes, recipe_order, final_references,
        conversion_records, default_status_updates, input_default_rewrites_avoided)
    for partial in applications
        Base.@inline _with_model_application(applications_by_id, partial) do application
            _model_input_names(application)
            schemas = _application_default_schemas(application, Val(:inputs))
            for id in application.target_ids
                Base.@inline _with_application_defaults(application, id, schemas, Val(:inputs)) do defaults, object_id
                    preparation = _status_preparation_for_object!(
                        recipes, recipe_order, model, object_id)
                    selected = (; context..., application_id=application.id, object_id)
                    _with_canonical_status_preparation(_stage_model_status_defaults!,
                        recipes, model.registry.objects.catalog, preparation, defaults,
                        keys(defaults), _stage_model_input_default!, selected)
                    return nothing
                end
            end
            return nothing
        end
    end

    for binding in bindings
        Base.@inline _with_model_input_binding(_stage_model_bound_input_reference!,
            bindings, binding, context)
    end

    result = _apply_status_recipes!(
        model,
        recipes,
        recipe_order;
        performance=performance,
    )
    record_conversions && merge!(model.status_conversion_records, conversion_records)
    for ((object_id, variable), is_default) in default_status_updates
        variables = get!(
            model.input_default_status_variables,
            object_id,
            Set{Symbol}(),
        )
        if is_default
            push!(variables, variable)
        else
            delete!(variables, variable)
        end
    end
    if !isnothing(input_default_rewrites_avoided) && !iszero(input_default_rewrites_avoided[])
        _runtime_performance_count!(
            performance,
            :input_default_status_rewrites_avoided,
            input_default_rewrites_avoided[],
        )
    end
    return result
end

function _private_temporal_value(value)
    return _private_initial_value(value)
end

# Test source ownership inside the existing finite application metadata branch.
_application_writes_source_variable(application, distributed_outputs, source_id, source_var) =
    _application_writes_object_variable(distributed_outputs, application, source_id, source_var)

function _temporal_source_application(
    binding::CompiledModelInputBinding,
    source_id::ObjectId,
    applications_by_id,
    application_positions,
    distributed_outputs=NoCompiledDistributedOutputs(),
)
    isempty(binding.source_application_ids) && return nothing
    length(binding.source_application_ids) == 1 &&
        return only(binding.source_application_ids)
    matches = Symbol[
        application_id for application_id in binding.source_application_ids
        if Base.@inline _with_metadata_entry(
            _application_writes_source_variable, applications_by_id, application_id,
            distributed_outputs, source_id, binding.source_var,
        )
    ]
    canonical_application = _distributed_temporal_source_application(
        distributed_outputs,
        source_id,
        binding.source_var,
        matches,
    )
    isnothing(canonical_application) || return canonical_application
    if length(matches) == 1
        return only(matches)
    elseif isempty(matches)
        binding.policy isa PreviousTimeStep && return nothing
        error(
            "Temporal model input `$(binding.input)` from ",
            "`$(_object_id_text(source_id)).$(binding.source_var)` has no source application ",
            "matching object `$(_object_id_text(source_id))`.",
        )
    elseif binding.policy isa PreviousTimeStep
        return last(sort!(matches; by=application_id -> application_positions[application_id]))
    end
    io = IOBuffer()
    print(io, "Temporal model input `", String(binding.input), "` from `",
        _object_id_text(source_id), ".", String(binding.source_var),
        "` has ambiguous source applications `")
    _print_selector_diagnostic(io, matches, Any[])
    print(io, "`. Add `application=...` to the `inputs=...` selector.")
    error(String(take!(io)))
end

_distributed_temporal_source_application(
    ::NoCompiledDistributedOutputs,
    ::ObjectId,
    ::Symbol,
    matches,
) = nothing

@inline function _last_matching_writer(matches, owners)
    for owner in Iterators.reverse(owners)
        matches(owner) && return owner
    end
    return nothing
end

@inline _last_matching_writer(matches, ::Tuple{}) = nothing
@inline function _last_matching_writer(matches, owners::Tuple)
    owner = last(owners)
    return matches(owner) ? owner : _last_matching_writer(matches, Base.front(owners))
end

function _distributed_temporal_source_application(
    distributed_outputs::CompiledDistributedOutputs,
    source_id::ObjectId,
    source_var::Symbol,
    matches,
)
    isempty(matches) && return nothing
    matching_ids = Set(matches)
    owners = get(
        distributed_outputs.writer_ownership,
        (source_id, source_var),
        (),
    )
    owner = _last_matching_writer(owner -> owner.application_id in matching_ids, owners)
    return isnothing(owner) ? nothing : owner.application_id
end

_status_view_execution_stamp(previous::CompiledModelStatusView, model, key) = previous.execution_stamp
@inline function _status_view_execution_stamp(model, key, previous, schema)
    isnothing(previous) && return _targeted_call_execution_stamp(model, key)
    return Base.@inline _with_model_status_view(_status_view_execution_stamp,
        schema, first(key), previous, model, key)
end

function _compile_model_status_views(
    model::CompositeModel,
    applications,
    applications_by_id,
    input_bindings_by_target,
    input_binding_storage,
    application_order,
    distributed_outputs=NoCompiledDistributedOutputs();
    status_view_schema,
)
    views = _object_key_index(Tuple{Symbol,keytype(model.registry.objects)}, Any)
    previous = getfield(model, :binding_cache)
    previous_views = previous isa CompiledCompositeModel ? previous.status_views_by_target : nothing
    positions = Dict(
        application_id => index
        for (index, application_id) in pairs(application_order)
    )
    for application in applications
        for object_id in application.target_ids
            key = (application.id, object_id)
            views[key] = _compile_model_status_view(
                model,
                application,
                object_id,
                get(input_bindings_by_target, key, ()),
                applications_by_id,
                positions,
                distributed_outputs,
                _status_view_execution_stamp(model, key,
                    isnothing(previous_views) ? nothing : get(previous_views, key, nothing), status_view_schema),
                status_view_schema, input_binding_storage,
            )
        end
    end
    return views
end

input_carrier(binding::CompiledModelInputBinding) = binding.carrier
has_reference_carrier(binding::CompiledModelInputBinding) = !isnothing(binding.carrier)
input_value(binding::CompiledModelInputBinding) = _input_value(binding.carrier)
_input_value(::Nothing) = nothing
_input_value(carrier::Ref) = carrier[]
_input_value(carrier::RefVector) = carrier
_input_value(carrier::ObjectRefVector) = carrier

# All partial applications share their plan and its output ports with the
# catalog entry. Read the planned writer once, before inspecting live membership.
_input_writer_targets(application, variable) =
    (application.target_ids, variable in _model_output_names(application))

_input_member_has_id(application, id) = application.id === id

function _planned_input_writer_matches(
    applications_by_object, applications_by_id, source_ids, source_var, application_id,
    distributed_outputs,
)
    target_ids, writes_local = _with_metadata_entry(
        _input_writer_targets, applications_by_id, application_id, source_var,
    )
    for source_id in source_ids
        writes_local && first(_sorted_object_id_position(target_ids, source_id)) && return true
        _is_distributed_input_writer(distributed_outputs, application_id, source_id, source_var) &&
            return true
        writes_local || continue
        # A targeted initializer can see a partial application before its
        # newborn appears in the published target vector.
        for member in get(applications_by_object, source_id, ())
            matched = Base.@inline _with_model_application(_input_member_has_id,
                applications_by_id, member::CompiledModelApplication, application_id)
            matched && return true
        end
    end
    return false
end

# All multi-producer input routes in this catalog share the same owner check.
# The live member can be a partial application from a targeted newborn.
Base.@noinline function _admitted_input_source_id(applications_by_id,
    @nospecialize(member::CompiledModelApplication))
    return _with_model_application(application -> application.id, applications_by_id, member)
end

function _matching_input_source_applications(
    applications_by_object,
    source_ids,
    source_var::Symbol,
    process_filter,
    application_filter,
    distributed_outputs=NoCompiledDistributedOutputs(),
    potential_source_application_ids=(),
    local_source_application_ids=nothing;
    applications_by_id::CompiledMetadataTable,
    allow_empty::Bool=false,
)
    potential_application_id =
        length(potential_source_application_ids) == 1 ?
        only(potential_source_application_ids) : nothing
    use_planned_singleton = !isnothing(potential_application_id) &&
                            haskey(applications_by_id, potential_application_id)
    matches = if use_planned_singleton
        application_id = potential_application_id
        matched = _planned_input_writer_matches(applications_by_object, applications_by_id,
            source_ids, source_var, application_id, distributed_outputs)
        matched ? Symbol[application_id] : Symbol[]
    else
        resolved = Symbol[]
        for source_id in source_ids
            for raw_application in get(applications_by_object, source_id, ())
                if isnothing(local_source_application_ids)
                    Base.@inline _with_model_application(
                        applications_by_id, raw_application::CompiledModelApplication,
                        resolved, source_var, process_filter, application_filter,
                    ) do application, matches, variable, process, application_name
                        variable in _model_output_names(application) || return nothing
                        isnothing(process) || application.process == process || return nothing
                        isnothing(application_name) || application.id == application_name || return nothing
                        application.id in matches || push!(matches, application.id)
                        return nothing
                    end
                else
                    id = _admitted_input_source_id(applications_by_id, raw_application::CompiledModelApplication)
                    id in local_source_application_ids && !(id in resolved) && push!(resolved, id)
                end
            end
            _append_distributed_input_source_applications!(
                resolved,
                distributed_outputs,
                source_id,
                source_var,
                process_filter,
                application_filter,
                applications_by_id,
            )
        end
        resolved
    end
    if !allow_empty &&
       (!isnothing(process_filter) || !isnothing(application_filter)) &&
       isempty(matches)
        error(
            "Input selector for source variable `$(source_var)` requested",
            isnothing(process_filter) ? "" : " process `$(process_filter)`",
            isnothing(application_filter) ? "" : " application `$(application_filter)`",
            ", but no matching source application was found."
        )
    end
    return matches
end

_append_distributed_input_source_applications!(
    matches,
    ::NoCompiledDistributedOutputs,
    args...,
) = matches

function _append_distributed_input_source_applications!(
    matches,
    distributed_outputs::CompiledDistributedOutputs,
    source_id::ObjectId,
    source_var::Symbol,
    process_filter,
    application_filter,
    applications_by_id,
)
    owners = get(
        distributed_outputs.writer_ownership,
        (source_id, source_var),
        (),
    )
    isempty(owners) && return matches
    for owner in owners
        isnothing(applications_by_id) && error(
            "Distributed output producer matching requires the compiled application index.",
        )
        owner.application_id in matches && continue
        haskey(applications_by_id, owner.application_id) || continue
        _with_metadata_entry(applications_by_id, owner.application_id) do application
            isnothing(process_filter) ||
                application.process == process_filter || return nothing
            isnothing(application_filter) ||
                application.id == application_filter || return nothing
            push!(matches, application.id)
            return nothing
        end
    end
    return matches
end

function _application_writes_object_variable(
    ::NoCompiledDistributedOutputs,
    application,
    object_id::ObjectId,
    variable::Symbol,
)
    return first(
        _sorted_object_id_position(
            application.target_ids,
            object_id,
        ),
    ) &&
           variable in _model_output_names(application)
end

function _application_writes_object_variable(
    distributed_outputs::CompiledDistributedOutputs,
    application,
    object_id::ObjectId,
    variable::Symbol,
)
    first(
        _sorted_object_id_position(
            application.target_ids,
            object_id,
        ),
    ) &&
        variable in _model_output_names(application) && return true
    return _is_distributed_input_writer(distributed_outputs, application.id, object_id, variable)
end

_is_distributed_input_writer(::NoCompiledDistributedOutputs, application_id, object_id, variable) = false

function _is_distributed_input_writer(distributed_outputs::CompiledDistributedOutputs,
    application_id, object_id, variable)
    return any(
        owner -> owner.application_id == application_id,
        get(distributed_outputs.writer_ownership, (object_id, variable), ()),
    )
end

_selector_constraint_values(value) =
    isnothing(value) ? () : _selector_candidate_values(value)

# Scenario plans can disprove overlap only when immutable fixed-label domains
# are disjoint. Scope, topology, relations, and object membership may change at
# lifecycle barriers, so every unresolved case remains a potential overlap.
# Object-level multiplicity and writer ambiguity are still validated when
# concrete targets exist.
function _selector_labels_may_overlap(left, right)
    a, b = criteria(left), criteria(right)
    return _selector_constraints_overlap(a, b, :scale) &&
        _selector_constraints_overlap(a, b, :kind) &&
        _selector_constraints_overlap(a, b, :species) &&
        _selector_constraints_overlap(a, b, :id)
end

@inline function _selector_constraints_overlap(left, right, key)
    a = _selector_constraint_values(_criteria_value(left, key))
    b = _selector_constraint_values(_criteria_value(right, key))
    return isempty(a) || isempty(b) || any(in(b), a)
end

# The consumer type varies with the model and its ports. Source discovery
# only needs the selected labels and the already indexed writer declarations.
Base.@nospecializeinfer function _potential_input_source_application_ids(
    writer_applications,
    consumer_application,
    selector,
    source_var::Symbol,
    process_filter,
    application_filter,
    origin::Symbol,
    distributed_output_plans,
    local_output_names,
)
    @nospecialize consumer_application selector
    _selector_from_status(selector) && return ()
    source_selector = origin == :inferred_same_object ?
                      applies_to(consumer_application.spec) : selector
    matches = Symbol[]
    for application in get(writer_applications, source_var, ())
        isnothing(process_filter) || application.process == process_filter || continue
        isnothing(application_filter) || application.id == application_filter || continue
        _application_may_output_variable(
            application,
            source_var,
            source_selector,
            local_output_names[application.id],
            distributed_output_plans,
        ) && push!(matches, application.id)
    end
    return Tuple(matches)
end

function _input_plan_writer_applications(
    applications,
    local_output_names,
    distributed_output_plans,
)
    writers = Dict{Symbol,Vector{AuthoredApplicationRecipe}}()
    for application in applications
        for variable in local_output_names[application.id]
            push!(get!(Vector{AuthoredApplicationRecipe}, writers, variable), application)
        end
        distributed_output_plans isa NoCompiledDistributedOutputPlans && continue
        for plan in get(
            distributed_output_plans.by_application,
            application.id,
            (),
        )
            for variable in plan.variable_names
                candidates = get!(Vector{AuthoredApplicationRecipe}, writers, variable)
                # An application can write the same name through several
                # destination plans. Keep it once, in application order.
                (isempty(candidates) || last(candidates).id != application.id) &&
                    push!(candidates, application)
            end
        end
    end
    return writers
end

function _application_may_output_variable(
    application,
    variable::Symbol,
    source_selector,
    local_output_names,
    plans::Union{NoCompiledDistributedOutputPlans,CompiledDistributedOutputPlans},
)
    variable in local_output_names &&
        _selector_labels_may_overlap(
            source_selector,
            applies_to(application.spec),
        ) && return true
    return _application_declares_distributed_output(application, variable, source_selector, plans)
end

_application_declares_distributed_output(
    application,
    variable::Symbol,
    source_selector,
    ::NoCompiledDistributedOutputPlans,
) = false

function _application_declares_distributed_output(
    application,
    variable::Symbol,
    source_selector,
    plans::CompiledDistributedOutputPlans,
)
    return Base.@inline _with_metadata_entry(
        _any_matching_output_destination, plans.by_application, application.id, variable, source_selector,
    )
end

@inline _matching_output_destination(plan, variable, selector) =
    variable in plan.variable_names && _selector_labels_may_overlap(selector, plan.selector)

function _any_matching_output_destination(plans, variable, selector)
    for index in eachindex(plans)
        (Base.@inline _with_metadata_entry(_matching_output_destination, plans, index,
            variable, selector)) && return true
    end
    return false
end

Base.@nospecializeinfer function _potential_call_application_ids(
    applications,
    selector,
    process_filter,
    application_filter,
)
    @nospecialize selector
    return Tuple(
        application.id for application in applications
        if (isnothing(process_filter) || application.process == process_filter) &&
           (isnothing(application_filter) || application.id == application_filter) &&
           _selector_labels_may_overlap(selector, applies_to(application.spec))
    )
end

Base.@nospecializeinfer function _input_plan_variable_contracts!(
    contracts_by_application::Dict{Symbol,NamedTuple},
    application,
)
    @nospecialize application
    application_id = application.id
    schema = get(contracts_by_application, application_id, nothing)
    isnothing(schema) || return schema
    schema = _authored_metadata_value(_application_ports(application).contracts)
    contracts_by_application[application_id] = schema
    return schema
end

# Preparation keeps real cells unchanged and retains every concrete prospective
# configured type. A current Ref32 does not change a future Default64 into Ref32.

function _many_scope_is_current(model, matcher)
    scope = matcher.scope
    scope isa Scope && return haskey(model.registry.objects,
        first(_named_scope_root_candidate(model, scope)))
    scope isa CompiledNamedScope && return haskey(model.registry.objects, scope.root_id)
    return true
end

function _many_current_application_targets(model, application)
    matcher = application.target_matcher
    _many_scope_is_current(model, matcher) || return ObjectId[]
    # Metadata needs membership, not the application's multiplicity check.
    many = _selector_as_many(applies_to(application.spec))
    return _resolve_object_ids(model, many, _resolve_selector_matcher(model, matcher))
end

function _status_reader_value_bound(model, ports, input, selector)
    T = _configured_status_value_type(model.status_conversion, input,
        getproperty(ports.input_types, input), get(ports.input_element_types, input, nothing))
    isnothing(T) && return nothing
    selector isa Many || return T
    return T <: AbstractVector ? eltype(T) : nothing
end

function _required_status_reader_bound(model, ports, input, selector)
    input in _required_input_names(ports) || return nothing
    return _status_reader_value_bound(model, ports, input, selector)
end

function _check_required_status_sources(_, ports, model, application_id, input, selector, variable, ids)
    T = _required_status_reader_bound(model, ports, input, selector)
    isnothing(T) && return nothing
    T === Union{} && throw(ArgumentError(
        "Required input `$input` on application `$application_id` can only read an empty selection."))
    for id in ids
        reference = _status_ref_or_nothing(model.registry.objects[id].status, variable)
        isnothing(reference) && continue
        eltype(reference) <: T || throw(ArgumentError(
            "Required input `$input` on application `$application_id` expects `$T` " *
            "from `$variable` on object `$(_object_id_text(id))`, got `$(eltype(reference))`."))
    end
    return nothing
end

function _many_current_source_ids(model, consumer, producer, variant, selector,
    source_selectors, distributed, input, source_var)
    current = Set{ObjectId}()
    if isnothing(producer)
        matcher = _authored_selector_matcher(selector)
        _many_scope_is_current(model, matcher) || return current
        matcher = _resolve_selector_matcher(model, matcher)
        # Status membership supplies type evidence at construction. The real
        # binding checks One/OptionalOne cardinality when the reader is active.
        evidence_selector = _selector_from_status(selector) ? _selector_as_many(selector) : selector
        for consumer_id in _many_current_application_targets(model, consumer)
            ids = _dependency_object_ids(model, evidence_selector, matcher, consumer_id)
            if _selector_from_status(selector) && !isempty(ids)
                _with_application_variant(_check_required_status_sources, consumer, consumer_id,
                    model, consumer.id, input, selector, source_var, ids)
            end
            union!(current, ids)
        end
    else
        isempty(source_selectors) && return current
        for execution_id in _many_current_application_targets(model, producer)
            _application_model(producer, execution_id) === variant || continue
            if distributed
                for destination in source_selectors
                    matcher = _authored_selector_matcher(destination)
                    _many_scope_is_current(model, matcher) || continue
                    union!(current, _dependency_object_ids(model, _selector_as_many(destination),
                        _resolve_selector_matcher(model, matcher), execution_id))
                end
            else
                push!(current, execution_id)
            end
        end
    end
    return current
end

function _many_model_variant_types(producer)
    model = model_(producer.spec)
    if model isa ObjectModelOverrides
        return map(model.variants.entries) do entry
            (entry.model, entry.ports.output_types, entry.ports.output_element_types)
        end
    end
    ports = _application_ports(producer)
    return ((model, ports.output_types, ports.output_element_types),)
end

function _add_status_writer_reference_types!(references, model, selector, variable, writers, plans)
    for writer in writers
        _application_may_output_variable(writer, variable, selector,
            _model_canonical_output_names(writer), plans) || continue
        _foreach_application_variant(writer) do _, ports
            R = _prepared_status_declared_reference(model.status_conversion, variable,
                getproperty(ports.output_types, variable), get(ports.output_element_types, variable, nothing))
            R === Union{} || append!(references, Base.uniontypes(R))
        end
    end
    return references
end

# Self can only select the consumer itself. An unscoped input defaults to Self
# on ordinary objects, but to SceneScope on scene objects.
function _disjoint_self_status_input(model, consumer, selector::Many)
    _selector_from_status(selector) || return false
    _selector_labels_may_overlap(applies_to(consumer.spec), selector) && return false
    matcher = _authored_selector_matcher(selector)
    (matcher.scope isa Self || matcher.relation isa Val{:self}) && return true
    isnothing(matcher.scope) && isnothing(matcher.relation) || return false
    targets = _many_current_application_targets(model, consumer)
    return !isempty(targets) && all(id -> _default_dependency_scope(model, id) isa Self, targets)
end

function _prepare_input_reference_types(model, consumer, input, selector,
    source_var, producer_ids, applications_by_id, writer_applications, distributed_output_plans)
    references = Any[]
    # A status read can see a canonical output before its first value has been
    # materialized. Its declared cell type does not create a stream dependency.
    if _selector_from_status(selector)
        _add_status_writer_reference_types!(references, model, selector, source_var,
            get(writer_applications, source_var, ()), distributed_output_plans)
    end
    add(R) = R in references || push!(references, R)
    bound = _status_reader_value_bound(model, _application_ports(consumer), input, selector)
    fallback = isnothing(bound) || bound === Union{} ? () : Base.uniontypes(bound)
    all(isconcretetype, fallback) || (fallback = ())
    producers = isempty(producer_ids) ? (nothing,) : producer_ids
    for producer_id in producers
        producer = isnothing(producer_id) ? nothing : applications_by_id[producer_id]
        distributed = !isnothing(producer) &&
            source_var in _model_distributed_output_names(producer)
        source_selectors = if isnothing(producer)
            (selector,)
        elseif distributed
            _application_output_selectors(producer, source_var, distributed_output_plans)
        elseif _publish_mode_for_output(producer.spec, source_var) === :stream_only
            ()
        else
            (applies_to(producer.spec),)
        end
        variants = isnothing(producer) ? ((nothing, nothing, nothing),) : _many_model_variant_types(producer)
        for (variant, output_types, element_types) in variants
            current = _many_current_source_ids(model, consumer, producer, variant,
                selector, source_selectors, distributed, input, source_var)
            missing_current = copy(current)
            for source_selector in source_selectors
                matcher = _authored_selector_matcher(source_selector)
                for object in values(model.registry.objects)
                    _matches_object_criteria(object; scale=matcher.scale, kind=matcher.kind,
                        species=matcher.species, id=matcher.id) || continue
                    status = object.status
                    status isa Status && hasproperty(status, source_var) || continue
                    reference = refvalue(status, source_var)
                    reference isa Ref || continue
                    add(typeof(reference))
                    delete!(missing_current, object.id)
                end
            end
            # Real current cells need no conversion. A concrete declared future
            # family is still admissible even when every current source has a cell.
            current_complete = !isempty(current) && isempty(missing_current)
            # The producer declaration chooses a prospective storage family;
            # actual transformed source references are still admitted by RT.
            candidates = if isnothing(producer)
                fallback
            else
                T = _configured_status_value_type(model.status_conversion, source_var,
                    getproperty(output_types, source_var), get(element_types, source_var, nothing))
                types = isnothing(T) || T === Union{} ? () : Base.uniontypes(T)
                isempty(types) || !all(isconcretetype, types) ? fallback : types
            end
            # An abstract Required may leave the prospective family unknown.
            # Existing complete references remain valid evidence; no transform
            # is called here to manufacture an additional type witness.
            if isempty(candidates)
                if selector isa Many && isempty(current) && isempty(references) &&
                   _disjoint_self_status_input(model, consumer, selector)
                    return Tuple{}
                end
                (current_complete || (isnothing(producer) && !isempty(references)) ||
                    (selector isa OptionalOne && isempty(current))) && continue
            end
            isempty(candidates) && throw(ArgumentError(
                "Many input `$(input)` on application `$(consumer.id)` has no concrete " *
                "configured source type for `$(source_var)`. Declare a concrete producer " *
                "or input element type, or provide its configured initial state."))
            for T in candidates
                T === Union{} && throw(ArgumentError(
                    "Many input `$(input)` has no configured source element type."))
                add(Base.RefValue{T})
            end
        end
    end
    if _selector_from_status(selector)
        bound = _required_status_reader_bound(model, _application_ports(consumer), input, selector)
        if !isnothing(bound)
            filter!(R -> bound !== Union{} && eltype(R) <: bound, references)
            isempty(references) && selector isa Many && return Tuple{}
        end
    end
    isempty(references) && !(selector isa OptionalOne) &&
        throw(ArgumentError("An input has no prepared reference family."))
    # Julia canonicalizes the union; its members give deterministic witness order.
    return Tuple{Base.uniontypes(Union{references...})...}
end

Base.@nospecializeinfer function _compiled_model_input_plan(
    model::CompositeModel,
    slot::Int,
    writer_applications,
    application,
    input::Symbol,
    selector,
    origin::Symbol,
    applications_by_id,
    distributed_output_plans,
    local_output_names,
    variable_contracts_by_application,
)
    # Selector and application values still determine the concrete final plan.
    @nospecialize application selector
    source_var = _selector_var(selector, input)
    process_filter = _criteria_get(criteria(selector), :process, nothing)
    application_filter = _selector_application(selector)
    order_after_application_ids = _validate_from_status_selector!(
        selector,
        process_filter,
        application_filter,
        applications_by_id,
        application.id,
    )
    potential_source_application_ids =
        _potential_input_source_application_ids(
        writer_applications,
        application,
        selector,
        source_var,
        process_filter,
        application_filter,
        origin,
        distributed_output_plans,
        local_output_names,
    )
    for producer_id in potential_source_application_ids
        _validate_model_variable_contract!(
            application,
            input,
            applications_by_id[producer_id],
            source_var,
            variable_contracts_by_application[application.id],
            _input_plan_variable_contracts!(
                variable_contracts_by_application,
                applications_by_id[producer_id],
            ),
        )
    end
    policy = _selector_has_policy(selector) ? _selector_policy(selector) : nothing
    breaks_same_step_cycle = policy isa PreviousTimeStep
    if breaks_same_step_cycle && policy.variable != input
        error(
            "PreviousTimeStep marker for input `$(input)` on application ",
            "`$(application.id)` names `$(policy.variable)`. Use ",
            "`PreviousTimeStep(:$(input))`."
        )
    end
    # Resolve local declarations once for a Many with several possible producers.
    # Object membership supplies the spatial filter and can change at each birth.
    local_source_application_ids = if _uses_planned_local_sources(selector, potential_source_application_ids)
        Symbol[writer.id for writer in get(writer_applications, source_var, ())
            if source_var in local_output_names[writer.id] &&
               (isnothing(process_filter) || writer.process === process_filter) &&
               (isnothing(application_filter) || writer.id === application_filter)]
    else
        nothing
    end
    route = InputRouteTag{input,source_var,_selector_from_status(selector)}(local_source_application_ids)
    return CompiledModelInputPlan(
        route,
        slot,
        application.slot,
        application.id,
        input,
        selector,
        _authored_selector_matcher(selector),
        origin,
        Tuple(order_after_application_ids),
        source_var,
        process_filter,
        application_filter,
        potential_source_application_ids,
        breaks_same_step_cycle,
        _selector_window(selector),
        _prepare_input_reference_types(model, application, input, selector,
            source_var, potential_source_application_ids,
            applications_by_id, writer_applications, distributed_output_plans),
    )
end

function _prepare_authored_input_records!(plans, model, applications, distributed_output_plans)
    records = Any[]
    applications_by_id = Dict(application.id => application for application in applications)
    local_output_names = Dict(application.id => _model_output_names(application)
        for application in applications)
    writer_applications = _input_plan_writer_applications(
        applications, local_output_names, distributed_output_plans)
    canonical_output_names = Dict(application.id => _model_canonical_output_names(application)
        for application in applications)
    variable_contracts_by_application = Dict{Symbol,NamedTuple}()
    for application in applications
        preflight = _capture_authored_metadata(:input_plans, application.id) do
            _input_plan_variable_contracts!(variable_contracts_by_application, application)
        end
        if preflight isa ScenarioPreparationFailure
            push!(records, preflight)
            continue
        end
        declared_inputs = value_inputs(application.spec)
        declared_inputs isa NamedTuple || (declared_inputs = NamedTuple())
        declared_names = Set(Symbol.(keys(declared_inputs)))
        for (input_name, selector) in pairs(declared_inputs)
            input = Symbol(input_name)
            record = _capture_authored_metadata(:input_plans, application.id) do
                _validate_declared_model_input_name!(application, input)
                selector isa AbstractObjectMultiplicity || error(
                    "Input binding `$(input)` on application `$(application.id)` must use an object selector.")
                _compiled_model_input_plan(model, length(plans) + 1, writer_applications,
                    application, input, selector,
                    get(input_origins(application.spec), input, :model_spec),
                    applications_by_id, distributed_output_plans, local_output_names,
                    variable_contracts_by_application)
            end
            push!(records, record)
            record isa CompiledModelInputPlan && push!(plans, record)
        end
        for input in _model_input_names(application)
            input in declared_names && continue
            for producer in get(writer_applications, input, ())
                producer.id == application.id && continue
                local_output = input in canonical_output_names[producer.id] &&
                    _selector_labels_may_overlap(applies_to(application.spec), applies_to(producer.spec))
                distributed_output = _application_declares_distributed_output(
                    producer, input, applies_to(application.spec), distributed_output_plans)
                (local_output || distributed_output) || continue
                selector = One(within=Self(), process=producer.process,
                    application=producer.id, var=input)
                record = _capture_authored_metadata(:input_plans, application.id) do
                    _compiled_model_input_plan(model, length(plans) + 1, writer_applications,
                        application, input, selector, :inferred_same_object,
                        applications_by_id, distributed_output_plans, local_output_names,
                        variable_contracts_by_application)
                end
                push!(records, record)
                record isa CompiledModelInputPlan && push!(plans, record)
            end
        end
    end
    return Tuple(records)
end

function _resolve_model_input_plan(model, plan::CompiledModelInputPlan, slot::Int)
    matcher = _resolve_selector_matcher(model, plan.matcher)
    matcher === plan.matcher && slot == plan.slot && return plan
    return CompiledModelInputPlan(plan.route, slot, plan.application_slot,
        plan.application_id, plan.input, plan.selector, matcher, plan.origin,
        plan.order_after_application_ids, plan.source_var, plan.process,
        plan.application, plan.potential_source_application_ids,
        plan.breaks_same_step_cycle, plan.window, plan.reference_types)
end

function _resolve_model_input_plans(model, preparation::ScenarioPreparation,
    applications, distributed_output_plans)
    program = preparation.program
    records = if _authored_program_matches(program, applications, distributed_output_plans)
        program.input_records
    else
        # A partial report is a different declaration set. Project the real
        # recipes through the SAME pure factory, without replaying a hook.
        _prepare_authored_input_records!(CompiledModelInputPlan[], model,
            _project_authored_applications(preparation, applications),
            distributed_output_plans)
    end
    plans = CompiledModelInputPlan[]
    for record in records
        plan = _authored_metadata_value(record)
        push!(plans, _resolve_model_input_plan(model, plan, length(plans) + 1))
    end
    return plans
end

function _prepare_authored_call_plans(application::AuthoredApplicationRecipe, applications, slot_offset::Int)
    plans = CompiledModelCallPlan[]
    calls = model_calls(application.spec)
    calls isa NamedTuple || return ()
    for (call_name, declaration) in pairs(calls)
        call = Symbol(call_name)
        selector = _call_binding_selector(declaration)
        mode = _call_binding_mode(declaration)
        process_filter = _criteria_get(criteria(selector), :process, nothing)
        application_filter = _selector_application(selector)
        potential_callee_application_ids = _potential_call_application_ids(
            applications, selector, process_filter, application_filter)
        push!(plans, CompiledModelCallPlan(
            slot_offset + length(plans) + 1, application.slot, application.id, call, mode,
            selector, _authored_selector_matcher(selector),
            get(call_origins(application.spec), call, :model_spec),
            process_filter, application_filter, multiplicity(selector),
            potential_callee_application_ids,
        ))
    end
    return Tuple(plans)
end

function _compile_model_call_plans(model::CompositeModel, applications)
    plans = CompiledModelCallPlan[]
    visible_applications = Set(application.id for application in applications)
    for application in applications
        for authored in application.call_plans
            # A partial diagnostic report can omit an invalid application.
            # Empty-but-valid applications remain visible, as in the full plan.
            potential = all(id -> id in visible_applications,
                authored.potential_callee_application_ids) ?
                authored.potential_callee_application_ids :
                Tuple(id for id in authored.potential_callee_application_ids
                    if id in visible_applications)
            push!(plans, CompiledModelCallPlan(
                length(plans) + 1, application.slot, application.id,
                authored.call, _compiled_call_mode(authored), authored.selector,
                _resolve_selector_matcher(model, authored.matcher), authored.origin,
                authored.process, authored.application, authored.multiplicity, potential,
            ))
        end
    end
    return plans
end

function _distributed_output_plans(applications, plans)
    isempty(plans) && return NoCompiledDistributedOutputPlans()
    return CompiledDistributedOutputPlans(Tuple(plans), _plans_by_application(applications, plans))
end

function _prepare_authored_output_records(applications)
    records = Any[]
    slot = 0
    for application in applications
        layout = _capture_authored_metadata(:output_destination_plans, application.id) do
            _output_destination_layout(application.spec,
                _model_distributed_output_names(application))
        end
        if layout isa ScenarioPreparationFailure
            push!(records, layout)
            continue
        end
        routes = Any[]
        for (destination_slot, destination) in enumerate(layout)
            record = _capture_authored_metadata(:output_destination_plans, application.id) do
                group = Symbol("output_", destination_slot)
                selector = destination.selector
                selector isa AbstractObjectMultiplicity || error(
                    "Output destination `$(group)` on application `$(application.id)` must use an object selector.")
                CompiledModelOutputDestinationPlan(slot + 1,
                    application.slot, application.id, group, selector,
                    _authored_selector_matcher(selector), destination.variable_names,
                    multiplicity(selector), destination.coverage)
            end
            push!(routes, record)
            record isa ScenarioPreparationFailure || (slot += 1)
        end
        push!(records, Tuple(routes))
    end
    ids = Tuple(application.id for application in applications)
    return CompiledMetadataTable(NamedTuple{ids}(Tuple(records)))
end

function _authored_distributed_output_plans(applications, output_records)
    plans = CompiledModelOutputDestinationPlan[]
    for application in applications
        records = output_records[application.id]
        records isa ScenarioPreparationFailure && continue
        for record in records
            record isa CompiledModelOutputDestinationPlan && push!(plans, record)
        end
    end
    return _distributed_output_plans(applications, plans)
end

function _resolve_model_output_destination_plans(model::CompositeModel,
    preparation::ScenarioPreparation, applications)
    plans = CompiledModelOutputDestinationPlan[]
    for application in applications
        # Deliver each saved partition error before this application's real
        # override validation and Scope resolution, retaining phase order.
        authored = _authored_metadata_value(preparation.program.output_records[application.id])
        distributed_names = _model_distributed_output_names(application)
        if !isnothing(_application_model_overrides(application))
            for replacement in values(_application_model_overrides(application))
                replacement_names = _distributed_output_names(replacement)
                _output_destination_layout(application.spec, replacement_names, replacement)
                Set(replacement_names) == Set(distributed_names) || error(
                    "Object override for application `$(application.id)` has incompatible distributed output names.")
            end
        end
        for record in authored
            plan = _authored_metadata_value(record)
            matcher = _resolve_selector_matcher(model, plan.matcher)
            push!(plans, CompiledModelOutputDestinationPlan(length(plans) + 1,
                plan.application_slot, plan.application_id, plan.group,
                plan.selector, matcher, plan.variable_names, plan.multiplicity,
                plan.coverage))
        end
    end
    return _distributed_output_plans(applications, plans)
end

function _project_authored_applications(preparation::ScenarioPreparation, applications)
    by_id = Dict(recipe.id => recipe for recipe in preparation.authored
        if recipe isa AuthoredApplicationRecipe)
    return Tuple(by_id[application.id] for application in applications)
end

function _authored_program_matches(program::AuthoredScenarioProgram,
    applications, distributed_output_plans)
    ids = Tuple(application.id for application in applications)
    ids === keys(program.output_records) || return false
    resolved = distributed_output_plans isa NoCompiledDistributedOutputPlans ?
        () : distributed_output_plans.plans
    index = 0
    for application in applications
        records = program.output_records[application.id]
        records isa ScenarioPreparationFailure && return false
        for authored in records
            authored isa ScenarioPreparationFailure && return false
            index += 1
            index <= length(resolved) || return false
            plan = resolved[index]
            authored.application_id === plan.application_id &&
                authored.group === plan.group && authored.selector === plan.selector &&
                authored.variable_names === plan.variable_names &&
                authored.coverage === plan.coverage || return false
        end
    end
    return index == length(resolved)
end

_application_plans(plans_by_application, application_id::Symbol) =
    plans_by_application[application_id]

function _append_potential_input_source_application!(
    application, matches, source_var::Symbol, process_filter, application_filter,
)
    if _application_declares_output_name(application, source_var) &&
       (isnothing(process_filter) || application.process == process_filter) &&
       (isnothing(application_filter) || application.id == application_filter)
        push!(matches, application.id)
    end
    return nothing
end

function _potential_input_source_applications(
    applications_by_id,
    source_var::Symbol,
    process_filter,
    application_filter,
)
    matches = Symbol[]
    for application_id in keys(applications_by_id)
        Base.@inline _with_metadata_entry(
            _append_potential_input_source_application!, applications_by_id,
            application_id, matches, source_var, process_filter, application_filter,
        )
    end
    sort!(matches)
    return matches
end

function _application_declares_output_name(application, variable::Symbol)
    # Destination layouts are validated before input bindings resolve.
    return variable in _application_ports(application).outputs.all_names
end

function _final_canonical_source_application(
    applications_by_object,
    source_ids,
    source_application_ids,
    source_var::Symbol,
    ::NoCompiledDistributedOutputs=NoCompiledDistributedOutputs();
    applications_by_id::CompiledMetadataTable,
)
    length(source_ids) == 1 || return source_application_ids
    matching_ids = Set(source_application_ids)
    canonical_ids = Symbol[]
    for raw_application in get(applications_by_object, only(source_ids), ())
        Base.@inline _with_model_application(
            applications_by_id, raw_application::CompiledModelApplication,
            canonical_ids, matching_ids, source_var,
        ) do application, resolved, matching, variable
            application.id in matching || return nothing
            _publish_mode_for_output(application.spec, variable) == :canonical || return nothing
            push!(resolved, application.id)
            return nothing
        end
    end
    isempty(canonical_ids) && return source_application_ids
    return Symbol[last(canonical_ids)]
end

function _final_canonical_source_application(
    applications_by_object,
    source_ids,
    source_application_ids,
    source_var::Symbol,
    distributed_outputs::CompiledDistributedOutputs;
    applications_by_id::CompiledMetadataTable,
)
    length(source_ids) == 1 || return source_application_ids
    matching_ids = Set(source_application_ids)
    owners = get(
        distributed_outputs.writer_ownership,
        (only(source_ids), source_var),
        (),
    )
    canonical_ids = Symbol[
        owner.application_id for owner in owners
        if owner.application_id in matching_ids
    ]
    isempty(canonical_ids) && return _final_canonical_source_application(
        applications_by_object,
        source_ids,
        source_application_ids,
        source_var,
        NoCompiledDistributedOutputs();
        applications_by_id,
    )
    return Symbol[last(canonical_ids)]
end

function _compile_model_input_bindings(
    model::CompositeModel,
    applications,
    manual_application_ids,
    input_recipes_by_application,
    distributed_outputs=NoCompiledDistributedOutputs();
    input_binding_storage=nothing,
    by_object=_applications_by_object(applications, model.registry.objects),
    by_id=_applications_by_id(applications),
)
    bindings = _model_input_binding_storage(input_binding_storage)
    return _compile_model_input_bindings!(bindings, model, applications, manual_application_ids,
        input_recipes_by_application, distributed_outputs, by_object, by_id)
end

function _compile_model_input_bindings!(bindings, model, applications, manual_application_ids,
    recipes, distributed_outputs, by_object, by_id, many_binding_cache=nothing,
    performance=nothing, recorder=nothing,
)
    for partial in applications
        isempty(partial.target_ids) && continue
        # Capturing the whole application would specialize the recipe lookup for every model type.
        application_id, process, target_ids = Base.@inline _with_model_application(by_id, partial) do application
            (application.id, application.process, application.target_ids)
        end
        _with_metadata_entry(recipes, application_id) do recipe
            _compile_application_consumer_bindings!(
                bindings, model, application_id, process, target_ids, recipe, manual_application_ids,
                by_object, by_id, distributed_outputs, many_binding_cache, performance, recorder,
            )
        end
    end
    return bindings
end

"""Resolved live object membership and validated producer ownership for one input."""
struct ResolvedInputSources{I<:AbstractVector{<:ObjectId}}
    source_ids::I
    source_application_ids::Vector{Symbol}
end

function _resolve_input_sources(
    model::CompositeModel,
    consumer_id::ObjectId,
    plan::CompiledModelInputPlan,
    applications_by_object,
    applications_by_id,
    source_ids_override=nothing,
    distributed_outputs=NoCompiledDistributedOutputs();
    query_cache=nothing, query_slot::Int=0,
)
    input_sym = _input_route_input(plan.route)
    selector = plan.selector
    source_var_tag = _input_route_source(plan.route)
    source_var = _input_reference_name(source_var_tag)
    process_filter = plan.process
    application_filter = plan.application
    source_ids = isnothing(source_ids_override) ?
        _input_route_source_ids(query_cache, query_slot, model, plan, consumer_id) :
        _input_binding_source_ids(model.registry.objects, source_ids_override)
    _filter_many_input_sources_by_writer!(
        source_ids,
        selector,
        source_var,
        process_filter,
        application_filter,
        applications_by_id,
        distributed_outputs,
        applications_by_object,
    )
    selector isa Many && sizehint!(source_ids, length(source_ids) + 1)
    source_application_ids = if _input_route_from_status(plan.route)
        Symbol[]
    else
        _matching_input_source_applications(
            applications_by_object,
            source_ids,
            source_var,
            process_filter,
            application_filter,
            distributed_outputs,
            plan.potential_source_application_ids,
            _planned_local_source_ids(plan);
            applications_by_id=applications_by_id,
            allow_empty=selector isa OptionalOne ||
                        (selector isa Many && isempty(source_ids)),
        )
    end
    if selector isa Many &&
       isempty(source_ids) &&
       (!isnothing(process_filter) || !isnothing(application_filter))
        source_application_ids = _potential_input_source_applications(
            applications_by_id,
            source_var,
            process_filter,
            application_filter,
        )
        isempty(source_application_ids) && error(
            "Input selector for source variable `$(source_var)` requested",
            isnothing(process_filter) ? "" : " process `$(process_filter)`",
            isnothing(application_filter) ? "" : " application `$(application_filter)`",
            ", but no matching source application was found.",
        )
    end
    if !(selector isa Many) &&
       isnothing(process_filter) &&
       isnothing(application_filter) &&
       length(source_application_ids) > 1
        source_application_ids = _final_canonical_source_application(
            applications_by_object,
            source_ids,
            source_application_ids,
            source_var,
            distributed_outputs;
            applications_by_id,
        )
    end
    if selector isa Many && length(source_application_ids) > 1
        source_application_ids = _final_many_source_applications(
            source_ids,
            source_application_ids,
            source_var,
            applications_by_id,
            distributed_outputs,
        )
    end
    if !(selector isa Many) && length(source_application_ids) > 1
        error(
            "Input `$(input_sym)` on application `$(plan.application_id)` matched several ",
            "source applications `", _selector_diagnostic_text(source_application_ids), "`. Add one of those canonical ",
            "identifiers as `application=...` to the `inputs=...` selector.",
        )
    end
    if selector isa OptionalOne &&
       (!isnothing(process_filter) || !isnothing(application_filter)) &&
       isempty(source_application_ids)
        source_ids = empty(source_ids)
    end
    return ResolvedInputSources(source_ids, source_application_ids)
end

function _materialize_input_route(
    model::CompositeModel,
    application_id::Symbol,
    application_process::Symbol,
    consumer_id::ObjectId,
    plan::CompiledModelInputPlan,
    sources::ResolvedInputSources,
    applications_by_id, statuses=nothing,
)
    input_sym = _input_route_input(plan.route)
    selector = plan.selector
    source_var_tag = _input_route_source(plan.route)
    source_var = _input_reference_name(source_var_tag)
    source_ids = sources.source_ids
    source_application_ids = sources.source_application_ids
    policy = _model_selector_policy(selector, applications_by_id, source_application_ids, source_var_tag)
    if policy isa PreviousTimeStep
        policy.variable == input_sym || error(
            "PreviousTimeStep marker for input `$(input_sym)` on application ",
            "`$(application_id)` names `$(policy.variable)`. Use ",
            "`PreviousTimeStep(:$(input_sym))`."
        )
    else
        _validate_policy_instance(
            something(_model_object(model, consumer_id).scale, :Default),
            application_process,
            input_sym,
            policy,
        )
    end
    stream_only_source = _has_stream_only_input_source(
        source_application_ids,
        source_var,
        applications_by_id,
    )
    carrier = if stream_only_source
        _stream_only_initial_carrier(
            model,
            selector,
            source_ids,
            source_application_ids,
            source_var,
            applications_by_id,
            plan.reference_types, statuses,
        )
    else
        _input_carrier(model, selector, source_ids, source_var_tag, plan.reference_types, statuses)
    end
    carrier_hint = if isempty(source_ids) && selector isa OptionalOne
        :optional_default
    elseif stream_only_source
        :temporal_stream
    else
        _carrier_hint(selector, policy, plan.window)
    end
    _validate_model_input_source!(
        model,
        application_id,
        consumer_id,
        input_sym,
        source_var,
        source_ids,
        carrier,
        carrier_hint, statuses,
    )
    return CompiledModelInputBinding(
        plan, consumer_id, source_ids, source_application_ids,
        policy, carrier_hint, carrier,
    )
end


function _resolve_materialize_input_route!(
    bindings,
    model::CompositeModel,
    application_id::Symbol,
    application_process::Symbol,
    consumer_id::ObjectId,
    plan::CompiledModelInputPlan,
    applications_by_object,
    applications_by_id,
    source_ids_override=nothing,
    distributed_outputs=NoCompiledDistributedOutputs();
    query_cache=nothing, query_slot::Int=0,
)
    sources = _resolve_input_sources(
        model, consumer_id, plan, applications_by_object, applications_by_id,
        source_ids_override, distributed_outputs; query_cache, query_slot,
    )
    push!(bindings, _materialize_input_route(
        model, application_id, application_process, consumer_id, plan,
        sources, applications_by_id, _route_cells(bindings),
    ))
    return bindings
end

_final_many_source_applications(
    source_ids,
    source_application_ids,
    source_var,
    applications_by_id,
    ::NoCompiledDistributedOutputs,
) = source_application_ids

function _final_many_source_applications(
    source_ids,
    source_application_ids,
    source_var::Symbol,
    applications_by_id,
    distributed_outputs::CompiledDistributedOutputs,
)
    matching_ids = Set(source_application_ids)
    canonical_ids = Symbol[]
    for source_id in source_ids
        owners = get(
            distributed_outputs.writer_ownership,
            (source_id, source_var),
            (),
        )
        writer = _last_matching_writer(owner -> owner.application_id in matching_ids, owners)
        final_owner = isnothing(writer) ? nothing : writer.application_id
        if isnothing(final_owner)
            for application_id in source_application_ids
                Base.@inline _with_metadata_entry(
                    _application_writes_source_variable, applications_by_id,
                    application_id, NoCompiledDistributedOutputs(), source_id, source_var,
                ) || continue
                application_id in canonical_ids ||
                    push!(canonical_ids, application_id)
            end
        elseif !(final_owner in canonical_ids)
            push!(canonical_ids, final_owner)
        end
    end
    return isempty(canonical_ids) ? source_application_ids : canonical_ids
end

function _filter_many_input_sources_by_writer!(
    source_ids,
    selector,
    source_var::Symbol,
    process_filter,
    application_filter,
    applications_by_id,
    distributed_outputs,
    applications_by_object,
)
    selector isa Many || return source_ids
    _selector_from_status(selector) && return source_ids
    isnothing(process_filter) && isnothing(application_filter) &&
        return source_ids
    filter!(source_ids) do source_id
        return _matches_input_source_writer(
            source_id,
            source_var,
            process_filter,
            application_filter,
            applications_by_id,
            distributed_outputs,
            applications_by_object,
        )
    end
    return source_ids
end

function _matches_input_source_writer(
    source_id,
    source_var,
    process_filter,
    application_filter,
    applications_by_id,
    distributed_outputs,
    applications_by_object,
)
    # This index also contains manual/stream-only writers and the targeted
    # initializer overlay, whose newborns are not in compiled target_ids yet.
    for raw_application in get(applications_by_object, source_id, ())
        local_writer = Base.@inline _with_model_application(
            applications_by_id, raw_application::CompiledModelApplication,
            source_var, process_filter, application_filter,
        ) do application, variable, process, application_name
            isnothing(process) || application.process == process || return false
            isnothing(application_name) || application.id == application_name || return false
            return variable in _model_output_names(application)
        end
        local_writer && return true
    end
    return _has_matching_distributed_input_writer(
        distributed_outputs,
        source_id,
        source_var,
        process_filter,
        application_filter,
        applications_by_id,
    )
end

_has_matching_distributed_input_writer(
    ::NoCompiledDistributedOutputs,
    args...,
) = false

function _has_matching_distributed_input_writer(
    distributed_outputs::CompiledDistributedOutputs,
    source_id,
    source_var,
    process_filter,
    application_filter,
    applications_by_id,
)
    owners = get(distributed_outputs.writer_ownership, (source_id, source_var), ())
    for owner in owners
        haskey(applications_by_id, owner.application_id) || continue
        matched = Base.@inline _with_metadata_entry(
            applications_by_id, owner.application_id, process_filter, application_filter,
        ) do application, process, application_name
            isnothing(process) || application.process == process || return false
            isnothing(application_name) || application.id == application_name || return false
            return true
        end
        matched && return true
    end
    return false
end

_model_input_names(application) = _application_ports(application).input_names

function _validate_model_input_source!(
    model::CompositeModel,
    application_id::Symbol,
    consumer_id::ObjectId,
    input_sym::Symbol,
    source_var::Symbol,
    source_ids::AbstractVector{I},
    carrier,
    carrier_hint::Symbol, statuses=nothing,
) where {I<:ObjectId}
    !isnothing(carrier) && return nothing
    status_source_ids = I[
        source_id for source_id in source_ids
        if _model_object(model, source_id).status isa Status ||
           (!isnothing(statuses) && haskey(statuses.recipes, source_id))
    ]
    isempty(status_source_ids) && return nothing
    io = IOBuffer()
    print(io, "Input binding `", String(input_sym), "` on application `", String(application_id),
        "` for object `", _object_id_text(consumer_id), "` reads `", String(source_var), "` from objects `[")
    for (index, source_id) in pairs(status_source_ids)
        index == 1 || print(io, ", ")
        _print_selector_diagnostic(io, source_id.value, Any[])
    end
    print(io, "]`, but no source `Status` reference is available.")
    error(String(take!(io)))
end

function _validate_declared_model_input_name!(application, input_sym::Symbol)
    input_names = Set(_model_input_names(application))
    input_sym in input_names && return nothing
    error(
        "Input binding `$(input_sym)` on application `$(application.id)` is not declared by ",
        "`inputs_` for process `$(application.process)`. Declared model inputs are ",
        "`", _selector_diagnostic_text(sort!(collect(input_names))), "`."
    )
end

function _bound_model_inputs(input_bindings, objects::AbstractDict{I}) where {I<:ObjectId}
    bound = _object_key_set(Tuple{Symbol,I,Symbol})
    for binding in input_bindings
        binding.policy isa PreviousTimeStep && continue
        binding.carrier_hint == :optional_default &&
            isnothing(binding.carrier) &&
            continue
        consumer_id = _index_object_id(objects, binding.consumer_id)
        push!(bound, (binding.application_id, consumer_id, binding.input))
    end
    return bound
end

function _validate_model_required_inputs!(model::CompositeModel, applications, applications_by_id, input_bindings)
    bound = _bound_model_inputs(input_bindings, model.registry.objects)
    I = keytype(model.registry.objects)
    missing = NamedTuple{(:application_id, :object_id, :input),Tuple{Symbol,I,Symbol}}[]
    for partial in applications
        Base.@inline _with_model_application(applications_by_id, partial) do application
            required_names = _required_input_names(_application_ports(application))
            for object_id in application.target_ids
                for input in required_names
                    (application.id, object_id, input) in bound && continue
                    status = model_status(model, object_id)
                    status isa Status && hasproperty(status, input) && continue
                    push!(
                        missing,
                        (
                            application_id=application.id,
                            object_id=_index_object_id(model.registry.objects, object_id),
                            input=input,
                        ),
                    )
                end
            end
            return nothing
        end
    end
    isempty(missing) && return nothing
    io = IOBuffer()
    print(io, "Missing required composite-model/object input(s): ")
    for (index, row) in pairs(missing)
        index == 1 || print(io, "; ")
        print(io, "`", String(row.application_id), "` on object `", _object_id_text(row.object_id),
            "` requires `", String(row.input), "`")
    end
    print(io, ". Provide the variable on object `Status`, add a `ModelSpec(...; inputs=...)` binding, ",
        "or add an unambiguous same-object producer.")
    error(String(take!(io)))
end

function _applications_by_object(applications, ::ObjectFamilyStore{I}) where {I<:ObjectId}
    by_object = Dict{I,Vector{Any}}()
    for application in applications
        for object_id in application.target_ids
            push!(get!(by_object, object_id, Any[]), application)
        end
    end
    return by_object
end

# A non-owning position view over the existing reverse-membership index. Its Any
# entries are compared only by identity inside the typed metadata owner. Positions
# belong to this catalog; a partial catalog need not use application.slot values.
struct ApplicationMembershipSlots{A<:CompiledMetadataTable,M}
    applications::A
    members::M
end

Base.eltype(::Type{<:ApplicationMembershipSlots}) = Int
Base.IteratorSize(::Type{<:ApplicationMembershipSlots}) = Base.HasLength()
Base.length(slots::ApplicationMembershipSlots) = length(slots.members)
Base.isempty(slots::ApplicationMembershipSlots) = isempty(slots.members)

@generated function _application_membership_slot(applications::CompiledMetadataTable{T}, member) where {T}
    branches = [:(member === getfield(getfield(applications, :entries), $slot) && return $slot)
        for slot in 1:fieldcount(T)]
    return quote
        $(branches...)
        throw(ArgumentError("Application membership is outside its compiled catalog."))
    end
end

function Base.iterate(slots::ApplicationMembershipSlots, state...)
    item = iterate(slots.members, state...)
    isnothing(item) && return nothing
    member, next = item
    return _application_membership_slot(slots.applications, member), next
end

@inline function _index_object_id(::AbstractDict{I}, object_id::ObjectId) where {I<:ObjectId}
    object_id isa I || throw(ArgumentError(
        "The object identity is outside the prepared index schema.",
    ))
    return object_id::I
end

function _application_membership_slots(compiled::CompiledCompositeModel, object_id::ObjectId)
    index = compiled.applications_by_object
    id = _index_object_id(index, object_id)
    return ApplicationMembershipSlots(compiled.applications_by_id, get(index, id, ()))
end

# The reverse index can also serve consumers that only need application names.
# Each slot is local to this catalog, including partial application catalogs.
function _application_membership_names(slots::ApplicationMembershipSlots)
    names = keys(slots.applications)
    return (names[slot] for slot in slots)
end

# Consume metadata inside its exact schema branch. Runtime Symbols select
# identities; integer keys select positions local to this owner, never model slots.
@generated function _with_metadata_entry(f::F, table::CompiledMetadataTable{T}, key::K, args::Vararg{Any,N}) where {F,T,K<:Union{Symbol,Integer},N}
    entry_keys = K <: Symbol ? fieldnames(T) : ntuple(identity, fieldcount(T))
    branches = [:(key == $(QuoteNode(entry_key)) &&
                  return f(getfield(getfield(table, :entries), $index), args...))
        for (index, entry_key) in enumerate(entry_keys)]
    missing = K <: Symbol ? :(throw(KeyError(key))) : :(throw(BoundsError(table, key)))
    return quote
        $(branches...)
        $missing
    end
end

# Some prepared indexes already own immutable named tuples. Select their
# scalar entry directly, without allocating a second metadata-table wrapper.
@generated function _with_metadata_entry(f::F, entries::T, key::Symbol,
    args::Vararg{Any,N},
) where {F,T<:NamedTuple,N}
    branches = [:(key === $(QuoteNode(name)) &&
                  return f(getfield(entries, $index), args...))
        for (index, name) in enumerate(fieldnames(T))]
    return quote
        $(branches...)
        throw(KeyError(key))
    end
end

# Execution plans already have a typed tuple boundary; its callback uses the
# same scalar-entry operation as fixed metadata owners. Never unwrap an owner
# into a tuple to enter this method.
@generated function _with_metadata_entry(f::F, entries::T, key::K, args::Vararg{Any,N}) where {F,T<:Tuple,K<:Integer,N}
    branches = [:(key == $index && return f(getfield(entries, $index), args...))
        for index in 1:fieldcount(T)]
    return quote
        $(branches...)
        throw(BoundsError(entries, key))
    end
end

@inline _with_metadata_entry(f, entries::AbstractVector, key::Integer, args::Vararg{Any,N}) where {N} = f(entries[key], args...)
@inline _with_metadata_entry(f, entries::AbstractDict, key::Symbol, args::Vararg{Any,N}) where {N} = f(entries[key], args...)

# Partial target selections borrow their existing target vector. Admit the
# actual application and its immutable plan in one typed metadata boundary.
@generated function _with_model_application(f::F, applications_by_id::CompiledMetadataTable{T},
    partial::CompiledModelApplication, args::Vararg{Any,N},
) where {F,T,N}
    branches = Expr[]
    for (index, application_id) in enumerate(fieldnames(T))
        A = fieldtype(T, index)
        A <: CompiledModelApplication || throw(ArgumentError(
            "Application metadata requires compiled model applications.",
        ))
        push!(branches, quote
            if application_id === $(QuoteNode(application_id))
                current = getfield(getfield(applications_by_id, :entries), $index)
                partial isa $A && getfield(partial, :plan) === getfield(current, :plan) ||
                    throw(ArgumentError("The application is outside its compiled metadata owner."))
                return f(partial::$A, args...)
            end
        end)
    end
    return quote
        $(Expr(:meta, :inline))
        plan = getfield(partial, :plan)::CompiledApplicationPlan
        application_id = getfield(plan, :id)::Symbol
        $(branches...)
        throw(KeyError(application_id))
    end
end

function _foreach_object_application(f::F, compiled::CompiledCompositeModel, object_id::ObjectId) where {F}
    slots = _application_membership_slots(compiled, object_id)
    for slot in slots
        _with_metadata_entry(f, slots.applications, slot, object_id)
    end
    return nothing
end

function _matching_callee_applications(applications, object_id::ObjectId, call_plan::CompiledModelCallPlan)
    proc, application_name_filter = call_plan.process, call_plan.application
    matches = Symbol[]
    for entry in get(applications, object_id, ())
        application = entry::CompiledModelApplication
        plan = getfield(application, :plan)::CompiledApplicationPlan
        isnothing(proc) || getfield(plan, :process) == proc || continue
        isnothing(application_name_filter) || getfield(plan, :id) == application_name_filter || continue
        push!(matches, getfield(plan, :id))
    end
    return matches
end

"""Resolve one call binding against the model and compiled application set.

This helper is deliberately non-mutating. Cold manual `Many` bindings use it
for diagnostics and graph inspection without enrolling themselves in lifecycle
tracking.
"""
function _resolved_compiled_call_membership(
    compiled::CompiledCompositeModel,
    binding::CompiledModelCallBinding,
)
    model = compiled.model
    object_ids = _application_target_ids(model, _dependency_object_ids(
        model,
        binding.selector,
        binding.matcher,
        binding.consumer_id,
    ))
    if bindings_dirty(model) && !isempty(lifecycle_delta(model).added)
        # A newborn has no compiled application/status/environment target until
        # the safe refresh barrier. Keep it out of a first complete view so the
        # observed binding's normal addition delta can append it exactly once.
        objects = model.registry.objects
        pending_added_ids = Set{keytype(objects)}()
        for snapshot in lifecycle_delta(model).added
            push!(pending_added_ids, _index_object_id(objects, snapshot.id))
        end
        filter!(object_id -> object_id ∉ pending_added_ids, object_ids)
    end
    application_ids = Symbol[]
    for object_id in object_ids
        append!(
            application_ids,
            _matching_callee_applications(
                compiled.applications_by_object,
                object_id,
                binding.plan,
            ),
        )
    end
    unique!(application_ids)
    return object_ids, application_ids
end

function _current_compiled_call_membership(
    compiled::CompiledCompositeModel,
    binding::CompiledModelCallBinding,
)
    _compiled_call_membership_is_observed(binding) && return (
        binding.callee_object_ids,
        binding.callee_application_ids,
    )
    return _resolved_compiled_call_membership(compiled, binding)
end

function _observe_compiled_call_membership!(
    compiled::CompiledCompositeModel,
    binding::CompiledModelCallBinding,
    ;
    resolve_current::Bool=true,
)
    _compiled_call_membership_is_observed(binding) && return binding
    if resolve_current
        object_ids, application_ids =
            _resolved_compiled_call_membership(compiled, binding)
        if binding.callee_object_ids != object_ids ||
           binding.callee_application_ids != application_ids
            empty!(binding.callee_object_ids)
            append!(binding.callee_object_ids, object_ids)
            empty!(binding.callee_application_ids)
            append!(binding.callee_application_ids, application_ids)
            _mark_compiled_call_membership_changed!(
                binding,
                compiled.model.revision,
            )
        end
    end
    _mark_compiled_call_membership_observed!(binding)
    binding_index = findfirst(
        candidate -> candidate === binding,
        compiled.call_bindings,
    )
    if !isnothing(binding_index)
        _index_dynamic_call_binding!(
            compiled.dynamic_call_binding_indices,
            compiled.model,
            binding,
            binding_index,
        )
        _index_observed_manual_call_binding_by_callee_target!(
            compiled.observed_manual_call_binding_indices_by_callee_target,
            binding,
            binding_index,
            compiled.applications_by_id,
        )
    end
    return binding
end

function _compile_call_plan_binding!(
    plan, bindings, model, application_id, consumer_id, application_objects,
)
    call_sym = plan.call
    selector = plan.selector
    proc = plan.process
    mode = _compiled_call_mode(plan)
    callee_object_ids, callee_application_ids = if mode === :initializer
        # Initializers never cache or track pre-existing target objects.
        # Their one scheduled application is statically validated, and
        # run_initializer! resolves only its explicit newborn identity.
        (
            keytype(model.registry.objects)[],
            Symbol[plan.potential_callee_application_ids...],
        )
    else
        object_ids = _application_target_ids(model, _dependency_object_ids(
            model,
            selector,
            plan.matcher,
            consumer_id,
        ))
        application_ids = Symbol[]
        for object_id in object_ids
            append!(
                application_ids,
                _matching_callee_applications(
                    application_objects,
                    object_id,
                    plan,
                ),
            )
        end
        unique!(application_ids)
        (object_ids, application_ids)
    end
    if mode === :manual &&
       isempty(callee_application_ids) && selector isa One
        matched_objects = join(String[_object_id_text(id) for id in callee_object_ids], ", ")
        error(
            "Call `$(call_sym)` on application `$(application_id)` matched objects ",
            "[$(matched_objects)] but no model application",
            isnothing(proc) ? "." : " with process `$(proc)`.",
        )
    end
    if mode === :manual && selector isa One &&
       length(callee_application_ids) != 1
        callee_applications = join([String(id) for id in callee_application_ids], ", ")
        error(
            "Call `$(call_sym)` on application `$(application_id)` expected one callee application, ",
            "got `[$(callee_applications)]`. Add `application=:name` to disambiguate."
        )
    elseif selector isa OptionalOne && length(callee_application_ids) > 1
        callee_applications = join([String(id) for id in callee_application_ids], ", ")
        error(
            "Call `$(call_sym)` on application `$(application_id)` expected zero or one callee application, ",
            "got `[$(callee_applications)]`. Add `application=:name` to disambiguate."
        )
    end
    push!(
        bindings,
        CompiledModelCallBinding(
            plan,
            consumer_id,
            callee_object_ids,
            callee_application_ids,
        ),
    )
    return nothing
end

function _compile_application_call_bindings!(
    plans, bindings, model, application_id, targets, application_objects,
)
    for consumer_id in targets, slot in eachindex(plans)
        Base.@inline _with_metadata_entry(
            _compile_call_plan_binding!, plans, slot, bindings, model, application_id,
            consumer_id, application_objects,
        )
    end
    return nothing
end

function _compile_model_call_bindings(
    model::CompositeModel,
    applications;
    by_object=_applications_by_object(applications, model.registry.objects),
    applications_by_id,
    plans_by_application,
)
    bindings = _model_call_binding_storage(
        plans_by_application, keytype(model.registry.objects),
    )
    for partial_application in applications
        id, targets = Base.@inline _with_model_application(applications_by_id, partial_application) do application
            (application.id, application.target_ids)
        end
        Base.@inline _with_metadata_entry(
            _compile_application_call_bindings!, plans_by_application, id,
            bindings, model, id, targets, by_object,
        )
    end
    return bindings
end

function _add_model_application_edge!(children, parent::Symbol, child::Symbol)
    parent == child && return nothing
    push!(get!(children, parent, Set{Symbol}()), child)
    return nothing
end

function _stable_topological_application_order(applications, children)
    application_ids = Symbol[application.id for application in applications]
    positions = Dict(application_id => index for (index, application_id) in pairs(application_ids))
    indegree = Dict(application_id => 0 for application_id in application_ids)
    for child_ids in values(children)
        for child_id in child_ids
            indegree[child_id] = get(indegree, child_id, 0) + 1
        end
    end
    ready = Symbol[application_id for application_id in application_ids if indegree[application_id] == 0]
    order = Symbol[]
    while !isempty(ready)
        sort!(ready; by=application_id -> positions[application_id])
        application_id = popfirst!(ready)
        push!(order, application_id)
        child_ids = sort!(collect(get(children, application_id, Set{Symbol}())); by=child_id -> positions[child_id])
        for child_id in child_ids
            indegree[child_id] -= 1
            indegree[child_id] == 0 && push!(ready, child_id)
        end
    end
    if length(order) != length(application_ids)
        remaining = Symbol[application_id for application_id in application_ids if indegree[application_id] > 0]
        error(
            "Composite model application dependency cycle detected among applications `$(remaining)`. ",
            "Break the same-timestep cycle with a temporal policy or revise `inputs=...`/`updates=...`."
        )
    end
    return order
end

function _ordered_model_applications(compiled::CompiledCompositeModel)
    return compiled.ordered_applications
end

function _diagnostic_bindings(model::CompositeModel)
    compiled = compiled_bindings(model)
    # A dirty binding refresh can update existing carriers and consume the
    # lifecycle delta that a running simulation still needs.
    return isnothing(compiled) ? refresh_bindings!(deepcopy(model)) : compiled
end

function explain_applications(compiled::CompiledCompositeModel)
    return [
        (
            application_slot=application.plan.slot,
            application_id=application.id,
            process=application.process,
            name=application.name,
            input_plan_count=length(
                _application_plans(
                    compiled.scenario_plan.input_plans_by_application,
                    application.id,
                ),
            ),
            call_plan_count=length(
                _application_plans(
                    compiled.scenario_plan.call_plans_by_application,
                    application.id,
                ),
            ),
            output_destination_plan_count=
                compiled.scenario_plan.distributed_output_plans isa
                NoCompiledDistributedOutputPlans ?
                0 :
                length(
                    _application_plans(
                        compiled.scenario_plan.distributed_output_plans.by_application,
                        application.id,
                    ),
                ),
            current_target_count=length(application.target_ids),
            target_ids=[id.value for id in application.target_ids],
            target_scales=sort!(unique!(Symbol[
                _model_object(compiled.model, id).scale
                for id in application.target_ids
                if !isnothing(_model_object(compiled.model, id).scale)
            ]); by=string),
            applies_to=application.applies_to,
            inputs=_model_input_names(application),
            outputs=_application_ports(application).outputs.all_names,
            local_outputs=_model_output_names(application),
            distributed_outputs=_model_distributed_output_names(application),
            environment_inputs=_model_environment_input_names(application),
            environment_outputs=_model_environment_output_names(application),
            timestep=application.timestep,
            clock=application.clock,
            model_type=typeof(_application_default_model(application)),
            model_storage=isnothing(_application_model_overrides(application)) ? :shared_application : :per_object_override,
            model_dispatch=_application_model_dispatch(application),
            object_overrides=isnothing(_application_model_overrides(application)) ?
                             NamedTuple[] :
                             [
                                 (
                                     object_id=object_id.value,
                                     model_type=typeof(model),
                                 )
                                 for (object_id, model) in sort!(
                                     collect(_application_model_overrides(application));
                                     by=pair -> _object_id_text(first(pair)),
                                 )
                             ],
        )
        for application in compiled.applications
    ]
end

explain_applications(model::CompositeModel) =
    explain_applications(_diagnostic_bindings(model))

function _application_model_dispatch(application::CompiledModelApplication)
    owner = _application_model_overrides(application)
    isnothing(owner) && return :concrete_shared
    default_type = typeof(_application_default_model(application))
    return all(entry -> typeof(entry.model) === default_type, owner.entries) ?
           :concrete_per_object : :heterogeneous_per_object
end

function explain_schedule(compiled::CompiledCompositeModel)
    timeline = compiled.scenario_plan.timeline
    manual_application_ids = _manual_call_application_ids(compiled)
    initializer_application_ids = _initializer_call_application_ids(
        compiled.scenario_plan.call_plans,
    )
    execution_positions = Dict(application_id => index for (index, application_id) in pairs(compiled.application_order))
    schedule_entries = Dict(
        entry.application_id => entry
        for entry in compiled.scenario_plan.application_schedule.entries
    )
    return [
        let entry = get(schedule_entries, application.id, nothing)
        (
            application_id=application.id,
            process=application.process,
            execution_index=execution_positions[application.id],
            timestep=application.timestep,
            clock=application.clock,
            dt_steps=application.clock.dt,
            phase=application.clock.phase,
            dt_seconds=float(application.clock.dt) * timeline.base_step_seconds,
            target_ids=[id.value for id in application.target_ids],
            root_scheduled=!(application.id in manual_application_ids),
            manual_call_only=application.id in manual_application_ids,
            initializer_target=application.id in initializer_application_ids,
            schedule_entry_index=isnothing(entry) ? nothing : entry.slot,
            schedule_kind=isnothing(entry) ? :manual_call_only : entry.kind,
            period_steps=isnothing(entry) ? nothing : entry.period_steps,
            phase_step=isnothing(entry) ? nothing : entry.phase_step,
            event_driven=!isnothing(entry) && entry.kind !== :generic,
        )
        end
        for application in _ordered_model_applications(compiled)
    ]
end

explain_schedule(model::CompositeModel) = explain_schedule(_diagnostic_bindings(model))

function _model_binding_carrier_kind(binding::CompiledModelInputBinding)
    binding.carrier_hint == :temporal_stream && return :temporal_stream
    binding.carrier_hint == :optional_default && return :optional_default
    carrier = binding.carrier
    isnothing(carrier) && return :unresolved
    carrier isa Ref && return :ref
    carrier isa RefVector && return :ref_vector
    carrier isa ObjectRefVector && return :object_ref_vector
    return :custom
end

function _model_binding_copy_semantics(binding::CompiledModelInputBinding)
    kind = _model_binding_carrier_kind(binding)
    kind in (:ref, :ref_vector, :object_ref_vector) && return :live_references
    kind == :temporal_stream && return :materialized_temporal_value
    kind == :optional_default && return :consumer_default
    kind == :unresolved && return :not_materialized
    return :backend_defined
end

function explain_bindings(compiled::CompiledCompositeModel)
    return [
        (
            input_plan_slot=binding.plan.slot,
            application_slot=binding.plan.application_slot,
            application_id=binding.application_id,
            consumer_id=binding.consumer_id.value,
            input=binding.input,
            origin=binding.origin,
            source_ids=[id.value for id in binding.source_ids],
            source_application_ids=copy(binding.source_application_ids),
            potential_source_application_ids=
                binding.plan.potential_source_application_ids,
            breaks_same_step_cycle=binding.plan.breaks_same_step_cycle,
            order_after_application_ids=binding.order_after_application_ids,
            source_var=binding.source_var,
            process=binding.process,
            application=binding.application,
            multiplicity=binding.multiplicity,
            policy=binding.policy,
            window=binding.window,
            carrier_hint=binding.carrier_hint,
            carrier_kind=_model_binding_carrier_kind(binding),
            copy_semantics=_model_binding_copy_semantics(binding),
            has_reference_carrier=has_reference_carrier(binding),
            carrier_type=isnothing(binding.carrier) ? nothing : typeof(binding.carrier),
            selector=binding.selector,
        )
        for binding in compiled.input_bindings
    ]
end

explain_bindings(model::CompositeModel) = explain_bindings(_diagnostic_bindings(model))

function explain_calls(compiled::CompiledCompositeModel)
    return [
        let
        callee_object_ids, callee_application_ids =
            _current_compiled_call_membership(compiled, binding)
        (
            call_plan_slot=binding.plan.slot,
            application_slot=binding.plan.application_slot,
            application_id=binding.application_id,
            consumer_id=binding.consumer_id.value,
            call=binding.call,
            mode=_compiled_call_mode(binding),
            origin=binding.origin,
            callee_object_ids=[id.value for id in callee_object_ids],
            callee_application_ids=copy(callee_application_ids),
            potential_callee_application_ids=
                binding.plan.potential_callee_application_ids,
            process=binding.process,
            application=binding.application,
            multiplicity=binding.multiplicity,
            publication_policy=_compiled_call_mode(binding) === :initializer ?
                               :canonical_status_only : :explicit_accept,
            default_publish=false,
            accepted_publish=_compiled_call_mode(binding) === :manual,
            resolved=!isempty(callee_application_ids),
            selector=binding.selector,
        )
        end
        for binding in compiled.call_bindings
    ]
end

explain_calls(model::CompositeModel) = explain_calls(_diagnostic_bindings(model))

"""
    Diagnostics.explain_output_bindings(model_or_compiled)

Return one structured row per compiled cross-object output destination. Rows
separate the application execution object from current destination object IDs
and report declared variables, carrier types, coverage, and lifecycle
generation.
"""
function explain_output_bindings(compiled::CompiledCompositeModel)
    return _explain_output_bindings(compiled.distributed_outputs, compiled)
end

_explain_output_bindings(::NoCompiledDistributedOutputs, compiled) = NamedTuple[]

function _explain_output_bindings(outputs::CompiledDistributedOutputs, compiled)
    rows = NamedTuple[]
    for binding in outputs.bindings
        spec = compiled.applications[binding.application_slot].spec
        destination_index = findfirst(eachindex(outputs_to(spec))) do index
            Symbol("output_", index) == binding.group
        end
        origin = isnothing(outputs_to(spec)[destination_index].vars) ? :inferred : :explicit
        push!(
            rows,
            (
                output_plan_slot=binding.plan.slot,
                application_slot=binding.plan.application_slot,
                application_id=binding.application_id,
                execution_object_id=binding.execution_object_id.value,
                group=binding.group,
                destination_index=destination_index,
                origin=origin,
                destination_ids=[id.value for id in binding.destination_ids],
                destination_count=length(binding.destination_ids),
                variables=Tuple(Symbol.(binding.plan.variable_names)),
                column_types=NamedTuple{Tuple(keys(binding.columns))}(
                    Tuple(typeof(column) for column in values(binding.columns)),
                ),
                multiplicity=binding.multiplicity,
                coverage=binding.coverage,
                membership_generation=binding.membership_generation,
                selector=binding.selector,
            ),
        )
    end
    sort!(rows; by=row -> (
        string(row.application_id),
        string(row.execution_object_id),
        string(row.group),
    ))
    return rows
end

explain_output_bindings(model::CompositeModel) =
    explain_output_bindings(_diagnostic_bindings(model))

function explain_writers(compiled::CompiledCompositeModel)
    return _explain_writers(compiled, compiled.distributed_outputs)
end

function _explain_writers(
    compiled::CompiledCompositeModel,
    ::NoCompiledDistributedOutputs,
)
    groups = _model_writer_groups(compiled.applications, compiled.applications_by_id,
        keytype(compiled.model.registry.objects), _manual_call_application_ids(compiled))
    rows = NamedTuple[]
    for ((object_id, variable), indexed_writers) in groups
        sort!(indexed_writers; by=first)
        applications = [compiled.applications_by_id[id] for (_, id) in indexed_writers]
        push!(
            rows,
            (
                object_id=object_id.value,
                variable=variable,
                application_ids=[application.id for application in applications],
                processes=[application.process for application in applications],
                update_application_ids=[
                    application.id for application in applications
                    if !isempty(_matching_updates(application.spec, variable))
                ],
                update_after=[
                    application.id => _update_after_labels(application.spec, variable)
                    for application in applications
                    if !isempty(_matching_updates(application.spec, variable))
                ],
                duplicate=length(applications) > 1,
            ),
        )
    end
    sort!(rows; by=row -> (string(row.object_id), string(row.variable)))
    return rows
end

function _explain_writers(
    compiled::CompiledCompositeModel,
    distributed_outputs::CompiledDistributedOutputs,
)
    rows = NamedTuple[]
    for ((object_id, variable), owners) in distributed_outputs.writer_ownership
        sorted_owners = sort!(copy(owners); by=owner -> owner.application_slot)
        applications = [
            compiled.applications[owner.application_slot]
            for owner in sorted_owners
        ]
        push!(
            rows,
            (
                object_id=object_id.value,
                variable=variable,
                application_ids=[owner.application_id for owner in sorted_owners],
                processes=[application.process for application in applications],
                owner_kinds=[owner.kind for owner in sorted_owners],
                execution_object_ids=[
                    owner.execution_object_id.value for owner in sorted_owners
                ],
                output_groups=[owner.group for owner in sorted_owners],
                update_application_ids=[
                    application.id for application in applications
                    if !isempty(_matching_updates(application.spec, variable))
                ],
                update_after=[
                    application.id => _update_after_labels(application.spec, variable)
                    for application in applications
                    if !isempty(_matching_updates(application.spec, variable))
                ],
                duplicate=length(applications) > 1,
            ),
        )
    end
    sort!(rows; by=row -> (string(row.object_id), string(row.variable)))
    return rows
end

explain_writers(model::CompositeModel) = explain_writers(_diagnostic_bindings(model))
