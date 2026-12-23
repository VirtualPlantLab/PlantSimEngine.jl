using BenchmarkTools
using CSV
using DataFrames
using Dates
using MultiScaleTreeGraph
using PlantMeteo
using PlantSimEngine
using PlantSimEngine.Examples
using Profile
using Statistics
using Test
using TOML

const BENCHMARK_TEST_PATTERN =
    isempty(ARGS) ? nothing : Regex(only(ARGS), "i")
function benchmark_test_enabled(name)
    if !isnothing(BENCHMARK_TEST_PATTERN)
        return occursin(BENCHMARK_TEST_PATTERN, name)
    end
    downstream = startswith(name, "XPalm") || startswith(name, "PlantBiophysics")
    return !downstream || get(ENV, "PSE_BENCHMARK_INCLUDE_DOWNSTREAM", "false") == "true"
end

if benchmark_test_enabled("full-performance project bootstrap smoke")
    @testset "full-performance project bootstrap smoke" begin
        include(
            joinpath(
                @__DIR__,
                "..",
                "prepare_full_performance_project.jl",
            ),
        )
        mktempdir() do directory
            project_path = joinpath(directory, "Project.toml")
            cp(
                joinpath(@__DIR__, "..", "Project.toml"),
                project_path,
            )
            prepare_full_performance_project!(project_path)
            project = TOML.parsefile(project_path)
            @test !haskey(project, "sources")
            @test haskey(project["deps"], "PlantSimEngine")
            @test haskey(project["deps"], "XPalm")
            @test haskey(project["deps"], "PlantBiophysics")
        end
        mktempdir() do directory
            project_path = joinpath(directory, "Project.toml")
            cp(
                joinpath(@__DIR__, "..", "Project.toml"),
                project_path,
            )
            prepare_plantbiophysics_performance_project!(project_path)
            project = TOML.parsefile(project_path)
            @test !haskey(project, "sources")
            @test haskey(project["deps"], "PlantSimEngine")
            @test haskey(project["deps"], "PlantBiophysics")
            @test !haskey(project["deps"], "XPalm")
        end

        release_root = joinpath(@__DIR__, "..", "release_baselines")
        release_projects = Dict(
            :plantbiophysics => TOML.parsefile(
                joinpath(release_root, "plantbiophysics", "Project.toml"),
            ),
            :xpalm => TOML.parsefile(
                joinpath(release_root, "xpalm", "Project.toml"),
            ),
        )
        @test release_projects[:plantbiophysics]["sources"][
            "PlantBiophysics"
        ]["rev"] == "9f39af4ffd48bab234e5d80b89cd52c67b9f3f82"
        @test release_projects[:plantbiophysics]["sources"][
            "PlantSimEngine"
        ]["rev"] == "503af98c3709a0b1207407e3741b7cb09ebfbcf7"
        @test release_projects[:xpalm]["sources"]["XPalm"]["rev"] ==
              "a0dbf2e8d6fa9e21f8e8ced3220da184b3ee3f4c"
        @test release_projects[:xpalm]["sources"][
            "PlantSimEngine"
        ]["rev"] == "503af98c3709a0b1207407e3741b7cb09ebfbcf7"
        for downstream in keys(release_projects)
            runner = joinpath(release_root, String(downstream), "run.jl")
            @test Meta.parseall(read(runner, String)) isa Expr
        end
    end
end

if benchmark_test_enabled("PlantSimEngine benchmark API smoke")
    @testset "PlantSimEngine benchmark API smoke" begin
        include(joinpath(@__DIR__, "..", "test-PSE-benchmark.jl"))
        model, requests, _ = setup_heavier_model_benchmark()
        simulation = benchmark_heavier_scene(model, requests, 1)
        @test current_step(simulation) == 1
        @test !isempty(collect_outputs(simulation; sink=nothing))
    end
end

if benchmark_test_enabled("status registry benchmark API smoke")
    @testset "status registry benchmark API smoke" begin
        include(
            joinpath(
                @__DIR__,
                "..",
                "test-status-registry-benchmark.jl",
            ),
        )
        for nobjects in (32, 256, 1_024)
            data = setup_status_registry_benchmark(nobjects)
            @test length(data.statuses) == nobjects
            @test all(
                data.statuses[left] !== data.statuses[right]
                for left in 2:nobjects
                for right in 1:(left - 1)
            )
            # This benchmark uses standalone Objects, so there is no MTG node
            # on which runtime status could be materialized as an attribute.
            @test all(:node ∉ propertynames(status) for status in data.statuses)
            @test benchmark_status_registry_lookup(
                data.model,
                data.lookup_status,
            ) == data.lookup_id
            @test all(
                benchmark_status_registry_lookup(
                    data.model,
                    data.statuses[index],
                ) == PlantSimEngine.ObjectId(index) for index in 1:nobjects
            )
            @test all(
                PlantSimEngine.model_object(data.model, index).status ===
                data.statuses[index] for index in 1:nobjects
            )
            @test benchmark_status_registry_sweep_checksum(
                data.model,
                data.statuses,
            ) == data.expected_checksum

            benchmark_status_registry_lookup(
                data.model,
                data.lookup_status,
            )
            @test benchmark_status_registry_lookup_allocations(
                data.model,
                data.lookup_status,
            ) == 0
            @test @allocated(
                benchmark_status_registry_sweep_checksum(
                    data.model,
                    data.statuses,
                )
            ) == 0
        end
    end
end

if benchmark_test_enabled("organ lifecycle benchmark API smoke")
    @testset "organ lifecycle benchmark API smoke" begin
        include(
            joinpath(
                @__DIR__,
                "..",
                "test-organ-lifecycle-benchmark.jl",
            ),
        )
        data = setup_organ_lifecycle_benchmark(32)
        @test length(PlantSimEngine.model_objects(data.model)) == 34
        @test !data.model.bindings_dirty
        @test !data.model.environment_bindings_dirty
        @test !data.model.lifecycle_delta.full_environment
        @test data.model.lifecycle_delta.structural_kind == :clean
        status = benchmark_add_organ!(data)
        added_id = PlantSimEngine.ObjectId(data.next_node_id)
        @test PlantSimEngine.object_id(data.model, status) == added_id
        @test PlantSimEngine.model_status(data.model, added_id) === status
        @test PlantSimEngine.source_node(data.model, status) ===
              MultiScaleTreeGraph.get_node(data.root, data.next_node_id)
        @test status.signal == 1.0
        @test data.model.bindings_dirty
        nodes = Any[]
        MultiScaleTreeGraph.traverse!(data.root) do node
            push!(nodes, node)
        end
        @test all(
            !haskey(
                MultiScaleTreeGraph.node_attributes(node),
                :plantsimengine_status,
            ) for node in nodes
        )
        benchmark_refresh_after_add!(data)
        @test !data.model.bindings_dirty
        @test added_id in data.model.binding_cache.applications_by_id[
            :organ_lifecycle_leaf
        ].target_ids

        recipe = setup_organ_status_recipe_refresh_benchmark(32)
        benchmark_status_recipe_refresh_after_add!(recipe)
        recipe_status = PlantSimEngine.model_status(
            recipe.model,
            PlantSimEngine.ObjectId(recipe.next_node_id),
        )
        @test propertynames(recipe_status) == (
            :node,
            ORGAN_LIFECYCLE_RECIPE_OUTPUT_NAMES...,
            ORGAN_LIFECYCLE_RECIPE_INPUT_NAMES...,
        )
        @test all(
            variable -> recipe_status[variable] == 0.0,
            ORGAN_LIFECYCLE_RECIPE_OUTPUT_NAMES,
        )
        @test all(
            variable -> recipe_status[variable] == 1.0,
            ORGAN_LIFECYCLE_RECIPE_INPUT_NAMES,
        )

        combined = setup_organ_lifecycle_benchmark(32)
        combined_status = benchmark_add_and_refresh!(combined)
        @test PlantSimEngine.object_id(combined.model, combined_status) ==
              PlantSimEngine.ObjectId(combined.next_node_id)
        @test !combined.model.bindings_dirty

        continued = setup_organ_lifecycle_benchmark(
            32;
            start_simulation=true,
        )
        initial_step = PlantSimEngine.current_step(continued.simulation)
        continued_status = benchmark_add_and_continue!(continued)
        @test PlantSimEngine.current_step(continued.simulation) ==
              initial_step + 1
        @test continued_status.signal == 2.0
        @test PlantSimEngine.object_id(
            continued.model,
            continued_status,
        ) == PlantSimEngine.ObjectId(continued.next_node_id)
        @test !continued.model.bindings_dirty
        @test !continued.model.environment_bindings_dirty
        @test isempty(continued.model.lifecycle_delta.added)
        @test isempty(continued.model.lifecycle_delta.removed)
        @test isempty(continued.model.lifecycle_delta.reparented)
        @test isempty(continued.model.lifecycle_delta.moved)
        @test isempty(continued.model.lifecycle_delta.structural_dirty_ids)
        @test isempty(continued.model.lifecycle_delta.environment_dirty_ids)
        @test isempty(continued.model.lifecycle_delta.initialized_targets)
        @test isnothing(
            continued.model.lifecycle_delta.targeted_topology_runtime,
        )
        @test continued.model.lifecycle_delta.structural_kind == :clean
        @test !continued.model.lifecycle_delta.full_environment
    end
