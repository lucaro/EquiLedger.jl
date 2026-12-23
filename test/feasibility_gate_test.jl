include(joinpath(@__DIR__, "..", "src", "EquiLedger.jl"))
using .EquiLedger, Test, TOML

# Minimal reproducer: one author with debt above the cap. a1 is the sole
# author of p1 at n=4, so debt 4 > global_cap 2. The fixture must otherwise be
# feasible: a1 keeps 4 candidate papers (>= pinned load 2), every paper has 9
# volunteer candidates (>= n), and aggregate capacity 20 covers 5*4=20 exactly.
function debt_above_cap_fixture(dir)
    write(joinpath(dir, "papers.csv"),
          "paper_id,num_authors\np1,1\np2,1\np3,1\np4,1\np5,1\n")
    write(joinpath(dir, "reviewers.csv"),
          "reviewer_id,kind,cap_override\na1,author,\n" *
          join(["v$i,volunteer," for i in 1:9], "\n") * "\n")
    write(joinpath(dir, "authorships.csv"), "reviewer_id,paper_id\na1,p1\n")
    rows = ["reviewer_id,paper_id,score"]
    for p in 2:5; push!(rows, "a1,p$p,1"); end
    for v in 1:9, p in 1:5; push!(rows, "v$v,p$p,1"); end
    write(joinpath(dir, "affinity.csv"), join(rows, "\n") * "\n")
    write(joinpath(dir, "conflicts.csv"), "reviewer_id,paper_id\n")
end

@testset "Debt above cap policy" begin
    mktempdir() do dir
        debt_above_cap_fixture(dir)
        # Default: inverted band stays visible -> gate proves IMPOSSIBLE.
        cfg = Config(n=4, global_cap=2)
        I = load_instance(dir, cfg)
        @test I.lower[1] == 4 && I.upper[1] == 2
        report = EquiLedger.feasibility_report(I, cfg)
        @test report["verdict"] == "IMPOSSIBLE"
        # Cap-wins policy: author pinned to cap (2 of 4 candidates), gate
        # verifies via the zero-objective flow.
        cfg2 = Config(n=4, global_cap=2, respect_cap_over_minimum=true)
        I2 = load_instance(dir, cfg2)
        @test I2.lower[1] == 2 && I2.upper[1] == 2
        out = joinpath(dir, "out")
        report2 = EquiLedger.run_feasibility_check(dir, out; cfg=cfg2)
        @test report2["verdict"] == "FEASIBLE"
        @test report2["authors_pinned_to_cap"] == 1
        @test TOML.parsefile(joinpath(out, "feasibility.toml"))["verdict"] == "FEASIBLE"
    end
end

@testset "Feasibility gate" begin
    mktempdir() do dir
        write(joinpath(dir, "papers.csv"), "paper_id,num_authors\np1,1\np2,1\np3,1\n")
        write(joinpath(dir, "reviewers.csv"),
              "reviewer_id,kind,cap_override\nv1,volunteer,\nv2,volunteer,\nv3,volunteer,\n")
        write(joinpath(dir, "authorships.csv"), "reviewer_id,paper_id\n")
        write(joinpath(dir, "affinity.csv"),
              "reviewer_id,paper_id,score\nv1,p1,1\nv1,p2,1\nv2,p1,1\nv2,p2,1\nv3,p3,1\n")
        write(joinpath(dir, "conflicts.csv"), "reviewer_id,paper_id\n")
        # rho=0.5 keeps (1+rho)*n integral (3.0) at n=2; the flow guard would
        # otherwise correctly decline verification (capacity 2.5 at rho=0.25).
        cfg = Config(n=2, rho=0.5)
        I = load_instance(dir, cfg)
        report = EquiLedger.feasibility_report(I, cfg)
        @test report["verdict"] == "IMPOSSIBLE"
        @test report["papers_with_fewer_than_n_candidates"] == 1
        @test !isempty(report["problems"])
        # feasible instance -> gate verifies via zero-objective flow
        # (every paper needs >= n candidates: p1 v1/v2, p2 v1/v2/v3, p3 v2/v3)
        write(joinpath(dir, "affinity.csv"),
              "reviewer_id,paper_id,score\nv1,p1,1\nv1,p2,1\nv2,p1,1\nv2,p2,1\nv2,p3,1\nv3,p2,1\nv3,p3,1\n")
        I2 = load_instance(dir, cfg)
        out = joinpath(dir, "out")
        report2 = EquiLedger.run_feasibility_check(dir, out; cfg=cfg)
        @test report2["verdict"] == "FEASIBLE"
        @test report2["flow_status"] == "FEASIBLE"
        @test isfile(joinpath(out, "feasibility.toml"))
        @test TOML.parsefile(joinpath(out, "feasibility.toml"))["verdict"] == "FEASIBLE"
        # impossible instance -> gate proves it before invoking the solver
        write(joinpath(dir, "affinity.csv"),
              "reviewer_id,paper_id,score\nv1,p1,1\nv2,p1,1\n")
        out2 = joinpath(dir, "out2")
        report3 = EquiLedger.run_feasibility_check(dir, out2; cfg=cfg)
        @test report3["verdict"] == "IMPOSSIBLE"
        @test !haskey(report3, "flow_status")
        @test isfile(joinpath(out2, "feasibility.txt"))
    end
end
