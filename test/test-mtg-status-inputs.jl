module MTGStatusInputChecks

using PlantSimEngine, Test
import MultiScaleTreeGraph as MTG
const PSE = PlantSimEngine

struct InitialStatus{T}
    original::Base.RefValue{T}
end
InitialStatus(value) = InitialStatus(Ref(value))

function (init::InitialStatus)(node)
    if MTG.symbol(node) === :Blade
        MTG.symbol(MTG.parent(node)) === :Numeric && return Status(mass=1.5)
        return Status((mass=init.original,))
    end
    return nothing
end

@process "birth_status_reader" verbose=false
struct NumericReader{T} <: AbstractBirth_Status_ReaderModel end
NumericReader() = NumericReader{Real}()
PSE.inputs_(::NumericReader{T}) where {T} = (values=Required(Vector{T}),)
PSE.outputs_(::NumericReader) = (total=0.0,)
function PSE.run!(::NumericReader, status, environment, constants, context)
    status.total = sum(bound_input(context, :values); init=0.0)
end

root() = MTG.Node(1, MTG.NodeMTG(:/, :Scene, 1, 0), NamedTuple())
child(id, parent, scale) = MTG.Node(id, parent, MTG.NodeMTG(:+, scale, 1, 1), NamedTuple())
reader(m, name, target, scope) = ModelSpec(m; name, on=target,
    inputs=(values=Many(within=scope, scale=:Blade, var=:mass, from_status=true),))
plant_leaf(model, parent, cell) = add_organ!(parent, model, :+, :Blade, 1;
    initial_status=Status((mass=cell,)))

@testset "A status field follows its selected reader or its original RAW family" begin
    tree = root()
    numeric = child(2, tree, :Numeric)
    mixed = child(3, tree, :Mixed)
    child(4, tree, :Blade)
    child(5, numeric, :Blade)
    init = InitialStatus("outside")
    model = CompositeModel(tree; status=init, applications=(
        reader(NumericReader(), :numeric, One(id=2), Subtree()),
        reader(NumericReader{Union{Float32,Float64}}(), :mixed, One(id=3), Subtree()),
    ))
    sim = run!(model; steps=1, outputs=:all)
    @test PSE.refvalue(model_status(model, 4), :mass) === init.original
    @test model_status(model, 2).total === 1.5
    previous_outputs = Dict(k => copy(v) for (k, v) in outputs(sim))
    previous_ids = object_ids(model)
    @test_throws ArgumentError plant_leaf(model, numeric, Ref("invalid"))
    @test object_ids(model) == previous_ids
    @test MTG.node_id.(MTG.children(numeric)) == [5] && isnothing(MTG.get_node(tree, 6))
    @test outputs(sim) == previous_outputs && current_step(sim) == 1

    mass = Ref(2.5)
    leaf = plant_leaf(model, numeric, mass)
    @test MTG.node_id(source_node(model, leaf)) == 6
    @test PSE.refvalue(leaf, :mass) === mass
    label = Ref(1.0f0)
    @test PSE.refvalue(plant_leaf(model, mixed, label), :mass) === label
    soft_mass = Ref(4.0)
    @test PSE.refvalue(plant_leaf(model, mixed, soft_mass), :mass) === soft_mass
    step!(sim)
    @test model_status(model, 2).total === 4.0
    @test model_status(model, 3).total === 5.0
    @test PSE.refvalue(model_status(model, 4), :mass) === init.original
end

@testset "A future reader checks independently owned data when it binds" begin
    for (value, valid) in (("outside", false), (3.5, true))
        tree = root()
        child(2, tree, :Blade)
        init = InitialStatus(value)
        model = CompositeModel(tree; status=init, applications=(
            reader(NumericReader(), :reader, Many(scale=:Numeric), SceneScope()),))
        sim = run!(model; steps=0, outputs=:all)
        @test PSE.refvalue(model_status(model, 2), :mass) === init.original
        add_organ!(tree, model, :+, :Numeric, 1)
        if valid
            step!(sim)
            @test model_status(model, 3).total === value
        else
            before = Dict(k => copy(v) for (k, v) in outputs(sim))
            @test_throws ArgumentError continue!(sim; steps=0)
            @test current_step(sim) == 0 && outputs(sim) == before
        end
        @test PSE.refvalue(model_status(model, 2), :mass) === init.original
    end
end

@testset "Prospective status cells follow the configured storage type" begin
    tree = root()
    model = CompositeModel(tree; type_promotion=Dict(Float64 => Float32), applications=(
        reader(NumericReader{Float64}(), :reader, One(id=1), SceneScope()),))
    leaf = add_organ!(tree, model, :+, :Blade, 1; initial_status=(mass=2.5,))
    @test leaf.mass === 2.5f0
    @test PSE.refvalue(leaf, :mass) === PSE.refvalue(model_status(model, 2), :mass)
    run!(model; steps=1)
    @test model_status(model, 1).total == 2.5
end

