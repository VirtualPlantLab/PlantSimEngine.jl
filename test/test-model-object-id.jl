struct CustomDisplayedObjectKey end
Base.show(io::IO, ::Tuple{CustomDisplayedObjectKey,Symbol}) = print(io, "custom-tuple-key")

@testset "ObjectId display" begin
    @test repr(ObjectId(42)) == "ObjectId(42)"
    @test repr(ObjectId(:leaf)) == "ObjectId(:leaf)"
    @test repr(ObjectId("leaf")) == "ObjectId(:leaf)"
    @test repr(ObjectId(1.0f0)) == "ObjectId(1.0f0)"
    for key in ((), (:root,), (1, :Leaf, 2), (:plant, :Leaf, 2), (:a, :+, -1),
        (CustomDisplayedObjectKey(), :leaf), (UInt8(2), :leaf)), compact in (false, true)
        context = IOContext(IOBuffer(), :compact => compact, :typeinfo => typeof(key))
        @test sprint(show, ObjectId(key); context) == "ObjectId(" * sprint(show, key; context) * ")"
    end
end

@testset "Bulk registration preserves predeclared children" begin
    parent = Object(:parent; children=[:trunk, :bud])
    trunk = Object(:trunk; parent=:parent)
    leaf = Object(:leaf; parent=:trunk)
    model = CompositeModel(leaf, trunk, parent)
    @test parent.children == ObjectId.([:trunk, :bud])
    @test trunk.children == [ObjectId(:leaf)]
    register_object!(model, Object(:bud; parent=:parent))
    @test parent.children == ObjectId.([:trunk, :bud])

    fresh = Object(:root)
    branch = Object(:trunk; parent=:root)
    CompositeModel(Object(:leaf; parent=:trunk), fresh, branch)
    @test fresh.children == [ObjectId(:trunk)]
    @test branch.children == [ObjectId(:leaf)]
    @test_throws ErrorException CompositeModel(Object(:root), Object(:root))
end

PlantSimEngine.@process "object_identity_probe" verbose = false

struct ObjectIdentityProbeModel{N,I} <: AbstractObject_Identity_ProbeModel
    source::N
    expected::I
end

PlantSimEngine.inputs_(::ObjectIdentityProbeModel) = NamedTuple()
PlantSimEngine.outputs_(::ObjectIdentityProbeModel) = (
    matches=false,
    current_object_matches=false,
    current_status_matches=false,
    current_node_matches=false,
)

function PlantSimEngine.run!(
    model::ObjectIdentityProbeModel,
    status,
    environment,
    constants,
    context,
)
    status.matches = object_id(context, model.source) == model.expected
    current_object = model_object(context)
    status.current_object_matches =
        object_id(context) == current_object.id &&
        current_object === model_object(runtime_model(context), object_id(context))
    status.current_status_matches =
        model_status(context) === current_object.status
    status.current_node_matches =
        source_node(context) ===
        source_node(runtime_model(context), object_id(context))
    return nothing
end

function _registered_object_id_allocations(model, id)
    object_id(model, id)
    return @allocated object_id(model, id)
end

_object_identity_nothing(node) = nothing

function _object_identity_reference_objects_from_mtg(root)
    objects = Object[]
    MultiScaleTreeGraph.traverse!(root) do node
        node_parent = MultiScaleTreeGraph.parent(node)
        parent_id = node === root || isnothing(node_parent) ?
                    nothing : MultiScaleTreeGraph.node_id(node_parent)
        push!(
            objects,
            Object(
                MultiScaleTreeGraph.node_id(node);
                scale=MultiScaleTreeGraph.symbol(node),
                kind=nothing,
                species=nothing,
                name=nothing,
                parent=parent_id,
                geometry=nothing,
                status=nothing,
            ),
        )
    end
    return objects
end

function _object_identity_standalone_objects_from_mtg(root)
    return objects_from_mtg(
        root;
        kind=_object_identity_nothing,
        species=_object_identity_nothing,
        name=_object_identity_nothing,
        geometry=_object_identity_nothing,
        status=_object_identity_nothing,
    )
end

function _object_identity_projection_allocations(f, root)
    f(root)
    return minimum(@allocated(f(root)) for _ in 1:3)
end

