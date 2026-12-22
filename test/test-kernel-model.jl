module KernelModelTests
using PlantSimEngine, Dates, Test
import KernelAbstractions
const PSE = PlantSimEngine

PSE.@process "kernel_balance" verbose=false
PSE.@process "kernel_response" verbose=false
PSE.@process "kernel_factor" verbose=false

struct Balance <: AbstractKernel_BalanceModel end
struct Response <: AbstractKernel_ResponseModel end
struct Factor <: AbstractKernel_FactorModel
    rate::Float32
end
struct Fixed <: AbstractKernel_FactorModel
    rate::Float32
end

const capture = Ref{Any}()
PSE.inputs_(::Union{Balance,Response,Factor,Fixed}) = NamedTuple()
PSE.outputs_(::Balance) = (value=0f0, count=0)
PSE.outputs_(::Union{Response,Factor,Fixed}) = (value=0f0,)

function PSE.run!(::Balance, status, env, constants, ctx)
    ctx isa PSE.RunContext && (capture[] = ctx)
    for i in 1:2
        run_call!(ctx, :response; sampled_environment=env, publish=false)
        status.count += 1
    end
    return nothing
end
function PSE.run!(::Response, status, env, constants, ctx)
    factor = call_model(ctx, :factor)
    run_call!(ctx, :factor; sampled_environment=env, publish=false)
    status.value += factor.rate
    return nothing
end
function PSE.run!(factor::Factor, status, env, constants, ctx)
    status.value += factor.rate * env.T
    return nothing
end
function PSE.run!(factor::Fixed, status, env, constants, ctx)
    status.value = factor.rate
    return nothing
end

function tree(law)
    response = PSE.KernelModel(Response(); factor=PSE.KernelModel(law))
    return PSE.KernelModel(Balance(); response)
end

@testset "Kernel models specialize the ordinary model methods" begin
    initial = (value=0f0, count=Int32(0))
    climate = (T=3f0,)
    names = Val((:count, :value))
    for (law, expected) in ((Factor(2f0), 16f0), (Fixed(2f0), 4f0))
        model = tree(law)
        @test isbits(model)
        output = @inferred PSE.kernel_step(model, initial, climate, nothing, names)
        @test output === (count=Int32(2), value=expected)
        @test initial === (value=0f0, count=Int32(0))
    end
    # Exercise the generic launch in CI using the KernelAbstractions CPU backend.
    rows = [(model=tree(Factor(k)), status=initial, environment=climate) for k in (1f0, 2f0, 3f0)]
    outputs = fill((count=Int32(0), value=0f0), length(rows))
    @test PSE.run_kernel!(outputs, rows, nothing, names; workgroupsize=2) === outputs
    @test getproperty.(outputs, :value) == [8f0, 16f0, 24f0]
    @test all(row -> row.status === initial, rows)
    @test_throws DimensionMismatch PSE.run_kernel!(outputs[1:2], rows, nothing, names)
    ctx = PSE.KernelContext(tree(Factor(2f0)).calls, initial, nothing)
    @test_throws ArgumentError run_call!(ctx, :response; sampled_environment=climate, publish=true)
end

@testset "Host trials preserve the identity of nested hard calls" begin
    scene = CompositeModel(Object(:leaf; scale=:Leaf); applications=(
        ModelSpec(Balance(); name=:balance, on=One(scale=:Leaf),
            calls=(response=One(within=Self(), application=:response),)),
        ModelSpec(Response(); name=:response, on=One(scale=:Leaf),
            calls=(factor=One(within=Self(), application=:factor),)),
        ModelSpec(Factor(2f0); name=:factor, on=One(scale=:Leaf)),
    ), environment=(T=3f0, duration=Hour(1)))
    sim = run!(scene; outputs=:all)
    ctx = capture[]
    @test final_state(sim, :leaf).value == 16f0
    @test isnothing(PSE.local_trial(ctx, :missing))
    response = PSE.local_trial(ctx, :response)
    @test response.model isa Response
    factor = PSE.local_trial(response, :factor)
    @test factor.model === Factor(2f0)
    @test factor.status.value == 16f0
    pending = evaluate_call!(ctx, :response; sampled_environment=(T=1f0,))
    PSE.record_trial!(factor)
    @test_throws ArgumentError accept_call!(pending)

    # A barrier can replace the compiled runtime while retaining the leaf.
    register_object!(scene, Object(:branch; scale=:Branch))
    continue!(sim)
    current = PSE.local_trial(capture[], :response)
    @test !isnothing(current)
    @test PSE.local_trial(current, :factor).model === Factor(2f0)
end

end
