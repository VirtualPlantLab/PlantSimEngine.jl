module AuthoredPortInventoryChecks
using Dates, PlantSimEngine, Test
const PSE = PlantSimEngine
const hook_zero = (inputs=0, outputs=0, environment_inputs=0, environment_outputs=0, contracts=0)
PSE.@process "authored_port_inventory" verbose=false
PSE.@process "authored_port_bad_input" verbose=false
PSE.@process "authored_port_source" verbose=false
PSE.@process "authored_port_ordered" verbose=false

function count_hook!(counter, name)
    counter[] = merge(counter[], NamedTuple{(name,)}((getproperty(counter[], name) + 1,)))
    return nothing
end
struct Probe{C,S} <: AbstractAuthored_Port_InventoryModel
    key::Symbol
    counter::C
    seed::S
end
input_name(model::Probe) = Symbol(:buffer_, model.key)
output_name(model::Probe) = Symbol(:seen_, model.key)
distributed_name(model::Probe) = Symbol(:payload_, model.key)
environment_input_name(model::Probe) = Symbol(:T_, model.key)
environment_output_name(model::Probe) = Symbol(:flux_, model.key)
function PSE.inputs_(model::Probe)
    count_hook!(model.counter, :inputs)
    return NamedTuple{(input_name(model),)}((Default(fill(model.seed[], 2)),))
end
function PSE.outputs_(model::Probe)
    count_hook!(model.counter, :outputs)
    return NamedTuple{(output_name(model), distributed_name(model))}((
        0f0, Distributed(Default(fill(model.seed[], 3))),
    ))
end
function PSE.environment_inputs_(model::Probe)
    count_hook!(model.counter, :environment_inputs)
    return NamedTuple{(environment_input_name(model),)}((0f0,))
end
function PSE.environment_outputs_(model::Probe)
    count_hook!(model.counter, :environment_outputs)
    return NamedTuple{(environment_output_name(model),)}((0f0,))
end
function PSE.variable_contracts_(model::Probe)
    count_hook!(model.counter, :contracts)
    names = (input_name(model), output_name(model), distributed_name(model),
        environment_input_name(model), environment_output_name(model))
    return NamedTuple{names}(ntuple(_ -> VariableContract(unit=:probe), length(names)))
end
function PSE.run!(model::Probe, status, environment, constants, context)
    value = sum(getproperty(status, input_name(model))) + getproperty(environment, environment_input_name(model))
    setproperty!(status, output_name(model), value)
    return nothing
end
spec(model::Probe) = ModelSpec(model; name=model.key, on=Many(kind=model.key, scale=:Leaf),
    outputs_to=(OutputTo(One(Self())),))

function inventory_is_value_free(value)
    value isa Union{Nothing,Symbol,VariableContract,Type} && return true
    value isa Tuple && return all(inventory_is_value_free, value)
    value isa NamedTuple && return all(inventory_is_value_free, values(value))
    value isa Union{Default,Required,Distributed,AbstractArray,Ref,AbstractModel} && return false
    parentmodule(typeof(value)) === PSE || return false
    return all(name -> inventory_is_value_free(getfield(value, name)), fieldnames(typeof(value)))
end

@testset "array element evidence stores types without initializer values" begin
    value = Real[1.0, 2.0]
    schema = (scalar=0f0, direct=value, distributed=Distributed(Default(value)),
        empty=Real[], required=Distributed(Required(Vector{Real})))
    elements = PSE._authored_output_element_types(schema)
    @test keys(elements) === (:direct, :distributed, :empty)
    @test values(elements) === (Tuple{Float64}, Tuple{Float64}, Tuple{})
    @test fieldtypes(typeof(elements)) ===
        (Type{Tuple{Float64}}, Type{Tuple{Float64}}, Type{Tuple{}})
    @test !hasproperty(elements, :scalar) && !hasproperty(elements, :required)
    @test inventory_is_value_free(elements)
    push!(value, 3)
    @test elements.direct === Tuple{Float64}
    current = PSE._authored_output_element_types(schema)
    @test current.direct === current.distributed === Tuple{Float64,Int}
    @test value == Real[1.0, 2.0, 3]
    @test PSE._output_element_types(Float32[1, 2]) === Tuple{Float32}
    @test PSE._output_element_types(Float32[]) === Tuple{}
end

struct DeclarationProbe{C,A,B} <: AbstractAuthored_Port_InventoryModel
    counter::C
    empty::A
    mixed::B
end
function PSE.inputs_(model::DeclarationProbe)
    count_hook!(model.counter, :inputs)
    return (required=Required(Vector{Real}), empty=Default(model.empty), mixed=Default(model.mixed))
end
function PSE.outputs_(model::DeclarationProbe)
    count_hook!(model.counter, :outputs)
    return (direct=model.empty, distributed=Distributed(Default(model.mixed)),
        needed=Distributed(Required(Real)))
end
PSE.run!(::DeclarationProbe, status, environment, constants, context) = nothing

