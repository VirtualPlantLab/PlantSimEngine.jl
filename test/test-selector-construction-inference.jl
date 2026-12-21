using PlantSimEngine
using PlantSimEngine.Diagnostics: object_address
using Test

@testset "Concrete selector declarations for native entry closure" begin
    # Model dep() may be called again when parameters are supplied to a prepared
    # program. Its result must stay concrete without reinterpreting the schema.
    call = @inferred Call(process=:root_growth)
    selector = @inferred One(within=Self(),application=:root_growth)
    @test object_address(call.selector).process === :root_growth
    @test object_address(selector).application === :root_growth
    @test typeof(Call(process=:alpha)) === typeof(Call(process=:beta))
    @test typeof(One(id=10,kind=:leaf)) === typeof(One(id=1000,kind=:root))
    @test object_address(One(id=10)).id == ObjectId(10)
    @test object_address(Many(id=[10,20])).id == (ObjectId(10),ObjectId(20))
    @test object_address(One(kind="leaf")).kind === :leaf
    @test_throws ErrorException One(unsupported=:value)
end

@testset "selectors without a Relation keep a concrete absent relation" begin
    model = CompositeModel(Object(:leaf; scale=:Leaf))
    direct = @inferred PlantSimEngine._compile_selector_matcher(model, One(id=:leaf))
    scoped = @inferred PlantSimEngine._compile_selector_matcher(model, Many(Subtree(); scale=:Leaf))
    @test direct.relation === nothing
    @test scoped.relation === nothing
    @test resolve_object_ids(model, One(id=:leaf)) == [ObjectId(:leaf)]
end

@testset "Scene-wide and relative dependency selectors share the object's ID type" begin
    model = PlantSimEngine._with_object_id_domain(CompositeModel(
        Object(:scene; scale=:Scene),
        Object(:east; scale=:Crown, kind=:crown, parent=:scene),
        Object(:west; scale=:Crown, kind=:crown, parent=:scene),
    ), ObjectId{Symbol})
    crowns = Many(scale=:Crown, kind=:crown, id=(:east, :west),
        within=SceneScope(), process=:light)
    relative = Many()
    crown_matcher = PlantSimEngine._compile_selector_matcher(model, crowns)
    relative_matcher = PlantSimEngine._compile_selector_matcher(model, relative)
    for context in (ObjectId(:scene), ObjectId(:west))
        ids = @inferred PlantSimEngine._dependency_object_ids(model, crowns, crown_matcher, context)
        @test ids == [ObjectId(:east), ObjectId(:west)]
        own = @inferred PlantSimEngine._dependency_object_ids(model, relative, relative_matcher, context)
        @test own == [context]
    end
    @test_throws "No model object with id" PlantSimEngine._dependency_object_ids(
        model, crowns, crown_matcher, ObjectId(:absent))
end

@testset "ID membership is data in prepared selectors" begin
    ids = [:east, :west]
    selected = @inferred Many(id=ids)
    @test typeof(selected) === typeof(Many(id=Symbol[]))
    @test isempty(object_address(Many(id=Any[])).id)
    ids[1] = :south
    @test object_address(selected).id == (ObjectId(:east), ObjectId(:west))
    @test typeof(selected) === typeof(Many(id=[:east]))
    @test typeof(selected) === typeof(Many(id=(:east, :west, :south)))
    @test selected == Many(id=("east", :west))
    @test Dict(selected => true)[Many(id=[:east, :west])]
    @test selected != Many(id=[:west, :east])
    @test selected != One(id=[:east, :west])
    @test object_address(One(id=ObjectId((1, :leaf)))).id == ObjectId((1, :leaf))
    scene = CompositeModel(Object(:east), Object(:west), Object(:south))
    @test resolve_object_ids(scene, selected) == ObjectId.([:east, :west])
    @test resolve_object_ids(scene, Many(id=Symbol[])) == ObjectId[]
    @test resolve_object_ids(scene, Many(id=[:east, :east])) == [ObjectId(:east)]
    @test resolve_object_ids(scene, One(id=[:east])) == [ObjectId(:east)]
    @test resolve_object_ids(scene, OptionalOne(id=[:missing])) == ObjectId[]
    @test PlantSimEngine._selector_labels_may_overlap(selected, Many(id=[:west]))
    @test !PlantSimEngine._selector_labels_may_overlap(selected, Many(id=[:south]))
end