@testset "standalone MTG projection stays lightweight" begin
    root = Node(MultiScaleTreeGraph.NodeMTG("/", :Scene, 1, 0))
    for index in 1:128
        Node(root, MultiScaleTreeGraph.NodeMTG("+", :Leaf, index, 1))
    end

    reference_allocations = _object_identity_projection_allocations(
        _object_identity_reference_objects_from_mtg,
        root,
    )
    standalone_allocations = _object_identity_projection_allocations(
        _object_identity_standalone_objects_from_mtg,
        root,
    )
    @test standalone_allocations <= reference_allocations + 4_096
end

@testset "registered object identity resolution" begin
    root = Node(MultiScaleTreeGraph.NodeMTG("/", :Scene, 1, 0))
    plant = Node(root, MultiScaleTreeGraph.NodeMTG("+", :Plant, 1, 1))
    leaf = Node(plant, MultiScaleTreeGraph.NodeMTG("+", :Leaf, 1, 2))
    mtg_id = node -> (MultiScaleTreeGraph.symbol(node), MultiScaleTreeGraph.node_id(node))
    leaf_id = ObjectId((:Leaf, MultiScaleTreeGraph.node_id(leaf)))
    adapted = objects_from_mtg(root; id=mtg_id)
    @test only(object for object in adapted if object.id == leaf_id).scale == :Leaf

    model = CompositeModel(
        root;
        id=mtg_id,
        applications=(
            ModelSpec(
                ObjectIdentityProbeModel(leaf, leaf_id);
                name=:object_identity_probe,
                on=One(scale=:Scene),
            ),
        ),
    )

    registered_leaf = model_object(model, leaf_id)
    @test object_id(model, leaf_id) == leaf_id
    @test _registered_object_id_allocations(model, leaf_id) == 0
    @test object_id(model, leaf_id.value) == leaf_id
    @test object_id(model, registered_leaf) == leaf_id
    @test object_id(model, leaf) == leaf_id
    @test _registered_object_id_allocations(model, leaf) == 0
    @test model_object(model, leaf) === registered_leaf
    @test source_node(model, leaf_id) === leaf

    copied_root = deepcopy(root)
    copied_leaf = MultiScaleTreeGraph.get_node(
        copied_root,
        MultiScaleTreeGraph.node_id(leaf),
    )
    copied_plant = MultiScaleTreeGraph.get_node(
        copied_root,
        MultiScaleTreeGraph.node_id(plant),
    )
    @test mtg_id(copied_leaf) == mtg_id(leaf)
    @test_throws ArgumentError object_id(model, copied_leaf)
    @test_throws ArgumentError object_id(
        model,
        Object(leaf_id.value; scale=:Leaf),
    )
    @test_throws ErrorException object_id(model, (:Leaf, 999))

    copied_child_count = length(MultiScaleTreeGraph.children(copied_plant))
    registered_before = object_ids(model)
    @test_throws ArgumentError add_organ!(
        copied_plant,
        model,
        :+,
        :Leaf,
        2;
        index=2,
    )
    @test length(MultiScaleTreeGraph.children(copied_plant)) == copied_child_count
    @test object_ids(model) == registered_before

    new_leaf_status = add_organ!(
        plant,
        model,
        :+,
        :Leaf,
        2;
        index=2,
    )
    new_leaf_id = ObjectId((:Leaf, 4))
    @test MultiScaleTreeGraph.node_id(source_node(model, new_leaf_status)) == 4
    @test object_id(model, new_leaf_status) == new_leaf_id
    @test object_id(model, source_node(model, new_leaf_status)) == new_leaf_id
    @test model_status(model, new_leaf_id) === new_leaf_status
    @test source_node(model, new_leaf_status) === source_node(model, new_leaf_status)

    simulation = run!(model; steps=1, outputs=:none)
    probe_status = model_object(model, (:Scene, 1)).status
    @test probe_status.matches
    @test probe_status.current_object_matches
    @test probe_status.current_status_matches
    @test probe_status.current_node_matches
    @test object_id(simulation, leaf) == leaf_id

    remove_object!(model, new_leaf_id)
    @test_throws ArgumentError object_id(model, new_leaf_status)
    remove_object!(model, leaf_id)
    @test_throws ErrorException object_id(model, leaf_id)
    @test_throws ArgumentError object_id(model, leaf)
end

