using Dates
using PlantSimEngine
using Test

PlantSimEngine.@process "distributed_runtime_scene_writer" verbose = false
PlantSimEngine.@process "distributed_runtime_leaf_consumer" verbose = false
PlantSimEngine.@process "distributed_runtime_leaf_updater" verbose = false
PlantSimEngine.@process "distributed_runtime_stateful_writer" verbose = false
PlantSimEngine.@process "distributed_runtime_plant_integrator" verbose = false
PlantSimEngine.@process "distributed_runtime_aggregating_updater" verbose = false
PlantSimEngine.@process "distributed_runtime_parent_reader" verbose = false

const DistributedRuntimeEvent = Tuple{Int,Symbol,Symbol,Float64}

struct DistributedRuntimeSceneWriterModel <:
       AbstractDistributed_Runtime_Scene_WriterModel
    events::Vector{DistributedRuntimeEvent}
end

struct DistributedRuntimeLeafConsumerModel <:
       AbstractDistributed_Runtime_Leaf_ConsumerModel
    events::Vector{DistributedRuntimeEvent}
end

struct DistributedRuntimeLeafUpdaterModel <:
       AbstractDistributed_Runtime_Leaf_UpdaterModel
    events::Vector{DistributedRuntimeEvent}
end

struct DistributedRuntimeStatefulWriterModel <:
       AbstractDistributed_Runtime_Stateful_WriterModel end

struct DistributedRuntimePlantIntegratorModel <:
       AbstractDistributed_Runtime_Plant_IntegratorModel end

struct DistributedRuntimeAggregatingUpdaterModel <:
       AbstractDistributed_Runtime_Aggregating_UpdaterModel end

struct DistributedRuntimeParentReaderModel <:
       AbstractDistributed_Runtime_Parent_ReaderModel end

PlantSimEngine.inputs_(::DistributedRuntimeSceneWriterModel) = NamedTuple()
PlantSimEngine.outputs_(::DistributedRuntimeSceneWriterModel) =
    (incident_par=Distributed(Default(0.0)),)

PlantSimEngine.inputs_(::DistributedRuntimeLeafConsumerModel) =
    (incident_par=Required(Float64),)
PlantSimEngine.outputs_(::DistributedRuntimeLeafConsumerModel) = (seen=0.0,)

PlantSimEngine.inputs_(::DistributedRuntimeLeafUpdaterModel) =
    (incoming=Required(Float64),)
PlantSimEngine.outputs_(::DistributedRuntimeLeafUpdaterModel) =
    (incident_par=0.0,)

PlantSimEngine.inputs_(::DistributedRuntimeStatefulWriterModel) = NamedTuple()
PlantSimEngine.outputs_(::DistributedRuntimeStatefulWriterModel) =
    (private_runs=0, incident_par=Distributed(Default(0.0)))

PlantSimEngine.inputs_(::DistributedRuntimePlantIntegratorModel) =
    (integrated_incident_par=Required(Vector{Float64}),)
PlantSimEngine.outputs_(::DistributedRuntimePlantIntegratorModel) =
    (integrated_total=0.0, integration_runs=0)

PlantSimEngine.inputs_(::DistributedRuntimeAggregatingUpdaterModel) =
    (incoming=Required(Float64),)
PlantSimEngine.outputs_(::DistributedRuntimeAggregatingUpdaterModel) =
    (incident_par=0.0,)
PlantSimEngine.output_policy(
    ::Type{<:DistributedRuntimeAggregatingUpdaterModel},
) = (incident_par=Aggregate(),)

PlantSimEngine.inputs_(::DistributedRuntimeParentReaderModel) =
    (lagged=Required(Vector{Float64}), selected=Default(Float64[]))
PlantSimEngine.outputs_(::DistributedRuntimeParentReaderModel) =
    (lagged_values=Float64[], selected_ids=Symbol[], selected_values=Float64[])

function PlantSimEngine.run!(
    ::DistributedRuntimeParentReaderModel, status, environment, constants, context,
)
    status.lagged_values = collect(status.lagged)
    selected = bound_input(context, :selected)
    status.selected_ids = Symbol[id.value for id in object_ids(selected)]
    status.selected_values = collect(selected)
    return nothing
end

function _distributed_runtime_value(object_id::ObjectId, time::Real)
    coefficient = if object_id == ObjectId(:leaf_a)
        10.0
    elseif object_id == ObjectId(:leaf_b)
        20.0
    elseif object_id in (ObjectId(:late_leaf), ObjectId(:leaf_z))
        30.0
    else
        1.0
    end
    return coefficient * float(time)
end

function _distributed_runtime_execution_target(
    simulation,
    application_id::Symbol,
    object_id::ObjectId,
)
    return only(
        target
        for group in simulation.execution_plan.groups
        if group.application.id == application_id
        for batch in group.batches
        for target in batch.targets
        if target.object_id == object_id
    )
end

function PlantSimEngine.run!(
    model::DistributedRuntimeSceneWriterModel,
    status,
    environment,
    constants,
    context,
)
    push!(
        model.events,
        (Int(context.time), :writer, context.object_id.value, 0.0),
    )
    destinations = output_targets(context, (:incident_par,))
    for index in eachindex(object_ids(destinations))
        object_id = object_ids(destinations)[index]
        destinations.columns.incident_par[index] =
            _distributed_runtime_value(object_id, context.time)
    end
    return nothing
end

function PlantSimEngine.run!(
    model::DistributedRuntimeLeafConsumerModel,
    status,
    environment,
    constants,
    context,
)
    status.seen = status.incident_par
    push!(
        model.events,
        (
            Int(context.time),
            :consumer,
            context.object_id.value,
            float(status.seen),
        ),
    )
    return nothing
end

function PlantSimEngine.run!(
    model::DistributedRuntimeLeafUpdaterModel,
    status,
    environment,
    constants,
    context,
)
    status.incident_par = status.incoming + 1.0
    push!(
        model.events,
        (
            Int(context.time),
            :updater,
            context.object_id.value,
            float(status.incident_par),
        ),
    )
    return nothing
end

function PlantSimEngine.run!(
    ::DistributedRuntimeStatefulWriterModel,
    status,
    environment,
    constants,
    context,
)
    status.private_runs += 1
    destinations = output_targets(context, (:incident_par,))
    for index in eachindex(object_ids(destinations))
        destinations.columns.incident_par[index] =
            100.0 + status.private_runs
    end
    return nothing
end


function PlantSimEngine.run!(
    ::DistributedRuntimePlantIntegratorModel,
    status,
    environment,
    constants,
    context,
)
    status.integrated_total = sum(status.integrated_incident_par)
    status.integration_runs += 1
    return nothing
end


function PlantSimEngine.run!(
    ::DistributedRuntimeAggregatingUpdaterModel,
    status,
    environment,
    constants,
    context,
)
    status.incident_par = status.incoming + 1.0
    return nothing
end

function _distributed_runtime_applications(
    events;
    writer_every=nothing,
    consumer_every=nothing,
)
    # The consumer is deliberately declared first: the distributed producer
    # dependency, rather than tuple order, must schedule the writer first.
    return (
        ModelSpec(
            DistributedRuntimeLeafConsumerModel(events);
            name=:distributed_runtime_consumer,
            on=Many(scale=:Leaf),
            every=consumer_every,
        ),
        ModelSpec(
            DistributedRuntimeSceneWriterModel(events);
            name=:distributed_runtime_writer,
            on=One(scale=:Scene),
            outputs_to=(
                OutputTo(
                    Many(scale=:Leaf, within=SceneScope());
                    vars=(:incident_par,),
                ),
            ),
            every=writer_every,
        ),
    )
end

