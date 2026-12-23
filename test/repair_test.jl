using Test
include(joinpath(@__DIR__, "..", "src", "EquiLedger.jl"))
using .EquiLedger
const EL = EquiLedger
@testset "Volunteer-rooted augmenting paths" begin
    mktempdir() do dir
        write(joinpath(dir,"papers.csv"), "paper_id,num_authors\np1,1\np2,1\np3,1\n")
        write(joinpath(dir,"reviewers.csv"), "reviewer_id,kind,cap_override\nv1,volunteer,\nv2,volunteer,\nv3,volunteer,\n")
        write(joinpath(dir,"authorships.csv"), "reviewer_id,paper_id\ne1,p1\ne2,p2\ne3,p3\n")
        write(joinpath(dir,"affinity.csv"), "reviewer_id,paper_id,score\nv1,p1,1\nv2,p1,1\nv2,p2,1\nv3,p2,1\nv3,p3,1\n")
        cfg = Config(n=1, volunteer_target=1, rho=0.0)
        I = load_instance(dir,cfg)
        # Only v1 is free; reaching p3 requires moving both v2 and v3.
        sol = EL.Solution(Dict((2,1)=>1.0,(3,2)=>1.0), Dict{Tuple{Int,Int},Float64}(),
            [0.0,0.0,1.0], NaN,"TIME_LIMIT",0.0,0.0,Dict{String,Float64}(),zeros(3))
        repaired = EL.repair_coverage(I,cfg,sol; seconds=10.0)
        @test length(repaired.x) == 3
        @test sum(repaired.s) == 0
        @test repaired.status == "HEURISTIC_FEASIBLE"
        @test isempty(verify_solution(I,cfg,repaired; require_certification=false))
        @test length(sol.x) == 2 # never mutate source checkpoint
        blocked = deepcopy(I)
        push!(blocked.conflicted,(3,3))
        nochange = EL.repair_coverage(blocked,cfg,sol; seconds=10.0)
        @test length(nochange.x) == 2
        @test isempty(verify_solution(blocked,cfg,nochange; require_certification=false))
        @test_throws ErrorException EL.repair_coverage(I,cfg,sol; seconds=-1.0)
    end
end

@testset "Feasibility-only credit witness" begin
    mktempdir() do dir
        write(joinpath(dir,"papers.csv"),"paper_id,num_authors\np1,1\np2,1\n")
        write(joinpath(dir,"reviewers.csv"),"reviewer_id,kind,cap_override\na,author,\nv,volunteer,\n")
        write(joinpath(dir,"authorships.csv"),"reviewer_id,paper_id\na,p1\ne,p2\n")
        write(joinpath(dir,"affinity.csv"),"reviewer_id,paper_id,score\na,p2,1\nv,p1,1\n")
        cfg=Config(n=1,volunteer_target=1,rho=0.0)
        I=load_instance(dir,cfg)
        z,status,obj,outside=EL.balance_credits(I,cfg,[1,1]; feasibility_only=true)
        @test status == "OPTIMAL"
        @test z[(1,1)] ≈ 1.0
        @test obj == 0.0 # feasibility objective, not a balanced-credit claim
        sol=EL.Solution(Dict((1,2)=>1.0,(2,1)=>1.0),z,zeros(2),NaN,
            "HEURISTIC_FEASIBLE",0.0,0.0,Dict{String,Float64}(),outside)
        @test isempty(verify_solution(I,cfg,sol; require_certification=false))
        z,status,_,_=EL.balance_credits(I,cfg,[2,0]; feasibility_only=true)
        @test z === nothing
        @test status == "INFEASIBLE"
    end
end

@testset "Full coverage gate rejects Hall bottleneck" begin
    mktempdir() do dir
        write(joinpath(dir,"papers.csv"),"paper_id,num_authors\np1,1\np2,1\np3,1\n")
        write(joinpath(dir,"reviewers.csv"),"reviewer_id,kind,cap_override\nv1,volunteer,\nv2,volunteer,\nv3,volunteer,\n")
        write(joinpath(dir,"authorships.csv"),"reviewer_id,paper_id\ne1,p1\ne2,p2\ne3,p3\n")
        write(joinpath(dir,"affinity.csv"),"reviewer_id,paper_id,score\nv1,p1,1\nv1,p2,1\nv2,p3,1\nv3,p3,1\n")
        cfg=Config(n=1,volunteer_target=1,rho=0.0)
        I=load_instance(dir,cfg)
        @test feasibility_report(I,cfg)["verdict"] == "NOT_PROVED"
        @test EL.solve_coverage_flow(I,cfg; feasibility_only=true).status == "INFEASIBLE"
    end
end
