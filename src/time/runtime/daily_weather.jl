# Only the selected row type should specialize the model and simulation. The
# original series remains available for inspection, including station metadata.
struct PreparedDailyWeather{Row<:NamedTuple}
    source::Union{PlantMeteo.TimeStepTable,Vector{<:NamedTuple}}
    rows::Vector{Row}
end

environment_backend(weather::PreparedDailyWeather) = GlobalConstant(weather.rows)

@inline _execution_environment(model::CompositeModel) = getfield(model, :environment)

@inline function Base.getproperty(model::CompositeModel{R,A,E}, name::Symbol) where {R,A,E<:PreparedDailyWeather}
    name === :environment && return _execution_environment(model).source
    return getfield(model, name)
end

# Inspect every application once, including applications on future organs.
# Avoid specializing this discovery pass on long tuples of unrelated models.
Base.@nospecializeinfer function _daily_weather_names(applications)
    @nospecialize applications
    fields = Set{Symbol}()
    for spec in applications
        spec isa ModelSpec || return nothing
        isnothing(environment_window(spec)) || return nothing
        isnothing(environment_config(spec)) || return nothing
        isempty(environment_bindings(spec)) || return nothing
        isnothing(timestep(spec)) || return nothing
        isnothing(timestep_hint(model_(spec))) || return nothing
        isnothing(environment_hint(model_(spec))) || return nothing
        isempty(environment_outputs_(spec)) || return nothing
        union!(fields, values(PreparedEnvironmentInputs(spec)))
    end
    isempty(fields) && return nothing
    delete!(fields, :date)
    delete!(fields, :duration)
    return (:date, :duration, sort!(collect(fields))...)
end

@inline function _daily_weather_row(row, ::Val{names}) where {names}
    NamedTuple{names}(ntuple(i -> Tables.getcolumn(row, names[i]), Val(length(names))))
end

function _daily_weather_snapshot(source, names::Val{fields}) where {fields}
    rows = Tables.rows(source)
    isempty(rows) && return source
    columns = Tables.columnnames(first(rows))
    all(name -> name in columns, fields) || return source
    selected = [_daily_weather_row(row, names) for row in rows]
    isconcretetype(eltype(selected)) || return source
    for row in selected
        isequal(row.duration, Dates.Day(1)) || return source
        any(ismissing, row) && return source
    end
    return PreparedDailyWeather(source, selected)
end

"""
    PlantSimEngine.prepare_daily_weather(source, applications)

Prepare a read-only daily series for applications that declare *all* weather
reads with `environment_inputs_`. Pass the result as the `environment` of
a `CompositeModel` with these same applications. Include applications for
future organs. Each row keeps `date`, `duration` and the declared fields in
a stable order, preserving their value types. The model's `environment`
property still exposes the original source.

Use this only for direct field access on fixed input data. Rebuild the
prepared input after editing the source or the applications. Models that use
the original row type, its parent, undeclared fields or mutable inputs must
use the original source directly. Empty declarations cannot detect such reads.

Supported inputs are PlantMeteo weather and vectors of concrete named tuples.
Unsuited inputs, missing required values, custom timing, environment bindings
and environment writers leave the source unchanged.
"""
function prepare_daily_weather(source, applications)
    if source isa Vector{<:NamedTuple}
        isconcretetype(eltype(source)) || return source
    elseif !(source isa PlantMeteo.TimeStepTable{<:PlantMeteo.Atmosphere})
        return source
    end
    names = _daily_weather_names(applications)
    isnothing(names) && return source
    return _daily_weather_snapshot(source, Val(names))
end