function _distributed_runtime_two_plant_scene(
    events=DistributedRuntimeEvent[];
    writer_every=nothing,
    consumer_every=nothing,
)
    # Reverse lexical declaration order to make incidental insertion order
    # visible if it leaks into the compiled Many target order.
    return CompositeModel(
        Object(:scene; scale=:Scene),
        Object(:plant_b; scale=:Plant, parent=:scene),
        Object(:leaf_b; scale=:Leaf, parent=:plant_b),
        Object(:plant_a; scale=:Plant, parent=:scene),
        Object(:leaf_a; scale=:Leaf, parent=:plant_a);
        applications=_distributed_runtime_applications(
            events;
            writer_every=writer_every,
            consumer_every=consumer_every,
        ),
        environment=(duration=Hour(1),),
    )
end

function _distributed_runtime_empty_scene(
    events=DistributedRuntimeEvent[],
)
    return CompositeModel(
        Object(:scene; scale=:Scene),
        Object(:plant; scale=:Plant, parent=:scene);
        applications=_distributed_runtime_applications(events),
        environment=(duration=Hour(1),),
    )
end

@testset "distributed writer schedules ordinary leaf consumers" begin
    events = DistributedRuntimeEvent[]
    model = _distributed_runtime_two_plant_scene(events)
    compiled = Advanced.refresh_bindings!(model)

    consumer_bindings = [
        row for row in Diagnostics.explain_bindings(compiled)
        if row.application_id == :distributed_runtime_consumer &&
           row.input == :incident_par
    ]
    @test length(consumer_bindings) == 2
    @test all(
        row.source_application_ids == [:distributed_runtime_writer]
        for row in consumer_bindings
    )
    schedule = Dict(
        row.application_id => row.execution_index
        for row in Diagnostics.explain_schedule(compiled)
    )
    @test schedule[:distributed_runtime_writer] <
          schedule[:distributed_runtime_consumer]

    simulation = run!(model; steps=2, outputs=:none)
    @test events == DistributedRuntimeEvent[
        (1, :writer, :scene, 0.0),
        (1, :consumer, :leaf_a, 10.0),
        (1, :consumer, :leaf_b, 20.0),
        (2, :writer, :scene, 0.0),
        (2, :consumer, :leaf_a, 20.0),
        (2, :consumer, :leaf_b, 40.0),
    ]
    states = final_state(simulation, Many(scale=:Leaf))
    @test states[:leaf_a].incident_par == states[:leaf_a].seen == 20.0
    @test states[:leaf_b].incident_par == states[:leaf_b].seen == 40.0
    @test isempty(outputs(simulation))
end

@testset "empty distributed destinations refresh before a new leaf runs" begin
    events = DistributedRuntimeEvent[]
    model = _distributed_runtime_empty_scene(events)
    simulation = run!(model; outputs=:none)
    @test events == DistributedRuntimeEvent[(1, :writer, :scene, 0.0)]

    register_object!(
        model,
        Object(:late_leaf; scale=:Leaf);
        parent=:plant,
    )
    continue!(simulation)

    @test events == DistributedRuntimeEvent[
        (1, :writer, :scene, 0.0),
        (2, :writer, :scene, 0.0),
        (2, :consumer, :late_leaf, 60.0),
    ]
    late_leaf = final_state(simulation, :late_leaf)
    @test late_leaf.incident_par == late_leaf.seen == 60.0
    binding = only(simulation.compiled.distributed_outputs.bindings)
    @test binding.destination_ids == ObjectId[ObjectId(:late_leaf)]
    @test isempty(outputs(simulation))

    retained_events = DistributedRuntimeEvent[]
    retained_model = _distributed_runtime_empty_scene(retained_events)
    request = OutputRequest(
        Many(scale=:Leaf),
        :incident_par;
        name=:dynamic_incident_par,
        application=:distributed_runtime_writer,
    )
    retained_simulation = run!(retained_model; outputs=request)
    empty_writer_target = _distributed_runtime_execution_target(
        retained_simulation,
        :distributed_runtime_writer,
        ObjectId(:scene),
    )
    empty_distributed_output = only(
        output for output in empty_writer_target.output_bindings
        if output isa PlantSimEngine.RuntimeDistributedOutputStream
    )
    @test isempty(empty_distributed_output.streams)
    register_object!(
        retained_model,
        Object(:late_leaf; scale=:Leaf);
        parent=:plant,
    )
    continue!(retained_simulation)
    populated_writer_target = _distributed_runtime_execution_target(
        retained_simulation,
        :distributed_runtime_writer,
        ObjectId(:scene),
    )
    @test populated_writer_target === empty_writer_target
    @test length(only(
        output for output in populated_writer_target.output_bindings
        if output isa PlantSimEngine.RuntimeDistributedOutputStream
    ).streams) == 1
    @test outputs(retained_simulation)[
        (
            :distributed_runtime_writer,
            ObjectId(:late_leaf),
            :incident_par,
        )
    ] == [(2.0, 60.0)]
    retained_rows = collect_outputs(
        retained_simulation,
        :dynamic_incident_par;
        sink=nothing,
    )
    @test getproperty.(retained_rows, :timestep) == [2]
    @test getproperty.(retained_rows, :object_id) == [:late_leaf]
end

@testset "monotonic distributed additions extend retained streams in place" begin
    model = _distributed_runtime_two_plant_scene()
    simulation = run!(model; outputs=:all)
    writer_target = _distributed_runtime_execution_target(
        simulation,
        :distributed_runtime_writer,
        ObjectId(:scene),
    )
    distributed_output = only(
        output for output in writer_target.output_bindings
        if output isa PlantSimEngine.RuntimeDistributedOutputStream
    )
    runtime_streams = distributed_output.streams
    leaf_a_stream = outputs(simulation)[
        (:distributed_runtime_writer, ObjectId(:leaf_a), :incident_par)
    ]
    @test length(runtime_streams) == 2

    register_object!(
        model,
        Object(:z_late_leaf; scale=:Leaf);
        parent=:plant_a,
    )
    continue!(simulation)

    refreshed_writer_target = _distributed_runtime_execution_target(
        simulation,
        :distributed_runtime_writer,
        ObjectId(:scene),
    )
    refreshed_distributed_output = only(
        output for output in refreshed_writer_target.output_bindings
        if output isa PlantSimEngine.RuntimeDistributedOutputStream
    )
    @test refreshed_writer_target === writer_target
    @test refreshed_distributed_output === distributed_output
    @test refreshed_distributed_output.streams === runtime_streams
    @test length(runtime_streams) == 3
    @test runtime_streams[1] === leaf_a_stream
    @test outputs(simulation)[
        (:distributed_runtime_writer, ObjectId(:z_late_leaf), :incident_par)
    ] == [(2.0, 2.0)]
end

@testset "targeted stream initialization follows affected distributed writers" begin
    model = _distributed_runtime_two_plant_scene()
    compiled = Advanced.refresh_bindings!(model)
    retention = PlantSimEngine.compile_model_output_retention(
        compiled,
        ();
        retain_all=true,
    )
    streams = Dict{Tuple{Symbol,ObjectId,Symbol},Any}()
    PlantSimEngine._initialize_model_output_streams!(
        streams,
        compiled,
        retention,
        0,
        Set([(:distributed_runtime_writer, ObjectId(:scene))]),
    )

    @test Set(keys(streams)) == Set([
        (
            :distributed_runtime_writer,
            ObjectId(:leaf_a),
            :incident_par,
        ),
        (
            :distributed_runtime_writer,
            ObjectId(:leaf_b),
            :incident_par,
        ),
    ])
end

