module StructuralDeltaIntersectionChecks

using PlantSimEngine, Random, Test

const PSE = PlantSimEngine

sorted_ids(values) = PSE._sort_object_ids!(ObjectId[ObjectId(value) for value in values])
intersects(sources, dirty) = PSE._sorted_object_ids_intersect_set(sources, dirty)

struct TiedOrderId
    group::Int
    member::Int
end
Base.isless(left::TiedOrderId, right::TiedOrderId) = isless(left.group, right.group)

@testset "distinct object identities with equal sort keys survive lookup and refresh" begin
    ids = [ObjectId(TiedOrderId(1, i)) for i in 1:5]
    bound = BoundMany(ids, collect(1:5))
    @test [bound[id] for id in ids] == collect(1:5)
    @test_throws KeyError bound[ObjectId(TiedOrderId(1, 6))]
    @test_throws ArgumentError BoundMany(ids[[1, 2, 1]], [1, 2, 3])

    store = PSE.ExecutionCohortStore()
    targets = Dict(id => (; object_id=id, status=Status(value=i)) for (i, id) in pairs(ids))
    build(id, previous) = targets[id]
    membership = PSE.refresh_cohort_membership!(build, store, :growth, ids, nothing).membership
    unchanged = PSE.refresh_cohort_membership!(build, store, :growth, ids, nothing; previous=membership)
    @test unchanged.targets_removed == 0
    @test unchanged.targets_reused == length(ids)
    @test membership.object_ids == ids

    remaining = ids[[1, 2, 4, 5]]
    changed = PSE.refresh_cohort_membership!(build, store, :growth, remaining, nothing; previous=membership)
    @test changed.targets_removed == 1
    @test membership.object_ids == remaining
    @test isnothing(PSE.cohort_location(store, :growth, ids[3]))
end

# Both the custom and built-in families can print the same type name. Values
# also may print alike while representing different object identities.
struct CollidingDisplayId{Family}
    rank::Int
    member::Int
end
Base.show(io::IO, ::Type{CollidingDisplayId{F}}) where {F} = show(io, Int)
Base.show(io::IO, id::CollidingDisplayId) = print(io, id.rank)

@testset "Many looks up distinct identities independently of display names" begin
    leaf(rank, member=1) = ObjectId(CollidingDisplayId{:leaf}(rank, member))
    stem(rank) = ObjectId(CollidingDisplayId{:stem}(rank, 1))
    nested(family, rank) = ObjectId(CollidingDisplayId{CollidingDisplayId{family}}(rank, 1))
    opaque(member, rank) = ObjectId(CollidingDisplayId{CollidingDisplayId{:marker}(1, member)}(rank, 1))
    typed(t, rank) = ObjectId(CollidingDisplayId{t}(rank, 1))
    orders = ((1, 2, 3), (1, 3, 2), (2, 1, 3), (2, 3, 1), (3, 1, 2), (3, 2, 1))

    for (ids, absent) in (
        ((leaf(2), ObjectId(0), leaf(1)), leaf(3)),
        ((leaf(2), stem(0), leaf(1)), stem(1)),
        ((nested(:leaf, 2), nested(:stem, 0), nested(:leaf, 1)), nested(:stem, 1)),
        ((opaque(1, 2), opaque(2, 0), opaque(1, 1)), opaque(2, 1)),
        ((typed(Vector, 2), typed(Matrix, 0), typed(Vector, 1)), typed(Matrix, 1)),
        ((typed(Union{Missing,Int}, 2), typed(Union{Missing,Float64}, 0),
          typed(Union{Missing,Int}, 1)), typed(Union{Missing,Float64}, 1)),
        ((leaf(1, 1), leaf(1, 2), leaf(1, 3)), leaf(1, 4)),
    )
        # Payload indices are fixed by identity, independent of selector order.
        model = CompositeModel((Object(id; status=Status(payload=i)) for (i, id) in pairs(ids))...)
        for order in orders
            selected = resolve_object_ids(model, Many(id=map(i -> ids[i], order)))
            view = BoundMany(selected, [model_status(model, id).payload for id in selected])
            @test Set(object_ids(view)) == Set(ids)
            for (i, id) in pairs(ids)
                @test view[id] == i
            end
            @test_throws KeyError view[absent]
        end
    end
end

@testset "indistinguishable nominal families are diagnosed when mixed" begin
    function replica_id()
        replica = Module(:Replica)
        Core.eval(replica, :(struct Organ end))
        return ObjectId(Base.invokelatest(getfield(replica, :Organ)))
    end
    first_id, second_id = replica_id(), replica_id()
    @test typeof(first_id.value) !== typeof(second_id.value)
    @test string(typeof(first_id.value)) == string(typeof(second_id.value))
    @test_throws "indistinguishable declarations" PSE._sort_object_ids!([first_id, second_id])
end

struct CustomSortKey end
Base.show(io::IO, ::Type{CustomSortKey}) = print(io, "AAA custom key")