end

if benchmark_test_enabled("multirate benchmark API smoke")
    @testset "multirate benchmark API smoke" begin
        include(joinpath(@__DIR__, "..", "test-multirate-buffer-benchmark.jl"))
        model, requests, nsteps =
            setup_multirate_buffer_benchmark(; ndays=1, nleaves=4)
        simulation =
            benchmark_multirate_output_request_run(model, requests, nsteps)
        @test current_step(simulation) == nsteps
        @test !isempty(collect_outputs(simulation; sink=nothing))
        no_output_model, _, no_output_steps =
            setup_multirate_buffer_benchmark(; ndays=1, nleaves=4)
        no_output_simulation =
            benchmark_multirate_no_output_run(
                no_output_model,
                no_output_steps,
            )
        @test current_step(no_output_simulation) == no_output_steps
        retention =
            PlantSimEngine.Diagnostics.explain_output_retention(
                no_output_simulation,
            )
        @test all(
            row.reasons == (:temporal_dependency,)
            for row in retention
        )
        @test maximum(
            length,
            values(outputs(no_output_simulation)),
        ) <= 25
    end
end

if benchmark_test_enabled("immutable scenario benchmark API smoke")
    @testset "immutable scenario benchmark API smoke" begin
        include(
            joinpath(
                @__DIR__,
                "..",
                "test-immutable-scenario-benchmark.jl",
            ),
        )
        for output_policy in (:none, :requests, :all)
            simulation = setup_immutable_scenario_benchmark(;
                nleaves=4,
                output_policy=output_policy,
            )
            benchmark_immutable_scenario_steps(simulation, 48)
            @test current_step(simulation) == 49
            @test only(model_objects(simulation.model; scale=:Plant)).status.total ==
                  4 * 48
            performance =
                PlantSimEngine.Advanced.runtime_performance(simulation)
            @test performance.counts[:steps_executed] == 49
            @test performance.counts[
                :initial_application_schedule_entries_compiled
            ] == 2
            @test performance.counts[:application_schedule_dispatches] == 49
            @test performance.counts[:application_schedule_entries_due] == 52
            @test performance.counts[:application_schedule_generic_checks] == 0
            @test performance.counts[:application_groups_considered] == 52
            @test performance.counts[:application_groups_visited] == 52
            @test performance.counts[:execution_batches_visited] == 52
            @test performance.counts[:execution_targets_visited] == 199
            @test performance.counts[:runtime_dirty_checks] == 52
            @test !haskey(
                performance.counts,
                :output_request_target_refreshes,
            )
            if output_policy === :requests
                @test !haskey(
                    performance.counts,
                    :output_request_selector_resolutions,
                )
                @test !isempty(collect_outputs(simulation; sink=nothing))

                register_object!(
                    simulation.model,
                    Object(:leaf_5; scale=:Leaf, kind=:leaf, parent=:plant),
                )
                continue!(simulation)
                lifecycle_performance =
                    PlantSimEngine.Advanced.runtime_performance(simulation)
                @test lifecycle_performance.counts[
                    :output_request_target_refreshes
                ] == 1
                @test lifecycle_performance.counts[
                    :output_request_incremental_object_checks
                ] == 1
                @test !haskey(
                    lifecycle_performance.counts,
                    :output_request_selector_resolutions,
                )
                @test count(
                    row -> row.object_id == :leaf_5,
                    collect_outputs(
                        simulation,
                        :leaf_signal;
                        sink=nothing,
                    ),
                ) == 1
            else
                @test !haskey(
                    performance.counts,
                    :output_request_selector_resolutions,
                )
            end
        end

        cadence_simulation, cadence_steps =
            setup_many_cadence_schedule_benchmark(;
                napplications=8,
                nsteps=24,
                performance=true,
            )
        benchmark_many_cadence_schedule(
            cadence_simulation,
            cadence_steps,
        )
        cadence_performance =
            PlantSimEngine.Advanced.runtime_performance(cadence_simulation)
        @test current_step(cadence_simulation) == 24
        @test cadence_performance.counts[:application_schedule_dispatches] == 24
        @test cadence_performance.counts[:application_schedule_entries_due] == 60
        @test cadence_performance.counts[:application_groups_considered] == 60
        @test cadence_performance.counts[:application_groups_visited] == 60
        @test cadence_performance.counts[:execution_batches_visited] == 60
        @test sum(
            object.status.signal
            for object in model_objects(cadence_simulation.model)
        ) == 60.0
    end
end

