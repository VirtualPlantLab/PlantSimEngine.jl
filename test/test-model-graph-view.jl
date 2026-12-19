abstract type AbstractModelGraphSourceModel <: PlantSimEngine.AbstractModel end
using PlantSimEngine.Authoring
import Dates

model_graph_global(application_id) = GlobalApplicationRef(application_id)
model_graph_template(instance, application_id) = TemplateApplicationRef(instance, application_id)
abstract type AbstractModelGraphConsumerModel <: PlantSimEngine.AbstractModel end
abstract type AbstractModelGraphCycleAModel <: PlantSimEngine.AbstractModel end
abstract type AbstractModelGraphCycleBModel <: PlantSimEngine.AbstractModel end
abstract type AbstractModelGraphEnvironmentModel <: PlantSimEngine.AbstractModel end
abstract type AbstractModelGraphDistributedWriterModel <: PlantSimEngine.AbstractModel end
abstract type AbstractModelGraphGenericTypeModel <: PlantSimEngine.AbstractModel end
abstract type AbstractModelGraphNoDummyModel <: PlantSimEngine.AbstractModel end

PlantSimEngine.process_(::Type{AbstractModelGraphSourceModel}) = :model_graph_source
PlantSimEngine.process_(::Type{AbstractModelGraphConsumerModel}) = :model_graph_consumer
PlantSimEngine.process_(::Type{AbstractModelGraphCycleAModel}) = :model_graph_cycle_a
PlantSimEngine.process_(::Type{AbstractModelGraphCycleBModel}) = :model_graph_cycle_b
PlantSimEngine.process_(::Type{AbstractModelGraphEnvironmentModel}) = :model_graph_environment
PlantSimEngine.process_(::Type{AbstractModelGraphDistributedWriterModel}) =
    :model_graph_distributed_writer
PlantSimEngine.process_(::Type{AbstractModelGraphGenericTypeModel}) =
    :model_graph_generic_type
PlantSimEngine.process_(::Type{AbstractModelGraphNoDummyModel}) = :model_graph_no_dummy

struct ModelGraphSourceModel{T} <: AbstractModelGraphSourceModel
    coefficient::T
end

ModelGraphSourceModel() = ModelGraphSourceModel(2.0)
PlantSimEngine.inputs_(::ModelGraphSourceModel) = (driver=Required(Float64),)
PlantSimEngine.outputs_(::ModelGraphSourceModel) = (signal=-Inf,)

struct ModelGraphConsumerModel <: AbstractModelGraphConsumerModel end
PlantSimEngine.inputs_(::ModelGraphConsumerModel) = (signal=Required(Float64),)
PlantSimEngine.outputs_(::ModelGraphConsumerModel) = (result=-Inf,)

struct ModelGraphCycleAModel <: AbstractModelGraphCycleAModel end
PlantSimEngine.inputs_(::ModelGraphCycleAModel) = (y=Required(Float64),)
PlantSimEngine.outputs_(::ModelGraphCycleAModel) = (x=-Inf,)

struct ModelGraphCycleBModel <: AbstractModelGraphCycleBModel end
PlantSimEngine.inputs_(::ModelGraphCycleBModel) = (x=Required(Float64),)
PlantSimEngine.outputs_(::ModelGraphCycleBModel) = (y=-Inf,)

struct ModelGraphEnvironmentModel <: AbstractModelGraphEnvironmentModel end
PlantSimEngine.inputs_(::ModelGraphEnvironmentModel) = NamedTuple()
PlantSimEngine.outputs_(::ModelGraphEnvironmentModel) = (result=-Inf,)
PlantSimEngine.environment_inputs_(::ModelGraphEnvironmentModel) = (T=-Inf,)
PlantSimEngine.environment_outputs_(::ModelGraphEnvironmentModel) = (leaf_temperature=-Inf,)

struct ModelGraphDistributedWriterModel <: AbstractModelGraphDistributedWriterModel end
PlantSimEngine.inputs_(::ModelGraphDistributedWriterModel) = NamedTuple()
PlantSimEngine.outputs_(::ModelGraphDistributedWriterModel) = (signal=Distributed(Default(0.0)),)

struct ModelGraphInitializerControllerModel <: AbstractModelGraphDistributedWriterModel end

struct ModelGraphMixedOutputModel <: AbstractModelGraphDistributedWriterModel end
PlantSimEngine.outputs_(::ModelGraphMixedOutputModel) = (
    local_values=Float32[0, 1],
    signal=Distributed(Default(0.0f0)),
    absorbed=Distributed(Required(Real)),
)

struct ModelGraphGenericTypeModel <: AbstractModelGraphGenericTypeModel end
PlantSimEngine.inputs_(::ModelGraphGenericTypeModel) = (driver=Required(Real),)
PlantSimEngine.outputs_(::ModelGraphGenericTypeModel) = (result=0.0,)

const MODEL_GRAPH_NO_DUMMY_CONSTRUCTIONS = Ref(0)

struct ModelGraphNoDummyModel <: AbstractModelGraphNoDummyModel
    coefficient::Float64

    function ModelGraphNoDummyModel(coefficient::Float64)
        MODEL_GRAPH_NO_DUMMY_CONSTRUCTIONS[] += 1
        return new(coefficient)
    end
end

PlantSimEngine.inputs_(::ModelGraphNoDummyModel) = (driver=Required(Float64),)
PlantSimEngine.outputs_(::ModelGraphNoDummyModel) = (result=0.0,)

struct ModelGraphStatusTransformCounter
    calls::Base.RefValue{Int}
end

function (counter::ModelGraphStatusTransformCounter)(variable, value)
    counter.calls[] += 1
    return value
end

struct ModelGraphWeatherBackend <: PlantSimEngine.EnvironmentAPI.AbstractEnvironmentBackend end
struct ModelGraphCanopyBackend <: PlantSimEngine.EnvironmentAPI.AbstractEnvironmentBackend end
PlantSimEngine.EnvironmentAPI.environment_variables(::ModelGraphWeatherBackend) = (:T, :RH)
PlantSimEngine.EnvironmentAPI.environment_variables(::ModelGraphCanopyBackend) = (:T, :wind)
PlantSimEngine.EnvironmentAPI.base_step_seconds(::Union{ModelGraphWeatherBackend,ModelGraphCanopyBackend}) = 3600.0
PlantSimEngine.EnvironmentAPI.get_nsteps(::Union{ModelGraphWeatherBackend,ModelGraphCanopyBackend}) = 1

@testset "CompositeModel graph discovery" begin
    @test AbstractModelGraphSourceModel in available_processes()
    @test ModelGraphSourceModel in available_models(:model_graph_source)

    description = describe_model(ModelGraphSourceModel())
    descriptor = to_dict(description)
    @test description.interface.process == :model_graph_source
    @test only(port for port in description.ports if port.name == :driver).declaration ==
          :required
    @test only(port for port in description.ports if port.name == :driver).expected_type ==
          "Float64"
    @test isnothing(only(port for port in description.ports if port.name == :driver).initial_value)
    @test only(port for port in description.ports if port.name == :signal).initial_value == -Inf
    @test descriptor["constructor"]["hasZeroArgConstructor"]
    @test descriptor["constructor"]["fields"][1]["name"] == "coefficient"

    MODEL_GRAPH_NO_DUMMY_CONSTRUCTIONS[] = 0
    library = PlantSimEngine._model_graph_model_library()
    parametric = only(
        item for item in library
        if item["name"] == string(nameof(ModelGraphSourceModel)) &&
           item["module"] == string(parentmodule(ModelGraphSourceModel))
    )
    @test parametric["type"] == string(ModelGraphSourceModel)
    @test parametric["type"] == parametric["constructor"]["type"]
    no_dummy = only(item for item in library if item["type"] == string(ModelGraphNoDummyModel))
    @test MODEL_GRAPH_NO_DUMMY_CONSTRUCTIONS[] == 0
    @test no_dummy["provenance"] == "best_effort"
    @test !no_dummy["complete"]
    @test !no_dummy["constructor"]["hasZeroArgConstructor"]
    @test !no_dummy["constructor"]["hasInspectedDefaults"]
    @test no_dummy["process"] == "model_graph_no_dummy"
    @test no_dummy["fieldProvenance"]["interface"] == "unavailable"
    @test no_dummy["fieldProvenance"]["constructor"]["defaults"] == "unavailable"
    @test isempty(no_dummy["inputs"])
    @test isempty(no_dummy["outputs"])
    @test only(no_dummy["diagnostics"])["code"] == "model_instance_required"
end