@testset "Updates defines the final distributed-output producer" begin
    events = DistributedRuntimeEvent[]
    model = CompositeModel(
        Object(:scene; scale=:Scene),
        Object(:leaf; scale=:Leaf, parent=:scene);
        applications=(
            ModelSpec(
                DistributedRuntimeSceneWriterModel(events);
                name=:distributed_runtime_writer,
                on=One(scale=:Scene),
                outputs_to=(
                    OutputTo(
                        Many(scale=:Leaf, within=SceneScope());
                        vars=(:incident_par,),
                    ),
                ),
            ),
            ModelSpec(
                DistributedRuntimeLeafUpdaterModel(events);
                name=:distributed_runtime_updater,
                on=One(scale=:Leaf),
                inputs=(
                    :incoming => One(
                        within=Self(),
                        application=:distributed_runtime_writer,
                        var=:incident_par,
                    ),
                ),
                updates=Updates(
                    :incident_par;
                    after=:distributed_runtime_writer,
                ),
            ),
            ModelSpec(
                DistributedRuntimeLeafConsumerModel(events);
                name=:distributed_runtime_consumer,
                on=One(scale=:Leaf),
            ),
        ),
        environment=(duration=Hour(1),),
    )

    compiled = Advanced.refresh_bindings!(model)
    consumer_binding = only(
        row for row in Diagnostics.explain_bindings(compiled)
        if row.application_id == :distributed_runtime_consumer &&
           row.input == :incident_par
    )
    @test consumer_binding.source_application_ids ==
          [:distributed_runtime_updater]
    writer = only(
        row for row in Diagnostics.explain_writers(compiled)
        if row.object_id == :leaf && row.variable == :incident_par
    )
    @test writer.application_ids == [
        :distributed_runtime_writer,
        :distributed_runtime_updater,
    ]

    simulation = run!(model; outputs=:none)
    @test events == DistributedRuntimeEvent[
        (1, :writer, :scene, 0.0),
        (1, :updater, :leaf, 2.0),
        (1, :consumer, :leaf, 2.0),
    ]
    @test final_state(simulation, :leaf).incident_par == 2.0
    @test final_state(simulation, :leaf).seen == 2.0
end

@testset "distributed histories use producer and destination identities" begin
    requested_model = _distributed_runtime_two_plant_scene()
    request = OutputRequest(
        Many(scale=:Leaf),
        :incident_par;
        name=:requested_incident_par,
        application=:distributed_runtime_writer,
    )
    requested = run!(requested_model; steps=3, outputs=request)
    expected_keys = Set([
        (
            :distributed_runtime_writer,
            ObjectId(:leaf_a),
            :incident_par,
        ),
        (
            :distributed_runtime_writer,
            ObjectId(:leaf_b),
            :incident_par,
        ),
    ])
    @test Set(keys(outputs(requested))) == expected_keys
    @test outputs(requested)[
        (:distributed_runtime_writer, ObjectId(:leaf_a), :incident_par)
    ] == [(1.0, 10.0), (2.0, 20.0), (3.0, 30.0)]
    @test outputs(requested)[
        (:distributed_runtime_writer, ObjectId(:leaf_b), :incident_par)
    ] == [(1.0, 20.0), (2.0, 40.0), (3.0, 60.0)]
    requested_rows = collect_outputs(
        requested,
        :requested_incident_par;
        sink=nothing,
    )
    @test unique(getproperty.(requested_rows, :application_id)) ==
          [:distributed_runtime_writer]
    @test Set(getproperty.(requested_rows, :object_id)) ==
          Set((:leaf_a, :leaf_b))

    all_model = _distributed_runtime_two_plant_scene()
    all_outputs = run!(all_model; steps=2, outputs=:all)
    distributed_keys = Set(
        key for key in keys(outputs(all_outputs))
        if first(key) == :distributed_runtime_writer
    )
    @test distributed_keys == expected_keys
    @test last.(outputs(all_outputs)[
        (:distributed_runtime_writer, ObjectId(:leaf_a), :incident_par)
    ]) == [10.0, 20.0]
    @test last.(outputs(all_outputs)[
        (:distributed_runtime_writer, ObjectId(:leaf_b), :incident_par)
    ]) == [20.0, 40.0]
end

@testset "distributed retention follows the producer cadence" begin
    model = _distributed_runtime_two_plant_scene(
        DistributedRuntimeEvent[];
        writer_every=Hour(2),
        consumer_every=Hour(1),
    )
    simulation = run!(model; steps=5, outputs=:all)

    writer_stream = outputs(simulation)[
        (:distributed_runtime_writer, ObjectId(:leaf_a), :incident_par)
    ]
    consumer_stream = outputs(simulation)[
        (:distributed_runtime_consumer, ObjectId(:leaf_a), :seen)
    ]
    @test first.(writer_stream) == [1.0, 3.0, 5.0]
    @test last.(writer_stream) == [10.0, 30.0, 50.0]
    @test first.(consumer_stream) == [1.0, 2.0, 3.0, 4.0, 5.0]
    @test last.(consumer_stream) == [10.0, 10.0, 30.0, 30.0, 50.0]
end

@testset "lifecycle preserves existing stream-only private output state" begin
    model = CompositeModel(
        Object(:scene; scale=:Scene),
        Object(:plant; scale=:Plant, parent=:scene);
        applications=(
            ModelSpec(
                DistributedRuntimeStatefulWriterModel();
                name=:distributed_runtime_stateful_writer,
                on=One(scale=:Scene),
                outputs_to=(
                    OutputTo(
                        Many(scale=:Leaf, within=SceneScope());
                        vars=(:incident_par,),
                    ),
                ),
                output_routing=(private_runs=:stream_only,),
            ),
        ),
        environment=(duration=Hour(1),),
    )

    simulation = run!(model; outputs=:all)
    @test outputs(simulation)[
        (
            :distributed_runtime_stateful_writer,
            ObjectId(:scene),
            :private_runs,
        )
    ] == [(1.0, 1)]
    @test !(:private_runs in propertynames(final_state(simulation, :scene)))

    register_object!(
        model,
        Object(:late_leaf; scale=:Leaf);
        parent=:plant,
    )
    continue!(simulation)

    @test outputs(simulation)[
        (
            :distributed_runtime_stateful_writer,
            ObjectId(:scene),
            :private_runs,
        )
    ] == [(1.0, 1), (2.0, 2)]
    @test final_state(simulation, :late_leaf).incident_par == 102.0
end

@testset "concrete output request selects disjoint distributed writer" begin
    model = CompositeModel(
        Object(:scene; scale=:Scene),
        Object(
            :sun_leaf;
            scale=:Leaf,
            kind=:sun,
            parent=:scene,
        ),
        Object(
            :shade_leaf;
            scale=:Leaf,
            kind=:shade,
            parent=:scene,
        );
        applications=(
            ModelSpec(
                DistributedRuntimeSceneWriterModel(
                    DistributedRuntimeEvent[],
                );
                name=:distributed_runtime_sun_writer,
                on=One(scale=:Scene),
                outputs_to=(
                    OutputTo(
                        Many(
                            scale=:Leaf,
                            kind=:sun,
                            within=SceneScope(),
                        );
                        vars=(:incident_par,),
                    ),
                ),
            ),
            ModelSpec(
                DistributedRuntimeSceneWriterModel(
                    DistributedRuntimeEvent[],
                );
                name=:distributed_runtime_shade_writer,
                on=One(scale=:Scene),
                outputs_to=(
                    OutputTo(
                        Many(
                            scale=:Leaf,
                            kind=:shade,
                            within=SceneScope(),
                        );
                        vars=(:incident_par,),
                    ),
                ),
            ),
        ),
        environment=(duration=Hour(1),),
    )

    simulation = run!(
        model;
        outputs=OutputRequest(
            One(kind=:sun),
            :incident_par;
            name=:sun_incident_par,
        ),
    )
    expected_key = (
        :distributed_runtime_sun_writer,
        ObjectId(:sun_leaf),
        :incident_par,
    )
    @test Set(keys(outputs(simulation))) == Set([expected_key])
    @test outputs(simulation)[expected_key] == [(1.0, 1.0)]
    rows = collect_outputs(simulation, :sun_incident_par; sink=nothing)
    @test getproperty.(rows, :application_id) ==
          [:distributed_runtime_sun_writer]
    @test getproperty.(rows, :object_id) == [:sun_leaf]