if benchmark_test_enabled("distributed output benchmark API smoke")
    @testset "distributed output benchmark API smoke" begin
        include(
            joinpath(
                @__DIR__,
                "..",
                "test-distributed-output-benchmark.jl",
            ),
        )
        data = setup_distributed_output_benchmark(16)
        expected_sum = sum(data.exact_values)
        @test benchmark_distributed_output_sum(data.ref_values) == expected_sum
        @test benchmark_distributed_output_sum(data.bound_values) == expected_sum
        @test benchmark_distributed_output_sum(data.heterogeneous_values) ==
              expected_sum
        @test benchmark_distributed_output_sum(
            data.bound_heterogeneous_values,
        ) == expected_sum
        @test getfield(object_ids(data.bound_values), :ids) === data.object_ids
        @test parent(data.bound_values) === data.ref_values
        @test parent(data.bound_heterogeneous_values) ===
              data.heterogeneous_values

        benchmark_distributed_output_sum(data.ref_values)
        benchmark_distributed_output_sum(data.bound_values)
        benchmark_distributed_output_allocations(
            benchmark_distributed_output_sum,
            data.ref_values,
        )
        @test benchmark_distributed_output_allocations(
            benchmark_distributed_output_sum,
            data.ref_values,
        ) == 0
        benchmark_distributed_output_allocations(
            benchmark_distributed_output_sum,
            data.bound_values,
        )
        @test benchmark_distributed_output_allocations(
            benchmark_distributed_output_sum,
            data.bound_values,
        ) == 0

        status_input_data = setup_distributed_output_input_benchmark(
            16;
            identity_aware=false,
        )
        bound_input_data = setup_distributed_output_input_benchmark(
            16;
            identity_aware=true,
        )
        @test model_object(
            status_input_data.simulation.model,
            :scene,
        ).status.total == status_input_data.expected_total
        @test model_object(
            bound_input_data.simulation.model,
            :scene,
        ).status.total == bound_input_data.expected_total
        benchmark_distributed_output_input_steps(
            status_input_data.simulation,
            2,
        )
        benchmark_distributed_output_input_steps(
            bound_input_data.simulation,
            2,
        )
        @test model_object(
            bound_input_data.simulation.model,
            :scene,
        ).status.total == model_object(
            status_input_data.simulation.model,
            :scene,
        ).status.total

        plain_model = setup_distributed_output_compilation_benchmark(
            16;
            distributed=false,
        )
        plain_compiled = benchmark_compile_distributed_output_model(plain_model)
        @test plain_compiled.distributed_outputs isa
              PlantSimEngine.NoCompiledDistributedOutputs

        active_model = setup_distributed_output_compilation_benchmark(
            16;
            distributed=true,
        )
        active_compiled = benchmark_compile_distributed_output_model(active_model)
        @test active_compiled.distributed_outputs isa
              Advanced.CompiledDistributedOutputs
        @test length(only(active_compiled.distributed_outputs.bindings).destination_ids) ==
              16

        lifecycle_model, new_index =
            setup_distributed_output_lifecycle_benchmark(16)
        refreshed = benchmark_refresh_distributed_output_lifecycle!(
            lifecycle_model,
            new_index,
        )
        @test length(only(refreshed.distributed_outputs.bindings).destination_ids) ==
              17
        @test model_object(lifecycle_model, Symbol(:leaf_, new_index)).status.incident_par ==
              0.0

        benchmark_assign_distributed_outputs_exact!(
            data.exact_targets,
            data.exact_values,
        )
        benchmark_assign_distributed_outputs_permuted!(
            data.permuted_targets,
            data.permuted_values,
            data.result_to_destination,
        )
        benchmark_assign_distributed_outputs_statuses_exact!(
            data.statuses,
            data.exact_values,
        )
        @test getproperty.(data.statuses, :signal) == data.exact_values
        fill!(data.status_targets, 0.0)
        benchmark_assign_distributed_outputs_broadcast!(
            data.status_targets,
            data.exact_values,
        )
        @test collect(data.status_targets) == data.exact_values
        benchmark_assign_distributed_output_columns_exact!(
            data.column_targets,
            data.column_values,
        )
        @test collect(data.column_targets.signal) == data.column_values.signal
        @test collect(data.column_targets.rank) == data.column_values.rank
        benchmark_assign_distributed_outputs_permuted!(
            data.sparse_targets,
            data.sparse_values,
            data.sparse_result_to_destination,
        )
        sparse_expected = zeros(length(data.exact_values))
        sparse_expected[data.sparse_result_to_destination] = data.sparse_values
        @test collect(data.sparse_targets) == sparse_expected
        benchmark_assign_distributed_outputs_exact!(
            data.heterogeneous_targets,
            data.exact_values,
        )
        @test collect(data.heterogeneous_targets) == data.exact_values
        @test collect(data.exact_targets) == data.exact_values
        @test collect(data.permuted_targets) == data.exact_values
        allocation_cases = (
            (
                benchmark_assign_distributed_outputs_exact!,
                data.exact_targets,
                data.exact_values,
            ),
            (
                benchmark_assign_distributed_outputs_permuted!,
                data.permuted_targets,
                data.permuted_values,
                data.result_to_destination,
            ),
            (
                benchmark_assign_distributed_outputs_broadcast!,
                data.status_targets,
                data.exact_values,
            ),
            (
                benchmark_assign_distributed_output_columns_exact!,
                data.column_targets,
                data.column_values,
            ),
        )
        for allocation_case in allocation_cases
            benchmark_distributed_output_allocations(allocation_case...)
            @test benchmark_distributed_output_allocations(allocation_case...) == 0
        end

        @test_throws DimensionMismatch begin
            compile_distributed_output_benchmark_permutation(
                data.object_ids,
                data.permuted_result_ids[2:end],
            )
        end
        @test_throws ArgumentError begin
            compile_distributed_output_benchmark_permutation(
                data.object_ids,
                [data.permuted_result_ids[1:end-1]; ObjectId(:unknown)],
            )
        end
        @test_throws ArgumentError begin
            compile_distributed_output_benchmark_permutation(
                data.object_ids,
                [
                    data.permuted_result_ids[1:end-1];
                    data.permuted_result_ids[1]
                ],
            )
        end
        sparse_mapping = compile_sparse_distributed_output_benchmark_mapping(
            data.object_ids,
            data.sparse_result_ids,
        )
        @test sparse_mapping == data.sparse_result_to_destination
        @test_throws ArgumentError begin
            compile_sparse_distributed_output_benchmark_mapping(
                data.object_ids,
                [data.sparse_result_ids; first(data.sparse_result_ids)],
            )
        end

        dynamic_destination_ids, dynamic_result_ids =
            setup_distributed_output_mapping_refresh_benchmark(16)
        dynamic_mapping =
            benchmark_refresh_distributed_output_assignment_mapping(
                dynamic_destination_ids,
                dynamic_result_ids,
            )
        @test dynamic_mapping == reverse(eachindex(dynamic_destination_ids))

        control_simulation =
            setup_distributed_output_assignment_control_benchmark(16)
        benchmark_distributed_output_public_assignment_step(
            control_simulation,
        )
        @test current_step(control_simulation) == 2

        if isdefined(PlantSimEngine, :output_targets) &&
           isdefined(PlantSimEngine, :assign_outputs!)
            expected_by_id = Dict(
                row_id => value for (row_id, value) in zip(
                    data.object_ids,
                    data.exact_values,
                )
            )
            for (order, paths) in (
                (:exact, (:table, :columns, :ref_loop, :broadcast)),
                (:permuted, (:table, :columns)),
            )
                for path in paths
                    public_simulation =
                        setup_distributed_output_public_assignment_benchmark(
                            16;
                            order=order,
                            path=path,
                        )
                    benchmark_distributed_output_public_assignment_step(
                        public_simulation,
                    )
                    @test all(
                        object.status.incident_par == expected_by_id[object.id]
                        for object in model_objects(
                            public_simulation.model;
                            scale=:Leaf,
                        )
                )
            end
            end

            expected_rank_by_id = Dict(
                row_id => rank for (row_id, rank) in zip(
                    data.object_ids,
                    data.column_values.rank,
                )
            )
            for order in (:exact, :permuted)
                paths = order === :exact ?
                        (:table, :columns, :ref_loop) :
                        (:table, :columns)
                for path in paths
                    public_simulation =
                        setup_distributed_output_public_assignment_benchmark(
                            16;
                            order=order,
                            path=path,
                            ncolumns=2,
                        )
                    benchmark_distributed_output_public_assignment_step(
                        public_simulation,
                    )
                    leaves = model_objects(public_simulation.model; scale=:Leaf)
                    @test all(
                        object.status.incident_par == expected_by_id[object.id]
                        for object in leaves
                    )
                    @test all(
                        object.status.rank == expected_rank_by_id[object.id]
                        for object in leaves
                    )
                end
            end

            for path in (:columns, :ref_loop)
                public_simulation =
                    setup_distributed_output_public_assignment_benchmark(
                        16;
                        order=:exact,
                        path=path,
                        heterogeneous=true,
                    )
                execution_target =
                    only(first(public_simulation.execution_plan.batches).targets)
                @test execution_target.output_targets.leaves.columns.incident_par isa
                      PlantSimEngine.ObjectRefVector
                benchmark_distributed_output_public_assignment_step(
                    public_simulation,
                )
                @test all(
                    object.status.incident_par == expected_by_id[object.id]
                    for object in model_objects(
                        public_simulation.model;
                        scale=:Leaf,
                    )
                )
            end
        end
    end
end