@testset "A copied plant grows independently of its source scene" begin
    scene = Node(MultiScaleTreeGraph.NodeMTG(:/, :Scene, 1, 0))
    plant = Node(scene, MultiScaleTreeGraph.NodeMTG(:/, :Plant, 1, 1))
    leaf = Node(plant, MultiScaleTreeGraph.NodeMTG(:+, :Leaf, 1, 2))
    Node(scene, MultiScaleTreeGraph.NodeMTG(:/, :Plant, 2, 1))

    branch = deepcopy(plant)
    copied_leaf = only(MultiScaleTreeGraph.children(branch))
    model = CompositeModel(branch)
    @test length(model_objects(model)) == 2
    @test isnothing(model_object(model, branch).parent)
    @test source_node(model, MultiScaleTreeGraph.node_id(leaf)) === copied_leaf
    @test_throws ArgumentError object_id(model, leaf)

    # The copied store can reserve different IDs depending on the MTG version.
    next_id = MultiScaleTreeGraph.new_id(branch)
    newborn = add_organ!(branch, model, :+, :Leaf, 2; index=2)
    @test object_id(model, newborn) == ObjectId(next_id)
    @test MultiScaleTreeGraph.parent(source_node(model, newborn)) === branch
    @test only(MultiScaleTreeGraph.children(plant)) === leaf
end

@testset "MTG adapter reserves ids from detached shared-store components" begin
    root = Node(MultiScaleTreeGraph.NodeMTG("/", :Scene, 1, 0))
    plant = Node(root, MultiScaleTreeGraph.NodeMTG("+", :Plant, 1, 1))
    detached = Node(plant, MultiScaleTreeGraph.NodeMTG("+", :Leaf, 1, 2))
    MultiScaleTreeGraph.reparent!(detached, nothing)

    @test MultiScaleTreeGraph.max_id(root) == 2
    @test MultiScaleTreeGraph.new_id(root) == 4

    model = CompositeModel(root)
    @test_throws ArgumentError object_id(model, detached)

    added = add_organ!(
        plant,
        model,
        :+,
        :Leaf,
        2;
        index=1,
    )

    @test MultiScaleTreeGraph.node_id(source_node(model, added)) == 4
    @test MultiScaleTreeGraph.parent(source_node(model, added)) === plant
    @test source_node(model, ObjectId(4)) === source_node(model, added)
    @test MultiScaleTreeGraph.new_id(root) == 5
    @test MultiScaleTreeGraph.node_id(detached) == 3
end

@testset "mixed identity types remain distinct in ordered input views" begin
    entries = (
        1 => 1.0,
        Symbol("1") => 101.0,
        Int32(1) => 201.0,
        2 => 2.0,
        10 => 10.0,
        Symbol("15") => 115.0,
    )
    model = CompositeModel((
        Object(id; scale=:Leaf, status=Status(signal=value))
        for (id, value) in entries
    )...)
    ids = resolve_object_ids(model, Many(scale=:Leaf))
    @test length(ids) == length(entries)
    @test length(unique(ids)) == length(entries)
    values = BoundMany(ids, [model_status(model, id).signal for id in ids])
    for (id, value) in entries
        @test values[ObjectId(id)] == value
    end
    values[ObjectId(Symbol("1"))] = -1.0
    @test values[ObjectId(1)] == 1.0
    @test values[ObjectId(Int32(1))] == 201.0
    @test values[ObjectId(Symbol("1"))] == -1.0
end

@testset "MTG identities remain stable after source mutation" begin
    root = Node(MultiScaleTreeGraph.NodeMTG("/", :Scene, 1, 0))
    plant = Node(root, MultiScaleTreeGraph.NodeMTG("+", :Plant, 1, 1))
    leaf_a = Node(plant, MultiScaleTreeGraph.NodeMTG("+", :Leaf, 1, 2))
    leaf_b = Node(plant, MultiScaleTreeGraph.NodeMTG("+", :Leaf, 2, 2))
    runtime_ids = IdDict{Any,Symbol}(
        root => :scene,
        plant => :plant,
        leaf_a => :leaf_a,
        leaf_b => :leaf_b,
    )
    mutable_id = node -> (runtime_ids[node], MultiScaleTreeGraph.node_id(node))
    model = CompositeModel(root; id=mutable_id)
    leaf_a_id = ObjectId((:leaf_a, 3))
    leaf_b_id = ObjectId((:leaf_b, 4))

    @test object_id(model, leaf_a) == leaf_a_id
    @test object_id(model, leaf_b) == leaf_b_id
    runtime_ids[leaf_a] = :leaf_b
    setfield!(leaf_a, :id, 4)
    @test mutable_id(leaf_a) == leaf_b_id.value
    @test object_id(model, leaf_a) == leaf_a_id
    @test object_id(model, leaf_b) == leaf_b_id
    setfield!(leaf_b, :id, 999)
    @test MultiScaleTreeGraph.node_id(leaf_b) == 999
    @test object_id(model, leaf_a) == leaf_a_id
    @test object_id(model, leaf_b) == leaf_b_id
    @test _registered_object_id_allocations(model, leaf_a) == 0
    @test _registered_object_id_allocations(model, leaf_b) == 0

    duplicate_root = Node(MultiScaleTreeGraph.NodeMTG("/", :Scene, 1, 0))
    Node(duplicate_root, MultiScaleTreeGraph.NodeMTG("+", :Plant, 1, 1))
    @test_throws ErrorException CompositeModel(duplicate_root; id=_ -> :duplicate)
