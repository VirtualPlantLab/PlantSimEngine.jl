# The object graph stays on the host. A device row holds its concrete model
# tree, the live inputs and either a shared sample or its own weather.
@inline _weather_at(weather::NamedTuple, i) = weather
@inline _weather_at(weather, i) = @inbounds weather[i]

@kernel function _batch_kernel!(outputs, models, inputs, weather, constants, initial, names)
    storage = @private typeof(initial) (1,)
    i = @index(Global, Linear)
    @inbounds begin
        status = merge(initial, inputs[i])
        outputs[i] = PSE.kernel_step!(storage, models[i], status, _weather_at(weather, i),
            constants, names)
    end
end

function _buffers(backend, trees, weather, input, defaults)
    n = length(trees)
    capacity = n + max(16, n ÷ 4)
    device(T) = PSE.gpu_vector(backend, T, capacity)
    host(T) = sizehint!(Vector{T}(undef, n), capacity)
    models = copyto!(device(eltype(trees)), 1, trees, 1, n)
    return (; trees=sizehint!(trees, capacity), models,
        rows=host(typeof(input)), inputs=device(typeof(input)),
        samples=host(typeof(weather)), spatial=device(typeof(weather)),
        output=device(typeof(defaults)), results=host(typeof(defaults)))
end

function _compute!(buffers, shared, constants, defaults)
    (; models, inputs, output) = buffers
    n = length(buffers.rows)
    copyto!(inputs, 1, buffers.rows, 1, n)
    weather = shared ? first(buffers.samples) : copyto!(buffers.spatial, 1, buffers.samples, 1, n)
    backend = KA.get_backend(inputs)
    initial = merge(defaults, first(buffers.rows))
    _batch_kernel!(backend, 128)(output, models, inputs, weather, constants, initial,
        Val(keys(defaults)); ndrange=n)
    KA.synchronize(backend)
    return copyto!(buffers.results, 1, output, 1, n)
end

# Merge the live inputs of each bound child. A single private status cannot
# represent different values for two inputs with the same name.
@inline _pack_children(pack, fields, ::Tuple{}) = fields
@inline function _pack_children(pack, fields, calls::Tuple)
    trial = first(calls)
    next = pack(trial.model, trial.status)
    next isa NamedTuple || return nothing
    joined = merge(fields, next)
    length(joined) == length(fields) + length(next) || return nothing
    nested = _pack_children(pack, joined, values(trial.calls))
    isnothing(nested) && return nothing
    return _pack_children(pack, nested, Base.tail(calls))
end

@inline _live_outputs(status, ::Val{names}) where {names} = _fields(status, names)
@inline _live_outputs(status, ::Nothing) = NamedTuple()
@inline function _packed(spec, row, calls)
    fields = spec.inputs(row.model, row.status)
    fields isa NamedTuple || return nothing
    packed = _pack_children(spec.inputs, fields, values(calls))
    isnothing(packed) && return nothing
    return merge(_live_outputs(row.status, spec.carry), packed)
end

# A projection is only needed for new and rebound rows. Each concrete model
# tree uses a fixed input layout and its own launch.
function _new_groups(spec, batch, trials, indices)
    trees = map(indices) do i
        PSE.kernel_tree(spec.model, batch[i].model, trials[i])
    end
    any(isnothing, trees) && return nothing
    groups = if isconcretetype(eltype(trees))
        [(; indices, trees)]
    else
        rows = Dict{DataType,Vector{Int}}()
        for (i, tree) in enumerate(trees)
            push!(get!(Vector{Int}, rows, typeof(tree)), i)
        end
        [(indices=indices[ii], trees=T[trees[i] for i in ii]) for (T, ii) in rows]
    end
    # Determine the fixed input schema once per group. Live data is read
    # again before launch, including on steps where the workspace is reused.
    return map(groups) do g
        i = first(g.indices)
        input = _packed(spec, batch[i], trials[i])
        (; g.indices, g.trees, input)
    end
end

function _new_group(backend, g, weather, outputs)
    return (; g.indices, buffers=_buffers(backend, g.trees, weather, g.input, outputs))
end

function _workspace(backend, spec, batch, trials, weather)
    groups = _new_groups(spec, batch, trials, collect(eachindex(batch)))
    (isnothing(groups) || any(_invalid_input, groups)) && return nothing
    return [_new_group(backend, g, weather, spec.outputs) for g in groups]
end

_invalid_input(g) = isnothing(g.input) || !isbits(g.input)

# indices maps a physical slot to the current logical row. A deletion makes
# a hole, which can be filled from the tail without shifting the other trees.
function _update_group!(backend, group, current, fresh, weather, outputs)
    (; indices, buffers) = group
    trees = buffers.trees
    tail = length(indices)
    for p in eachindex(indices)
        indices[p] = current[indices[p]]
    end
    n = count(!iszero, indices) + (isnothing(fresh) ? 0 : length(fresh.indices))
    iszero(n) && return nothing
    resize!(trees, max(tail, n))
    resize!(indices, max(tail, n))
    changed = Int[]
    next = 1
    for p in 1:n
        p <= tail && !iszero(indices[p]) && continue
        while tail > n && iszero(indices[tail])
            tail -= 1
        end
        if tail > n
            indices[p], trees[p] = indices[tail], trees[tail]
            tail -= 1
        else
            indices[p], trees[p] = fresh.indices[next], fresh.trees[next]
            next += 1
        end
        push!(changed, p)
    end
    resize!(indices, n)
    resize!(trees, n)
    n > length(buffers.models) && return (; indices, buffers=_buffers(backend, trees, weather, first(buffers.rows), outputs))
    resize!(buffers.rows, n)
    resize!(buffers.samples, n)
    resize!(buffers.results, n)
    # Transfer consecutive edits (typically an appended suffix) in one copy.
    i = 1
    while i <= length(changed)
        start = stop = changed[i]
        while i < length(changed) && changed[i + 1] == stop + 1
            stop += 1
            i += 1
        end
        copyto!(buffers.models, start, trees, start, stop - start + 1)
        i += 1
    end
    return group
