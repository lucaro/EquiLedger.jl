using Test
include(joinpath(@__DIR__, "..", "src", "EquiLedger.jl"))
using .EquiLedger
const EL = EquiLedger

function credit_fixture(f; reroute=false, fractional=false)
    mktempdir() do dir
        papers = fractional ? "p1,4\np2,4\np3,1\n" : "p1,2\np2,2\np3,1\n"
        authorships = fractional ? "a,p1\ne1,p1\ne2,p1\ne3,p1\na,p2\ne4,p2\ne5,p2\ne6,p2\ne7,p3\n" :
            "a,p1\nb,p1\n$(reroute ? "b" : "e1"),p2\ne2,p2\ne3,p3\n"
        write(joinpath(dir,"papers.csv"), "paper_id,num_authors\n" * papers)
        write(joinpath(dir,"reviewers.csv"), "reviewer_id,kind,cap_override\na,author,\nb,author,\nv,volunteer,\n")
        write(joinpath(dir,"authorships.csv"), "reviewer_id,paper_id\n" * authorships)
        write(joinpath(dir,"affinity.csv"), "reviewer_id,paper_id,score\na,p3,1\nb,p3,1\nv,p1,1\nv,p2,1\n")
        cfg = Config(n=1, volunteer_target=1, rho=0.0)
        I = load_instance(dir,cfg)
        # v is at capacity. For the blocked fixture b fully occupies p1's
        # credit budget. Reroute permits b to move that credit to authored p2.
        x = fractional ? Dict((3,1)=>1.0) : Dict((2,3)=>1.0,(3,1)=>1.0)
        z = fractional ? Dict{Tuple{Int,Int},Float64}() : Dict((2,1)=>1.0)
        s = fractional ? [0.0,1.0,1.0] : [0.0,1.0,0.0]
        # a can fill p2 but cannot credit it: a authored p1, not p2.
        if !fractional
            I.aff_edges_rev[1] = [(2,1.0)]
        end
        source = EL.Solution(x,z,s,NaN,"HEURISTIC_FEASIBLE",0.0,0.0,
                             Dict{String,Float64}(),zeros(3))
        f(I,cfg,source)
    end
end

@testset "Credit-aware author roots" begin
    credit_fixture(;reroute=true) do I,cfg,source
        @test isempty(verify_solution(I,cfg,source; require_certification=false))
        @test sum(EL.repair_coverage(I,cfg,source; seconds=10).s) == 1
        repaired = EL.repair_coverage(I,cfg,source; seconds=10,author_roots=true)
        @test sum(repaired.s) == 0
        @test get(repaired.z,(1,1),0.0) ≈ 1.0
        @test get(repaired.z,(2,2),0.0) ≈ 1.0
        @test repaired.status == "HEURISTIC_FEASIBLE"
        @test isempty(verify_solution(I,cfg,repaired; require_certification=false))
        @test source.z == Dict((2,1)=>1.0)
        @test length(source.x) == 2
        @test sum(source.s) == 1
        unchanged = EL.repair_coverage(I,cfg,source; seconds=0,author_roots=true)
        @test unchanged.x == source.x && unchanged.z == source.z
        blocked = deepcopy(I); push!(blocked.conflicted,(1,2))
        @test sum(EL.repair_coverage(blocked,cfg,source; seconds=10,author_roots=true).s) == 1
    end
    credit_fixture() do I,cfg,source
        @test I.upper[1] == 1 # load band permits increase, credit cap does not
        repaired = EL.repair_coverage(I,cfg,source; seconds=10,author_roots=true)
        @test repaired.x == source.x && repaired.z == source.z
        @test isempty(verify_solution(I,cfg,repaired; require_certification=false))
    end
    credit_fixture(;fractional=true) do I,cfg,source
        # One committed review occupies half of each authored-paper slot.
        # Adding one integer review needs both remaining fractional slots.
        I.ledger_capacity[1] = 1.0
        source.z[(1,1)] = 0.5; source.z[(1,2)] = 0.5
        @test isempty(verify_solution(I,cfg,source; require_certification=false))
        repaired = EL.repair_coverage(I,cfg,source; seconds=10,author_roots=true)
        @test sum(repaired.s) == 1
        @test isempty(verify_solution(I,cfg,repaired; require_certification=false))
        @test source.z == Dict((1,1)=>0.5,(1,2)=>0.5)
    end
end