@testset "CompositeModel selector diagnostics preserve normalized fields" begin
    selector = Many(
        Relation(:parent);
        within=SceneScope(),
        kind=:plant,
        species=:oil_palm,
        scale=:Leaf,
        id=:leaf_1,
        process=:energy_balance,
        application=:sunlit_energy,
        var=:temperature,
        policy=Integrate(),
        window=Dates.Hour(2),
        from_status=true,
        after=("radiation", :water),
    )
    payload = PlantSimEngine._model_graph_selector_criteria(selector)

    @test Set(keys(payload)) == Set([
        "selectors",
        "within",
        "kind",
        "species",
        "scale",
        "id",
        "process",
        "application",
        "var",
        "policy",
        "window",
        "from_status",
        "after",
    ])
    @test only(payload["selectors"]) == Dict(
        "type" => "Relation",
        "relation" => "parent",
    )
    @test payload["within"] == Dict("type" => "SceneScope")
    @test payload["after"] == ["radiation", "water"]
    @test payload["window"]["mode"] == "period"
    @test payload["window"]["unit"] == "Hour"
end

@testset "CompositeModel graph application and resolved views" begin
    model = CompositeModel(
        Object(:leaf; name=:leaf, scale=:Leaf, kind=:organ, status=Status(driver=1.0));
        applications=(
            ModelSpec(ModelGraphSourceModel(); name=:source, on=One(id=:leaf)),
            ModelSpec(ModelGraphConsumerModel(); name=:consumer, on=One(id=:leaf)),
        ),
    )

    report = PlantSimEngine.compile_model_report(model)
    @test isempty(report.diagnostics)
    @test !isnothing(report.compiled)
    @test report.application_order == [:source, :consumer]

    view = model_graph_view(model)
    @test view isa ModelGraphView
    @test view.metadata["objectCount"] == 1
    @test view.metadata["applicationCount"] == 2
    @test view.metadata["executionCount"] == 2
    @test !view.metadata["cyclic"]
    @test any(application -> application["applicationId"] == "source", view.applications)
    source_application = only(
        application for application in view.applications
        if application["applicationId"] == "source"
    )
    @test source_application["inputs"] isa Vector
    @test source_application["outputs"] isa Vector
    @test source_application["environmentInputs"] isa Vector
    @test source_application["environmentOutputs"] isa Vector
    @test source_application["updates"] isa Vector
    @test source_application["owner"] == Dict(
        "scope" => "global",
        "instance" => nothing,
        "applicationId" => "source",
        "templateId" => nothing,
    )
    @test source_application["cadence"]["mode"] == "default"
    @test isempty(source_application["environmentInputs"])
    @test isempty(source_application["environmentOutputs"])
    @test isempty(source_application["updates"])
    @test any(
        edge -> edge["kind"] in ("value_binding", "inferred_same_object") &&
                edge["sourceVariable"] == "signal" &&
                edge["targetVariable"] == "signal",
        view.edges,
    )

    resolved = model_graph_view(model; level=:resolved)
    @test length(resolved.executions) == 2
    @test any(edge -> edge["kind"] in ("value_binding", "inferred_same_object"), resolved.edges)

    json = model_graph_view_json(view)
    @test occursin("\"applications\"", json)
    @test occursin("ModelGraphSourceModel", json)
    @test JSON.parse(json)["schemaVersion"] == 2

    path = write_model_graph_view(
        joinpath(mktempdir(), "model-graph.html"),
        view;
        renderer=:standalone,
    )
    html = read(path, String)
    @test occursin("PlantSimEngine CompositeModel Graph", html)
    @test occursin("pse-model-graph-data", html)
    @test occursin("Applications", html)
end

@testset "Distributed graph ports and scenario serialization" begin
    destinations = (
        (OutputTo(Many(scale=:Leaf, within=SceneScope())),),
        (OutputTo(Many(scale=:Leaf, within=SceneScope()); vars=(:absorbed, :signal)),),
        (
            OutputTo(Many(scale=:Leaf, within=SceneScope()); vars=(:signal,)),
            OutputTo(One(id=11); vars=(:absorbed,)),
        ),
    )
    for output_destinations in destinations
        spec = ModelSpec(ModelGraphMixedOutputModel(); name=:writer, on=One(id=10), outputs_to=output_destinations)
        model = CompositeModel(
            Object(10; scale=:Scene),
            Object(11; scale=:Leaf, parent=10, status=Status(absorbed=1.0f0));
            applications=(spec,),
        )
        view = model_graph_view(model)
        @test isempty(view.diagnostics)
        application = only(view.applications)
        ports = Dict(port["name"] => port for port in application["outputs"])
        @test ports["local_values"]["storage"] == "local"
        @test ports["local_values"]["expectedType"] == "Vector{Float32}"
        @test ports["signal"]["storage"] == ports["absorbed"]["storage"] == "distributed"
        @test ports["signal"]["expectedType"] == "Float32"
        @test ports["signal"]["default"] === 0.0f0
        @test ports["absorbed"]["expectedType"] == "Real"
        @test ports["absorbed"]["declaration"] == "required"
        @test isnothing(ports["absorbed"]["default"])
        @test length(application["outputsTo"]) == length(output_destinations)
        for (entry, original) in zip(application["outputsTo"], output_destinations)
            @test entry["vars"] == (isnothing(original.vars) ? nothing : collect(string.(original.vars)))
            @test entry["origin"] == (isnothing(original.vars) ? "inferred" : "explicit")
            @test entry["resolvedVars"] == (isnothing(original.vars) ? ["signal", "absorbed"] : collect(string.(original.vars)))
        end
        output_rows = filter(row -> row["role"] == "output", view.initialization)
        @test only(row for row in output_rows if row["variable"] == "local_values")["objectId"] == 10
        @test all(row["objectId"] == 11 && row["storage"] == "distributed"
                  for row in output_rows if row["variable"] in ("signal", "absorbed"))
        @test length(output_rows) == 3
        @test isnothing(model_object(model, 10).status)
        @test propertynames(model_object(model, 11).status) == (:absorbed,)

        code = Authoring.scenario_source(model)
        @test occursin("outputs_to=(OutputTo(", code)
        restored = Base.include_string(Main, code, "distributed_graph_scenario_roundtrip.jl")
        restored_destinations = outputs_to(only(restored.applications))
        @test length(restored_destinations) == length(output_destinations)
        for (restored_entry, original) in zip(restored_destinations, output_destinations)
            @test restored_entry.vars == original.vars
            @test repr(restored_entry.selector) == repr(original.selector)
            @test restored_entry.coverage == original.coverage
        end
        @test isempty(model_graph_view(restored).diagnostics)
    end

    missing_binding = CompositeModel(
        Object(10; scale=:Scene);
        applications=(ModelSpec(ModelGraphMixedOutputModel(); name=:writer, on=One(id=10)),),
    )
    missing_view = model_graph_view(missing_binding)
    @test any(diagnostic["severity"] == "error" for diagnostic in missing_view.diagnostics)
    @test isempty(only(missing_view.applications)["outputsTo"])

    missing_storage = CompositeModel(
        Object(10; scale=:Scene), Object(11; scale=:Leaf, parent=10);
        applications=(ModelSpec(ModelGraphMixedOutputModel(); name=:writer, on=One(id=10),
            outputs_to=(OutputTo(One(id=11)),)),),
    )
    missing_storage_view = model_graph_view(missing_storage)
    @test any(diagnostic["severity"] == "error" for diagnostic in missing_storage_view.diagnostics)
    required = only(row for row in missing_storage_view.initialization if row["variable"] == "absorbed")
    @test required["disposition"] == "required"
    @test required["objectId"] == 11
    @test required["expectedType"] == "Real"
    @test required["storage"] == "distributed"
end

@testset "Graph destination edits preserve anonymous declaration intent" begin
    model = CompositeModel(
        Object(:scene; scale=:Scene), Object(:leaf; scale=:Leaf, parent=:scene);
        applications=(ModelSpec(ModelGraphDistributedWriterModel(); name=:writer, on=One(id=:scene),
            outputs_to=(OutputTo(Many(scale=:Leaf, within=SceneScope())),)),),
    )
    edited = apply_model_graph_edit(model, SetModelOutputDestinations(
        model_graph_global(:writer), (OutputTo(One(id=:leaf); vars=(:signal,)),),
    ))
    @test only(outputs_to(only(model.applications))).vars === nothing
    @test only(outputs_to(only(edited.applications))).vars == (:signal,)
    @test only(only(model_graph_view(edited).applications)["outputsTo"])["origin"] == "explicit"
    @test_throws "distributed" apply_model_graph_edit(model, SetModelOutputDestinations(
        model_graph_global(:writer), (OutputTo(One(id=:leaf); vars=(:unknown,)),),
    ))
end