if benchmark_test_enabled("lifecycle benchmark API smoke")
    @testset "lifecycle benchmark API smoke" begin
        isdefined(@__MODULE__, :BenchmarkCallSourceModel) ||
            include(
                joinpath(
                    @__DIR__,
                    "..",
                    "test-hard-call-path-benchmark.jl",
                ),
            )
        for (nobjects, usage) in (
            (8, :zero),
            (64, :zero),
            (16, :dense),
        )
            simulation, new_index =
                setup_lifecycle_hard_call_benchmark(;
                    nobjects=nobjects,
                    usage=usage,
                )
            benchmark_lifecycle_event(simulation, new_index)
            new_id = Symbol(:leaf_, new_index)
            new_object = only(
                object for object in model_objects(
                    simulation.model;
                    scale=:Leaf,
                )
                if object.id == ObjectId(new_id)
            )
            @test current_step(simulation) == 2
            @test new_object.status.work == 1
            @test new_object.status.signal == 1
            if usage == :dense
                @test new_object.status.called_signal == 1
            end
            performance =
                PlantSimEngine.Advanced.runtime_performance(simulation)
            @test performance.counts[
                :execution_target_rebuild_new
            ] <= 3
            @test performance.counts[:lifecycle_barriers] == 1
            @test performance.counts[:lifecycle_added_objects] == 1
            @test performance.counts[
                :lifecycle_environment_dirty_objects
            ] == 1
            @test PlantSimEngine.Advanced.lifecycle_delta(
                simulation.model,
            ).structural_kind == :clean
        end
    end
end

if benchmark_test_enabled("hard-call path benchmark API smoke")
    @testset "hard-call path benchmark API smoke" begin
        include(joinpath(@__DIR__, "..", "test-hard-call-path-benchmark.jl"))
        expected_call_targets = Dict(
            :zero => 0,
            :sparse => 1,
            :dense => 16,
        )
        for usage in (:zero, :sparse, :dense)
            model, steps = setup_hard_call_path_benchmark(;
                nobjects=16,
                usage=usage,
                steps=2,
            )
            summary = hard_call_path_summary(model)
            @test summary.call_capable_targets ==
                  expected_call_targets[usage]
            @test summary.unrelated_no_call_targets == 16
            simulation = benchmark_hard_call_path(model, steps)
            @test current_step(simulation) == steps
            @test all(
                object.status.work == steps
                for object in model_objects(model; scale=:Leaf)
            )
        end
        for (kind, repeats, target_count, expected_signal) in (
            (:singular, 1, 1, 2),
            (:repeated, 8, 1, 16),
            (:nested, 1, 1, 2),
            (:many, 1, 8, 2),
            (:published, 1, 1, 2),
        )
            model, steps = setup_compiled_hard_call_benchmark(;
                kind=kind,
                repeats=repeats,
                target_count=target_count,
                steps=2,
            )
            simulation = benchmark_compiled_hard_call(model, steps)
            @test current_step(simulation) == steps
            leaves = model_objects(model; scale=:Leaf)
            @test length(leaves) == target_count
            @test all(
                leaf.status.signal == expected_signal for leaf in leaves
            )
        end
        heterogeneous_model, heterogeneous_steps =
            setup_compiled_hard_call_benchmark(;
                kind=:heterogeneous,
                steps=2,
            )
        heterogeneous_simulation = benchmark_compiled_hard_call(
            heterogeneous_model,
            heterogeneous_steps,
        )
        heterogeneous_leaves = sort!(
            model_objects(heterogeneous_model; scale=:Leaf);
            by=object -> string(object.id.value),
        )
        @test current_step(heterogeneous_simulation) == 2
        @test getproperty.(getproperty.(heterogeneous_leaves, :status), :signal) ==
              [2, 4]
        sampled_model, sampled_steps = setup_compiled_hard_call_benchmark(;
            kind=:sampled_environment,
            steps=2,
        )
        sampled_simulation = benchmark_compiled_hard_call(
            sampled_model,
            sampled_steps,
        )
        sampled_leaf = only(model_objects(sampled_model; scale=:Leaf))
        @test current_step(sampled_simulation) == 2
        @test sampled_leaf.status.temperature_seen == 30.0
        for kind in (:transient_environment, :nested_transient_environment)
            transient_model, transient_steps = setup_compiled_hard_call_benchmark(;
                kind=kind,
                steps=2,
            )
            transient_simulation = benchmark_compiled_hard_call(
                transient_model,
                transient_steps,
            )
            @test current_step(transient_simulation) == 2
            leaf = only(model_objects(transient_model; scale=:Leaf))
            @test leaf.status.temperature_seen == 30.0
        end
        for (kind, repeats, target_count) in (
            (:singular, 1, 1),
            (:repeated, 8, 1),
            (:nested, 1, 1),
            (:many, 1, 8),
            (:heterogeneous, 1, 2),
        )
            setup_compiled_hard_call_step(;
                kind=kind,
                repeats=repeats,
                target_count=target_count,
            )
            context = BENCHMARK_BULK_CALL_CONTEXT[]
            @test compiled_hard_call_invocation_allocations(
                context;
                repeats=repeats,
                publish=false,
            ) == 0
        end
        setup_compiled_hard_call_step(; kind=:published)
        published_context = BENCHMARK_BULK_CALL_CONTEXT[]
        @test compiled_hard_call_invocation_allocations(
            published_context;
            publish=true,
        ) <= 256
        setup_compiled_hard_call_step(; kind=:sampled_environment)
        sampled_context = BENCHMARK_BULK_CALL_CONTEXT[]
        @test sampled_hard_call_invocation_allocations(
            sampled_context,
            (T=31.0,),
        ) == 0
        for kind in (:transient_environment, :nested_transient_environment)
            simulation = setup_compiled_hard_call_step(; kind=kind)
            context = BENCHMARK_BULK_CALL_CONTEXT[]
            trial = (T=31.0, duration=Hour(1))
            @test transient_hard_call_invocation_allocations(context, trial) == 0
            leaf = only(model_objects(simulation.model; scale=:Leaf))
            @test leaf.status.temperature_seen == 31.0
            # A same-type new value must refresh the inherited trial state,
            # rather than reusing the row from cache creation or warm-up.
            benchmark_transient_hard_call_invocation(context, (T=32.0, duration=Hour(1)))
            @test leaf.status.temperature_seen == 32.0
        end
    end
end

if benchmark_test_enabled("internal-only benchmark suite assembly smoke")
    @testset "internal-only benchmark suite assembly smoke" begin
        benchmark_module = Module(:InternalOnlyBenchmarkSuite)
        Core.eval(
            benchmark_module,
            :(include(path) = Base.include(@__MODULE__, path)),
        )
        Core.eval(benchmark_module, :(const Object = Nothing))
        include_error = try
            withenv(
                "GITHUB_ACTIONS" => nothing,
                "PSE_BENCHMARK_INCLUDE_DOWNSTREAM" => nothing,
                "PSE_BENCHMARK_FORCE_LEGACY_BASELINE" => nothing,
            ) do
                Base.include(
                    benchmark_module,
                    joinpath(@__DIR__, "..", "benchmarks.jl"),
                )
            end
            nothing
        catch error
            sprint(showerror, error, catch_backtrace())
        end
        @test isnothing(include_error)
        if isnothing(include_error)
            suite = getfield(
                benchmark_module,
                :SUITE,
            )[getfield(benchmark_module, :suite_name)]
            @test haskey(suite, "PSE_status_read_write")
            @test haskey(suite, "PSE_status_registry_lookup_32")
            @test haskey(suite, "PSE_status_registry_sweep_1024")
            @test haskey(suite, "PSE_selector_subtree_tip_2048")
            @test haskey(suite, "PSE_selector_subtree_root_2048")
            @test haskey(suite, "PSE_organ_adaptation_32")
            @test haskey(suite, "PSE_organ_add_1024")
            @test haskey(suite, "PSE_organ_refresh_1024")
            @test haskey(suite, "PSE_organ_status_recipe_refresh_1024")
            @test haskey(suite, "PSE_organ_add_refresh_1024")
            @test haskey(suite, "PSE_organ_add_continue_1024")
            @test haskey(suite, "PSE")
            @test haskey(suite, "PSE_hard_calls_zero")
            @test haskey(suite, "PSE_compiled_hard_call_transient_environment")
            @test haskey(suite, "PSE_compiled_hard_call_nested_transient_environment")
            @test haskey(suite, "PSE_call_binding_signature_4096")
            @test haskey(suite, "PSE_lifecycle_large")
            @test haskey(suite, "PSE_immutable_scenario_none")
            @test haskey(suite, "PSE_immutable_scenario_requests")
            @test haskey(suite, "PSE_immutable_scenario_all")
            @test haskey(suite, "PSE_distributed_assign_exact_10")
            @test haskey(suite, "PSE_distributed_assign_sparse_1000")
            @test haskey(suite, "PSE_distributed_mapping_refresh_10000")
            @test haskey(suite, "PSE_assign_outputs_control_1000")
            if isdefined(PlantSimEngine, :output_targets) &&
               isdefined(PlantSimEngine, :assign_outputs!)
                @test haskey(
                    suite,
                    "PSE_assign_outputs_columns_exact_1000",
                )
                @test haskey(
                    suite,
                    "PSE_assign_outputs_columns_2columns_permuted_1000",
                )
                @test haskey(
                    suite,
                    "PSE_assign_outputs_columns_heterogeneous_exact_1000",
                )
                @test haskey(
                    suite,
                    "PSE_assign_outputs_columns_7columns_exact_1000",
                )
                @test haskey(
                    suite,
                    "PSE_assign_outputs_columns_19columns_exact_1000",
                )
            end
            @test !haskey(suite, "PBP")
            @test !haskey(suite, "PBP_batch_run")
            @test !haskey(suite, "XPalm_run_100")
            @test !haskey(suite, "XPalm_all_outputs_100")
        end
    end