@testset "A RAW field on an existing scale does not authorize another scale" begin
    init = InitialStatus("outside")
    tree = root()
    child(2, tree, :Blade)
    model = CompositeModel(tree; status=init)
    sim = run!(model; steps=0, outputs=:all)
    @test PSE.refvalue(model_status(model, 2), :mass) === init.original
    new_cell = Ref("another blade")
    @test PSE.refvalue(plant_leaf(model, tree, new_cell), :mass) === new_cell
    ids = object_ids(model)
    before = Dict(k => copy(v) for (k, v) in outputs(sim))
    @test_throws ArgumentError add_organ!(tree, model, :+, :Flower, 1;
        initial_status=(mass="novel scale",))
    @test object_ids(model) == ids && isnothing(MTG.get_node(tree, 4))
    @test current_step(sim) == 0 && outputs(sim) == before
end

struct ScalarReader{T} <: AbstractBirth_Status_ReaderModel end
ScalarReader() = ScalarReader{Real}()
PSE.inputs_(::ScalarReader{T}) where {T} = (value=Required(T),)
PSE.outputs_(::ScalarReader) = (total=0.0,)
PSE.run!(::ScalarReader, status, environment, constants, context) = (status.total = status.value)

@testset "One and OptionalOne keep the declared scalar input type" begin
    for selector in (One, OptionalOne)
        function build(value)
            tree = root()
            child(2, tree, :Blade)
            init = InitialStatus(value)
            model = CompositeModel(tree; status=init, applications=(ModelSpec(ScalarReader();
                name=:reader, on=One(id=1), inputs=(value=selector(
                    within=SceneScope(), id=2, var=:mass, from_status=true),)),))
            return model, init
        end
        model, init = build(3.0)
        run!(model; steps=1)
        @test model_status(model, 1).total === 3.0
        @test PSE.refvalue(model_status(model, 1), :value) === init.original
        @test_throws ArgumentError run!(first(build("invalid")); steps=0)
    end
end

@testset "A future reader can own a compatible cell before its first target exists" begin
    for (reader, input, selector) in ((ScalarReader{Float64}(), :value, One),
        (NumericReader{Float64}(), :values, Many))
        root = MTG.Node(1, MTG.NodeMTG(:/, :Scene, 1, 0), NamedTuple())
        source = selector(within=SceneScope(), scale=:Blade, var=:x, from_status=true)
        spec = ModelSpec(reader; name=:reader, on=Many(scale=:Collector), inputs=(; input => source))
        model = CompositeModel(root; applications=(spec,))
        sim = run!(model; steps=0, outputs=:all)
        real = Ref(2.0)
        leaf = add_organ!(root, model, :+, :Blade, 1; initial_status=Status((x=real,)))
        @test PSE.refvalue(leaf, :x) === real
        add_organ!(root, model, :+, :Collector, 1)
        step!(sim)
        @test model_status(model, 3).total === 2.0
        @test PSE.refvalue(model_status(model, 2), :x) === real
    end
end

@testset "One gathers prospective types on an empty scale and binds exactly one" begin
    function build()
        tree = root()
        spec = ModelSpec(ScalarReader{Union{Float32,Float64}}(); name=:reader, on=One(id=1),
            inputs=(value=One(within=SceneScope(), scale=:Blade, var=:mass, from_status=true),))
        return tree, CompositeModel(tree; applications=(spec,))
    end
    _, empty = build()
    @test_throws "Expected exactly one" run!(empty; steps=0)
    for value in (1.0f0, 2.0)
        tree, model = build()
        cell = Ref(value)
        leaf = plant_leaf(model, tree, cell)
        run!(model; steps=1)
        @test PSE.refvalue(leaf, :mass) === cell
        @test PSE.refvalue(model_status(model, 1), :value) === cell
        @test model_status(model, 1).total == value
    end
    tree, multiple = build()
    plant_leaf(multiple, tree, Ref(1.0))
    plant_leaf(multiple, tree, Ref(2.0f0))
    @test_throws "Expected exactly one" run!(multiple; steps=0)
end

@testset "An abstract reader alone cannot supply a storage class" begin
    for bound in (Real, Any)
        spec = reader(NumericReader{bound}(), :reader, One(id=1), SceneScope())
        @test_throws "no concrete configured source type" run!(
            CompositeModel(root(); applications=(spec,)); steps=0)
    end
end

@testset "Finite element types reach an initially empty Many in both preparations" begin
    for prepared in (false, true)
        tree = root()
        spec = reader(NumericReader{Union{Float32,Float64}}(), :reader, One(id=1), SceneScope())
        model = CompositeModel(tree; applications=(spec,))
        sim = prepared ? Compilation.prepare(model; growth=true, outputs=:all) :
            run!(model; steps=0, outputs=:all)
        model = sim.model
        tree = source_node(model, 1)
        first_cell = Ref(1.5f0)
        second_cell = Ref(2.5)
        @test PSE.refvalue(plant_leaf(model, tree, first_cell), :mass) === first_cell
        @test PSE.refvalue(plant_leaf(model, tree, second_cell), :mass) === second_cell
        ids = object_ids(model)
        @test_throws ArgumentError plant_leaf(model, tree, Ref{Real}(3.0))
        @test object_ids(model) == ids && isnothing(MTG.get_node(tree, 4))
        step!(sim)
        @test model_status(model, 1).total === 4.0
    end
end

end