@testset "CompositeModel graph compiles distributed writers like the strict compiler" begin
    leaf_destination = () -> OutputTo(
        Many(scale=:Leaf, within=SceneScope());
        vars=(:signal,),
    )
    model = CompositeModel(
        Object(:scene; scale=:Scene),
        Object(:leaf; scale=:Leaf, parent=:scene);
        applications=(
            ModelSpec(
                ModelGraphConsumerModel();
                name=:consumer,
                on=One(scale=:Leaf),
            ),
            ModelSpec(
                ModelGraphDistributedWriterModel();
                name=:first_writer,
                on=One(scale=:Scene),
                outputs_to=(leaf_destination(),),
            ),
            ModelSpec(
                ModelGraphDistributedWriterModel();
                name=:second_writer,
                on=One(scale=:Scene),
                outputs_to=(leaf_destination(),),
                updates=Updates(:signal; after=:first_writer),
            ),
        ),
    )

    report = PlantSimEngine.compile_model_report(model)
    strict_report = PlantSimEngine.compile_model_report(model; strict=true)

    @test isempty(report.diagnostics)
    @test !isnothing(report.compiled)
    @test report.application_order == [:first_writer, :second_writer, :consumer]
    @test report.application_order == strict_report.application_order
    @test :second_writer in report.dependency_children[:first_writer]
    @test :consumer in report.dependency_children[:second_writer]

    signal_binding = only(
        binding for binding in report.input_bindings
        if binding.application_id == :consumer && binding.input == :signal
    )
    strict_signal_binding = only(
        binding for binding in strict_report.input_bindings
        if binding.application_id == :consumer && binding.input == :signal
    )
    @test signal_binding.source_ids == ObjectId[ObjectId(:leaf)]
    @test signal_binding.source_application_ids == [:second_writer]
    @test signal_binding.source_application_ids ==
          strict_signal_binding.source_application_ids
    @test input_value(signal_binding) == 0.0

    consumer_view = report.compiled.status_views_by_target[
        (:consumer, ObjectId(:leaf))
    ]
    @test consumer_view.status.signal == 0.0
    @test isnothing(only(model_objects(model; scale=:Leaf)).status)

    output_bindings = Diagnostics.explain_output_bindings(report.compiled)
    @test length(output_bindings) == 2
    @test all(row.destination_ids == [:leaf] for row in output_bindings)
    writer = only(
        row for row in Diagnostics.explain_writers(report.compiled)
        if row.object_id == :leaf && row.variable == :signal
    )
    @test writer.application_ids == [:first_writer, :second_writer]
    @test writer.execution_object_ids == [:scene, :scene]
    @test writer.owner_kinds == [:output_destination, :output_destination]

    initialization = only(
        row for row in model_graph_view(model).initialization
        if row["applicationId"] == "consumer" && row["variable"] == "signal"
    )
    @test initialization["disposition"] == "producer_bound"
    @test initialization["sourceApplicationIds"] == ["second_writer"]

    resolved = model_graph_view(model; level=:resolved)
    resolved_binding = only(
        edge for edge in resolved.edges
        if get(edge, "projection", nothing) == "resolved" &&
           get(edge, "targetApplicationId", nothing) == "consumer"
    )
    @test resolved_binding["source"] == only(
        execution["id"] for execution in resolved.executions
        if execution["applicationId"] == "second_writer" && execution["objectId"] == "scene"
    )
    @test resolved_binding["sourceObjectIds"] == ["leaf"]
    @test resolved_binding["sourceExecutionObjectIds"] == ["scene"]
    @test resolved_binding["source"] in
          Set(execution["id"] for execution in resolved.executions)

    empty_model = CompositeModel(
        Object(:empty_scene; scale=:Scene);
        applications=(
            ModelSpec(
                ModelGraphConsumerModel();
                name=:empty_consumer,
                on=Many(scale=:Leaf),
            ),
            ModelSpec(
                ModelGraphDistributedWriterModel();
                name=:empty_writer,
                on=One(scale=:Scene),
                outputs_to=(leaf_destination(),),
            ),
        ),
    )
    empty_report = PlantSimEngine.compile_model_report(empty_model)
    empty_strict_report = PlantSimEngine.compile_model_report(empty_model; strict=true)
    @test isempty(empty_report.diagnostics)
    @test isempty(empty_report.input_bindings)
    @test empty_report.application_order == [:empty_writer, :empty_consumer]
    @test empty_report.application_order == empty_strict_report.application_order
end

@testset "CompositeModel graph instances and overrides" begin
    template = CompositeModelTemplate(
        (
            ModelSpec(ModelGraphSourceModel(); name=:source, on=Many(scale=:Leaf)),
        );
        kind=:plant,
        species=:test_species,
    )
    plant_a = ObjectInstance(
        :plant_a,
        template;
        root=Object(:plant_a; scale=:Plant, kind=:plant),
        objects=(Object(:leaf_a; scale=:Leaf, kind=:organ, parent=:plant_a, status=Status(driver=1.0)),),
    )
    plant_b = ObjectInstance(
        :plant_b,
        template;
        root=Object(:plant_b; scale=:Plant, kind=:plant),
        objects=(Object(:leaf_b; scale=:Leaf, kind=:organ, parent=:plant_b, status=Status(driver=1.0)),),
        overrides=(source=ModelGraphSourceModel(3.0),),
    )
    model = CompositeModel(plant_a, plant_b)
    view = model_graph_view(model)

    @test view.metadata["instanceCount"] == 2
    @test length(view.templates) == 1
    @test only(view.templates)["source"] == "model"
    @test Set(only(view.templates)["mountedInstances"]) == Set(["plant_a", "plant_b"])
    @test Set(instance["name"] for instance in view.instances) == Set(["plant_a", "plant_b"])
    @test all(instance["templateId"] == only(view.templates)["id"] for instance in view.instances)
    @test all(instance["objectOverrides"] isa Vector for instance in view.instances)
    @test Set(application["applicationId"] for application in view.applications) ==
          Set(["plant_a__source", "plant_b__source"])
    plant_b_application = only(
        application for application in view.applications
        if application["applicationId"] == "plant_b__source"
    )
    @test plant_b_application["modelParameters"]["coefficient"]["value"] == 3.0
    @test plant_b_application["targetIds"] == ["leaf_b"]
    @test plant_b_application["owner"]["scope"] == "template"
    @test plant_b_application["owner"]["applicationId"] == "source"
    @test any(edge -> edge["kind"] == "template_mount", view.edges)
end

@testset "CompositeModel graph schema v2 catalogs and environments" begin
    template = CompositeModelTemplate((
        ModelSpec(ModelGraphSourceModel(); name=:source, on=Many(scale=:Leaf), every=Dates.Hour(1)),
    ); kind=:plant, species=:test_species)
    weather = ModelGraphWeatherBackend()
    model = CompositeModel(
        ObjectInstance(
            :plant,
            template;
            root=Object(:plant; name=:plant, scale=:Plant),
            objects=(Object(:leaf; scale=:Leaf, parent=:plant, status=Status(driver=1.0)),),
        );
        environment=weather,
    )
    view = model_graph_view(
        model;
        templates=(oil_palm=template,),
        environments=(weather=weather, canopy=ModelGraphCanopyBackend()),
    )

    @test view.metadata["sceneEnvironmentId"] == "environment:weather"
    @test only(view.instances)["templateId"] == "catalog:oil_palm"
    @test only(view.templates)["source"] == "catalog"
    @test Set(environment["id"] for environment in view.environments) ==
          Set(["environment:weather", "environment:canopy"])
    active = only(environment for environment in view.environments if environment["active"])
    @test active["variables"] == ["RH", "T"]
    application = only(view.applications)
    @test application["owner"]["applicationId"] == "source"
    @test application["cadence"]["mode"] == "period"
    @test application["cadence"]["unit"] == "Hour"
    @test application["cadence"]["value"] == 1
end

@testset "CompositeModel template bindings stay instance-local" begin
    template = CompositeModelTemplate((
        ModelSpec(ModelGraphSourceModel(); name=:source, on=Many(scale=:Leaf)),
        ModelSpec(ModelGraphConsumerModel(); name=:consumer, on=Many(scale=:Leaf)),
    ))
    model = CompositeModel(
        ObjectInstance(
            :plant_a,
            template;
            root=Object(:plant_a; name=:plant_a, scale=:Plant),
            objects=(Object(:leaf_a; scale=:Leaf, parent=:plant_a, status=Status(driver=1.0)),),
        ),
        ObjectInstance(
            :plant_b,
            template;
            root=Object(:plant_b; name=:plant_b, scale=:Plant),
            objects=(Object(:leaf_b; scale=:Leaf, parent=:plant_b, status=Status(driver=1.0)),),
        ),
    )
    report = PlantSimEngine.compile_model_report(model)
    bindings = [binding for binding in report.input_bindings if binding.input == :signal]

    @test length(bindings) == 2
    @test all(length(binding.source_ids) == 1 for binding in bindings)
    @test Set((binding.consumer_id.value, only(binding.source_ids).value) for binding in bindings) ==
          Set([(:leaf_a, :leaf_a), (:leaf_b, :leaf_b)])
    @test Set(only(binding.source_application_ids) for binding in bindings) ==
          Set([:plant_a__source, :plant_b__source])