end

@testset "PreviousTimeStep retains bounded distributed history" begin
    events = DistributedRuntimeEvent[]
    model = CompositeModel(
        Object(:scene; scale=:Scene),
        Object(:lag_leaf; scale=:Leaf, parent=:scene);
        applications=(
            ModelSpec(
                DistributedRuntimeSceneWriterModel(events);
                name=:distributed_runtime_lag_writer,
                on=One(scale=:Scene),
                outputs_to=(
                    OutputTo(
                        Many(scale=:Leaf, within=SceneScope());
                        vars=(:incident_par,),
                    ),
                ),
            ),
            ModelSpec(
                DistributedRuntimeLeafConsumerModel(events);
                name=:distributed_runtime_lag_consumer,
                on=One(scale=:Leaf),
                inputs=(
                    PreviousTimeStep(:incident_par) => One(
                        within=Self(),
                        application=:distributed_runtime_lag_writer,
                        var=:incident_par,
                    ),
                ),
            ),
        ),
        environment=(duration=Hour(1),),
    )

    simulation = run!(model; steps=5, outputs=:none)
    @test [
        event[4] for event in events
        if event[2] == :consumer
    ] == [0.0, 1.0, 2.0, 3.0, 4.0]

    dependency_stream = outputs(simulation)[
        (
            :distributed_runtime_lag_writer,
            ObjectId(:lag_leaf),
            :incident_par,
        )
    ]
    @test dependency_stream isa
          PlantSimEngine.TemporalDependencyBuffer{Float64}
    @test length(dependency_stream.times) == 2
    @test dependency_stream == [(4.0, 4.0), (5.0, 5.0)]
    retention = only(
        row for row in Diagnostics.explain_output_retention(simulation)
        if row.application_id == :distributed_runtime_lag_writer &&
           row.variable == :incident_par
    )
    @test retention.reasons == (:temporal_dependency,)
    @test retention.retention_steps == 2.0
end

@testset "temporal Many uses final Updates writer after distributed output" begin
    events = DistributedRuntimeEvent[]
    model = CompositeModel(
        Object(:scene; scale=:Scene),
        Object(:plant; scale=:Plant, parent=:scene),
        Object(:leaf_a; scale=:Leaf, parent=:plant),
        Object(:leaf_b; scale=:Leaf, parent=:plant);
        applications=(
            ModelSpec(
                DistributedRuntimeSceneWriterModel(events);
                name=:distributed_runtime_integrated_writer,
                on=One(scale=:Scene),
                outputs_to=(
                    OutputTo(
                        Many(scale=:Leaf, within=SceneScope());
                        vars=(:incident_par,),
                    ),
                ),
                every=Hour(1),
            ),
            ModelSpec(
                DistributedRuntimeLeafUpdaterModel(events);
                name=:distributed_runtime_integrated_updater,
                on=Many(scale=:Leaf),
                inputs=(
                    :incoming => One(
                        within=Self(),
                        application=:distributed_runtime_integrated_writer,
                        var=:incident_par,
                    ),
                ),
                updates=Updates(
                    :incident_par;
                    after=:distributed_runtime_integrated_writer,
                ),
                every=Hour(1),
            ),
            ModelSpec(
                DistributedRuntimePlantIntegratorModel();
                name=:distributed_runtime_integrator,
                on=One(scale=:Plant),
                inputs=(
                    :integrated_incident_par => Many(
                        scale=:Leaf,
                        within=Subtree(),
                        var=:incident_par,
                        policy=Integrate(),
                        window=Hour(2),
                    ),
                ),
                every=Hour(2),
            ),
        ),
        environment=(duration=Hour(1),),
    )

    compiled = Advanced.refresh_bindings!(model)
    temporal_input = only(
        compiled.status_views_by_target[
            (:distributed_runtime_integrator, ObjectId(:plant))
        ].temporal_inputs,
    )
    @test temporal_input.source_applications == [
        :distributed_runtime_integrated_updater,
        :distributed_runtime_integrated_updater,
    ]

    simulation = run!(model; steps=3, outputs=:none)
    plant = final_state(simulation, :plant)
    @test plant.integration_runs == 2
    @test plant.integrated_total > 0.0
    for leaf_id in (:leaf_a, :leaf_b)
        @test outputs(simulation)[
            (
                :distributed_runtime_integrated_updater,
                ObjectId(leaf_id),
                :incident_par,
            )
        ] isa PlantSimEngine.TemporalDependencyBuffer{Float64}
    end
end

@testset "reparent and removal refresh destinations without losing history" begin
    model = CompositeModel(
        Object(:scene; scale=:Scene),
        Object(:plant_a; scale=:Plant, parent=:scene),
        Object(:plant_b; scale=:Plant, parent=:scene),
        Object(:moving_leaf; scale=:Leaf, parent=:plant_a);
        applications=(
            ModelSpec(
                DistributedRuntimeSceneWriterModel(
                    DistributedRuntimeEvent[],
                );
                name=:distributed_runtime_plant_writer,
                on=Many(scale=:Plant),
                outputs_to=(
                    OutputTo(
                        Many(scale=:Leaf, within=Subtree());
                        vars=(:incident_par,),
                    ),
                ),
            ),
        ),
        environment=(duration=Hour(1),),
    )

    simulation = run!(model; outputs=:all)
    stream_key = (
        :distributed_runtime_plant_writer,
        ObjectId(:moving_leaf),
        :incident_par,
    )
    retained_stream = outputs(simulation)[stream_key]
    @test retained_stream == [(1.0, 1.0)]
    plant_a_target = _distributed_runtime_execution_target(
        simulation,
        :distributed_runtime_plant_writer,
        ObjectId(:plant_a),
    )
    plant_b_target = _distributed_runtime_execution_target(
        simulation,
        :distributed_runtime_plant_writer,
        ObjectId(:plant_b),
    )
    initial_targets =
        simulation.compiled.distributed_outputs.by_execution_target
    @test initial_targets[
        (:distributed_runtime_plant_writer, ObjectId(:plant_a))
    ].output_1.destination_ids == ObjectId[ObjectId(:moving_leaf)]
    @test isempty(
        initial_targets[
            (:distributed_runtime_plant_writer, ObjectId(:plant_b))
        ].output_1.destination_ids,
    )

    reparent_object!(model, :moving_leaf, :plant_b)
    continue!(simulation)

    reparented_targets =
        simulation.compiled.distributed_outputs.by_execution_target
    reparented_plant_a_target = _distributed_runtime_execution_target(
        simulation,
        :distributed_runtime_plant_writer,
        ObjectId(:plant_a),
    )
    reparented_plant_b_target = _distributed_runtime_execution_target(
        simulation,
        :distributed_runtime_plant_writer,
        ObjectId(:plant_b),
    )
    @test reparented_plant_a_target !== plant_a_target
    @test reparented_plant_b_target !== plant_b_target
    @test isempty(
        reparented_targets[
            (:distributed_runtime_plant_writer, ObjectId(:plant_a))
        ].output_1.destination_ids,
    )
    plant_b_binding = reparented_targets[
        (:distributed_runtime_plant_writer, ObjectId(:plant_b))
    ].output_1
    @test plant_b_binding.destination_ids ==
          ObjectId[ObjectId(:moving_leaf)]
    moving_leaf = only(model_objects(model; scale=:Leaf))
    @test only(parent(plant_b_binding.columns.incident_par)) ===
          PlantSimEngine.refvalue(moving_leaf.status, :incident_par)
    owner = only(
        simulation.compiled.distributed_outputs.writer_ownership[
            (ObjectId(:moving_leaf), :incident_par)
        ],
    )
    @test owner.execution_object_id == ObjectId(:plant_b)
    @test outputs(simulation)[stream_key] === retained_stream
    @test retained_stream == [(1.0, 1.0), (2.0, 2.0)]

    remove_object!(model, :moving_leaf)
    continue!(simulation)

    removed_targets =
        simulation.compiled.distributed_outputs.by_execution_target
    removed_plant_b_target = _distributed_runtime_execution_target(
        simulation,
        :distributed_runtime_plant_writer,
        ObjectId(:plant_b),
    )
    @test removed_plant_b_target !== reparented_plant_b_target
    @test all(
        isempty(
            removed_targets[
                (:distributed_runtime_plant_writer, ObjectId(plant_id))
            ].output_1.destination_ids,
        )
        for plant_id in (:plant_a, :plant_b)
    )
    @test !haskey(
        simulation.compiled.distributed_outputs.writer_ownership,
        (ObjectId(:moving_leaf), :incident_par),
    )
    @test outputs(simulation)[stream_key] === retained_stream
    @test retained_stream == [(1.0, 1.0), (2.0, 2.0)]