end

function _refresh_workspace(backend, spec, previous, sources, batch, trials, weather)
    isnothing(previous) && return _workspace(backend, spec, batch, trials, weather)
    rows = findall(iszero, sources)
    additions = isempty(rows) ? () : _new_groups(spec, batch, trials, rows)
    (isnothing(additions) || any(_invalid_input, additions)) && return nothing
    current = zeros(Int, sum(g -> length(g.indices), previous))
    for (i, old) in enumerate(sources)
        iszero(old) || (current[old] = i)
    end
    pending = Dict{DataType,Any}(eltype(g.trees) => g for g in additions)
    groups = NamedTuple[]
    for group in previous
        fresh = pop!(pending, eltype(group.buffers.trees), nothing)
        updated = _update_group!(backend, group, current, fresh, weather, spec.outputs)
        isnothing(updated) || push!(groups, updated)
    end
    for g in values(pending)
        push!(groups, _new_group(backend, g, weather, spec.outputs))
    end
    return length(groups) == 1 ? [only(groups)] : groups
end

function _pack!(group, spec, batch, trials, common)
    (; indices, buffers) = group
    shared = true
    buffers.samples[1] = common
    env = first(batch).environment
    @inbounds for (j, i) in enumerate(indices)
        row = batch[i]
        input = _packed(spec, row, trials[i])
        input isa eltype(buffers.rows) || return nothing
        buffers.rows[j] = input
        if row.environment !== env
            if shared
                fill!(buffers.samples, common)
                shared = false
            end
            weather = spec.environment(row)
            weather isa typeof(common) || return nothing
            buffers.samples[j] = weather
        end
    end
    return shared
end

_no_check(result, id) = nothing

@inline _fields(source, names) = NamedTuple{names}(map(name -> getproperty(source, name), names))
@inline _declared_inputs(model, status) = _fields(status, keys(PSE.inputs_(model)))
@inline _declared_weather(row) = _fields(row.environment, keys(PSE.environment_inputs_(row.model)))

function PSE.run_kernel_batch!(batch::PSE.ModelBatch, backend::KA.Backend;
    outputs=nothing, inputs=_declared_inputs, model=identity, environment=_declared_weather,
    constants=nothing, validate=_no_check, revision=nothing)
    isempty(batch) && return nothing
    declared = PSE.outputs_(first(batch).model)
    carry = isnothing(outputs) ? Val(keys(declared)) : nothing
    isnothing(outputs) && (outputs = declared)
    outputs isa NamedTuple && isbits(outputs) && isbits(constants) || return PSE.BatchUnavailable()
    keys(outputs) == keys(declared) ||
        throw(ArgumentError("Supply the declared root outputs in model order"))
    trials = PSE.local_trials(batch)
    isnothing(trials) && return PSE.BatchUnavailable()
    common = environment(first(batch))
    common isa NamedTuple && isbits(common) || return PSE.BatchUnavailable()
    spec = (; inputs, model, environment, outputs, validate, carry)
    key = (PSE.gpu_device_key(backend), model, inputs, typeof(common), typeof(outputs), carry, revision)
    update = (previous, sources) -> _refresh_workspace(backend, spec, previous, sources, batch, trials, common)
    groups = PSE.batch_workspace!(batch, key; update) do
        _workspace(backend, spec, batch, trials, common)
    end
    result = isnothing(groups) ? PSE.BatchUnavailable() :
             _run_groups!(groups, spec, batch, trials, common, constants)
    if result isa PSE.BatchUnavailable
        # A changed input layout may be representable on the next step.
        # Keep the validated call bindings, discard the stale buffer schema.
        isnothing(batch.owner) || (batch.owner.workspace = nothing)
    end
    return result
end

function _run_groups!(groups, spec, batch, trials, common, constants)
    # Decide fallback for the whole invocation before launching the first group.
    shared = map(group -> _pack!(group, spec, batch, trials, common), groups)
    any(isnothing, shared) && return PSE.BatchUnavailable()
    for (group, uniform) in zip(groups, shared)
        _compute_and_validate!(group, batch, uniform, constants, spec)
    end
    PSE.record_trials!(trials)
    for group in groups
        _write_results!(batch, group.indices, group.buffers.results)
    end
    return nothing
end

function _compute_and_validate!(group, batch, uniform, constants, spec)
    results = _compute!(group.buffers, uniform, constants, spec.outputs)
    for (i, result) in zip(group.indices, results)
        spec.validate(result, batch[i].object_id)
    end
    return nothing
end

function _write_results!(batch, indices, results)
    for (i, result) in zip(indices, results)
        status = batch[i].status
        names = keys(result)
        ntuple(Val(length(names))) do j
            setproperty!(status, names[j], getfield(result, j))
            nothing
        end
    end
    return nothing
end