end

@testset "CompositeModel graph resolves selector multiplicity globally and per template" begin
    global_model = CompositeModel(
        Object(:plant; name=:plant, scale=:Plant, status=Status(driver=1.0)),
        Object(:leaf_1; scale=:Leaf, parent=:plant, status=Status(driver=1.0)),
        Object(:leaf_2; scale=:Leaf, parent=:plant, status=Status(driver=1.0));
        applications=(
            ModelSpec(ModelGraphSourceModel(); name=:one, on=One(scale=:Plant)),
            ModelSpec(ModelGraphSourceModel(); name=:optional, on=OptionalOne(scale=:Flower)),
            ModelSpec(ModelGraphSourceModel(); name=:many, on=Many(scale=:Leaf)),
        ),
    )
    global_counts = Dict(
        application["applicationId"] => application["targetCount"]
        for application in model_graph_view(global_model).applications
    )
    @test global_counts == Dict("one" => 1, "optional" => 0, "many" => 2)

    template = CompositeModelTemplate((
        ModelSpec(ModelGraphSourceModel(); name=:one, on=One(scale=:Plant)),
        ModelSpec(ModelGraphSourceModel(); name=:optional, on=OptionalOne(scale=:Flower)),
        ModelSpec(ModelGraphSourceModel(); name=:many, on=Many(scale=:Leaf)),
    ))
    template_model = CompositeModel(
        ObjectInstance(
            :plant_a,
            template;
            root=Object(:plant_a; name=:plant_a, scale=:Plant, status=Status(driver=1.0)),
            objects=(
                Object(:leaf_a_1; scale=:Leaf, parent=:plant_a, status=Status(driver=1.0)),
                Object(:leaf_a_2; scale=:Leaf, parent=:plant_a, status=Status(driver=1.0)),
            ),
        ),
        ObjectInstance(
            :plant_b,
            template;
            root=Object(:plant_b; name=:plant_b, scale=:Plant, status=Status(driver=1.0)),
            objects=(Object(:leaf_b; scale=:Leaf, parent=:plant_b, status=Status(driver=1.0)),),
        ),
    )
    template_counts = Dict(
        application["applicationId"] => application["targetCount"]
        for application in model_graph_view(template_model).applications
    )
    @test template_counts == Dict(
        "plant_a__one" => 1,
        "plant_a__optional" => 0,
        "plant_a__many" => 2,
        "plant_b__one" => 1,
        "plant_b__optional" => 0,
        "plant_b__many" => 1,
    )
end

@testset "CompositeModel graph invalid and cyclic reports" begin
    invalid_scene = CompositeModel(
        Object(:leaf; name=:leaf, scale=:Leaf);
        applications=(ModelSpec(ModelGraphSourceModel(); name=:source),),
    )
    invalid_report = PlantSimEngine.compile_model_report(invalid_scene)
    @test any(diagnostic -> diagnostic.phase == :applications, invalid_report.diagnostics)
    @test_throws Exception PlantSimEngine.compile_model_report(invalid_scene; strict=true)

    cyclic_scene = CompositeModel(
        Object(:leaf; name=:leaf, scale=:Leaf, status=Status());
        applications=(
            ModelSpec(ModelGraphCycleAModel(); name=:cycle_a, on=One(id=:leaf)),
            ModelSpec(ModelGraphCycleBModel(); name=:cycle_b, on=One(id=:leaf)),
        ),
    )
    report = PlantSimEngine.compile_model_report(cyclic_scene)
    @test report.cycles == [[:cycle_a, :cycle_b]]
    @test any(diagnostic -> diagnostic.code == :application_cycle, report.diagnostics)
    @test isnothing(report.compiled)

    view = model_graph_view(cyclic_scene)
    @test view.metadata["cyclic"]
    @test length(view.cycles) == 1
    @test Set(view.cycles[1]["applicationIds"]) == Set(["cycle_a", "cycle_b"])
    @test length(view.cycles[1]["breakCandidates"]) == 2
    @test any(edge -> edge["cycle"] == true, view.edges)
    @test_throws Exception compile_composite_model(cyclic_scene)

    broken_scene = CompositeModel(
        Object(:leaf; name=:leaf, scale=:Leaf, status=Status(y=0.0));
        applications=(
            ModelSpec(ModelGraphCycleAModel(); name=:cycle_a, on=One(id=:leaf), inputs=(PreviousTimeStep(:y) => One(within=Self(), var=:y))),
            ModelSpec(ModelGraphCycleBModel(); name=:cycle_b, on=One(id=:leaf)),
        ),
    )
    broken_view = model_graph_view(broken_scene)
    @test !broken_view.metadata["cyclic"]
    @test any(edge -> edge["kind"] == "previous_timestep", broken_view.edges)
end

@testset "CompositeModel graph initialization comes from Julia" begin
    model = CompositeModel(
        Object(:leaf; name=:leaf, scale=:Leaf, status=Status());
        applications=(
            ModelSpec(ModelGraphConsumerModel(); name=:consumer, on=One(id=:leaf)),
        ),
    )
    view = model_graph_view(model)
    unresolved = only(
        row for row in view.initialization
        if row["applicationId"] == "consumer" && row["variable"] == "signal"
    )
    @test unresolved["disposition"] == "required"
    @test view.metadata["unresolvedInitializationCount"] == 1
end

@testset "CompositeModel graph initialization reports effective status types" begin
    model = CompositeModel(
        Object(:leaf; name=:leaf, scale=:Leaf, status=Status(driver=1.0));
        applications=(
            ModelSpec(
                ModelGraphGenericTypeModel();
                name=:generic,
                on=One(id=:leaf),
            ),
        ),
        type_promotion=Dict(Float64 => Float32),
    )
    initialization = model_graph_view(model).initialization
    driver = only(
        row for row in initialization
        if row["applicationId"] == "generic" && row["variable"] == "driver"
    )
    result = only(
        row for row in initialization
        if row["applicationId"] == "generic" && row["variable"] == "result"
    )

    @test driver["declaredType"] == "Real"
    @test driver["originalType"] == "Float64"
    @test driver["effectiveType"] == "Float32"
    @test driver["typeMappingApplied"]
    @test driver["typeMappingRule"] == Dict(
        "first" => "Float64",
        "second" => "Float32",
    )
    @test result["declaredType"] == "Float64"
    @test result["originalType"] == "Float64"
    @test result["effectiveType"] == "Float32"
end

@testset "CompositeModel graph edits are transactional" begin
    model = CompositeModel(Object(:leaf; name=:leaf, scale=:Leaf, status=Status(driver=1.0)))
    source_spec = ModelSpec(ModelGraphSourceModel(); name=:source, on=One(id=:leaf))
    with_source = apply_model_graph_edit(model, AddModelApplication(source_spec))
    @test isempty(model.applications)
    @test length(with_source.applications) == 1
    @test_throws "already exists" apply_model_graph_edit(
        with_source,
        AddModelApplication(source_spec),
    )
    @test length(with_source.applications) == 1

    changed_model = apply_model_graph_edit(
        with_source,
        ReplaceModelApplicationModel(model_graph_global(:source), ModelGraphSourceModel(4.0)),
    )
    changed_view = model_graph_view(changed_model)
    changed_application = only(changed_view.applications)
    @test changed_application["modelParameters"]["coefficient"]["value"] == 4.0

    changed_status = apply_model_graph_edit(
        changed_model,
        SetModelObjectStatus(:leaf, :driver, 3.0),
    )
    @test only(model_objects(changed_status)).status.driver == 3.0
    @test only(model_objects(changed_model)).status.driver == 1.0

    removed = apply_model_graph_edit(
        changed_status,
        RemoveModelApplication(model_graph_global(:source)),
    )
    @test isempty(removed.applications)
end