end

@testset "removed MTG identities can be reused by new nodes" begin
    root = Node(
        MultiScaleTreeGraph.NodeMTG("/", :Scene, 1, 0),
        (runtime_id=:scene,),
    )
    plant = Node(
        root,
        MultiScaleTreeGraph.NodeMTG("+", :Plant, 1, 1),
        (runtime_id=:plant,),
    )
    old_leaf = Node(
        plant,
        MultiScaleTreeGraph.NodeMTG("+", :Leaf, 1, 2),
        (runtime_id=:reusable_leaf,),
    )
    model = CompositeModel(root; id=node -> node[:runtime_id])
    reusable_id = ObjectId(:reusable_leaf)
    old_raw_id = MultiScaleTreeGraph.node_id(old_leaf)

    remove_object!(model, reusable_id)
    @test_throws ArgumentError object_id(model, old_leaf)

    new_leaf_status = add_organ!(
        plant,
        model,
        :+,
        :Leaf,
        2;
        index=2,
        id=10,
        attributes=(runtime_id=:reusable_leaf,),
    )
    @test source_node(model, new_leaf_status) !== old_leaf
    @test MultiScaleTreeGraph.node_id(source_node(model, new_leaf_status)) != old_raw_id
    @test object_id(model, source_node(model, new_leaf_status)) == reusable_id
    @test_throws ArgumentError object_id(model, old_leaf)
end

@testset "empty application plan survives structural refresh" begin
    root = Node(MultiScaleTreeGraph.NodeMTG("/", :Scene, 1, 0))
    plant = Node(root, MultiScaleTreeGraph.NodeMTG("+", :Plant, 1, 1))
    Node(plant, MultiScaleTreeGraph.NodeMTG("+", :Leaf, 1, 2))
    model = CompositeModel(
        root;
        status=node -> Status(signal=0.0),
    )
    simulation = run!(model; steps=1, outputs=:none)
    initial_step = current_step(simulation)

    added = add_organ!(
        plant,
        model,
        :+,
        :Leaf,
        2;
        index=2,
        initial_status=(signal=1.0,),
    )
    @test Advanced.bindings_dirty(model)
    @test continue!(simulation) === simulation
    @test current_step(simulation) == initial_step + 1
    @test !Advanced.bindings_dirty(model)
    @test object_id(model, added) == ObjectId(4)
end