end

@testset "Reparenting a writer refreshes readers on surviving destinations" begin
    function parent_writer_scene(; leaf_parent=:plant_a)
        objects = (
            Object(:scene; scale=:Scene, status=Status(lagged=zeros(2))),
            Object(:plant_a; scale=:Plant, parent=:scene),
            Object(:plant_b; scale=:Plant, parent=:scene),
        )
        if !isnothing(leaf_parent)
            objects = (objects..., Object(:moving_leaf; scale=:Leaf, parent=leaf_parent))
        end
        return CompositeModel(
            objects...;
            applications=(
                ModelSpec(
                    DistributedRuntimeSceneWriterModel(DistributedRuntimeEvent[]);
                    name=:background,
                    on=One(scale=:Scene),
                    outputs_to=(OutputTo(Many(scale=:Plant, within=SceneScope())),),
                ),
                ModelSpec(
                    DistributedRuntimeStatefulWriterModel();
                    name=:leaf_writer,
                    on=Many(scale=:Leaf),
                    outputs_to=(OutputTo(Many(Relation(:parent); scale=:Plant)),),
                    updates=Updates(:incident_par; after=:background),
                ),
                ModelSpec(
                    DistributedRuntimeParentReaderModel();
                    name=:reader,
                    on=One(scale=:Scene),
                    inputs=(
                        PreviousTimeStep(:lagged) => Many(
                            scale=:Plant, within=SceneScope(), var=:incident_par,
                        ),
                        :selected => Many(
                            scale=:Plant, within=SceneScope(), var=:incident_par,
                            application=:leaf_writer,
                        ),
                    ),
                ),
            ),
            environment=(duration=Hour(1),),
        )
    end

    for retention in (:none, :all)
        model = parent_writer_scene()
        simulation = run!(model; steps=2, outputs=retention)
        initial = final_state(simulation, :scene)
        @test initial.lagged_values == [101.0, 1.0]
        @test initial.selected_ids == [:plant_a]
        @test initial.selected_values == [102.0]

        reparent_object!(model, :moving_leaf, :plant_b)
        continue!(simulation; steps=2)
        reparented = final_state(simulation, :scene)
        fresh = run!(parent_writer_scene(; leaf_parent=:plant_b); steps=4, outputs=retention)
        @test reparented == final_state(fresh, :scene)
        @test reparented.lagged_values == [3.0, 103.0]
        @test reparented.selected_ids == [:plant_b]
        @test reparented.selected_values == [104.0]

        remove_object!(model, :moving_leaf)
        continue!(simulation; steps=2)
        removed = final_state(simulation, :scene)
        fresh = run!(parent_writer_scene(; leaf_parent=nothing); steps=6, outputs=retention)
        @test removed == final_state(fresh, :scene)
        @test removed.lagged_values == [5.0, 5.0]
        @test isempty(removed.selected_ids)
        @test isempty(removed.selected_values)
    end
end

@testset "Many application filter restricts distributed source membership" begin
    model = CompositeModel(
        Object(:scene; scale=:Scene),
        Object(:plant; scale=:Plant, parent=:scene),
        Object(:leaf_a; scale=:Leaf, kind=:sun, parent=:plant),
        Object(:leaf_b; scale=:Leaf, kind=:shade, parent=:plant);
        applications=(
            ModelSpec(
                DistributedRuntimeSceneWriterModel(
                    DistributedRuntimeEvent[],
                );
                name=:distributed_runtime_sun_only_writer,
                on=One(scale=:Scene),
                outputs_to=(
                    OutputTo(
                        Many(
                            scale=:Leaf,
                            kind=:sun,
                            within=SceneScope(),
                        );
                        vars=(:incident_par,),
                    ),
                ),
            ),
            ModelSpec(
                DistributedRuntimePlantIntegratorModel();
                name=:distributed_runtime_sun_only_consumer,
                on=One(scale=:Plant),
                inputs=(
                    :integrated_incident_par => Many(
                        scale=:Leaf,
                        within=Subtree(),
                        application=:distributed_runtime_sun_only_writer,
                        var=:incident_par,
                    ),
                ),
            ),
            ModelSpec(
                DistributedRuntimeSceneWriterModel(
                    DistributedRuntimeEvent[],
                );
                name=:distributed_runtime_shade_only_writer,
                on=One(scale=:Scene),
                outputs_to=(
                    OutputTo(
                        Many(
                            scale=:Leaf,
                            kind=:shade,
                            within=SceneScope(),
                        );
                        vars=(:incident_par,),
                    ),
                ),
            ),
        ),
        environment=(duration=Hour(1),),
    )

    compiled = Advanced.refresh_bindings!(model)
    binding = only(
        candidate for candidate in compiled.input_bindings
        if candidate.application_id ==
           :distributed_runtime_sun_only_consumer
    )
    @test binding.source_ids == ObjectId[ObjectId(:leaf_a)]
    @test binding.plan.potential_source_application_ids ==
          (:distributed_runtime_sun_only_writer,)
    @test binding.source_application_ids ==
          [:distributed_runtime_sun_only_writer]

    original_carrier = binding.carrier
    original_references = parent(original_carrier)
    simulation = run!(model; outputs=:none, performance=true)
    @test final_state(simulation, :plant).integrated_total == 10.0
    @test final_state(simulation, :leaf_b).incident_par == 20.0

    register_object!(
        model,
        Object(
            :leaf_z;
            scale=:Leaf,
            kind=:sun,
            parent=:plant,
        ),
    )
    continue!(simulation)

    refreshed = only(
        candidate for candidate in simulation.compiled.input_bindings
        if candidate.application_id ==
           :distributed_runtime_sun_only_consumer
    )
    @test refreshed === binding
    @test refreshed.carrier === original_carrier
    @test parent(refreshed.carrier) === original_references
    @test refreshed.source_ids == ObjectId.([:leaf_a, :leaf_z])
    @test parent(refreshed.carrier)[end] === PlantSimEngine.refvalue(
        model_status(model, :leaf_z),
        :incident_par,
    )
    @test final_state(simulation, :plant).integrated_total == 80.0
    counts = Advanced.runtime_performance(simulation).counts
    @test counts[:lifecycle_many_input_binding_direct_appends] == 1
    @test counts[:lifecycle_many_input_binding_direct_sources_appended] == 1
end