@testset "CompositeModel graph edit breaks inferred cycles" begin
    model = CompositeModel(
        Object(:leaf; name=:leaf, scale=:Leaf, status=Status(y=0.0));
        applications=(
            ModelSpec(ModelGraphCycleAModel(); name=:cycle_a, on=One(id=:leaf)),
            ModelSpec(ModelGraphCycleBModel(); name=:cycle_b, on=One(id=:leaf)),
        ),
    )
    @test model_graph_view(model).metadata["cyclic"]

    broken = apply_model_graph_edit(
        model,
        MarkModelPreviousTimeStep(model_graph_global(:cycle_a), :y),
    )
    broken_view = model_graph_view(broken)
    @test !broken_view.metadata["cyclic"]
    @test any(edge -> edge["kind"] == "previous_timestep", broken_view.edges)

    restored = apply_model_graph_edit(
        broken,
        UnmarkModelPreviousTimeStep(model_graph_global(:cycle_a), :y),
    )
    @test model_graph_view(restored).metadata["cyclic"]

    initialized_scene = CompositeModel(
        Object(:leaf; name=:leaf, scale=:Leaf, status=Status());
        applications=(
            ModelSpec(ModelGraphCycleAModel(); name=:cycle_a, on=One(id=:leaf)),
            ModelSpec(ModelGraphCycleBModel(); name=:cycle_b, on=One(id=:leaf)),
        ),
    )
    lagged_without_initial_value = apply_model_graph_edit(
        initialized_scene,
        MarkModelPreviousTimeStep(model_graph_global(:cycle_a), :y),
    )
    lagged_row = only(
        row for row in model_graph_view(lagged_without_initial_value).initialization
        if row["applicationId"] == "cycle_a" && row["variable"] == "y"
    )
    @test lagged_row["previousTimeStep"]
    @test lagged_row["disposition"] == "required"
    initialized_break = apply_model_graph_edit(
        initialized_scene,
        BreakModelCycle(model_graph_global(:cycle_a), :y, true, 0.25),
    )
    @test !model_graph_view(initialized_break).metadata["cyclic"]
    @test only(model_objects(initialized_break)).status.y == 0.25
end

@testset "CompositeModel graph edits preserve application configuration" begin
    model = CompositeModel(
        Object(:leaf; name=:leaf, scale=:Leaf, kind=:organ, status=Status(driver=1.0));
        applications=(
            ModelSpec(ModelGraphSourceModel(); name=:source, on=One(id=:leaf)),
        ),
    )

    configured = apply_model_graph_edit(
        model,
        SetModelApplicationEnvironment(model_graph_global(:source), (provider=:model, sources=(T=:temperature,))),
    )
    configured = apply_model_graph_edit(
        configured,
        SetModelOutputRouting(model_graph_global(:source), :signal, :stream_only),
    )
    configured = apply_model_graph_edit(
        configured,
        SetModelUpdateOrdering(model_graph_global(:source), (Updates(:signal; after=:driver),)),
    )
    spec = only(configured.applications)
    @test environment_config(spec).config ==
          (provider=:model, sources=(T=:temperature,))
    @test output_routing(spec) == (signal=:stream_only,)
    @test only(updates(spec)).variables == (:signal,)
    configured_application = only(model_graph_view(configured).applications)
    @test configured_application["environment"]["provider"] == "model"
    @test configured_application["outputRouting"]["signal"] == "stream_only"
    @test configured_application["updates"] == [Dict(
        "variables" => ["signal"],
        "after" => ["driver"],
    )]

    ordered_writers = CompositeModel(
        Object(:leaf; name=:leaf, scale=:Leaf, status=Status(driver=1.0));
        applications=(
            ModelSpec(ModelGraphSourceModel(1.0); name=:first_writer, on=One(id=:leaf)),
            ModelSpec(ModelGraphSourceModel(2.0); name=:second_writer, on=One(id=:leaf), updates=Updates(:signal; after=:first_writer)),
        ),
    )
    update_edge = only(
        edge for edge in model_graph_view(ordered_writers).edges
        if edge["kind"] == "update_order"
    )
    @test update_edge["sourceApplicationId"] == "first_writer"
    @test update_edge["targetApplicationId"] == "second_writer"
    @test update_edge["variables"] == ["signal"]

    environment_scene = CompositeModel(
        Object(:leaf; name=:leaf, scale=:Leaf);
        applications=(
            ModelSpec(ModelGraphEnvironmentModel(); name=:environment_user, on=One(id=:leaf), environment=Environment(provider=:forcing, sink=:canopy)),
        ),
    )
    environment_edges = [
        edge for edge in model_graph_view(environment_scene).edges
        if edge["kind"] == "environment_binding" && edge["projection"] == "applications"
    ]
    @test length(environment_edges) == 2
    @test Set(edge["sourceVariable"] for edge in environment_edges) ==
          Set(["T", "leaf_temperature"])
    @test all(haskey(edge, "provider") for edge in environment_edges)
    environment_input_edge = only(
        edge for edge in environment_edges if edge["sourceVariable"] == "T"
    )
    environment_output_edge = only(
        edge for edge in environment_edges if edge["sourceVariable"] == "leaf_temperature"
    )
    @test environment_input_edge["provider"] == "forcing"
    @test environment_output_edge["provider"] == "canopy"
    @test environment_output_edge["sink"] == "canopy"

    metadata = apply_model_graph_edit(
        configured,
        SetModelObjectMetadata(:leaf; scale=:Organ, kind=:leaf, species=:test, name=:leaf_1),
    )
    object = only(model_objects(metadata))
    @test (object.scale, object.kind, object.species, object.name) == (:Organ, :leaf, :test, "leaf_1")
    @test object_ids(metadata; scale=:Organ) == [ObjectId(:leaf)]
    @test isempty(object_ids(metadata; scale=:Leaf))

    without_status = apply_model_graph_edit(metadata, RemoveModelObjectStatus(:leaf, :driver))
    @test isnothing(only(model_objects(without_status)).status)
    @test only(model_objects(metadata)).status.driver == 1.0
end

@testset "CompositeModel graph edit command coverage" begin
    model = CompositeModel(
        Object(:source_object; name=:source_object, scale=:Leaf, status=Status(driver=1.0)),
        Object(:consumer_object; name=:consumer_object, scale=:Plant);
        applications=(
            ModelSpec(ModelGraphSourceModel(); name=:source, on=One(id=:source_object)),
            ModelSpec(ModelGraphConsumerModel(); name=:consumer, on=One(id=:consumer_object)),
        ),
    )

    configured = apply_model_graph_edit(
        model,
        SetModelApplicationTargets(model_graph_global(:consumer), OptionalOne(id=:consumer_object)),
    )
    configured = apply_model_graph_edit(
        configured,
        SetModelInputBinding(
            model_graph_global(:consumer),
            :signal,
            One(id=:source_object, application=:source, var=:signal),
        ),
    )
    configured = apply_model_graph_edit(
        configured,
        SetModelCallBinding(
            model_graph_global(:consumer),
            :source_call,
            One(id=:source_object, application=:source),
        ),
    )
    configured = apply_model_graph_edit(
        configured,
        SetModelApplicationCadence(model_graph_global(:consumer), Dates.Hour(2)),
    )
    configured = apply_model_graph_edit(
        configured,
        SetModelUpdateOrdering(model_graph_global(:consumer), (Updates(:result; after=:source),)),
    )

    consumer = PlantSimEngine._model_edit_spec(configured, model_graph_global(:consumer))
    @test applies_to(consumer) isa OptionalOne
    @test PlantSimEngine.criteria(value_inputs(consumer).signal).application == :source
    @test PlantSimEngine.criteria(model_calls(consumer).source_call).application == :source
    @test consumer.timestep == Dates.Hour(2)
    consumer_view = only(
        application for application in model_graph_view(configured).applications
        if application["applicationId"] == "consumer"
    )
    @test haskey(consumer_view["inputBindings"], "signal")
    @test haskey(consumer_view["callBindings"], "source_call")

    renamed = apply_model_graph_edit(configured, RenameModelApplication(model_graph_global(:source), :driver_source))
    renamed_consumer = PlantSimEngine._model_edit_spec(renamed, model_graph_global(:consumer))
    @test PlantSimEngine.criteria(value_inputs(renamed_consumer).signal).application == :driver_source
    @test PlantSimEngine.criteria(model_calls(renamed_consumer).source_call).application == :driver_source
    @test PlantSimEngine._update_after(only(updates(renamed_consumer))) == (:driver_source,)
    @test_throws "already exists" apply_model_graph_edit(
        renamed,
        RenameModelApplication(model_graph_global(:driver_source), :consumer),
    )

    without_input = apply_model_graph_edit(
        renamed,
        RemoveModelInputBinding(model_graph_global(:consumer), :signal),
    )
    @test isempty(value_inputs(PlantSimEngine._model_edit_spec(without_input, model_graph_global(:consumer))))
    without_call = apply_model_graph_edit(
        without_input,
        RemoveModelCallBinding(model_graph_global(:consumer), :source_call),
    )
    @test isempty(model_calls(PlantSimEngine._model_edit_spec(without_call, model_graph_global(:consumer))))

    child = Object(:child; name=:child, scale=:Leaf, parent=:consumer_object)
    add_child = AddModelObject(child)
    with_objects = apply_model_graph_edit(without_call, add_child)
    replayed = apply_model_graph_edit(without_call, add_child)
    @test model_object(with_objects, :child) !== model_object(replayed, :child)
    @test model_object(with_objects, :child) !== child
    @test_throws ArgumentError apply_model_graph_edit(with_objects,
        SetModelObjectStatus(:child, :extra, 2.0); preserve=(model_object(with_objects, :child),))
    with_objects = apply_model_graph_edit(
        with_objects,
        ReparentModelObject(:child, :source_object),
    )
    @test PlantSimEngine._model_object(with_objects, ObjectId(:child)).parent == ObjectId(:source_object)
    with_objects = apply_model_graph_edit(
        with_objects,
        SetModelObjectStatuses([:source_object, :child], :shared_value, 5),
    )
    @test all(
        PlantSimEngine._model_object(with_objects, ObjectId(id)).status.shared_value == 5
        for id in (:source_object, :child)
    )
    without_child = apply_model_graph_edit(with_objects, RemoveModelObject(:child))
    @test !(ObjectId(:child) in object_ids(without_child))
    @test ObjectId(:child) in object_ids(with_objects)