@testset "registered Status identity resolution" begin
    supplied_status = Status(signal=1.0)
    signal_reference = PlantSimEngine.refvalue(supplied_status, :signal)
    object = Object(:leaf; scale=:Leaf, status=supplied_status)
    model = CompositeModel(object)
    status = model_status(model, object)

    @test status !== supplied_status
    @test PlantSimEngine.refvalue(status, :signal) === signal_reference
    @test_throws ArgumentError object_id(model, supplied_status)
    @test object_id(model, status) == ObjectId(:leaf)
    @test _registered_object_id_allocations(model, status) == 0
    @test object_id(model, object) == ObjectId(:leaf)
    @test model_object(model, status) === object
    @test model_status(model, object) === status
    foreign_mtg = Node(MultiScaleTreeGraph.NodeMTG("/", :Leaf, 1, 1))
    @test_throws ArgumentError object_id(model, foreign_mtg)
    @test_throws ArgumentError object_id(model, Status(signal=1.0))
    @test_throws ArgumentError source_node(model, status)

    empty_status_a = Status()
    empty_status_b = Status()
    @test empty_status_a !== empty_status_b
    empty_model = CompositeModel(
        Object(:empty_a; scale=:Leaf, status=empty_status_a),
        Object(:empty_b; scale=:Leaf, status=empty_status_b),
    )
    registered_empty_a = model_status(empty_model, :empty_a)
    registered_empty_b = model_status(empty_model, :empty_b)
    @test registered_empty_a !== empty_status_a
    @test registered_empty_b !== empty_status_b
    @test registered_empty_a !== registered_empty_b
    @test object_id(empty_model, registered_empty_a) == ObjectId(:empty_a)
    @test object_id(empty_model, registered_empty_b) == ObjectId(:empty_b)
    @test_throws ArgumentError object_id(empty_model, empty_status_a)
    @test_throws ArgumentError object_id(empty_model, empty_status_b)

    shared_status = Status(signal=2.0)
    @test_throws ArgumentError CompositeModel(
        Object(:scene; scale=:Scene),
        Object(:leaf_a; scale=:Leaf, parent=:scene, status=shared_status),
        Object(:leaf_b; scale=:Leaf, parent=:scene, status=shared_status),
    )

    mtg_root = Node(MultiScaleTreeGraph.NodeMTG("/", :Scene, 1, 0))
    mtg_plant = Node(mtg_root, MultiScaleTreeGraph.NodeMTG("+", :Plant, 1, 1))
    mtg_leaf_a = Node(mtg_plant, MultiScaleTreeGraph.NodeMTG("+", :Leaf, 1, 2))
    mtg_leaf_b = Node(mtg_plant, MultiScaleTreeGraph.NodeMTG("+", :Leaf, 2, 2))
    shared_mtg_status = Status(node=mtg_leaf_a, signal=3.0)
    statuses = IdDict{Any,Any}(
        mtg_leaf_a => shared_mtg_status,
        mtg_leaf_b => shared_mtg_status,
    )
    @test_throws ArgumentError CompositeModel(
        mtg_root;
        status=node -> get(statuses, node, nothing),
    )

    canonical_mtg = CompositeModel(mtg_root)
    @test isnothing(model_status(canonical_mtg, mtg_leaf_a))
    @test source_node(canonical_mtg, mtg_leaf_b) === mtg_leaf_b
end

@testset "newborn source ownership survives official header replacement" begin
    model = CompositeModel(Object(:seed; scale=:Leaf, status=Status(signal=1.0)))
    source = Status(signal=2.0)
    reference = PlantSimEngine.refvalue(source, :signal)
    born = Object(:born; scale=:Leaf, status=source)
    @test register_object!(model, born) === born
    official = model_status(model, :born)
    @test official !== source
    @test PlantSimEngine.refvalue(official, :signal) === reference
    @test object_id(model, official) === ObjectId(:born)
    @test_throws ArgumentError object_id(model, source)

    source_owners = copy(model.status_source_owners)
    source_identities = copy(model.status_source_identities)
    ids = Set(object_ids(model))
    revision = PlantSimEngine.Advanced.model_revision(model)
    rejected = Object(:duplicate; scale=:Leaf, status=source)
    @test_throws ArgumentError register_object!(model, rejected)
    @test Set(object_ids(model)) == ids
    @test PlantSimEngine.Advanced.model_revision(model) == revision
    @test model.status_source_owners == source_owners
    @test model.status_source_identities == source_identities
    @test rejected.status === source
    @test model_status(model, :born) === official
    @test PlantSimEngine.refvalue(official, :signal) === reference

    remove_object!(model, :born)
    reborn = Object(:reborn; scale=:Leaf, status=source)
    @test register_object!(model, reborn) === reborn
    @test object_id(model, model_status(model, :reborn)) === ObjectId(:reborn)
    @test PlantSimEngine.refvalue(model_status(model, :reborn), :signal) === reference
    @test_throws ArgumentError object_id(model, source)
end

PlantSimEngine.@process "identity_signal" verbose = false

struct IdentitySignalModel{T} <: AbstractIdentity_SignalModel
    increment::T
end

PlantSimEngine.inputs_(::IdentitySignalModel) = NamedTuple()
PlantSimEngine.outputs_(::IdentitySignalModel) = (signal=0.0,)
function PlantSimEngine.run!(model::IdentitySignalModel, status, environment, constants, context)
    status.signal += model.increment
    return nothing
end

PlantSimEngine.@process "identity_total" verbose = false

struct IdentityTotalModel <: AbstractIdentity_TotalModel end