@testset "Many default policy follows final distributed Updates writer" begin
    model = CompositeModel(
        Object(:scene; scale=:Scene),
        Object(:plant; scale=:Plant, parent=:scene),
        Object(:leaf; scale=:Leaf, parent=:plant);
        applications=(
            ModelSpec(
                DistributedRuntimeSceneWriterModel(
                    DistributedRuntimeEvent[],
                );
                name=:distributed_runtime_policy_writer,
                on=One(scale=:Scene),
                outputs_to=(
                    OutputTo(
                        Many(scale=:Leaf, within=SceneScope());
                        vars=(:incident_par,),
                    ),
                ),
            ),
            ModelSpec(
                DistributedRuntimeAggregatingUpdaterModel();
                name=:distributed_runtime_policy_updater,
                on=One(scale=:Leaf),
                inputs=(
                    :incoming => One(
                        within=Self(),
                        application=:distributed_runtime_policy_writer,
                        var=:incident_par,
                    ),
                ),
                updates=Updates(
                    :incident_par;
                    after=:distributed_runtime_policy_writer,
                ),
            ),
            ModelSpec(
                DistributedRuntimePlantIntegratorModel();
                name=:distributed_runtime_policy_consumer,
                on=One(scale=:Plant),
                inputs=(
                    :integrated_incident_par => Many(
                        scale=:Leaf,
                        within=Subtree(),
                        var=:incident_par,
                    ),
                ),
            ),
        ),
        environment=(duration=Hour(1),),
    )

    compiled = Advanced.refresh_bindings!(model)
    binding = only(
        candidate for candidate in compiled.input_bindings
        if candidate.application_id == :distributed_runtime_policy_consumer
    )
    @test binding.source_application_ids ==
          [:distributed_runtime_policy_updater]
    @test binding.policy isa Aggregate
end


# Same closure mechanism used by the maintained finite-registry fixtures. Every
# status family here is an actual fully initialized object in this small scene.
@testset "Closed distributed memberships retain the registry ID domain and live carriers" begin
    PSE = PlantSimEngine
    for (scene, leaves, added) in ((10, (20,), 30),
        (:scene, (:leaf_a,), :leaf_z), (:scene, (20, :leaf_a), :leaf_z))
        model = CompositeModel(
            Object(scene; scale=:Scene, status=Status(private_runs=0)),
            (Object(id; scale=:Leaf, parent=scene, status=Status(incident_par=0.0)) for id in leaves)...;
            applications=(ModelSpec(DistributedRuntimeStatefulWriterModel();
                name=:closed_destination_writer, on=One(id=scene),
                outputs_to=(OutputTo(Many(scale=:Leaf, within=SceneScope()); vars=(:incident_par,)),)),),
            environment=(duration=Hour(1),))
        model = PSE._with_object_id_domain(model)
        simulation = run!(model; steps=0, outputs=:all, performance=true)
        I = keytype(model.registry.objects)
        binding = only(simulation.compiled.distributed_outputs.bindings)
        ids = binding.destination_ids
        index = simulation.compiled.distributed_outputs.destination_ids_by_application_variable
        @test ids isa Vector{I}
        @test fieldtype(typeof(binding), :destination_ids) === typeof(ids)
        @test keytype(binding.destination_index) === I
        @test index[(:closed_destination_writer, :incident_par)] === ids
        @test object_ids(PSE.OutputTargets(binding, 1)).ids === ids
        application = simulation.compiled.applications_by_id[:closed_destination_writer]
        declarations = PSE._with_application_variant(PSE._read_model_output_destination_declarations,
            application, binding.execution_object_id, binding.plan)
        resolved = PSE.ResolvedModelOutputDestination(binding.plan, declarations, binding.execution_object_id, ids)
        @test resolved.destination_ids === ids
        @test fieldtype(typeof(resolved), :destination_ids) === typeof(ids)
        carrier = binding.columns.incident_par
        references = parent(carrier)
        old_references = Tuple(references)
        continue!(simulation)
        register_object!(model, Object(added; scale=:Leaf, status=Status(incident_par=0.0)); parent=scene)
        continue!(simulation)
        current = only(simulation.compiled.distributed_outputs.bindings)
        @test current === binding
        @test current.destination_ids === ids
        @test current.columns.incident_par === carrier
        @test parent(carrier) === references
        @test all(references[i] === old_references[i] for i in eachindex(old_references))
        @test simulation.compiled.distributed_outputs.destination_ids_by_application_variable[
            (:closed_destination_writer, :incident_par)] === ids
        @test eltype(ids) === I
        @test ids == PSE._sort_object_ids!(ObjectId.([leaves..., added]))
        @test all(references[i] === PSE.refvalue(model_status(model, ids[i]), :incident_par) for i in eachindex(ids))
        @test all(model_status(model, id).incident_par == 102.0 for id in ids)
        @test outputs(simulation)[(:closed_destination_writer, ObjectId(first(leaves)), :incident_par)] == [(1.0, 101.0), (2.0, 102.0)]
        @test outputs(simulation)[(:closed_destination_writer, ObjectId(added), :incident_par)] == [(2.0, 102.0)]
    end
end

@testset "Closed distributed context and Self destinations share their normalized IDs" begin
    PSE = PlantSimEngine
    for (scene, other) in ((1, 2), (:scene, :other), (1, :other)),
        selector in (Many(), Many(within=Self()))
        model = CompositeModel(
            Object(scene; scale=:Scene, status=Status(private_runs=0, incident_par=0.0)),
            Object(other; scale=:Other, status=Status(private_runs=0, incident_par=0.0));
            applications=(ModelSpec(DistributedRuntimeStatefulWriterModel();
                name=:closed_context_writer, on=One(id=scene),
                outputs_to=(OutputTo(selector; vars=(:incident_par,)),)),))
        model = PSE._with_object_id_domain(model)
        simulation = run!(model; steps=0, outputs=:all)
        binding = only(simulation.compiled.distributed_outputs.bindings)
        I = keytype(model.registry.objects)
        @test eltype(binding.destination_ids) === I
        @test keytype(binding.destination_index) === I
        @test binding.destination_ids == ObjectId[ObjectId(scene)]
        @test simulation.compiled.distributed_outputs.destination_ids_by_application_variable[
            (:closed_context_writer, :incident_par)] === binding.destination_ids
        continue!(simulation)
        @test model_status(model, scene).incident_par == 101.0
        @test model_status(model, other).incident_par == 0.0
    end
end

@testset "Closed empty and merged distributed indices preserve membership ownership" begin
    PSE = PlantSimEngine
    # The spare object declares the real leaf status family without selecting it.
    empty_model = CompositeModel(
        Object(1; scale=:Scene, status=Status(private_runs=0)),
        Object(2; scale=:Spare, status=Status(incident_par=0.0));
        applications=(ModelSpec(DistributedRuntimeStatefulWriterModel();
            name=:closed_empty_writer, on=One(id=1),
            outputs_to=(OutputTo(Many(scale=:Leaf, within=SceneScope()); vars=(:incident_par,)),)),))
    empty_model = PSE._with_object_id_domain(empty_model)
    simulation = run!(empty_model; steps=0, outputs=:all)
    binding = only(simulation.compiled.distributed_outputs.bindings)
    @test isempty(binding.destination_ids)
    @test eltype(binding.destination_ids) === keytype(empty_model.registry.objects)
    @test simulation.compiled.distributed_outputs.destination_ids_by_application_variable[
        (:closed_empty_writer, :incident_par)] === binding.destination_ids
    register_object!(empty_model, Object(3; scale=:Leaf, status=Status(incident_par=0.0)); parent=1)
    continue!(simulation)
    binding = only(simulation.compiled.distributed_outputs.bindings)
    @test binding.destination_ids == ObjectId[ObjectId(3)]
    @test simulation.compiled.distributed_outputs.destination_ids_by_application_variable[
        (:closed_empty_writer, :incident_par)] === binding.destination_ids
    @test outputs(simulation)[(:closed_empty_writer, ObjectId(3), :incident_par)] == [(1.0, 101.0)]

    merged_model = CompositeModel(
        Object(1; scale=:Plant, status=Status(private_runs=0)),
        Object(2; scale=:Plant, status=Status(private_runs=0)),
        Object(10; scale=:Leaf, parent=1, status=Status(incident_par=0.0)),
        Object(20; scale=:Leaf, parent=2, status=Status(incident_par=0.0));
        applications=(ModelSpec(DistributedRuntimeStatefulWriterModel();
            name=:closed_merged_writer, on=Many(scale=:Plant),
            outputs_to=(OutputTo(Many(scale=:Leaf, within=Subtree()); vars=(:incident_par,)),)),))
    merged_model = PSE._with_object_id_domain(merged_model)
    simulation = run!(merged_model; steps=0, outputs=:all)
    bindings = simulation.compiled.distributed_outputs.bindings
    combined = simulation.compiled.distributed_outputs.destination_ids_by_application_variable[
        (:closed_merged_writer, :incident_par)]
    @test length(bindings) == 2
    @test combined == ObjectId.(Int[10, 20])
    @test all(combined !== binding.destination_ids for binding in bindings)
    @test [copy(binding.destination_ids) for binding in bindings] == [ObjectId.([10]), ObjectId.([20])]
    register_object!(merged_model, Object(30; scale=:Leaf, status=Status(incident_par=0.0)); parent=2)
    continue!(simulation)
    @test combined == ObjectId.(Int[10, 20, 30])
    @test all(combined !== binding.destination_ids for binding in bindings)
    @test model_status(merged_model, 30).incident_par == 101.0