end

@testset "CompositeModel graph editor preserves initializer bindings" begin
    model = CompositeModel(
        Object(:plant; name=:plant, scale=:Plant),
        Object(
            :leaf;
            name=:leaf,
            scale=:Leaf,
            parent=:plant,
            status=Status(driver=1.0),
        );
        applications=(
            ModelSpec(
                ModelGraphSourceModel();
                name=:source,
                on=Many(scale=:Leaf),
            ),
            ModelSpec(
                ModelGraphInitializerControllerModel();
                name=:creator,
                on=One(id=:plant),
            ),
        ),
    )

    configured = apply_model_graph_edit(
        model,
        SetModelCallBinding(
            model_graph_global(:creator),
            :source_initializer,
            Initializer(
                One(
                    scale=:Leaf,
                    within=Subtree(),
                    application=:source,
                ),
            ),
        ),
    )
    configured_creator =
        PlantSimEngine._model_edit_spec(configured, model_graph_global(:creator))
    configured_binding = model_calls(configured_creator).source_initializer
    @test configured_binding isa Initializer
    @test PlantSimEngine._call_binding_mode(configured_binding) == :initializer

    renamed = apply_model_graph_edit(
        configured,
        RenameModelApplication(model_graph_global(:source), :renamed_source),
    )
    renamed_creator =
        PlantSimEngine._model_edit_spec(renamed, model_graph_global(:creator))
    renamed_binding = model_calls(renamed_creator).source_initializer
    @test renamed_binding isa Initializer
    @test PlantSimEngine._call_binding_mode(renamed_binding) == :initializer
    @test PlantSimEngine.criteria(renamed_binding.selector).application ==
          :renamed_source

    report = PlantSimEngine.compile_model_report(renamed; strict=true)
    call = only(report.call_bindings)
    @test PlantSimEngine._compiled_call_mode(call) == :initializer
    @test isempty(call.callee_object_ids)
    @test call.callee_application_ids == [:renamed_source]

    application_view = model_graph_view(renamed)
    initializer_edge = only(
        edge for edge in application_view.edges
        if edge["kind"] == "initializer"
    )
    @test initializer_edge["mode"] == "initializer"
    @test initializer_edge["projection"] == "applications"
    creator_view = only(
        application for application in application_view.applications
        if application["applicationId"] == "creator"
    )
    @test creator_view["callBindings"]["source_initializer"]["mode"] ==
          "initializer"

    resolved_view = model_graph_view(renamed; level=:resolved)
    @test !any(
        edge -> edge["kind"] == "initializer" &&
                edge["projection"] == "resolved",
        resolved_view.edges,
    )
end

function model_graph_override_fixture(;
    type_promotion=nothing,
    status_transform=nothing,
)
    template = CompositeModelTemplate(
        (
            ModelSpec(ModelGraphSourceModel(1.0); name=:source, on=Many(scale=:Leaf)),
        );
        kind=:plant,
        species=:test_species,
    )
    return CompositeModel(
        ObjectInstance(
            :plant_a,
            template;
            root=Object(:plant_a; scale=:Plant),
            objects=(Object(:leaf_a; scale=:Leaf, parent=:plant_a, status=Status(driver=1.0)),),
        ),
        ObjectInstance(
            :plant_b,
            template;
            root=Object(:plant_b; scale=:Plant),
            objects=(Object(:leaf_b; scale=:Leaf, parent=:plant_b, status=Status(driver=1.0)),),
        );
        type_promotion=type_promotion,
        status_transform=status_transform,
    )
end


@testset "CompositeModel global rename rewrites shared template declarations" begin
    template = CompositeModelTemplate((
        ModelSpec(
            ModelGraphConsumerModel();
            name=:consumer,
            on=Many(scale=:Leaf),
            inputs=(signal=One(within=SceneScope(), application=:source, var=:signal),),
        ),
    ))
    model = CompositeModel(
        ObjectInstance(
            :plant,
            template;
            root=Object(:plant; name=:plant, scale=:Plant),
            objects=(Object(:leaf; scale=:Leaf, parent=:plant, status=Status(driver=1.0)),),
        );
        applications=(
            ModelSpec(ModelGraphSourceModel(); name=:source, on=One(id=:leaf)),
        ),
    )
    renamed = apply_model_graph_edit(
        model,
        RenameModelApplication(model_graph_global(:source), :renamed_source),
    )
    template_spec = PlantSimEngine.as_model_spec(
        only(only(renamed.instances).template.applications),
    )
    @test PlantSimEngine.criteria(value_inputs(template_spec).signal).application == :renamed_source
    mounted_spec = PlantSimEngine._model_edit_spec(
        renamed,
        model_graph_template(:plant, :consumer),
    )
    @test PlantSimEngine.criteria(value_inputs(mounted_spec).signal).application == :renamed_source
end


@testset "CompositeModel graph instance override edit" begin
    model = model_graph_override_fixture()
    @test length(model.instances) == 2
    _, instance = PlantSimEngine._model_edit_instance(model, :plant_b)
    @test PlantSimEngine._model_edit_template_application_id(instance, :source) == :source
    overrides = PlantSimEngine._model_edit_namedtuple_set(
        instance.overrides,
        :source,
        ModelGraphSourceModel(2.0),
    )
    @test haskey(overrides, :source)
    replacement = PlantSimEngine._model_edit_normalize_instance(instance; overrides=overrides)
    @test replacement.name == :plant_b
    instance_override = apply_model_graph_edit(
        model,
        SetModelInstanceOverride(:plant_b, :source, ModelGraphSourceModel(2.0)),
    )
    view = model_graph_view(instance_override)
    plant_a = only(application for application in view.applications if application["applicationId"] == "plant_a__source")
    plant_b = only(application for application in view.applications if application["applicationId"] == "plant_b__source")
    @test plant_a["modelParameters"]["coefficient"]["value"] == 1.0
    @test plant_b["modelParameters"]["coefficient"]["value"] == 2.0

    restored_instance = apply_model_graph_edit(
        instance_override,
        RemoveModelInstanceOverride(:plant_b, :source),
    )
    restored_b = only(
        application for application in model_graph_view(restored_instance).applications
        if application["applicationId"] == "plant_b__source"
    )
    @test restored_b["modelParameters"]["coefficient"]["value"] == 1.0
    @test model_graph_view(model).metadata["applicationCount"] == 2
    @test_throws Exception apply_model_graph_edit(
        model,
        SetModelInstanceOverride(:plant_b, :source, ModelGraphConsumerModel()),
    )
end

@testset "CompositeModel graph rebuilds preserve materialized status policy" begin
    transform = ModelGraphStatusTransformCounter(Ref(0))
    model = model_graph_override_fixture(
        ; type_promotion=Dict(Float64 => Float32), status_transform=transform,
    )
    materialization_calls = transform.calls[]
    @test materialization_calls > 0

    overridden = apply_model_graph_edit(
        model,
        SetModelInstanceOverride(:plant_b, :source, ModelGraphSourceModel(2.0)),
    )
    overridden_transform = overridden.status_conversion.transform
    @test overridden_transform isa ModelGraphStatusTransformCounter
    @test overridden_transform.calls[] == materialization_calls
    @test model_status(overridden, :leaf_a).driver isa Float32
    @test model_status(overridden, :leaf_b).driver isa Float32

    changed_environment = apply_model_graph_edit(
        overridden,
        SetCompositeModelEnvironment(ModelGraphCanopyBackend()),
    )
    changed_transform = changed_environment.status_conversion.transform
    @test changed_transform isa ModelGraphStatusTransformCounter
    @test changed_transform.calls[] == materialization_calls
    @test changed_environment.environment isa ModelGraphCanopyBackend