PlantSimEngine.inputs_(::IdentityTotalModel) = (signals=Default([0.0]),)
PlantSimEngine.outputs_(::IdentityTotalModel) = (total=0.0,)
function PlantSimEngine.run!(::IdentityTotalModel, status, environment, constants, context)
    status.total = sum(status.signals)
    return nothing
end

@testset "objects need only an identity to run" begin
    object = Object(17)
    @test object.id == ObjectId(17)
    @test isnothing(object.name)
    @test isnothing(object.scale)
    @test isnothing(object.kind)
    @test isnothing(object.species)

    model = CompositeModel(
        object;
        applications=(ModelSpec(IdentitySignalModel(2.0); on=One(id=17)),),
    )
    simulation = run!(model; steps=1, outputs=:all)
    @test final_state(simulation).signal == 2.0
    @test only(explain_applications(simulation.compiled)).application_id == :identity_signal
    @test haskey(outputs(simulation), (:identity_signal, ObjectId(17), :signal))

    thin = CompositeModel(IdentitySignalModel(3.0); id=17, scale=nothing)
    @test isnothing(model_object(thin, 17).name)
    @test final_state(run!(thin; steps=1)).signal == 3.0
    @test isnothing(model_object(CompositeModel(IdentitySignalModel(1.0)), :scene).name)
end

@testset "object labels do not participate in identity or selection" begin
    compound = ObjectId((:plant, 1, :leaf, 2))
    model = CompositeModel(
        Object(101; name="Upper leaf", scale=:Leaf),
        Object("101"; name="Upper leaf", scale=:Leaf),
        Object(compound; name=:upper_leaf, scale=:Leaf, parent=101),
    )
    @test model_object(model, 101).name == "Upper leaf"
    @test model_object(model, "101").name == "Upper leaf"
    @test model_object(model, compound).name == "upper_leaf"
    @test object_ids(model; id=101) == [ObjectId(101)]
    @test object_ids(model; id="101") == [ObjectId(Symbol("101"))]
    @test object_ids(model; id=compound) == [compound]
    @test object_ids(model; id=101, scale=:Plant) == ObjectId[]
    @test resolve_object_ids(model, One(id=101)) == [ObjectId(101)]
    @test resolve_object_ids(model, One(id="101")) == [ObjectId(Symbol("101"))]
    @test resolve_object_ids(model, One(id=compound)) == [compound]
    @test Set(resolve_object_ids(model, Many(id=(101, compound)))) == Set([ObjectId(101), compound])
    @test Set(object_ids(model; id=[101, compound])) == Set([ObjectId(101), compound])
    @test resolve_object_ids(model, OptionalOne(id=999)) == ObjectId[]
    @test_throws ErrorException resolve_object_ids(model, One(id=999))
    @test Set(resolve_object_ids(model, Many(within=Scope(101)))) == Set([compound, ObjectId(101)])
    @test resolve_object_ids(model, One(within=Scope(compound))) == [compound]
    @test_throws ErrorException resolve_object_ids(model, One(within=Scope(:upper_leaf)))
    @test_throws "Unsupported object selector keyword" One(name=:upper_leaf)
    @test_throws MethodError object_ids(model; name="Upper leaf")
    @test_throws ErrorException register_object!(model, Object(101; name="Another leaf"))

    registered = register_object!(model, Object(102; name="Upper leaf", scale=:Leaf))
    @test registered.id == ObjectId(102)
    @test resolve_object_ids(model, One(id=102)) == [registered.id]
end

@testset "renaming a display label leaves value connections and output identities intact" begin
    model = CompositeModel(
        Object(1; name="Plant"),
        Object(2; name="Plant");
        applications=(
            ModelSpec(IdentitySignalModel(2.0); name=:source, on=One(id=1)),
            ModelSpec(
                IdentityTotalModel();
                name=:consumer,
                on=One(id=2),
                inputs=(signals=Many(id=1, within=SceneScope(), application=:source, var=:signal),),
            ),
        ),
    )
    simulation = run!(model; steps=1, outputs=:all)
    @test model_status(model, 2).total == 2.0
    binding = only(explain_bindings(simulation.compiled))
    @test binding.source_ids == [1]
    @test binding.source_application_ids == [:source]

    model_object(model, 1).name = "Renamed source"
    model_object(model, 2).name = nothing
    continue!(simulation; steps=1)
    @test model_status(model, 2).total == 4.0
    @test only(explain_bindings(simulation.compiled)).source_ids == [1]
    @test last.(outputs(simulation)[(:consumer, ObjectId(2), :total)]) == [2.0, 4.0]
end

