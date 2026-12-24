module PreparedDailyWeatherTests

using Dates, Test, PlantSimEngine
const PSE = PlantSimEngine
const PM = PSE.PlantMeteo

PSE.@process "daily_air" verbose=false
struct Air <: AbstractDaily_AirModel end
PSE.environment_inputs_(::Air) = (T=0.0, Rh=0.0)
PSE.outputs_(::Air) = (total_T=0.0, total_Rh=0.0)
function PSE.run!(::Air, status, env, constants, context)
    status.total_T += env.T
    status.total_Rh += env.Rh
    return nothing
end

PSE.@process "daily_light" verbose=false
struct Sensor <: AbstractDaily_LightModel end
PSE.environment_inputs_(::Sensor) = (understorey_light=0f0,)
PSE.outputs_(::Sensor) = (light_sum=0f0,)
function PSE.run!(::Sensor, status, env, constants, context)
    status.light_sum += env.understorey_light::Float32
    return nothing
end

struct Writer <: AbstractDaily_LightModel end
PSE.environment_outputs_(::Writer) = (understorey_light=0f0,)

const specs = (
    ModelSpec(Air(); name=:air, on=One(id=:a)),
    ModelSpec(Sensor(); name=:light, on=One(id=:b)),
)
common(i) = (date=Date(2025, 1, i), duration=Day(1), T=20.0 + i, Wind=1.0, Rh=0.5)
r1(i) = PM.Atmosphere(; common(i)..., station=:a, understorey_light=Float32(i))
r2(i) = PM.Atmosphere(; common(i)..., understorey_light=Float32(i), station=:b)
r3(i) = PM.Atmosphere(; common(i)..., sensor_id=10, understorey_light=Float32(i))

function simulate(source; prepare)
    environment = prepare ? PSE.prepare_daily_weather(source, specs) : source
    scene = CompositeModel(
        Object(:a; scale=:Leaf), Object(:b; scale=:Leaf);
        applications=specs, environment,
    )
    sim = run!(scene; steps=length(source), outputs=:none)
    @test sim.model.environment === source
    @test PSE.current_step(sim) == 3
    a, b = model_objects(scene; scale=:Leaf)
    @test a.status.total_T == 66.0
    @test a.status.total_Rh == 1.5
    @test b.status.light_sum === 6f0
    return typeof(scene), typeof(sim), typeof(sim.environment_bindings), typeof(sim.execution_plan)
end

@testset "One daily layout for two model applications" begin
    w1 = PM.Weather(r1.(1:3), (latitude=4.2,))
    w2 = PM.Weather(r2.(1:3), (latitude=7.6,))
    w3 = PM.Weather([r3(1), r1(2), r2(3)])
    rows = [merge(common(i), (understorey_light=Float32(i),)) for i in 1:3]
    @test typeof(w1) !== typeof(w2)
    @test ismissing(w3[1].station)
    projected = PSE.prepare_daily_weather(w1, specs)
    @test keys(first(projected.rows)) == (:date, :duration, :Rh, :T, :understorey_light)
    @test projected.rows == PSE.prepare_daily_weather(rows, reverse(specs)).rows
    direct = simulate(w1; prepare=false)
    prepared = simulate(w1; prepare=true)
    @test direct !== prepared
    @test prepared === simulate(w2; prepare=true)
    @test prepared === simulate(w3; prepare=true)
    @test prepared === simulate(rows; prepare=true)
    @test getfield(w1, :metadata) === (latitude=4.2,)
    snapshot = PSE.prepare_daily_weather(rows, specs)
    rows[1] = merge(first(rows), (understorey_light=50f0,))
    @test snapshot.rows[1].understorey_light === 1f0
    @test PSE.prepare_daily_weather(rows, specs).rows[1].understorey_light === 50f0
end

@testset "Keep the original sampling path when projection is not applicable" begin
    day = [common(1)]
    hourly = [merge(common(1), (duration=Hour(1),))]
    absent = [merge(common(1), (T=missing,))]
    mixed = NamedTuple[common(1), (date=Date(2025, 1, 2), duration=Day(1))]
    no_rows = empty(day)
    readers = (first(specs),)
    for source in (nothing, common(1), hourly, absent, mixed, no_rows)
        @test PSE.prepare_daily_weather(source, readers) === source
    end
    for apps in (
        (), specs, (first(specs), ModelSpec(Writer())),
        (ModelSpec(Air(); every=Day(1)),),
        (ModelSpec(Air(); environment=Environment(sources=(T=:air_temperature,))),),
        (ModelSpec(Air(); environment_window=PM.RollingWindow(2)),),
        (ModelSpec(Air(); environment_bindings=(T=(source=:T,),)),),
    )
        @test PSE.prepare_daily_weather(day, apps) === day
    end
end
end