end

if benchmark_test_enabled("legacy benchmark suite assembly smoke")
    @testset "legacy benchmark suite assembly smoke" begin
        benchmark_module = Module(:LegacyBenchmarkSuite)
        Core.eval(
            benchmark_module,
            :(include(path) = Base.include(@__MODULE__, path)),
        )
        include_error = try
            withenv(
                "GITHUB_ACTIONS" => "true",
                "PSE_BENCHMARK_INCLUDE_DOWNSTREAM" => nothing,
                "PSE_BENCHMARK_FORCE_LEGACY_BASELINE" => "true",
            ) do
                Base.include(
                    benchmark_module,
                    joinpath(@__DIR__, "..", "benchmarks.jl"),
                )
            end
            nothing
        catch error
            sprint(showerror, error, catch_backtrace())
        end
        @test isnothing(include_error)
        if isnothing(include_error)
            suite = getfield(
                benchmark_module,
                :SUITE,
            )[getfield(benchmark_module, :suite_name)]
            @test haskey(suite, "PSE_status_read_write")
            @test !haskey(suite, "PSE_status_registry_lookup_32")
            @test !haskey(suite, "PSE_status_registry_sweep_1024")
            @test !haskey(suite, "PSE_organ_adaptation_32")
            @test !haskey(suite, "PSE_organ_add_1024")
            @test !haskey(suite, "PSE_organ_refresh_1024")
            @test !haskey(suite, "PSE_organ_add_refresh_1024")
            @test !haskey(suite, "PSE_organ_add_continue_1024")
            @test !haskey(suite, "PSE")
            @test !haskey(suite, "PSE_multirate_no_output_run")
            @test !haskey(suite, "PSE_hard_calls_zero")
            @test !haskey(suite, "PBP")
            @test !haskey(suite, "XPalm_run_100")
        end
    end
end

if benchmark_test_enabled("PlantBiophysics benchmark API smoke")
    @testset "PlantBiophysics benchmark API smoke" begin
        include(joinpath(@__DIR__, "..", "test-plantbiophysics.jl"))
        scenes = setup_benchmark_plantbiophysics_batch(; n=2)
        @test isnothing(benchmark_plantbiophysics_batch(scenes))
        model, nsteps = setup_plantbiophysics_multistep(; nsteps=2)
        simulation = benchmark_plantbiophysics_multistep(
            model,
            nsteps;
            outputs=:none,
        )
        @test current_step(simulation) == nsteps
        state = final_state(simulation)
        @test all(isfinite, (state.A, state.Gₛ, state.Tₗ, state.λE))
        retained_model, retained_steps = setup_plantbiophysics_multistep(; nsteps=2)
        retained = benchmark_plantbiophysics_multistep(
            retained_model,
            retained_steps;
            outputs=:all,
        )
        retained_state = final_state(retained)
        @test retained_state.A ≈ state.A
        @test retained_state.Gₛ ≈ state.Gₛ
        @test retained_state.Tₗ ≈ state.Tₗ
        @test retained_state.λE ≈ state.λE
        records = run_plantbiophysics_performance_profile(;
            nsteps=2,
            fanout_scenes=2,
            samples=2,
        )
        @test Set(record.stage for record in records) ==
              Set([
            "steady_state_no_retention",
            "steady_state_retain_all",
            "construction_only",
            "one_step_fanout",
        ])
        steady_records = filter(
            record -> record.scope == "one_setup_many_timesteps",
            records,
        )
        @test length(steady_records) == 2
        @test all(record.nscenes == 1 for record in steady_records)
        @test all(record.nsteps_per_scene == 2 for record in steady_records)
        @test all(record.total_model_steps == 2 for record in steady_records)
        @test all(record.samples == 2 for record in records)
        @test all(record.minimum_time_ns > 0 for record in records)
    end
end

if !isnothing(BENCHMARK_TEST_PATTERN) &&
   benchmark_test_enabled("PlantBiophysics benchmark performance")
    @testset "PlantBiophysics benchmark performance" begin
        isdefined(@__MODULE__, :run_plantbiophysics_performance_profile) ||
            include(joinpath(@__DIR__, "..", "test-plantbiophysics.jl"))
        output_path = get(
            ENV,
            "PSE_PLANTBIOPHYSICS_BENCHMARK_OUTPUT",
            joinpath(
                @__DIR__,
                "..",
                "results",
                "plantbiophysics-full-latest.csv",
            ),
        )
        samples = parse(
            Int,
            get(ENV, "PSE_PLANTBIOPHYSICS_BENCHMARK_SAMPLES", "10"),
        )
        nsteps = parse(
            Int,
            get(ENV, "PSE_PLANTBIOPHYSICS_BENCHMARK_STEPS", "8760"),
        )
        fanout_scenes = parse(
            Int,
            get(ENV, "PSE_PLANTBIOPHYSICS_FANOUT_SCENES", "100"),
        )
        records = write_plantbiophysics_performance_profile(
            output_path;
            nsteps=nsteps,
            fanout_scenes=fanout_scenes,
            samples=samples,
        )
        @test isfile(output_path)
        @test length(records) == 4
        @test only(
            record.nsteps_per_scene for record in records
            if record.stage == "steady_state_no_retention"
        ) == nsteps
        @test only(
            record.nscenes for record in records
            if record.stage == "one_step_fanout"
        ) == fanout_scenes
        @test all(record.samples == samples for record in records)
    end
end

if benchmark_test_enabled("XPalm benchmark API smoke")
    @testset "XPalm benchmark API smoke" begin
        include(joinpath(@__DIR__, "..", "test-xpalm.jl"))
        model, requests, _ = xpalm_default_param_create()
        simulation = PlantSimEngine.run!(model; steps=1, outputs=requests)
        @test current_step(simulation) == 1
        @test !isempty(xpalm_default_param_collect_outputs(simulation))
    end
end