end

@testset "CompositeModel graph object override edit" begin
    model = model_graph_override_fixture()
    @test length(model.instances) == 2
    object_override = apply_model_graph_edit(
        model,
        SetModelObjectOverride(:plant_a, :leaf_a, :source, ModelGraphSourceModel(3.0)),
    )
    application = only(
        application for application in model_graph_view(object_override).applications
        if application["applicationId"] == "plant_a__source"
    )
    @test application["modelStorage"] == "per_object_override"
    @test only(application["objectOverrides"])["parameters"]["coefficient"]["value"] == 3.0

    restored_object = apply_model_graph_edit(
        object_override,
        RemoveModelObjectOverride(:plant_a, :leaf_a, :source),
    )
    restored_application = only(
        application for application in model_graph_view(restored_object).applications
        if application["applicationId"] == "plant_a__source"
    )
    @test restored_application["modelStorage"] == "shared_application"
    @test_throws Exception apply_model_graph_edit(
        model,
        SetModelObjectOverride(:plant_a, :leaf_a, :source, ModelGraphConsumerModel()),
    )
end


@testset "CompositeModel graph shared template application edit" begin
    model = model_graph_override_fixture()
    updated = apply_model_graph_edit(
        model,
        UpdateModelApplication(
            model_graph_template(:plant_a, :source),
            ModelGraphSourceModel(4.0),
            :source,
            Many(scale=:Leaf),
            Dates.Hour(2),
        ),
    )
    applications = model_graph_view(updated).applications
    @test Set(application["applicationId"] for application in applications) ==
          Set(["plant_a__source", "plant_b__source"])
    @test all(
        application["modelParameters"]["coefficient"]["value"] == 4.0
        for application in applications
    )
    @test all(application["targetCount"] == 1 for application in applications)
    @test all(
        application["cadence"]["mode"] == "period" &&
        application["cadence"]["unit"] == "Hour" &&
        application["cadence"]["value"] == 2
        for application in applications
    )
    @test all(
        application["modelParameters"]["coefficient"]["value"] == 1.0
        for application in model_graph_view(model).applications
    )

    preset_view = model_graph_view(updated; templates=(preset=first(model.instances).template,))
    @test Set(template["source"] for template in preset_view.templates) == Set(["catalog", "model"])
    @test isempty(only(template for template in preset_view.templates if template["source"] == "catalog")["mountedInstances"])
    @test Set(only(template for template in preset_view.templates if template["source"] == "model")["mountedInstances"]) ==
          Set(["plant_a", "plant_b"])
end


@testset "CompositeModel graph instance transactions retain object subtrees" begin
    template = CompositeModelTemplate((
        ModelSpec(ModelGraphSourceModel(); name=:source, on=Many(scale=:Leaf)),
    ))
    base = CompositeModel(
        Object(:plant; name=:plant, scale=:Plant),
        Object(:leaf; scale=:Leaf, parent=:plant, status=Status(driver=1.0)),
    )
    mounted = apply_model_graph_edit(base, AddModelInstance(:plant, template, :plant))
    @test length(mounted.instances) == 1
    @test Set(object.id for object in model_objects(mounted)) == Set([ObjectId(:plant), ObjectId(:leaf)])
    @test only(model_graph_view(mounted).applications)["targetIds"] == ["leaf"]
    @test isempty(base.instances)

    new_root = Object(:new_plant; name=:new_plant, scale=:Plant, kind=:plant)
    add_plant = AddModelInstance(:new_plant, template, :new_plant; root_object=new_root)
    atomic = apply_model_graph_edit(CompositeModel(), add_plant)
    replayed = apply_model_graph_edit(CompositeModel(), add_plant)
    @test model_object(atomic, :new_plant) !== model_object(replayed, :new_plant)
    @test model_object(CompositeModel(new_root), :new_plant) === new_root
    @test only(atomic.instances).name == :new_plant
    @test ObjectId(:new_plant) in object_ids(atomic)

    unmounted = apply_model_graph_edit(mounted, RemoveModelInstance(:plant))
    @test isempty(unmounted.instances)
    @test isempty(unmounted.applications)
    @test Set(object.id for object in model_objects(unmounted)) == Set([ObjectId(:plant), ObjectId(:leaf)])
    @test_throws "Unmount object instance" apply_model_graph_edit(
        mounted,
        RemoveModelObject(:plant),
    )
    renamed = apply_model_graph_edit(
        mounted,
        SetModelObjectMetadata(:plant; name="Renamed plant"),
    )
    @test model_object(renamed, :plant).name == "Renamed plant"
    @test only(renamed.instances).name == :plant
    @test only(model_graph_view(renamed).applications)["targetIds"] == ["leaf"]
    @test model_object(mounted, :plant).name == "plant"

    @test_throws Exception apply_model_graph_edit(
        mounted,
        AddModelInstance(:overlap, template, :leaf),
    )
    @test length(mounted.instances) == 1

    two_plants = model_graph_override_fixture()
    @test_throws "ownership boundary" apply_model_graph_edit(
        two_plants,
        ReparentModelObject(:leaf_a, :plant_b),
    )
    @test PlantSimEngine._model_object(two_plants, ObjectId(:leaf_a)).parent == ObjectId(:plant_a)
end


@testset "CompositeModel graph replaces scene environment transactionally" begin
    model = CompositeModel(
        Object(:leaf; name=:leaf, scale=:Leaf, status=Status(driver=1.0));
        applications=(ModelSpec(ModelGraphSourceModel(); name=:source, on=One(id=:leaf)),),
        environment=ModelGraphWeatherBackend(),
    )
    changed = apply_model_graph_edit(
        model,
        SetCompositeModelEnvironment(ModelGraphCanopyBackend()),
    )
    @test changed.environment isa ModelGraphCanopyBackend
    @test model.environment isa ModelGraphWeatherBackend
    @test length(changed.applications) == 1
    @test length(model_objects(changed)) == 1
end

@testset "graph labels can change without changing model or instance identities" begin
    template = CompositeModelTemplate((
        ModelSpec(ModelGraphSourceModel(); name=:source, on=Many(scale=:Leaf)),
    ))
    model = CompositeModel(
        ObjectInstance(
            :first_plant,
            template;
            root=Object(10; scale=:Plant, name="First plant"),
            objects=(Object(11; scale=:Leaf, parent=10, status=Status(driver=1.0)),),
        ),
        ObjectInstance(
            :second_plant,
            template;
            root=Object(20; scale=:Plant, name="Plant"),
            objects=(Object(21; scale=:Leaf, parent=20, status=Status(driver=2.0)),),
        ),
    )
    before = model_graph_view(model)
    renamed = apply_model_graph_edit(model, SetModelObjectMetadata(10; name="Plant"))
    after = model_graph_view(renamed)
    @test model_object(renamed, 10).name == model_object(renamed, 20).name == "Plant"
    @test model_object(model, 10).name == "First plant"
    @test [instance["name"] for instance in after.instances] ==
          [instance["name"] for instance in before.instances]
    @test Dict(application["applicationId"] => application["targetIds"] for application in after.applications) ==
          Dict("first_plant__source" => [11], "second_plant__source" => [21])
    @test Dict(application["applicationId"] => application["targetIds"] for application in after.applications) ==
          Dict(application["applicationId"] => application["targetIds"] for application in before.applications)

    code = PlantSimEngine.Authoring.scenario_source(renamed)
    restored = Base.include_string(Main, code, "graph_label_identity_roundtrip.jl")
    @test object_ids(restored) == object_ids(model)
    @test model_object(restored, 10).name == model_object(restored, 20).name == "Plant"
    @test isnothing(model_object(restored, 11).name)
    @test Dict(application["applicationId"] => application["targetIds"] for application in model_graph_view(restored).applications) ==
          Dict(application["applicationId"] => application["targetIds"] for application in after.applications)
end