end


include("fixtures/distributed_growth.jl")

@testset "same-step leaf and producer growth preserves weather, lagged Many and history" begin
    # Growth, leaf sources and the newborn producer run hourly. The other
    # producer and reader can run every two hours across the birth at tick 2.
    # PreviousTimeStep uses global t-1, not the reader's preceding invocation.
    for cadence in (Hour(1), Hour(2))
        model = DistributedGrowthFixture.make_model(; reader_every=cadence, distributor_every=cadence)
        simulation = run!(model; steps=0, outputs=:all)
        lag_key = (:reader, ObjectId(:root), :lagtotal)
        lag_stream = outputs(simulation)[lag_key]
        @test isempty(lag_stream)
        @test Set(object_ids(model)) == Set(ObjectId.((:root, :leaf_a)))

        expected_lag = cadence == Hour(1) ?
            [(1.0, 1f0), (2.0, 12f0), (3.0, 14f0), (4.0, 16f0)] :
            [(1.0, 1f0), (3.0, 14f0)]
        expected_delivery = cadence == Hour(1) ?
            [(1.0, 10f0), (2.0, 20f0), (3.0, 30f0), (4.0, 40f0)] :
            [(1.0, 10f0), (3.0, (20f0 + 30f0) / 2)]
        for hour in 1:4
            step!(simulation)
            streams = outputs(simulation)
            @test current_step(simulation) == hour
            @test streams[lag_key] === lag_stream
            @test lag_stream == filter(sample -> first(sample) <= hour, expected_lag)
            @test final_state(simulation, :root).lagtotal === last(last(lag_stream))
            @test streams[(:grower, ObjectId(:root), :seen)] ==
                [(Float64(t), (10.0, 20.0, 30.0, 40.0)[t]) for t in 1:hour]
            @test streams[(:grower, ObjectId(:root), :dose)] ==
                [(Float64(t), (10.0, 30.0, 60.0, 100.0)[t]) for t in 1:hour]
            @test streams[(:source, ObjectId(:leaf_a), :x)] ==
                [(Float64(t), Float32(t + 1)) for t in 1:hour]
            @test streams[(:distributed, ObjectId(:leaf_a), :delivered)] ==
                filter(sample -> first(sample) <= hour, expected_delivery)
            if hour < 2
                @test Set(object_ids(model)) == Set(ObjectId.((:root, :leaf_a)))
                @test !haskey(streams, (:prospective_distributor, ObjectId(:leaf_a), :prospective))
            else
                @test Set(object_ids(model)) == Set(ObjectId.((:root, :leaf_a, :leaf_b, :emitter)))
                # B and its previously absent producer BOTH execute on birth tick 2.
                @test streams[(:source, ObjectId(:leaf_b), :x)] ==
                    [(Float64(t), Float32(t + 9)) for t in 2:hour]
                @test get(streams, (:distributed, ObjectId(:leaf_b), :delivered),
                    Tuple{Float64,Float32}[]) ==
                    filter(sample -> 2 <= first(sample) <= hour, expected_delivery)
                if cadence == Hour(2) && hour == 2
                    # The old producer is not due: supplied data survives until
                    # its next tick, which averages temperature over hours 2 and 3.
                    @test final_state(simulation, :leaf_b).delivered === -7f0
                end
                for leaf in (:leaf_a, :leaf_b)
                    @test streams[(:prospective_distributor, ObjectId(leaf), :prospective)] ==
                        [(Float64(t), 20f0 * t) for t in 2:hour]
                end
            end
        end
        # At global tick 3 the reader uses the actual tick-2 source publications:
        # A=3 and newborn B=11. Both are newer than the reader's preceding tick 1.
        @test outputs(simulation)[(:source, ObjectId(:leaf_a), :x)][2] == (2.0, 3f0)
        @test first(outputs(simulation)[(:source, ObjectId(:leaf_b), :x)]) == (2.0, 11f0)
        @test only(sample for sample in lag_stream if first(sample) == 3.0) == (3.0, 14f0)
    end
end


@testset "existing distributed producers acquire a new destination together" begin
    model = DistributedGrowthFixture.make_model()
    simulation = run!(model; steps=2, outputs=:all)
    retained = outputs(simulation)[(:distributed, ObjectId(:leaf_a), :delivered)]
    supplied = Status(x=20f0, tick=0, delivered=-7f0, prospective=-11f0)
    delivered = PlantSimEngine.refvalue(supplied, :delivered)
    prospective = PlantSimEngine.refvalue(supplied, :prospective)
    # Both producers already exist; only a monotonic new destination is added.
    register_object!(model, Object(:leaf_c; scale=:Leaf, parent=:root, status=supplied))
    step!(simulation)
    @test outputs(simulation)[(:distributed, ObjectId(:leaf_a), :delivered)] === retained
    @test retained == [(1.0, 10f0), (2.0, 20f0), (3.0, 30f0)]
    @test PlantSimEngine.refvalue(model_status(model, :leaf_c), :delivered) === delivered
    @test PlantSimEngine.refvalue(model_status(model, :leaf_c), :prospective) === prospective
    @test delivered[] === 30f0
    @test prospective[] === 60f0
    @test final_state(simulation, :leaf_c).x === 21f0
    # PreviousTimeStep reads A=3, B=11 published at2, and C's initial20.
    @test final_state(simulation, :root).lagtotal === 34f0
    @test outputs(simulation)[(:distributed, ObjectId(:leaf_c), :delivered)] == [(3.0, 30f0)]
    @test outputs(simulation)[(:prospective_distributor, ObjectId(:leaf_c), :prospective)] == [(3.0, 60f0)]
end


@testset "a newborn producer publishes to all thirty existing leaves on its birth step" begin
    model = DistributedGrowthFixture.make_producer_birth_model()
    ids = DistributedGrowthFixture.producer_birth_leaf_ids()
    leaves = [model_object(model, id) for id in ids]
    ordinal_refs = [PlantSimEngine.refvalue(model_status(model, id), :ordinal) for id in ids]
    simulation = run!(model; steps=0, outputs=:all)
    @test length(model_objects(model; scale=:Leaf)) == 30
    @test !haskey(model.registry.objects, ObjectId(:emitter))
    for day in 0:1
        day == 1 && step!(simulation)
        @test current_step(simulation) == day
        for (index, id) in enumerate(ids)
            @test model_object(model, id) === leaves[index]
            @test !hasproperty(model_status(model, id), :signal)
            @test isempty(get(outputs(simulation), (:producer, id, :signal), Tuple{Float64,Float32}[]))
        end
    end
    step!(simulation)
    @test current_step(simulation) == 2
    @test haskey(model.registry.objects, ObjectId(:emitter))
    @test length(model_objects(model; scale=:Leaf)) == 30
    signal_refs = [PlantSimEngine.refvalue(model_status(model, id), :signal) for id in ids]
    streams = [outputs(simulation)[(:producer, id, :signal)] for id in ids]
    for day in 2:3
        day == 3 && step!(simulation)
        @test current_step(simulation) == day
        for (index, id) in enumerate(ids)
            status = model_status(model, id)
            @test model_object(model, id) === leaves[index]
            @test PlantSimEngine.refvalue(status, :ordinal) === ordinal_refs[index]
            @test status.ordinal == index
            @test PlantSimEngine.refvalue(status, :signal) === signal_refs[index]
            @test status.signal === Float32(20day)
            @test outputs(simulation)[(:producer, id, :signal)] === streams[index]
            @test streams[index] == [(Float64(tick), Float32(20tick)) for tick in 2:day]
        end
    end