if benchmark_test_enabled("XPalm reference oracle smoke")
    @testset "XPalm reference oracle smoke" begin
        isdefined(@__MODULE__, :xpalm_reference_param_create) ||
            include(joinpath(@__DIR__, "..", "test-xpalm.jl"))
        xpalm_root = dirname(dirname(pathof(XPalm)))
        reference_relpath = joinpath(
            "test", "references", "regression", XPALM_REFERENCE_BASELINE,
        )
        expected = xpalm_reference_full_cycle_expected_state()
        summary = only(CSV.File(joinpath(xpalm_root, reference_relpath, "summary.csv")))
        @test expected.current_step == summary.nsteps == 4160
        @test expected.phytomer_count == summary.final_phytomer_count
        @test expected.lai == summary.final_lai
        @test expected.ftsw == summary.final_ftsw
        historical_summary = only(CSV.File(joinpath(
            xpalm_root, "test", "references", "regression", "v0.6.1", "summary.csv",
        )))
        @test !xpalm_reference_state_matches(
            merge(expected, (lai=historical_summary.final_lai,)), expected,
        )

        # A newer checkout can retain earlier scientific references.
        mktempdir() do root
            for baseline in ("v0.7.0", "v0.7.0-lifecycle-dev", "v0.7.0-catchup-dev", "v0.8.0")
                mkpath(joinpath(root, "test", "references", "regression", baseline))
                @test _xpalm_reference_baseline(root) == baseline
            end
        end
        @test _xpalm_reference_identity("v0.8.0") == _xpalm_reference_identity("v0.7.0-lifecycle-dev")

        mktempdir() do fixture_root
            mkpath(joinpath(fixture_root, "0-data"))
            cp(joinpath(xpalm_root, "0-data", "meteo.csv"),
                joinpath(fixture_root, "0-data", "meteo.csv"))
            for baseline in unique(("v0.7.0", XPALM_REFERENCE_BASELINE))
                relative = joinpath("test", "references", "regression", baseline)
                isdir(joinpath(xpalm_root, relative)) || continue
                mkpath(joinpath(fixture_root, relative))
                for file in ("metadata.toml", "summary.csv", "trajectory_checkpoints.csv", "harvest_events.csv")
                    cp(joinpath(xpalm_root, relative, file), joinpath(fixture_root, relative, file))
                end
            end
            @test _xpalm_reference_baseline(fixture_root) == XPALM_REFERENCE_BASELINE
            @test xpalm_reference_full_cycle_expected_state(; xpalm_root=fixture_root) == expected
            historical = xpalm_reference_full_cycle_expected_state(;
                xpalm_root=fixture_root, baseline="v0.7.0")
            @test historical.current_step == expected.current_step == 4160
            @test_throws ErrorException xpalm_reference_full_cycle_expected_state(;
                xpalm_root=fixture_root, baseline="unreviewed")
            candidate_dir = joinpath(fixture_root, reference_relpath)
            if XPALM_REFERENCE_BASELINE != "v0.7.0"
                @test !xpalm_reference_state_matches(historical, expected)
                # Simulate an older checkout containing only the published data.
                inactive = joinpath(fixture_root, "inactive-reference")
                mv(candidate_dir, inactive)
                @test _xpalm_reference_baseline(fixture_root) == "v0.7.0"
                @test xpalm_reference_full_cycle_expected_state(; xpalm_root=fixture_root) == historical
                mv(inactive, candidate_dir)
            end
            metadata_path = joinpath(fixture_root, reference_relpath, "metadata.toml")
            metadata = TOML.parsefile(metadata_path)
            for (section, key, wrong_value) in (
                ("source", "baseline_id", "v0.6.1"),
                ("source", "release_state", metadata["source"]["release_state"] == "released" ? "unreleased" : "released"),
                ("source", "xpalm_commit", "unknown"),
                ("source", "parameter_source", "historical_parameters()"),
                ("source", "scientific_change_id", "unreviewed-change"),
                ("source", "predecessor_baseline", "unreviewed-predecessor"),
                ("stochastic_configuration", "sex_determination_seed", 2),
                ("inputs", "nsteps", 1000),
                ("inputs", "meteo_sha256", repeat("0", 64)),
            )
                changed_metadata = deepcopy(metadata)
                changed_metadata[section][key] = wrong_value
                open(metadata_path, "w") do io
                    TOML.print(io, changed_metadata)
                end
                @test_throws ErrorException xpalm_reference_full_cycle_expected_state(;
                    xpalm_root=fixture_root,
                )
            end
            open(metadata_path, "w") do io
                TOML.print(io, metadata)
            end
            for file in ("trajectory_checkpoints.csv", "harvest_events.csv", "summary.csv")
                path = joinpath(fixture_root, reference_relpath, file)
                original = read(path)
                write(path, [original; UInt8(0x0a)])
                @test_throws ErrorException xpalm_reference_full_cycle_expected_state(;
                    xpalm_root=fixture_root,
                )
                write(path, original)
            end
            summary_path = joinpath(fixture_root, reference_relpath, "summary.csv")
            changed_summary = CSV.read(summary_path, DataFrame)
            changed_summary.nsteps[1] -= 1
            CSV.write(summary_path, changed_summary)
            @test_throws ErrorException xpalm_reference_full_cycle_expected_state(;
                xpalm_root=fixture_root,
            )
        end
    end
end

if benchmark_test_enabled("XPalm performance measurement lifetime smoke")
    @testset "XPalm performance measurement lifetime smoke" begin
        isdefined(@__MODULE__, :_measure_performance_stage!) ||
            include(joinpath(@__DIR__, "..", "performance_regression.jl"))
        for use_factory in (false, true)
            calls = Ref(0)
            first_result = Ref{Any}(nothing)
            sample_results = WeakRef[]
            second_released_before_third = Ref(false)
            factory_payloads = WeakRef[]
            factory_released_before_third = Ref(false)
            operation = () -> begin
                calls[] += 1
                if calls[] == 3
                    GC.gc(true)
                    second_released_before_third[] = sample_results[2].value === nothing
                    factory_released_before_third[] = !use_factory ||
                        factory_payloads[1].value === nothing
                end
                local payload = Ref(calls[])
                if calls[] == 1
                    first_result[] = payload
                end
                push!(sample_results, WeakRef(payload))
                return payload
            end
            factory = () -> begin
                local held = Ref(0)
                push!(factory_payloads, WeakRef(held))
                return () -> begin
                    held[] += 1
                    operation()
                end
            end
            records = NamedTuple[]
            result = _measure_performance_stage!(
                operation, records, NamedTuple(), :smoke, :result_lifetime;
                samples=3, sample_factory=use_factory ? factory : nothing,
            )
            @test result === first_result[]
            @test result[] == 1
            @test calls[] == length(sample_results) == 3
            @test second_released_before_third[]
            @test factory_released_before_third[]
            metrics = Dict(row.metric => row.value for row in records)
            @test metrics["samples"] == 3
            @test metrics["minimum_time"] <= metrics["median_time"]
            @test metrics["minimum_time"] <= metrics["wall_time"]
            @test metrics["minimum_memory"] <= metrics["median_memory"]
            @test metrics["minimum_memory"] <= metrics["allocated"]
            @test metrics["minimum_allocations"] <= metrics["median_allocations"]
            @test metrics["minimum_allocations"] <= metrics["allocations"]
        end

        summarized_calls = Ref(0)
        transform_calls = Ref(0)
        raw_results = WeakRef[]
        prior_results_released = Bool[]
        summarized_operation = () -> begin
            GC.gc(true)
            push!(prior_results_released, all(ref -> ref.value === nothing, raw_results))
            summarized_calls[] += 1
            local payload = Ref(summarized_calls[])
            push!(raw_results, WeakRef(payload))
            return payload
        end
        summarized_records = NamedTuple[]
        summary = _measure_performance_stage!(
            summarized_operation, summarized_records, NamedTuple(), :smoke, :summary_lifetime;
            samples=3,
            result_transform=payload -> begin
                transform_calls[] += 1
                payload[]
            end,
        )
        @test summary == 1
        @test summarized_calls[] == 3
        @test transform_calls[] == 1
        @test all(prior_results_released)
        @test length(raw_results) == 3
        @test only(row.value for row in summarized_records if row.metric == "samples") == 3
    end
end