@testset "graph node identities distinguish numeric and symbolic object IDs" begin
    model = CompositeModel(
        Object(42; name="Leaf", scale=:Leaf, status=Status(driver=1.0)),
        Object("42"; name="Leaf", scale=:Leaf, status=Status(driver=2.0));
        applications=(ModelSpec(ModelGraphSourceModel(); name=:source, on=Many(scale=:Leaf)),),
    )
    view = model_graph_view(model; level=:resolved)
    @test length(view.objects) == 2
    @test length(unique(object["id"] for object in view.objects)) == 2
    @test length(view.executions) == 2
    @test length(unique(execution["id"] for execution in view.executions)) == 2
    for raw_id in (42, "42")
        object = only(object for object in view.objects if object["objectId"] == raw_id)
        execution = only(execution for execution in view.executions if execution["objectId"] == raw_id)
        @test execution["objectNodeId"] == object["id"]
        @test execution["applicationId"] == "source"
    end
    target_edges = filter(edge -> edge["kind"] == "application_target", view.edges)
    @test length(unique(edge["id"] for edge in target_edges)) == 2
    @test Set(edge["target"] for edge in target_edges) == Set(object["id"] for object in view.objects)
end


struct ModelGraphStatusEditObservedModel <: AbstractModelGraphSourceModel
    input_reads::Base.RefValue{Int}
    output_reads::Base.RefValue{Int}
end
function PlantSimEngine.inputs_(model::ModelGraphStatusEditObservedModel)
    model.input_reads[] += 1
    return (driver=Required(Float64),)
end
function PlantSimEngine.outputs_(model::ModelGraphStatusEditObservedModel)
    model.output_reads[] += 1
    return (signal=0.0,)
end

struct ModelGraphStatusEditTransform{R}
    calls::Base.RefValue{Int}
    untouched_reference::R
end
function (transform::ModelGraphStatusEditTransform)(variable, value)
    transform.calls[] += 1
    return value
end

@testset "graph initial-data edits prepare one new namespace without replaying hooks" begin
    process_model = ModelGraphStatusEditObservedModel(Ref(0), Ref(0))
    # Base.deepcopy consults its preservation map for these mutable observables,
    # rather than for their immutable model container.
    preserved_reads = (process_model.input_reads, process_model.output_reads)
    first_status = Status(driver=1f0)
    transform = ModelGraphStatusEditTransform(Ref(0), PlantSimEngine.refvalue(first_status, :driver))
    model = CompositeModel(
        Object(:first; scale=:Leaf, status=first_status),
        Object(:second; scale=:Leaf, status=Status(driver=2f0));
        applications=(ModelSpec(process_model; name=:source, on=Many(scale=:Leaf)),),
        type_promotion=Dict(Float64 => Float32), status_transform=transform,
    )
    preparation = model.scenario_plan_cache
    reads = (process_model.input_reads[], process_model.output_reads[])
    conversions = transform.calls[]
    original_statuses = Dict(id => model_status(model, id) for id in (:first, :second))
    original_references = Dict(id => PlantSimEngine.refvalue(status, :driver)
        for (id, status) in original_statuses)
    edited = apply_model_graph_edit(model,
        SetModelObjectStatuses([:first, :second], :shared_value, 5.0);
        preserve=preserved_reads)
    @test edited !== model
    @test model.scenario_plan_cache === preparation
    @test (process_model.input_reads[], process_model.output_reads[]) == reads
    @test transform.calls[] == conversions
    @test edited.status_conversion.transform.calls[] == conversions + 2
    @test edited.scenario_plan_cache.owner === edited
    @test PlantSimEngine.model_(only(edited.scenario_plan_cache.authored).spec) === process_model
    @test PlantSimEngine.model_(only(edited.scenario_plan_cache.authored).spec).input_reads ===
          process_model.input_reads
    @test PlantSimEngine.model_(only(edited.scenario_plan_cache.authored).spec).output_reads ===
          process_model.output_reads
    @test PlantSimEngine.refvalue(model_status(edited, :first), :driver) ===
          edited.status_conversion.transform.untouched_reference
    @test edited.registry.objects.catalog.status_manifest === edited.scenario_plan_cache.status_manifest
    @test :shared_value in PlantSimEngine._status_schema_names(
        edited.scenario_plan_cache.status_manifest.status_type)
    @test !(:shared_value in PlantSimEngine._status_schema_names(preparation.status_manifest.status_type))
    for id in (:first, :second)
        official = model_status(edited, id)
        @test official.shared_value === 5f0
        @test official.driver === original_statuses[id].driver
        @test PlantSimEngine.refvalue(official, :driver) !== original_references[id]
        @test model_status(model, id) === original_statuses[id]
        @test PlantSimEngine.refvalue(model_status(model, id), :driver) === original_references[id]
        @test !hasproperty(model_status(model, id), :shared_value)
    end
    # Resolve the whole edit before conversion: a missing second target neither
    # publishes a first replacement nor invokes an explicitly shared callback.
    @test_throws ErrorException apply_model_graph_edit(model,
        SetModelObjectStatuses([:first, :missing], :shared_value, 5.0);
        preserve=(preserved_reads..., transform.calls))
    @test transform.calls[] == conversions
    @test (process_model.input_reads[], process_model.output_reads[]) == reads
    @test model.scenario_plan_cache === preparation
    @test all(model_status(model, id) === original_statuses[id] &&
        PlantSimEngine.refvalue(model_status(model, id), :driver) === original_references[id] &&
        !hasproperty(model_status(model, id), :shared_value) for id in (:first, :second))

    single = apply_model_graph_edit(model, SetModelObjectStatus(:first, :shared_value, 7.0);
        preserve=preserved_reads)
    @test model_status(single, :first).shared_value === 7f0
    @test !hasproperty(model_status(single, :second), :shared_value)
    @test single.status_conversion.transform.calls[] == conversions + 1
    @test (process_model.input_reads[], process_model.output_reads[]) == reads
end

@testset "graph initial-data reconstruction retains already mounted instance owners" begin
    model = model_graph_override_fixture()
    edited = apply_model_graph_edit(model,
        SetModelObjectStatuses([:leaf_a, :leaf_b], :shared_value, 5))
    @test length(edited.instances) == length(model.instances) == 2
    @test length(edited.applications) == length(model.applications) == 2
    @test getproperty.(edited.instances, :name) == [:plant_a, :plant_b]
    @test map(PlantSimEngine._model_edit_application_id, edited.applications) ==
          map(PlantSimEngine._model_edit_application_id, model.applications)
    @test edited.instances[1].template === edited.instances[2].template
    for instance in edited.instances
        if instance.root isa Object
            @test instance.root === PlantSimEngine._model_object(edited, instance.root.id)
        end
    end
    @test all(model_status(edited, id).shared_value == 5 for id in (:leaf_a, :leaf_b))
    @test all(!hasproperty(model_status(model, id), :shared_value) for id in (:leaf_a, :leaf_b))
end


import MultiScaleTreeGraph as ModelGraphMTG

@testset "graph initial-data edits retain source-node round trips without reimport" begin
    root = ModelGraphMTG.Node(1, ModelGraphMTG.NodeMTG(:/, :Scene, 1, 0), (note="scene",))
    leaf = ModelGraphMTG.Node(2, root, ModelGraphMTG.NodeMTG(:+, :Leaf, 1, 1), (note="leaf",))
    imports = Ref(0)
    import_status = node -> begin
        imports[] += 1
        ModelGraphMTG.symbol(node) === :Leaf ? Status(driver=1.0) : nothing
    end
    model = CompositeModel(root; status=import_status,
        applications=(ModelSpec(ModelGraphSourceModel(); name=:source, on=Many(scale=:Leaf)),))
    before = imports[]
    official = model_status(model, leaf)
    reference = PlantSimEngine.refvalue(official, :driver)
    edited = apply_model_graph_edit(model, SetModelObjectStatus(2, :shared_value, 5);
        preserve=(import_status,))
    @test imports[] == before
    @test edited.source_adapter !== model.source_adapter
    @test length(edited.source_adapter.nodes_by_object_id) == 2
    @test length(edited.source_adapter.object_ids_by_node) == 2
    edited_leaf = source_node(edited, 2)
    @test edited_leaf !== leaf
    @test source_node(edited, model_status(edited, 2)) === edited_leaf
    @test object_id(edited, edited_leaf) == ObjectId(2)
    @test model_status(edited, edited_leaf) === model_status(edited, 2)
    @test edited.source_adapter.root === source_node(edited, 1)
    @test ModelGraphMTG.parent(edited_leaf) === source_node(edited, 1)
    @test model_status(edited, edited_leaf).shared_value == 5
    @test edited_leaf[:note] == "leaf"
    @test_throws ArgumentError object_id(edited, leaf)
    @test source_node(model, 2) === leaf
    @test model_status(model, leaf) === official
    @test PlantSimEngine.refvalue(official, :driver) === reference
    @test !hasproperty(official, :shared_value)
end