end

struct DistributedRuntimeRealWriter <: AbstractDistributed_Runtime_Stateful_WriterModel end
PlantSimEngine.inputs_(::DistributedRuntimeRealWriter) = NamedTuple()
PlantSimEngine.outputs_(::DistributedRuntimeRealWriter) = (incident_par=Distributed(Required(Real)),)
function PlantSimEngine.run!(::DistributedRuntimeRealWriter, status, environment, constants, context)
    column = output_targets(context, (:incident_par,)).columns.incident_par
    for index in eachindex(column)
        column[index] = 100.0 + context.time
    end
    return nothing
end

@testset "The first destination and a widened column retain the actual leaf cells" begin
    PSE = PlantSimEngine
    events = DistributedRuntimeEvent[]
    model = CompositeModel(Object(:scene; scale=:Scene);
        applications=_distributed_runtime_applications(events),
        environment=(duration=Hour(1),))
    sim = run!(model; steps=0, outputs=:all)
    @test isempty(only(sim.compiled.distributed_outputs.bindings).destination_ids)

    register_object!(model, Object(:leaf_a; scale=:Leaf, parent=:scene))
    step!(sim)
    binding = only(sim.compiled.distributed_outputs.bindings)
    column = binding.columns.incident_par
    leaf = model_status(model, :leaf_a)
    @test binding.destination_ids == [ObjectId(:leaf_a)]
    @test only(parent(column)) === PSE.refvalue(leaf, :incident_par)
    @test leaf.seen === 10.0
    @test length(sim.compiled.input_bindings) == 1

    register_object!(model, Object(:leaf_z; scale=:Leaf, parent=:scene))
    step!(sim)
    @test binding.columns.incident_par === column
    @test last(parent(column)) === PSE.refvalue(model_status(model, :leaf_z), :incident_par)
    @test model_status(model, :leaf_z).seen === 60.0
    @test outputs(sim)[(:distributed_runtime_writer, ObjectId(:leaf_a), :incident_par)] ==
        [(1.0, 10.0), (2.0, 20.0)]

    # The canonical manifest admits both precisions. A new Float32 destination
    # widens the previous homogeneous column while preserving its Float64 cell.
    supplied = Status(incident_par=0.0)
    mixed = CompositeModel(Object(:scene; scale=:Scene),
        Object(:leaf_a; scale=:Leaf, parent=:scene, status=supplied),
        Object(:sample; scale=:Leaf, parent=:scene, status=Status(incident_par=0f0));
        applications=(ModelSpec(DistributedRuntimeRealWriter(); name=:writer,
            on=One(id=:scene), outputs_to=(OutputTo(Many(scale=:Leaf, within=SceneScope());
                vars=(:incident_par,)),)),))
    mixed_sim = run!(mixed; steps=0, outputs=:all)
    remove_object!(mixed, :sample)
    step!(mixed_sim)
    homogeneous = only(mixed_sim.compiled.distributed_outputs.bindings)
    @test homogeneous.columns.incident_par isa PSE.RefVector{Float64}
    before = PSE.refvalue(supplied, :incident_par)
    added = Status(incident_par=0f0)
    register_object!(mixed, Object(:leaf_z; scale=:Leaf, parent=:scene, status=added))
    step!(mixed_sim)
    after = PSE.refvalue(added, :incident_par)
    group = only(mixed_sim.compiled.distributed_outputs.bindings)
    @test group.destination_ids == ObjectId.([:leaf_a, :leaf_z])
    @test parent(group.columns.incident_par)[1] === before
    @test parent(group.columns.incident_par)[2] === after
    @test before[] === 102.0 && after[] === 102f0
    @test only(outputs(mixed_sim)[(:writer, ObjectId(:leaf_z), :incident_par)]) == (2.0, 102f0)
end

@testset "A rejected first destination can be retried after its reader acquires a source" begin
    model = CompositeModel(Object(:scene; scale=:Scene),
        Object(:sample; scale=:Gate, parent=:scene, status=Status(permit=[0.0]));
        applications=(
            ModelSpec(DistributedRuntimeStatefulWriterModel(); name=:writer, on=One(id=:scene),
                outputs_to=(OutputTo(Many(scale=:Leaf, within=SceneScope()); vars=(:incident_par,)),)),
            ModelSpec(DistributedRuntimePlantIntegratorModel(); name=:reader, on=Many(scale=:Leaf),
                inputs=(integrated_incident_par=One(SceneScope(); scale=:Gate, from_status=true, var=:permit),)),
        ))
    remove_object!(model, :sample)
    sim = run!(model; steps=0, outputs=:all)
    leaf_id = ObjectId(:leaf_a)
    group = only(sim.compiled.distributed_outputs.bindings)
    register_object!(model, Object(leaf_id; scale=:Leaf, parent=:scene))
    initial = model_status(model, leaf_id)
    for attempt in 1:2
        @test_throws "Expected exactly one object" step!(sim)
        @test current_step(sim) == 0
        @test model_status(model, leaf_id) === initial
        @test isempty(group.destination_ids)
        @test isempty(group.columns.incident_par)
        @test isempty(sim.compiled.input_bindings)
        @test !haskey(sim.compiled.distributed_outputs.writer_ownership, (leaf_id, :incident_par))
        @test !haskey(outputs(sim), (:writer, leaf_id, :incident_par))
    end
    register_object!(model, Object(:gate; scale=:Gate, parent=:scene, status=Status(permit=[7.0])))
    step!(sim)
    @test current_step(sim) == 1
    @test group.destination_ids == [leaf_id]
    @test only(parent(group.columns.incident_par)) === PlantSimEngine.refvalue(model_status(model, leaf_id), :incident_par)
    @test only(sim.compiled.input_bindings).carrier === PlantSimEngine.refvalue(model_status(model, :gate), :permit)
    @test model_status(model, leaf_id).integrated_total === 7.0
    @test outputs(sim)[(:writer, leaf_id, :incident_par)] == [(1.0, 101.0)]
end

@testset "Prepared homogeneous output keeps its column when the first target appears" begin
    request = OutputRequest(Many(scale=:Leaf), :incident_par; name=:leaf_par, application=:writer)
    for policy in (:none, :all, request)
        model = CompositeModel(Object(:scene; scale=:Scene);
            applications=(ModelSpec(DistributedRuntimeStatefulWriterModel();
                name=:writer, on=One(id=:scene),
                outputs_to=(OutputTo(Many(SceneScope(); scale=:Leaf)),)),))
        sim = Compilation.prepare(model; growth=true, outputs=policy)
        group() = only(sim.compiled.distributed_outputs.bindings)
        @test group().columns.incident_par isa PlantSimEngine.RefVector{Float64}
        @test isempty(group().columns.incident_par)

        register_object!(runtime_model(sim), Object(:leaf; scale=:Leaf, parent=:scene))
        step!(sim)
        column = group().columns.incident_par
        status = model_status(sim, :leaf)
        @test column isa PlantSimEngine.RefVector{Float64}
        @test only(parent(column)) === PlantSimEngine.refvalue(status, :incident_par)
        @test status.incident_par === 101.0
        if policy !== :none
            @test outputs(sim)[(:writer, ObjectId(:leaf), :incident_par)] == [(1.0, 101.0)]
        else
            @test isempty(outputs(sim))
        end
    end
end
