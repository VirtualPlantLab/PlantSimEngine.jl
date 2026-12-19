# Import A Plant From An MTG

A MultiScaleTreeGraph (MTG) stores a plant's organs and their relationships.
Use it when you already have a measured or generated architecture. The models
and value connections are the same as in [One multiscale plant](../../journeys/users/one_plant.md);
the MTG supplies the objects and records which organ each one belongs to.

Install `MultiScaleTreeGraph` in your project to run this example. We create a
small MTG here so no external data file is needed:

```@example import_mtg
using PlantSimEngine, MultiScaleTreeGraph, DataFrames
using PlantSimEngine.Examples

root = Node(NodeMTG("/", :Plant, 1, 0))
leaf_1 = Node(root, NodeMTG("/", :Leaf, 1, 1))
leaf_2 = Node(root, NodeMTG("/", :Leaf, 2, 1))
leaf_1[:carbon_biomass] = 50.0
leaf_2[:carbon_biomass] = 100.0
nothing # hide
```

The `/` links describe leaves as components at a finer scale than the plant;
this reduced architecture omits stems and petioles. For an existing MTG file, replace these lines with
`root = read_mtg("my_plant.mtg")`. Inspect its symbols first: this example uses
`:Plant` and `:Leaf`, but your file may use different names.

## Choose which attributes become simulation state

PlantSimEngine imports each node's ID and parent automatically. By default,
it uses the MTG symbol, such as `:Leaf`, as the object's `scale` label.
It does **not** automatically copy numerical attributes into `Status`,
where models read and store their values. Supply a function that returns a
`Status` for each node to choose which attributes to import. It can read the
node's attributes, provide missing initial values, or return an empty
`Status()`.

PlantSimEngine calls `status_from_node(node)` once per node in the initial
tree. Here the two leaves start with 50 and 100 g C respectively, while the
plant starts with an empty `Status`. If your measurements are in a separate
table, the same function can look them up by `MultiScaleTreeGraph.node_id(node)`.

```@example import_mtg
status_from_node(node) = MultiScaleTreeGraph.symbol(node) == :Leaf ?
    Status(carbon_biomass=node[:carbon_biomass]) : Status()

model = CompositeModel(
    root;
    status=status_from_node,
    applications=(
        ModelSpec(ToyLeafSurfaceModel(0.02);
            name=:leaf_surface, on=Many(scale=:Leaf)),
        ModelSpec(ToyPlantLeafSurfaceModel();
            name=:plant_surface, on=One(scale=:Plant),
            inputs=(leaf_surfaces=Many(
                scale=:Leaf, within=Subtree(),
                application=:leaf_surface, var=:surface,
            ),)),
    ),
)

@assert model_status(model, leaf_1).carbon_biomass == 50.0 # hide
@assert model_status(model, leaf_2).carbon_biomass == 100.0 # hide
DataFrames.select(DataFrame(Diagnostics.explain_objects(model)), :id, :scale, :parent)
```

The teaching leaf model uses carbon biomass in g C and a specific leaf area
of 0.02 m² per g C. It gives leaf areas of 1 and 2 m², whose sum is 3 m²:

```@example import_mtg
simulation = run!(model; outputs=:all)
plant_area = final_state(simulation, One(scale=:Plant)).surface
@assert plant_area ≈ 3.0 # hide
plant_area
```

If you only need a list of objects, you can import the original tree with
`objects_from_mtg(root; status=status_from_node)`. Use `CompositeModel(root; ...)`
to keep the link to the source nodes and grow the plant as shown below.

## Keep the link to the MTG when the plant grows

For a leaf born during the simulation, `add_organ!` creates the node and
returns its `Status`. It skips `status_from_node`. Give this third leaf
25 g C through `initial_status` and a field tag through `attributes`.

```@example import_mtg
young = add_organ!(root, model, "/", :Leaf, 1; index=3,
    initial_status=(carbon_biomass=25.0,), attributes=(tag="leaf 3",))
continue!(simulation; steps=1)
node = source_node(model, young)
@assert node[:tag] == "leaf 3" # hide
@assert !hasproperty(young, :tag) # hide
@assert young.carbon_biomass == 25.0 # hide
@assert young.surface ≈ 0.5 # hide
(area=young.surface, tag=node[:tag])
```

During growth, each new leaf uses the field types and numerical conversions
prepared for its models. `source_node(model, young)` returns the live MTG
node, and `object_id(model, node)` gives its simulation identifier.
The values in `initial_status` initialize the organ once. If a geometry
library later changes a dimension on the MTG, a model can read the updated
dimension and publish it as an output on that organ. Other models can then
read the live value through their usual input bindings.
Use a key such as `tag` for field notes. The default MTG adapter uses
`kind` and `species` to select model objects, and `name` for display.

`add_organ!` records the birth in both the source MTG and the simulation.
`remove_object!` removes a simulation object and its association with the
source node. `reparent_object!` changes an object's parent in the simulation.
A geometry calculation that traverses the source MTG after pruning or
grafting also needs the corresponding edit on that tree.

### Grow an MTG in a native application

Native growth needs both tree-edit preparation and the application-specific
simulation preparation described in the [JuliaC guide](../compile_scenario.md).
For the tree, use a version of MultiScaleTreeGraph that provides
`prepare_node_edits`. PSE infers the types of the default
`kind`, `species` and `name` labels from the tree. Declare a column before
preparation if future organs will inherit its default, for example
`add_column!(root, :Leaf, :kind, Symbol; default=:expanding)`. An application
can also supply the label at birth with `attributes=(kind=:expanding,)`
when the prepared tree supports that column type. On a tree with only numeric
columns, declare the symbol column first. To set only the simulation object's
label, pass `kind=:expanding` directly to `add_organ!`.

A growth model can pass an `initial_status` value for a field read from a
new organ. For example, a plant model with `masses=Required(Vector{Float64})`
can read each new leaf's `mass` through
`Many(scale=:Leaf, within=Subtree(), var=:mass, from_status=true)`.
Use `initial_status=(mass=2.5,)` when adding a leaf. The reader supplies the
storage type even when the plant starts without leaves. Use MTG `attributes`
for annotations that no simulation model reads or writes.

See [Growth within a time step](../../tutorials/growing_plant/part1_growth.md).