@testset "declaration evidence distinguishes Required and genuine array defaults" begin
    probe = DeclarationProbe(Ref((inputs=0, outputs=0)), Real[], Real[1f0, 2.0, 1//2])
    model = CompositeModel(Object(:scene; scale=:Scene); applications=(
        ModelSpec(probe; name=:declarations, on=Many(scale=:Future),
            outputs_to=(OutputTo(Many(scale=:Destination)),)),))
    ports = only(model.scenario_plan_cache.authored).ports
    @test probe.counter[] == (inputs=1, outputs=1)
    @test values(ports.input_types) === (Vector{Real}, Vector{Real}, Vector{Real})
    @test values(ports.input_declaration_types) ===
        (Required{Vector{Real}}, Default{Vector{Real}}, Default{Vector{Real}})
    @test fieldtypes(typeof(ports.input_declaration_types)) ===
        (Type{Required{Vector{Real}}}, Type{Default{Vector{Real}}}, Type{Default{Vector{Real}}})
    @test values(ports.output_declaration_types) ===
        (Vector{Real}, Distributed{Default{Vector{Real}}}, Distributed{Required{Real}})
    @test fieldtypes(typeof(ports.output_declaration_types)) ===
        (Type{Vector{Real}}, Type{Distributed{Default{Vector{Real}}}}, Type{Distributed{Required{Real}}})
    @test keys(ports.input_element_types) === (:empty, :mixed)
    @test values(ports.input_element_types) === (Tuple{}, Tuple{Float32,Float64,Rational{Int}})
    @test fieldtypes(typeof(ports.input_element_types)) ===
        (Type{Tuple{}}, Type{Tuple{Float32,Float64,Rational{Int}}})
    @test keys(ports.output_element_types) === (:direct, :distributed)
    @test values(ports.output_element_types) === values(ports.input_element_types)
    @test inventory_is_value_free(ports)
    @test isnothing(model_status(model, :scene))

    # Mutation changes fresh evidence, never the constructor's type-only snapshot.
    push!(probe.empty, 3f0)
    push!(probe.mixed, 4)
    @test ports.input_element_types.empty === Tuple{}
    @test ports.input_element_types.mixed === Tuple{Float32,Float64,Rational{Int}}
    contract = PSE.model_interface(probe) # deliberate inspection, including its name validation
    before = probe.counter[]
    @test before == (inputs=3, outputs=3)
    variant = PSE._configured_variant_ports(contract)
    @test probe.counter[] == before
    @test variant.input_declaration_types === ports.input_declaration_types
    @test variant.output_declaration_types === ports.output_declaration_types
    @test keys(variant.input_element_types) === (:empty, :mixed)
    @test values(variant.input_element_types) ===
        (Tuple{Float32}, Tuple{Float32,Float64,Rational{Int},Int})
    @test values(variant.output_element_types) === values(variant.input_element_types)
    @test inventory_is_value_free(variant)
    @test probe.empty == Real[3f0]
    @test probe.mixed == Real[1f0, 2.0, 1//2, 4]
    for owner in (ports, variant)
        before = probe.counter[].outputs
        defaults = @inferred PSE._read_application_defaults(probe, Val(:outputs), owner)
        @test keys(defaults) === (:direct,)
        @test defaults.direct === probe.empty
        @test probe.counter[].outputs == before + 1
    end
end

@testset "constructor owns one instance-specific value-free port inventory" begin
    a = Probe(:a, Ref(hook_zero), Ref(1f0))
    b = Probe(:b, Ref(hook_zero), Ref(2f0))
    @test typeof(a) === typeof(b)
    model = CompositeModel(Object(:a1; scale=:Leaf, kind=:a), Object(:b1; scale=:Leaf, kind=:b);
        applications=(spec(a), spec(b)), environment=(T_a=1f0, T_b=2f0,
            flux_a=0f0, flux_b=0f0, duration=Hour(1)))
    expected = map(_ -> 1, hook_zero)
    @test a.counter[] == expected
    @test b.counter[] == expected
    recipes = model.scenario_plan_cache.authored
    for (recipe, process_model) in zip(recipes, (a, b))
        has_inventory = hasproperty(recipe, :ports)
        @test has_inventory
        if has_inventory
            ports = recipe.ports
            @test (@inferred PSE._authored_port_names(ports.inputs)) === (input_name(process_model),)
            @test ports.input_names === (input_name(process_model),)
            @test getproperty(ports.input_types, input_name(process_model)) === Vector{Float32}
            @test fieldtype(typeof(ports.input_types), 1) === Type{Vector{Float32}}
            @test getproperty(ports.input_declaration_types, input_name(process_model)) === Default{Vector{Float32}}
            @test fieldtypes(typeof(ports.input_declaration_types)) === (Type{Default{Vector{Float32}}},)
            @test keys(ports.input_element_types) === (input_name(process_model),)
            @test values(ports.input_element_types) === (Tuple{Float32},)
            @test fieldtypes(typeof(ports.input_element_types)) === (Type{Tuple{Float32}},)
            @test values(ports.output_declaration_types) === (Float32, Distributed{Default{Vector{Float32}}})
            @test fieldtypes(typeof(ports.output_declaration_types)) ===
                (Type{Float32}, Type{Distributed{Default{Vector{Float32}}}})
            @test getproperty(ports.output_types, output_name(process_model)) === Float32
            @test getproperty(ports.output_types, distributed_name(process_model)) === Vector{Float32}
            @test fieldtypes(typeof(ports.output_types)) === (Type{Float32}, Type{Vector{Float32}})
            @test keys(ports.output_element_types) === (distributed_name(process_model),)
            @test getproperty(ports.output_element_types, distributed_name(process_model)) === Tuple{Float32}
            @test fieldtypes(typeof(ports.output_element_types)) === (Type{Tuple{Float32}},)
            @test ports.outputs.all_names === (output_name(process_model), distributed_name(process_model))
            @test ports.outputs.local_names === (output_name(process_model),)
            @test ports.outputs.distributed_names === (distributed_name(process_model),)
            @test ports.outputs.canonical_names === ports.outputs.local_names
            @test ports.environment_input_names === (environment_input_name(process_model),)
            @test ports.environment_output_names === (environment_output_name(process_model),)
            @test keys(ports.contracts) == (input_name(process_model), output_name(process_model),
                distributed_name(process_model), environment_input_name(process_model),
                environment_output_name(process_model))
            @test inventory_is_value_free(ports)
        end
    end
    # Compiler-only preparation must not replay any metadata getter.
    before_a, before_b = a.counter[], b.counter[]
    applications = PSE._compile_model_applications(model, PSE._model_timeline(model))
    destinations = PSE._resolve_model_output_destination_plans(model, PSE._scenario_preparation(model), applications)
    PSE._resolve_model_input_plans(model, PSE._scenario_preparation(model), applications, destinations)
    PSE._compile_environment_application_plans(model, applications,
        PSE._applications_by_id(applications); prepare_runtime=false)
    @test a.counter[] == before_a
    @test b.counter[] == before_b
    if all(recipe -> hasproperty(recipe, :ports), recipes)
        @test identity(applications[1].plan.ports === recipes[1].ports)
        @test identity(applications[2].plan.ports === recipes[2].ports)
    end

    a.seed[], b.seed[] = 7f0, 9f0
    simulation = run!(model; outputs=:all)
    state_a, state_b = model_status(model, :a1), model_status(model, :b1)
    @test state_a.buffer_a == fill(7f0, 2)
    @test state_b.buffer_b == fill(9f0, 2)
    @test state_a.payload_a == fill(7f0, 3)
    @test state_b.payload_b == fill(9f0, 3)
    @test state_a.seen_a === 15f0
    @test state_b.seen_b === 20f0
    @test a.counter[].inputs > before_a.inputs
    @test a.counter[].outputs > before_a.outputs
    @test a.counter[].environment_inputs == before_a.environment_inputs
    @test a.counter[].environment_outputs == before_a.environment_outputs
    @test a.counter[].contracts == before_a.contracts
    a.seed[] = 11f0
    register_object!(model, Object(:a2; scale=:Leaf, kind=:a))
    step!(simulation)
    newborn = model_status(model, :a2)
    @test newborn.buffer_a == fill(11f0, 2)
    @test newborn.payload_a == fill(11f0, 3)
    @test identity(newborn.buffer_a !== state_a.buffer_a)
    @test identity(newborn.payload_a !== state_a.payload_a)
    @test newborn.seen_a === 23f0
    @test state_a.buffer_a == fill(7f0, 2)
    @test state_a.payload_a == fill(7f0, 3)
    before_ordinary_a, before_ordinary_b = a.counter[], b.counter[]
    step!(simulation)
    @test a.counter[] == before_ordinary_a
    @test b.counter[] == before_ordinary_b
    @test outputs(simulation)[(:a, ObjectId(:a1), :seen_a)] == [(1.0, 15f0), (2.0, 15f0), (3.0, 15f0)]
    @test outputs(simulation)[(:a, ObjectId(:a2), :seen_a)] == [(2.0, 23f0), (3.0, 23f0)]
    previous_contracts = a.counter[].contracts
    previous_environment = a.counter[].environment_inputs
    current = Advanced.refresh_bindings!(model; force=true)
    @test identity(only(app for app in current.applications if app.id === :a).plan.ports !== recipes[1].ports)
    @test a.counter[].contracts == previous_contracts + 1
    @test a.counter[].environment_inputs == previous_environment + 1
    step!(simulation)
    @test identity(simulation.compiled === current)
    @test a.counter[].contracts == previous_contracts + 1
    @test a.counter[].environment_inputs == previous_environment + 1
    @test state_a.buffer_a == fill(7f0, 2)
    @test newborn.buffer_a == fill(11f0, 2)
    @test outputs(simulation)[(:a, ObjectId(:a1), :seen_a)] ==
          [(1.0, 15f0), (2.0, 15f0), (3.0, 15f0), (4.0, 15f0)]
end

const broken_input_calls = Ref(0)
struct BrokenInput{T} <: AbstractAuthored_Port_Bad_InputModel
    token::T
end
function PSE.inputs_(model::BrokenInput)
    broken_input_calls[] += 1
    model.token === :repaired && return NamedTuple()
    error("captured input declaration failure")
end
PSE.outputs_(::BrokenInput) = (bad_seen=0f0,)
PSE.run!(::BrokenInput, status, environment, constants, context) = nothing

@testset "failed input metadata is frozen without hiding valid target applications" begin
    broken_input_calls[] = 0
    model = CompositeModel(Object(:leaf; scale=:Leaf); applications=(
        ModelSpec(BrokenInput(:application); name=:broken, on=One(id=:leaf)),))
    @test broken_input_calls[] == 1
    @test model.scenario_plan_cache.failure isa PSE.ScenarioPreparationFailure
    @test hasproperty(only(model.scenario_plan_cache.authored), :ports)
    failed_ports = only(model.scenario_plan_cache.authored).ports
    @test failed_ports.input_declaration_types === failed_ports.input_types
    @test failed_ports.input_element_types === failed_ports.input_types
    @test failed_ports.input_types isa PSE.ScenarioPreparationFailure
    @test failed_ports.input_types.phase === :input_ports
    failure = model.scenario_plan_cache.failure
    @test failure === only(model.scenario_plan_cache.program.input_records)
    @test failure.error === failed_ports.input_types.error
    @test failure.phase === :input_plans
    @test failure.application_id === :broken
    for _ in 1:2
        report = PSE.compile_model_report(model)
        @test [app.id for app in report.applications] == [:broken]
        @test any(diagnostic -> occursin("captured input declaration failure", diagnostic.message), report.diagnostics)
        @test broken_input_calls[] == 1
        @test_throws "captured input declaration failure" run!(model; steps=0)
        @test broken_input_calls[] == 1
    end
    view = try
        PSE.GraphEditor.model_graph_view(model)
    catch error
        @info "failed port graph inspection" error=sprint(showerror, error)
        nothing
    end
    @test !isnothing(view)
    if !isnothing(view)
        @test only(view.applications)["applicationId"] == "broken"
        @test !isempty(view.diagnostics)
    end
    @test broken_input_calls[] == 1
    @test isnothing(model_status(model, :leaf))
end

@testset "a repaired input schema retains future Scope resolution" begin
    broken_input_calls[] = 0
    model = CompositeModel(Object(:scene; scale=:Scene); applications=(
        ModelSpec(BrokenInput(:application); name=:broken,
            on=One(Scope(ObjectId(:future_root)); scale=:Leaf)),))
    @test broken_input_calls[] == 1
    failure = model.scenario_plan_cache.failure
    @test failure === only(model.scenario_plan_cache.program.input_records)
    @test failure isa PSE.ScenarioPreparationFailure
    @test failure.error === only(model.scenario_plan_cache.authored).ports.input_types.error
    @test failure.phase === :input_plans
    @test failure.application_id === :broken
    @test_throws "captured input declaration failure" run!(model; steps=0)
    ids = Set(object_ids(model))
    @test_throws "captured input declaration failure" register_object!(model,
        Object(:future_root; scale=:Plant))
    @test Set(object_ids(model)) == ids
    @test broken_input_calls[] == 1
    @test isnothing(model_status(model, :scene))

    # A hook that failed before returning its names/types cannot supply a fixed
    # namespace. Repairing authoring requires a new prepared model; the same
    # genuine future Scope remains resolvable once its declarations are known.
    repaired = CompositeModel(Object(:scene; scale=:Scene); applications=(
        ModelSpec(BrokenInput(:repaired); name=:broken,
            on=One(Scope(ObjectId(:future_root)); scale=:Leaf)),))
    @test broken_input_calls[] == 2
    @test_throws "No instance or object ID" run!(repaired; steps=0)
    @test broken_input_calls[] == 2
    register_object!(repaired, Object(:future_root; scale=:Plant))
    register_object!(repaired, Object(:future_leaf; scale=:Leaf, parent=:future_root))
    @test broken_input_calls[] == 2
    @test isnothing(model_status(repaired, :future_leaf))
    run!(repaired; steps=0)
    @test model_status(repaired, :future_leaf).bad_seen === 0f0
    @test isnothing(model_status(repaired, :future_root))
    reads = broken_input_calls[]
    preparation = repaired.scenario_plan_cache
    for _ in 1:2
        PSE._validate_authored_scenario(PSE._scenario_preparation(repaired))
    end
    @test repaired.scenario_plan_cache === preparation
    @test broken_input_calls[] == reads
end

struct Source{UNIT} <: AbstractAuthored_Port_SourceModel end
PSE.inputs_(::Source) = NamedTuple()
PSE.outputs_(::Source) = (value=0f0,)
PSE.variable_contracts_(::Source{UNIT}) where {UNIT} = (value=VariableContract(unit=UNIT),)
PSE.run!(::Source, status, environment, constants, context) = nothing
struct Ordered{C} <: AbstractAuthored_Port_OrderedModel
    contracts::C
end
PSE.inputs_(::Ordered) = (first=Required(Float32), second=Required(Float32))
PSE.outputs_(::Ordered) = (seen=0f0,)
function PSE.variable_contracts_(model::Ordered)
    model.contracts[] += 1
    return (first=VariableContract(unit=:first), second=VariableContract(unit=:wrong))
end
PSE.run!(::Ordered, status, environment, constants, context) = nothing

@testset "constructor retains future application types before targets exist" begin
    calls = Ref(0)
    model = CompositeModel(Object(:scene; scale=:Scene); applications=(
        ModelSpec(Ordered(calls); name=:future_reader, on=Many(scale=:FutureLeaf)),
    ))
    ports = only(model.scenario_plan_cache.authored).ports
    @test values(ports.input_types) === (Float32, Float32)
    @test fieldtypes(typeof(ports.input_types)) === (Type{Float32}, Type{Float32})
    @test values(ports.output_types) === (Float32,)
    @test fieldtypes(typeof(ports.output_types)) === (Type{Float32},)
    @test calls[] == 1
    @test isnothing(model_status(model, :scene))
    @test inventory_is_value_free(ports)
    for seed in (1f0, 1.0)
        future = Probe(:future, Ref(hook_zero), Ref(seed))
        future_model = CompositeModel(Object(:scene; scale=:Scene);
            applications=(spec(future),))
        future_ports = only(future_model.scenario_plan_cache.authored).ports
        T = typeof(seed)
        @test future_ports.input_types.buffer_future === Vector{T}
        @test fieldtypes(typeof(future_ports.input_types)) === (Type{Vector{T}},)
        @test values(future_ports.output_types) === (Float32, Vector{T})
        @test fieldtypes(typeof(future_ports.output_types)) === (Type{Float32}, Type{Vector{T}})
        @test future.counter[] == map(_ -> 1, hook_zero)
        @test inventory_is_value_free(future_ports)
    end
end

@testset "earlier live route scope still wins over a later pure contract error" begin
    calls = Ref(0)
    model = CompositeModel(Object(:leaf; scale=:Leaf); applications=(
        ModelSpec(Source{:first}(); name=:first_source, on=Many(scale=:FirstSource)),
        ModelSpec(Source{:second}(); name=:second_source, on=Many(scale=:SecondSource)),
        ModelSpec(Ordered(calls); name=:reader, on=One(id=:leaf), inputs=(
            first=One(Scope(ObjectId(:future)); application=:first_source, var=:value),
            second=One(application=:second_source, var=:value),
        )),
    ))
    @test calls[] == 1
    @test_throws "No instance or object ID" run!(model; steps=0)
    @test calls[] == 1
    register_object!(model, Object(:future; scale=:Plant))
    @test_throws "Incompatible variable contracts for input `second`" run!(model; steps=0)
    @test calls[] == 1
    @test isnothing(model_status(model, :leaf))
end
PSE.@process "authored_port_bad_environment" verbose=false
struct BrokenEnvironment{WHICH} <: AbstractAuthored_Port_Bad_EnvironmentModel end
const failed_environment_inputs = Ref(0)
const failed_environment_outputs = Ref(0)
PSE.inputs_(::BrokenEnvironment) = NamedTuple()
PSE.outputs_(::BrokenEnvironment) = (seen=0f0,)
PSE.run!(::BrokenEnvironment, status, environment, constants, context) = nothing
function PSE.environment_inputs_(::BrokenEnvironment{WHICH}) where {WHICH}
    WHICH === :inputs || return NamedTuple()
    failed_environment_inputs[] += 1
    error("captured environment input declaration failure")
end
function PSE.environment_outputs_(::BrokenEnvironment{WHICH}) where {WHICH}
    WHICH === :outputs || return NamedTuple()
    failed_environment_outputs[] += 1
    error("captured environment output declaration failure")
end

@testset "empty remapping defers failed environment metadata without replay" begin
    for which in (:inputs, :outputs)
        failed_environment_inputs[] = failed_environment_outputs[] = 0
        declaration = which === :inputs ? BrokenEnvironment{:inputs}() : BrokenEnvironment{:outputs}()
        counter = which === :inputs ? failed_environment_inputs : failed_environment_outputs
        message = which === :inputs ? "captured environment input declaration failure" :
            "captured environment output declaration failure"
        model = CompositeModel(Object(:leaf; scale=:Leaf); applications=(
            ModelSpec(declaration; name=:probe, on=One(id=:leaf),
                environment=Environment(sources=NamedTuple())),))
        @test counter[] == 1
        @test isnothing(model.scenario_plan_cache.failure)
        applications = PSE._compile_model_applications(model, PSE._model_timeline(model))
        @test counter[] == 1 # empty remap must not demand failed names early
        destinations = PSE._resolve_model_output_destination_plans(model, PSE._scenario_preparation(model), applications)
        @test_throws message PSE._resolve_model_input_plans(model, PSE._scenario_preparation(model), applications, destinations)
        @test counter[] == 1 # even empty contracts validate all declared port names
        @test_throws message PSE._compile_environment_application_plans(model, applications,
            PSE._applications_by_id(applications); prepare_runtime=false)
        @test counter[] == 1
        @test_throws message run!(model; steps=0)
        @test counter[] == 1
        report = PSE.compile_model_report(model)
        @test [app.id for app in report.applications] == [:probe]
        @test any(diagnostic -> occursin(message, diagnostic.message), report.diagnostics)
        @test counter[] == 1
    end
end

PSE.@process "authored_port_shape_before_names" verbose=false
struct BadShapeBeforeNames <: AbstractAuthored_Port_Shape_Before_NamesModel end
const shape_input_calls = Ref(0)
const shape_contract_calls = Ref(0)
function PSE.inputs_(::BadShapeBeforeNames)
    shape_input_calls[] += 1
    error("input failure must not beat malformed contracts")
end
PSE.outputs_(::BadShapeBeforeNames) = (seen=0f0,)
function PSE.variable_contracts_(::BadShapeBeforeNames)
    shape_contract_calls[] += 1
    return 42
end
PSE.run!(::BadShapeBeforeNames, status, environment, constants, context) = nothing
@testset "contract shape errors keep precedence over saved port failures" begin
    shape_input_calls[] = shape_contract_calls[] = 0
    model = CompositeModel(Object(:leaf; scale=:Leaf); applications=(
        ModelSpec(BadShapeBeforeNames(); name=:probe, on=One(id=:leaf)),))
    @test shape_input_calls[] == shape_contract_calls[] == 1
    failure = model.scenario_plan_cache.failure
    @test failure === only(model.scenario_plan_cache.program.input_records)
    @test failure isa PSE.ScenarioPreparationFailure
    @test failure.error === only(model.scenario_plan_cache.authored).ports.contracts.error
    @test failure.phase === :input_plans
    @test failure.application_id === :probe
    @test_throws "must return a NamedTuple" run!(model; steps=0)
    @test shape_input_calls[] == shape_contract_calls[] == 1
    @test isnothing(model_status(model, :leaf))
end

PSE.@process "authored_port_commit" verbose=false
PSE.@process "authored_port_capture" verbose=false
const EA = PSE.EnvironmentAPI
mutable struct CommitBackend{T} <: EA.AbstractEnvironmentBackend
    value::T
    writes::Vector{NamedTuple}
end
EA.base_step_seconds(::CommitBackend) = 3600.0
EA.get_nsteps(::CommitBackend) = 4
EA.environment_variables(::CommitBackend) = Set((:T,))
EA.bind_environment(::CommitBackend, object::PSE.Object, context, config) =
    (application=context.application, sink=isnothing(config) ? nothing : get(config, :sink, nothing))
EA.sample(backend::CommitBackend, handle, ::Symbol, time) = backend.value
function EA.commit_environment!(backend::CommitBackend, handle, state, time)
    handle.sink === :inventory_commit || error("missing inventory commit sink")
    backend.value = state.T
    push!(backend.writes, (application=handle.application, value=state.T, time=Float64(time)))
    return nothing
end
struct CommitProbe{T,Q,F} <: AbstractAuthored_Port_CommitModel
    zero_value::T
    queries::Q
    forbidden::F
end
PSE.inputs_(::CommitProbe) = NamedTuple()
PSE.outputs_(model::CommitProbe) = (seen=model.zero_value, calls=0)
PSE.environment_inputs_(model::CommitProbe) = (T=model.zero_value,)
function PSE.environment_outputs_(model::CommitProbe)
    model.queries[] += 1
    model.forbidden[] && error("environment output metadata was replayed")
    return (T=model.zero_value,)
end
function PSE.run!(::CommitProbe, status, environment, constants, context)
    status.calls += 1
    status.seen = environment.T + one(status.seen)
    commit_environment!(context, (T=status.seen,))
    return nothing
end
struct Capture{C} <: AbstractAuthored_Port_CaptureModel
    capture::C
end
PSE.inputs_(::Capture) = NamedTuple()
PSE.outputs_(::Capture) = (owners=0,)
function PSE.run!(model::Capture, status, environment, constants, context)
    model.capture[] = context
    status.owners += 1
    return nothing
end

@testset "commits use captured names with fresh state in scheduled and evaluated execution" begin
    for T in (Float32, Float64)
        queries, forbidden = Ref(0), Ref(false)
        backend = CommitBackend(zero(T), NamedTuple[])
        probe = ModelSpec(CommitProbe(zero(T), queries, forbidden); name=:probe,
            on=One(id=:leaf), environment=Environment(provider=:inventory_commit, sink=:inventory_commit))
        model = CompositeModel(Object(:leaf); applications=(probe,), environment=backend)
        @test queries[] == 1
        forbidden[] = true
        simulation = run!(model; steps=2, outputs=:all)
        @test queries[] == 1
        @test backend.value === T(2)
        @test [row.value for row in backend.writes] == T[1, 2]
        @test outputs(simulation)[(:probe, ObjectId(:leaf), :seen)] == [(1.0, T(1)), (2.0, T(2))]

        queries, forbidden = Ref(0), Ref(false)
        backend = CommitBackend(zero(T), NamedTuple[])
        capture = Ref{Any}()
        model = CompositeModel(Object(:owner), Object(:leaf; parent=:owner); applications=(
            ModelSpec(Capture(capture); name=:owner, on=One(id=:owner), calls=(
                child=One(SceneScope(); id=:leaf, application=:probe),)),
            ModelSpec(CommitProbe(zero(T), queries, forbidden); name=:probe,
                on=One(id=:leaf), environment=Environment(provider=:inventory_commit, sink=:inventory_commit)),
        ), environment=backend)
        @test queries[] == 1
        forbidden[] = true
        simulation = run!(model; outputs=:all)
        target = only(call_targets(capture[], :child))
        run_call!(target; publish=false)
        @test target.status.calls == 1
        @test isempty(backend.writes)
        @test backend.value === zero(T)
        evaluation = evaluate_call!(target; sampled_environment=(T=T(4),))
        @test target.status.calls == 2
        @test target.status.seen === T(5)
        @test isempty(backend.writes)
        @test identity(accept_call!(evaluation) === evaluation)
        @test target.status.calls == 2 # acceptance never reruns its kernel
        @test backend.value === T(5)
        @test [row.value for row in backend.writes] == T[5]
        run_call!(target; publish=true)
        @test target.status.calls == 3
        @test backend.value === T(6)
        @test [row.value for row in backend.writes] == T[5, 6]
        run_call!(target; publish=false)
        @test target.status.calls == 4
        @test target.status.seen === T(7)
        @test backend.value === T(6)
        @test length(backend.writes) == 2
        @test queries[] == 1
        @test outputs(simulation)[(:probe, ObjectId(:leaf), :seen)] == [(1.0, T(6))]
    end
end

PSE.@process "authored_port_native_metadata" verbose=false
struct NativeMetadataProbe{HAS_OUTPUT} <: AbstractAuthored_Port_Native_MetadataModel end
const native_metadata_queries = Ref(0)
const native_metadata_forbidden = Ref(false)
PSE.inputs_(::NativeMetadataProbe) = NamedTuple()
PSE.outputs_(::NativeMetadataProbe) = (seen=0f0,)
PSE.environment_inputs_(::NativeMetadataProbe) = (T=0f0,)
function PSE.environment_outputs_(::NativeMetadataProbe{HAS_OUTPUT}) where {HAS_OUTPUT}
    native_metadata_queries[] += 1
    native_metadata_forbidden[] && error("native metadata was replayed")
    return HAS_OUTPUT ? (T=0f0,) : NamedTuple()
end
function PSE.run!(::NativeMetadataProbe{HAS_OUTPUT}, status, environment, constants, context) where {HAS_OUTPUT}
    status.seen = environment.T + 1f0
    HAS_OUTPUT && commit_environment!(context, (T=status.seen,))
    return nothing
end
@testset "fixed preparation uses authored environment names and owns its commits" begin
    for has_output in (false, true)
        native_metadata_queries[] = 0
        native_metadata_forbidden[] = false
        process_model = has_output ? NativeMetadataProbe{true}() : NativeMetadataProbe{false}()
        backend = CommitBackend(0f0, NamedTuple[])
        model = CompositeModel(Object(:leaf); applications=(
            ModelSpec(process_model; name=:probe, on=One(id=:leaf),
                environment=Environment(provider=:inventory_commit, sink=:inventory_commit)),),
            environment=backend)
        @test native_metadata_queries[] == 1
        native_metadata_forbidden[] = true
        program = PSE.Compilation.prepare(model)
        continue!(program; steps=2)
        @test final_state(program).seen === (has_output ? 2f0 : 1f0)
        @test [row.value for row in runtime_model(program).environment.writes] ==
              (has_output ? Float32[1, 2] : Float32[])
        @test isempty(backend.writes)
        @test backend.value === 0f0
        @test native_metadata_queries[] == 1
        @test isnothing(model_status(model, :leaf))
    end
end

module CapturedPreparationErrorIdentityChecks
using PlantSimEngine, Test
const PSE = PlantSimEngine

mutable struct TaggedHookError <: Exception
    marker::Symbol
end
Base.showerror(io::IO, error::TaggedHookError) = print(io, "saved hook error: ", error.marker)

@testset "saved declaration errors keep identity and original traces" begin
    for error in (ErrorException("saved declaration"),
        MethodError(identity, (1, 2)), TaggedHookError(:original))
        calls = Ref(0)
        failure = PSE._capture_authored_metadata(:input_ports, :identity) do
            calls[] += 1
            throw(error)
        end
        original_backtrace = failure.backtrace
        original_frames = copy(original_backtrace)
        message = sprint(showerror, error)
        @test calls[] == 1
        @test !isempty(original_backtrace)
        for reader in (PSE._authored_port_names, PSE._authored_metadata_value), _ in 1:2
            caught = try
                reader(failure)
                nothing
            catch exception
                exception
            end
            @test caught === error
            @test sprint(showerror, caught) == message
            @test failure.error === error
            @test failure.backtrace === original_backtrace
            @test failure.backtrace == original_frames
            @test (failure.phase, failure.application_id) == (:input_ports, :identity)
            @test calls[] == 1
        end
        copied = deepcopy(failure)
        @test copied.error === error
        @test copied.backtrace !== original_backtrace
        @test copied.backtrace == original_frames
        @test calls[] == 1
    end
end
end

PSE.@process "captured_required_names" verbose=false
struct InstanceRequiredNames{D,C} <: AbstractCaptured_Required_NamesModel
    names::NTuple{3,Symbol}
    declarations::D
    calls::C
end
function PSE.inputs_(model::InstanceRequiredNames)
    model.calls[] += 1
    return NamedTuple{model.names}(model.declarations)
end
PSE.outputs_(::InstanceRequiredNames) = NamedTuple()
PSE.run!(::InstanceRequiredNames, status, environment, constants, context) = nothing

function required_name_model(; reverse=false)
    names = reverse ? (:a, :buffer, :z) : (:z, :buffer, :a)
    declarations = reverse ? (Required(Integer), Default(1f0), Required(Float32)) :
        (Required(Float32), Default(1f0), Required(Integer))
    return InstanceRequiredNames(names, declarations, Ref(0))
end

@testset "Required validation uses captured instance names in declaration order" begin
    process_model = required_name_model()
    cell = Ref(3f0)
    model = CompositeModel(Object(:first; status=Status((z=cell, a=Ref(4),)));
        applications=(ModelSpec(process_model; name=:dynamic, on=Many()),))
    applications = PSE._compile_model_applications(model, PSE._model_timeline(model))
    table = PSE._applications_by_id(applications)
    application = only(applications)
    before = process_model.calls[]
    @test PSE._required_input_names(PSE._application_ports(application)) === (:z, :a)
    @test PSE._validate_model_required_inputs!(model, applications, table,
        PSE.CompiledModelInputBinding[]) === nothing
    @test process_model.calls[] == before
    @test PSE.refvalue(model_status(model, :first), :z) === cell
    required = PSE._initialization_required_input_schema(application)
    @test Set(keys(required)) == Set((:z, :a))
    @test required[:z] isa Required{Float32}
    @test required[:a] isa Required{Integer}
    @test process_model.calls[] == before
    # Real-value inspection remains fresh; only Required membership is captured.
    @test keys(PSE._model_input_schema(application)) === (:z, :buffer, :a)
    @test process_model.calls[] == before + 1

    # The supplied object provides the physical cell type for Required(Integer).
    missing_model = CompositeModel(Object(:first), Object(:second),
        Object(:supplied; status=Status(z=1f0, a=1));
        applications=(ModelSpec(process_model; name=:dynamic, on=Many()),))
    missing_apps = PSE._compile_model_applications(missing_model, PSE._model_timeline(missing_model))
    before = process_model.calls[]
    error = try
        PSE._validate_model_required_inputs!(missing_model, missing_apps,
            PSE._applications_by_id(missing_apps), PSE.CompiledModelInputBinding[])
        nothing
    catch exception
        exception
    end
    @test error isa ErrorException
    fields = [(match.captures[1], match.captures[2]) for match in
        eachmatch(r"on object `([^`]+)` requires `([^`]+)`", sprint(showerror, error))]
    @test fields == [("first", "z"), ("first", "a"), ("second", "z"), ("second", "a")]
    @test process_model.calls[] == before
end

@testset "object overrides preserve canonical Required order without replay" begin
    base, replacement = required_name_model(), required_name_model(; reverse=true)
    template = CompositeModelTemplate((ModelSpec(base; name=:dynamic, on=Many(scale=:Leaf)),))
    instance = ObjectInstance(:stand, template; root=Object(:plant; scale=:Plant),
        objects=(Object(:base_leaf; scale=:Leaf, parent=:plant, status=Status(z=1f0, a=1)),
            Object(:leaf; scale=:Leaf, parent=:plant)),
        object_overrides=(Override(object=:leaf, application=:dynamic, model=replacement),))
    model = CompositeModel(instance)
    applications = PSE._compile_model_applications(model, PSE._model_timeline(model))
    before = (base.calls[], replacement.calls[])
    error = try
        PSE._validate_model_required_inputs!(model, applications,
            PSE._applications_by_id(applications), PSE.CompiledModelInputBinding[])
        nothing
    catch exception
        exception
    end
    @test error isa ErrorException
    fields = [match.captures[1] for match in eachmatch(r"requires `([^`]+)`", sprint(showerror, error))]
    @test fields == ["z", "a"]
    @test (base.calls[], replacement.calls[]) == before
    application = only(applications)
    PSE._with_application_variant(application, ObjectId(:leaf)) do effective, ports
        @test effective === replacement
        @test ports.input_names === (:a, :buffer, :z)
        @test getproperty(ports.input_declaration_types, :a) === Required{Integer}
        @test getproperty(ports.input_declaration_types, :z) === Required{Float32}
    end
end

@testset "Required names are inferred for wide prepared contracts" begin
    names = ntuple(i -> Symbol(:field_, i), 32)
    declarations = ntuple(i -> isodd(i) ? Required(Integer) : Default(1.0), length(names))
    types = PSE._authored_port_types(typeof, NamedTuple{names}(declarations))
    ports = (input_names=names, input_declaration_types=types)
    @test (@inferred PSE._required_input_names(ports)) === names[1:2:end]
end

end