if benchmark_test_enabled("XPalm staged performance profile smoke")
    @testset "XPalm staged performance profile smoke" begin
        isdefined(@__MODULE__, :_measure_performance_stage!) ||
            include(joinpath(@__DIR__, "..", "performance_regression.jl"))
        metadata = _performance_metadata(; warmup_policy="metadata smoke")
        @test length(metadata.manifest_hash) == 64
        @test length(metadata.fixture_hash) == 64
        @test !isempty(metadata.hostname)
        @test !isempty(metadata.plantgeom_revision)
        result = run_xpalm_performance_profile(; profile=:smoke)
        @test result.no_output_state == result.reference_state
        @test result.small_state == result.reference_state
        @test result.all_output_state == result.reference_state
        @test result.reference_state.current_step == PERFORMANCE_SMOKE_STEPS
        @test any(
            row ->
                row.stage == "simulation_reference_outputs" &&
                    row.metric == "steps_executed" &&
                    row.value == PERFORMANCE_SMOKE_STEPS,
            result.records,
        )
        @test any(
            row ->
                row.stage == "initial_scene_compilation" &&
                    row.metric == "median_time",
            result.records,
        )
        @test any(
            row ->
                row.stage == "clean_steady_state_step" &&
                    row.metric == "median_time",
            result.records,
        )
        @test any(
            row ->
                row.stage == "simulation_small_outputs" &&
                    row.metric == "median_time",
            result.records,
        )
        @test any(
            row ->
                row.stage == "simulation_all_outputs" &&
                    row.metric == "median_time",
            result.records,
        )
        @test any(
            row ->
                row.stage == "collect_reference_outputs" &&
                    row.metric == "wall_time",
            result.records,
        )
        @test any(
            row ->
                row.stage == "simulation_reference_outputs" &&
                    row.metric == "median_time",
            result.records,
        )
        @test any(
            row ->
                row.stage == "simulation_reference_outputs" &&
                    row.metric == "minimum_allocations",
            result.records,
        )
        @test only(
            row.value for row in result.records
            if row.stage == "simulation_reference_outputs" &&
               row.metric == "samples"
        ) == PERFORMANCE_STATISTICAL_SAMPLES
        trial = BenchmarkTools.@benchmark 1 + 1 samples = 2 evals = 1
        group = BenchmarkTools.BenchmarkGroup()
        group["tiny"] = trial
        summary = _benchmark_summary_records(group, metadata)
        @test length(summary) == 1
        @test only(summary).benchmark == "tiny"
        @test only(summary).samples == 2
        @test only(summary).minimum_time_ns <= only(summary).median_time_ns
        @test only(summary).median_allocations == 0
    end
end

if !isnothing(BENCHMARK_TEST_PATTERN) &&
   benchmark_test_enabled("benchmark suite assembly smoke")
    @testset "benchmark suite assembly smoke" begin
        include(joinpath(@__DIR__, "..", "benchmarks.jl"))
        suite = SUITE[suite_name]
        @test haskey(suite, "PSE_hard_calls_zero")
        @test haskey(suite, "PSE_hard_calls_sparse")
        @test haskey(suite, "PSE_hard_calls_dense")
        @test haskey(suite, "PSE_compiled_hard_call_singular")
        @test haskey(suite, "PSE_compiled_hard_call_repeated")
        @test haskey(suite, "PSE_compiled_hard_call_nested")
        @test haskey(suite, "PSE_compiled_hard_call_many")
        @test haskey(suite, "PSE_compiled_hard_call_heterogeneous")
        @test haskey(suite, "PSE_compiled_hard_call_sampled_environment")
        @test haskey(suite, "PSE_compiled_hard_call_transient_environment")
        @test haskey(suite, "PSE_compiled_hard_call_nested_transient_environment")
        @test haskey(suite, "PSE_compiled_hard_call_published")
        @test haskey(suite, "PSE_lifecycle_small")
        @test haskey(suite, "PSE_lifecycle_large")
        @test haskey(
            suite,
            "PSE_lifecycle_immediate_hard_call",
        )
        @test haskey(suite, "PSE_multirate_no_output_run")
        @test haskey(suite, "PBP_multistep_no_outputs")
        @test haskey(suite, "PBP_multistep_all_outputs")
        @test haskey(suite, "PBP_construction")
        @test haskey(suite, "PBP_one_step_fanout")
        @test haskey(suite, "XPalm_small_outputs_100")
        @test haskey(suite, "XPalm_all_outputs_100")
    end
end

if !isnothing(BENCHMARK_TEST_PATTERN) &&
   benchmark_test_enabled("XPalm staged performance profile short")
    @testset "XPalm staged performance profile short" begin
        include(joinpath(@__DIR__, "..", "performance_regression.jl"))
        output_path = joinpath(
            @__DIR__,
            "..",
            "results",
            "xpalm-short-latest.csv",
        )
        result = write_xpalm_performance_profile(output_path; profile=:short)
        @test result.no_output_state == result.reference_state
        @test result.reference_state.current_step == PERFORMANCE_SHORT_STEPS
        @test isfile(output_path)
        @test any(
            row ->
                row.stage == "simulation_no_outputs" &&
                    row.metric == "execution_targets_visited",
            result.records,
        )
    end
end

if !isnothing(BENCHMARK_TEST_PATTERN) &&
   benchmark_test_enabled("XPalm staged performance profile medium")
    @testset "XPalm staged performance profile medium" begin
        include(joinpath(@__DIR__, "..", "performance_regression.jl"))
        output_path = joinpath(
            @__DIR__,
            "..",
            "results",
            "xpalm-medium-latest.csv",
        )
        result = write_xpalm_performance_profile(output_path; profile=:medium)
        @test result.no_output_state == result.reference_state
        @test result.reference_state.current_step == PERFORMANCE_MEDIUM_STEPS
        @test isfile(output_path)
        @test any(
            row ->
                row.stage == "simulation_no_outputs" &&
                    row.metric == "output_retention_reuses",
            result.records,
        )
    end
end

if !isnothing(BENCHMARK_TEST_PATTERN) &&
   benchmark_test_enabled("XPalm staged performance profile full")
    @testset "XPalm staged performance profile full" begin
        isdefined(@__MODULE__, :_measure_performance_stage!) ||
            include(joinpath(@__DIR__, "..", "performance_regression.jl"))
        output_path = joinpath(
            @__DIR__,
            "..",
            "results",
            "xpalm-full-latest.csv",
        )
        result = write_xpalm_performance_profile(output_path; profile=:full)
        @test result.no_output_state == result.reference_state
        @test xpalm_reference_state_matches(result.reference_state)
        @test isfile(output_path)
        @test any(
            row ->
                row.stage == "historical_end_to_end_reference" &&
                    row.metric == "wall_time",
            result.records,
        )
    end
end

if !isnothing(BENCHMARK_TEST_PATTERN) &&
   benchmark_test_enabled("XPalm full no-output performance")
    @testset "XPalm full no-output performance" begin
        include(joinpath(@__DIR__, "..", "performance_regression.jl"))
        _warmup_xpalm_performance!(PERFORMANCE_FULL_STEPS)
        metadata = _performance_metadata(;
            warmup_policy="unmeasured full-profile standard warmup",
        )
        records = NamedTuple[]
        output_path = joinpath(
            @__DIR__,
            "..",
            "results",
            "xpalm-full-no-output-latest.csv",
        )
        model, nsteps = _measure_performance_stage!(
            records,
            metadata,
            :full,
            :scene_construction_no_outputs,
            output_path,
        ) do
            xpalm_reference_model_create(; nsteps=PERFORMANCE_FULL_STEPS)
        end
        simulation = _measure_performance_stage!(
            records,
            metadata,
            :full,
            :simulation_no_outputs,
            output_path,
        ) do
            xpalm_reference_param_run(
                model,
                OutputRequest[],
                nsteps;
                outputs=:none,
            )
        end
        final_state = xpalm_reference_final_state(simulation)
        _record_xpalm_state!(
            records,
            metadata,
            :full,
            :final_state_no_outputs,
            final_state,
        )
        _checkpoint_performance_records(output_path, records)
        @test final_state.current_step == PERFORMANCE_FULL_STEPS
        @test final_state.phytomer_count == 344
        @test isfile(output_path)
    end