@testset "instance scopes use root IDs across display changes and growth" begin
    template = CompositeModelTemplate((
        ModelSpec(IdentitySignalModel(1.0); name=:source, on=Many(scale=:Leaf)),
        ModelSpec(
            IdentityTotalModel();
            name=:total,
            on=One(scale=:Plant),
            inputs=(signals=Many(scale=:Leaf, within=SelfPlant(), var=:signal),),
        ),
    ); kind=:plant)
    model = CompositeModel(
        ObjectInstance(
            :first,
            template;
            root=Object(100; scale=:Plant, name="Plant"),
            objects=(Object(101; scale=:Leaf, name="Leaf", parent=100),),
        ),
        ObjectInstance(
            :second,
            template;
            root=Object(200; scale=:Plant, name="Plant"),
            objects=(Object(201; scale=:Leaf, name="Leaf", parent=200),),
            overrides=(source=IdentitySignalModel(3.0),),
        ),
        # A symbolic object ID may coincide with a separate instance identity.
        Object(:first; name="Plant"),
    )
    @test model_object(model, 100).name == "Plant"
    @test model_object(model, 200).name == "Plant"
    @test resolve_object_ids(model, Many(within=Scope(:first))) == ObjectId.([100, 101])
    @test resolve_object_ids(model, One(within=Scope(ObjectId(:first)))) == [ObjectId(:first)]
    @test resolve_object_ids(model, Many(within=SelfPlant()); context=101) == ObjectId.([100, 101])
    instance_scopes = filter(row -> row.scope_type == :instance_scope, explain_scopes(model))
    @test only(row for row in instance_scopes if row.name == :first).root_id == 100
    @test only(row for row in instance_scopes if row.name == :second).root_id == 200

    simulation = run!(model; steps=1, outputs=:all)
    @test model_status(model, 100).total == 1.0
    @test model_status(model, 200).total == 3.0
    @test Set(row.application_id for row in explain_applications(simulation.compiled)) ==
          Set([:first__source, :first__total, :second__source, :second__total])

    model_object(model, 100).name = "Renamed plant"
    register_object!(model, Object(102; scale=:Leaf, name="Leaf"); parent=100)
    continue!(simulation; steps=1)
    @test model_status(model, 100).total == 3.0
    @test model_status(model, 200).total == 6.0
    @test resolve_object_ids(model, Many(scale=:Leaf, within=Scope(:first))) == ObjectId.([101, 102])
    @test resolve_object_ids(model, Many(scale=:Leaf, within=Scope(:second))) == [ObjectId(201)]
    @test only(row for row in explain_objects(model) if row.id == 102).instance == :first
    @test haskey(outputs(simulation), (:first__source, ObjectId(102), :signal))
    @test !haskey(outputs(simulation), (:second__source, ObjectId(102), :signal))

    remove_object!(model, 102)
    continue!(simulation; steps=1)
    @test model_status(model, 100).total == 3.0
    @test model_status(model, 200).total == 9.0
    @test last.(outputs(simulation)[(:first__source, ObjectId(102), :signal)]) == [1.0]
end

module ObjectKeyIndexContractChecks
using Test, PlantSimEngine
const PSE = PlantSimEngine
const I = Union{ObjectId{Symbol},ObjectId{Tuple{Symbol,Symbol,Int}}}

struct UnfaithfulKey{T}
    value::T
end
Base.convert(::Type{K}, key::UnfaithfulKey) where {K<:Tuple} = convert(K, key.value)

function caught(f)
    try
        f()
        return nothing
    catch error
        return error
    end
end