@testset "mixed object IDs keep the order of their concrete type names" begin
    keys = (:leaf, (:plant, :leaf, 2), 7, (:a, :b), (1.0, 'z'), CustomSortKey())
    domain = Union{ObjectId{Symbol},ObjectId{Tuple{Symbol,Symbol,Int}},ObjectId{Int}}
    for a in keys, b in keys
        typeof(a) === typeof(b) && continue
        expected = isless(string(typeof(a)), string(typeof(b)))
        @test PSE._object_id_isless(ObjectId(a), ObjectId(b)) == expected
        @test PSE._object_id_isless_in(domain, ObjectId(a), ObjectId(b)) == expected
    end
    wide = ObjectId{Union{Int,Symbol}}(2)
    mixed = Union{typeof(wide),ObjectId{Symbol},ObjectId{Tuple{Int,Symbol}}}[
        ObjectId((1, :leaf)), ObjectId(:leaf), wide,
    ]
    @test PSE._sort_object_ids!(mixed) == [wide, ObjectId(:leaf), ObjectId((1, :leaf))]
end

@testset "structural binding intersections preserve set membership" begin
    empty_sources = ObjectId[]
    empty_dirty = Set{ObjectId}()
    singleton = sorted_ids(((:plant, :Leaf, 7),))
    @test !intersects(empty_sources, empty_dirty)
    @test !intersects(empty_sources, Set(singleton))
    @test !intersects(singleton, empty_dirty)
    @test intersects(singleton, Set(singleton))

    # The common lifecycle case has one source and thousands of unrelated
    # changed objects; the reverse case has a large Many source and few changes.
    large_sources = sorted_ids((:plant, :Leaf, index) for index in 1:4096)
    large_dirty = Set(large_sources)
    @test intersects(singleton, large_dirty)
    @test !intersects(sorted_ids(((:plant, :Leaf, 4097),)), large_dirty)
    for slot in (1, 2048, 4096)
        @test intersects(large_sources, Set(sorted_ids(((:plant, :Leaf, slot),))))
    end
    @test !intersects(large_sources, Set(sorted_ids(((:plant, :Leaf, 4097),))))

    # IDs with equal display text retain distinct typed identities in either
    # intersection direction. Sorting uses the production ObjectId ordering.
    integer_id, symbolic_id = ObjectId(1), ObjectId(Symbol("1"))
    @test !intersects([integer_id], Set((symbolic_id,)))
    @test !intersects([symbolic_id], Set((integer_id,)))
    @test intersects([integer_id], Set((integer_id, symbolic_id)))
    mixed_sources = sorted_ids((1, :other, (:plant, :Leaf, 1)))
    @test !intersects(mixed_sources, Set((symbolic_id,)))
    @test intersects(mixed_sources, Set((integer_id,)))

    # The sort order may tie while the registry treats the identities as distinct.
    tied_sources = sorted_ids((TiedOrderId(0, 1), TiedOrderId(1, 1),
        TiedOrderId(1, 2), TiedOrderId(2, 1)))
    @test intersects(tied_sources, Set((ObjectId(TiedOrderId(1, 2)),)))
    @test !intersects(tied_sources, Set((ObjectId(TiedOrderId(1, 3)),)))

    rng = Xoshiro(0x6ae4b871)
    pool = ObjectId[ObjectId(index) for index in 1:32]
    append!(pool, ObjectId[ObjectId(Symbol(string(index))) for index in 1:32])
    append!(pool, sorted_ids((:plant, :Leaf, index) for index in 1:32))
    for _ in 1:128
        sources = unique!(rand(rng, pool, rand(rng, 0:length(pool))))
        PSE._sort_object_ids!(sources)
        dirty = Set(rand(rng, pool, rand(rng, 0:length(pool))))
        original_sources, original_dirty = copy(sources), copy(dirty)
        @test intersects(sources, dirty) == !isdisjoint(sources, dirty)
        @test sources == original_sources
        @test dirty == original_dirty
    end
end

function repeat_intersections!(sink, sources, dirty, repetitions)
    matches = 0
    for _ in 1:repetitions
        matches += intersects(sources, dirty)
    end
    sink[] = matches
    return nothing
end

function intersection_allocations!(sink, sources, dirty, repetitions)
    repeat_intersections!(sink, sources, dirty, repetitions)
    return @allocated repeat_intersections!(sink, sources, dirty, repetitions)
end

@testset "singular binding intersection allocation is bounded as lifecycle grows" begin
    sources = sorted_ids(((:plant, :Leaf, 0),))
    small_dirty = Set(sorted_ids((:plant, :Leaf, index) for index in 1:16))
    large_dirty = Set(sorted_ids((:plant, :Leaf, index) for index in 1:4096))
    sink = Ref(-1)
    # Warm both the helper and the measuring specialization before recording;
    # all source/set construction is outside the allocation measurement.
    intersection_allocations!(sink, sources, small_dirty, 1)
    intersection_allocations!(sink, sources, large_dirty, 1)
    small_bytes = intersection_allocations!(sink, sources, small_dirty, 128)
    large_bytes = intersection_allocations!(sink, sources, large_dirty, 128)
    @test sink[] == 0
    # Deliberately allow fixed runtime/version overhead without permitting an
    # allocation proportional to every unrelated dirty ID on each lookup.
    @test large_bytes <= small_bytes + 16_384
    @test large_bytes <= 65_536
end

end # module StructuralDeltaIntersectionChecks