end

if !isnothing(BENCHMARK_TEST_PATTERN) &&
    benchmark_test_enabled("XPalm full warmed no-output performance")
    @testset "XPalm full warmed no-output performance" begin
        isdefined(@__MODULE__, :_measure_performance_stage!) ||
            include(joinpath(@__DIR__, "..", "performance_regression.jl"))
        @info "XPalm complete lifecycle warmup starting" steps=PERFORMANCE_FULL_STEPS
        warmup_model, warmup_steps =
            xpalm_reference_model_create(; nsteps=PERFORMANCE_FULL_STEPS)
        xpalm_reference_param_run(
            warmup_model,
            OutputRequest[],
            warmup_steps;
            outputs=:none,
        )
        @info "XPalm complete lifecycle warmup completed" peak_rss_bytes=Sys.maxrss()
        model, nsteps =
            xpalm_reference_model_create(; nsteps=PERFORMANCE_FULL_STEPS)
        metadata = _performance_metadata(;
            warmup_policy="unmeasured complete 4,160-day lifecycle run",
        )
        records = NamedTuple[]
        output_path = joinpath(
            @__DIR__,
            "..",
            "results",
            "xpalm-full-warmed-no-output-latest.csv",
        )
        simulation = _measure_performance_stage!(
            records,
            metadata,
            :full,
            :simulation_warmed_no_outputs,
            output_path,
        ) do
            xpalm_reference_param_run(
                model,
                OutputRequest[],
                nsteps;
                outputs=:none,
            )
        end
        final_state = xpalm_reference_final_state(simulation)
        _record_xpalm_state!(
            records,
            metadata,
            :full,
            :final_state_warmed_no_outputs,
            final_state,
        )
        _checkpoint_performance_records(output_path, records)
        wall_time = only(
            row.value for row in records
            if row.stage == "simulation_warmed_no_outputs" &&
               row.metric == "wall_time"
        )
        @test final_state.current_step == PERFORMANCE_FULL_STEPS
        @test final_state.phytomer_count == 344
        @test xpalm_reference_state_matches(final_state)
        @test wall_time <= 20.0
        @test isfile(output_path)
    end
end

if !isnothing(BENCHMARK_TEST_PATTERN) &&
   benchmark_test_enabled("XPalm full steady tail performance")
    @testset "XPalm full steady tail performance" begin
        include(joinpath(@__DIR__, "..", "performance_regression.jl"))
        _warmup_xpalm_performance!(PERFORMANCE_SHORT_STEPS)
        model, nsteps =
            xpalm_reference_model_create(; nsteps=PERFORMANCE_FULL_STEPS)
        tail_steps = 660
        simulation = xpalm_reference_param_run(
            model,
            OutputRequest[],
            nsteps - tail_steps;
            outputs=:none,
        )
        GC.gc()
        measurement = @timed PlantSimEngine.continue!(
            simulation;
            steps=tail_steps,
        )
        output_path = joinpath(
            @__DIR__,
            "..",
            "results",
            "xpalm-full-steady-tail-latest.csv",
        )
        CSV.write(
            output_path,
            DataFrame(
                metric=["wall_time", "allocated", "gc_time"],
                value=[
                    measurement.time,
                    measurement.bytes,
                    measurement.gctime,
                ],
            ),
        )
        @test current_step(simulation) == PERFORMANCE_FULL_STEPS
        @test isfile(output_path)
    end
end

if !isnothing(BENCHMARK_TEST_PATTERN) &&
   benchmark_test_enabled("XPalm allocation profile short")
    @testset "XPalm allocation profile short" begin
        include(joinpath(@__DIR__, "..", "performance_regression.jl"))
        _warmup_xpalm_performance!(PERFORMANCE_SHORT_STEPS)
        model, nsteps =
            xpalm_reference_model_create(; nsteps=PERFORMANCE_SHORT_STEPS)
        Profile.Allocs.clear()
        simulation = Profile.Allocs.@profile sample_rate = 0.01 xpalm_reference_param_run(
            model,
            OutputRequest[],
            nsteps;
            outputs=:none,
        )
        allocation_results = Profile.Allocs.fetch()
        pse_root = dirname(dirname(@__DIR__))
        xpalm_root = dirname(dirname(pathof(XPalm)))
        totals = Dict{
            Tuple{String,String,Int,String,String},
            Tuple{Int,Int},
        }()
        for allocation in allocation_results.allocs
            frame_index = findfirst(allocation.stacktrace) do frame
                file = string(frame.file)
                occursin(pse_root, file) || occursin(xpalm_root, file)
            end
            isnothing(frame_index) && continue
            frame = allocation.stacktrace[frame_index]
            file = string(frame.file)
            source = occursin(pse_root, file) ? "PlantSimEngine" : "XPalm"
            key = (
                source,
                file,
                frame.line,
                string(frame.func),
                string(allocation.type),
            )
            count, bytes = get(totals, key, (0, 0))
            totals[key] = (count + 1, bytes + allocation.size)
        end
        rows = [
            (
                source=first(key),
                file=key[2],
                line=key[3],
                function_name=key[4],
                allocation_type=key[5],
                sampled_allocations=first(value),
                sampled_bytes=last(value),
                sample_rate=0.01,
            )
            for (key, value) in totals
        ]
        sort!(rows; by=row -> row.sampled_bytes, rev=true)
        output_path = joinpath(
            @__DIR__,
            "..",
            "results",
            "xpalm-allocations-short-latest.csv",
        )
        CSV.write(output_path, DataFrame(rows))
        @test current_step(simulation) == PERFORMANCE_SHORT_STEPS
        @test !isempty(rows)
        @test isfile(output_path)
    end
end

if !isnothing(BENCHMARK_TEST_PATTERN) &&
   benchmark_test_enabled("XPalm CPU profile medium")
    @testset "XPalm CPU profile medium" begin
        include(joinpath(@__DIR__, "..", "performance_regression.jl"))
        _warmup_xpalm_performance!(PERFORMANCE_MEDIUM_STEPS)
        model, nsteps =
            xpalm_reference_model_create(; nsteps=PERFORMANCE_MEDIUM_STEPS)
        Profile.clear()
        simulation = Profile.@profile xpalm_reference_param_run(
            model,
            OutputRequest[],
            nsteps;
            outputs=:none,
        )
        output_path = joinpath(
            @__DIR__,
            "..",
            "results",
            "xpalm-cpu-medium-latest.txt",
        )
        open(output_path, "w") do io
            Profile.print(
                io;
                format=:flat,
                sortedby=:count,
                C=false,
                combine=true,
            )
        end
        @test current_step(simulation) == PERFORMANCE_MEDIUM_STEPS
        @test isfile(output_path)
    end
end

if !isnothing(BENCHMARK_TEST_PATTERN) &&
   benchmark_test_enabled("XPalm CPU profile full")
    @testset "XPalm CPU profile full" begin
        include(joinpath(@__DIR__, "..", "performance_regression.jl"))
        _warmup_xpalm_performance!(PERFORMANCE_FULL_STEPS)
        model, nsteps =
            xpalm_reference_model_create(; nsteps=PERFORMANCE_FULL_STEPS)
        profiled_steps = 660
        simulation = xpalm_reference_param_run(
            model,
            OutputRequest[],
            nsteps - profiled_steps;
            outputs=:none,
        )
        Profile.clear()
        Profile.@profile PlantSimEngine.continue!(
            simulation;
            steps=profiled_steps,
        )
        output_path = joinpath(
            @__DIR__,
            "..",
            "results",
            "xpalm-cpu-full-latest.txt",
        )
        open(output_path, "w") do io
            Profile.print(
                io;
                format=:flat,
                sortedby=:count,
                C=false,
                combine=true,
            )
        end
        @test current_step(simulation) == PERFORMANCE_FULL_STEPS
        @test isfile(output_path)
    end
end