@testset "nominal object indexes preserve public tuple collection contracts" begin
    for arity in (2, 3)
        K = arity == 2 ? Tuple{Symbol,I} : Tuple{Symbol,I,Symbol}
        index = PSE._object_key_index(K, Any)
        reference = Dict{K,Any}()
        raw_keys = K[]
        for number in 1:64
            id = isodd(number) ? ObjectId(Symbol(:leaf_, number)) : ObjectId((:tree, :leaf, number))
            key = arity == 2 ? (:probe, id) : (:probe, id, :signal)
            cell = Ref{Any}(number)
            push!(raw_keys, key)
            @test setindex!(index, cell, key) === index
            reference[key] = cell
            @test index[key] === cell
            stored = PSE._stored_object_key(PSE._stored_object_key_type(K), key)
            @test isconcretetype(typeof(stored))
            for seed in (UInt(0), UInt(0x123456), typemax(UInt))
                @test hash(stored, seed) == hash(key, seed)
            end
        end
        @test collect(keys(index)) == collect(keys(reference))
        @test collect(index) == collect(reference)
        @test Dict(index) == reference
        clone = copy(index)
        @test typeof(clone) === typeof(index)
        @test clone !== index
        @test all(clone[key] === reference[key] for key in raw_keys)
        first_key = first(raw_keys)
        first_cell = index[first_key]
        clone[first_key] = Ref{Any}(:copy_only)
        @test index[first_key] === first_cell
        bare = empty(index)
        @test isempty(bare) && typeof(bare) === typeof(index)
        @test sizehint!(bare, 128) === bare
        bare[first_key] = first_cell
        @test bare[first_key] === first_cell
        @test empty!(bare) === bare && isempty(bare)

        actual_set = PSE._object_key_set(K)
        reference_set = Set{K}()
        @test sizehint!(actual_set, 128) === actual_set
        sizehint!(reference_set, 128)
        union!(actual_set, raw_keys)
        union!(reference_set, raw_keys)
        @test collect(actual_set) == collect(reference_set)
        @test all(key in actual_set for key in raw_keys)
        set_clone = copy(actual_set)
        delete!(set_clone, first_key)
        @test first_key in actual_set && !(first_key in set_clone)
        @test typeof(empty(actual_set)) === typeof(actual_set)
        @test isempty(empty(actual_set))
        @test empty!(set_clone) === set_clone && isempty(set_clone)

        missing_id = ObjectId((:tree, :leaf, 999))
        missing = arity == 2 ? (:probe, missing_id) : (:probe, missing_id, :signal)
        for operation in (getindex, pop!)
            error = caught(() -> operation(index, missing))
            @test error isa KeyError
            @test error.key === missing
        end
        marker = Ref{Any}(:missing)
        @test get(index, missing, marker) === marker
        @test pop!(index, missing, marker) === marker
        outside = arity == 2 ? (:probe, ObjectId(1)) : (:probe, ObjectId(1), :signal)
        @test get(index, outside, marker) === get(reference, outside, marker) === marker
        @test haskey(index, outside) == haskey(reference, outside) == false
        @test delete!(index, outside) === index
        @test length(index) == length(reference)
        bad = UnfaithfulKey(first_key)
        for mode in (:setindex, :get_default, :get_thunk)
            target = empty(index)
            control = Dict{K,Any}()
            calls = Ref(0)
            make = () -> (calls[] += 1; marker)
            operation = mode === :setindex ? ((d, k) -> setindex!(d, marker, k)) :
                        mode === :get_default ? ((d, k) -> get!(d, k, marker)) :
                        ((d, k) -> get!(make, d, k))
            expected = caught(() -> operation(control, bad))
            observed = caught(() -> operation(target, bad))
            @test typeof(observed) === typeof(expected)
            @test observed isa Exception
            @test isempty(target) && isempty(control)
            @test calls[] == 0
        end
        bad_set = PSE._object_key_set(K)
        expected = caught(() -> push!(Set{K}(), bad))
        observed = caught(() -> push!(bad_set, bad))
        @test typeof(observed) === typeof(expected)
        @test isempty(bad_set)
    end
end

@testset "stored key arity and ordinary identity pools" begin
    pair = (:probe, ObjectId(:leaf))
    triple = (:probe, ObjectId(:leaf), nothing)
    KP = Tuple{Symbol,I}
    KT = Tuple{Symbol,I,Nothing}
    stored_pair = PSE._stored_object_key(PSE._stored_object_key_type(KP), pair)
    stored_triple = PSE._stored_object_key(PSE._stored_object_key_type(KT), triple)
    @test !isequal(stored_pair, stored_triple)
    for seed in (UInt(0), UInt(42))
        @test hash(stored_pair, seed) == hash(pair, seed)
        @test hash(stored_triple, seed) == hash(triple, seed)
    end
    @test PSE._object_key_index(Tuple{Symbol,ObjectId{Int}}, Any) isa Dict
    @test PSE._object_key_set(Tuple{Symbol,ObjectId{Int}}) isa Set
    open_index = PSE._object_key_index(Tuple{Symbol,ObjectId}, Any)
    @test open_index isa Dict
    cell = Ref{Any}(:live)
    open_index[(:probe, ObjectId((:future, 1.0f0)))] = cell
    @test only(values(open_index)) === cell
end
end
