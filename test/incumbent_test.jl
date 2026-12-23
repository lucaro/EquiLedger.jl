using Test
include(joinpath(@__DIR__, "..", "src", "EquiLedger.jl"))
using .EquiLedger
const EL = EquiLedger
@testset "Bounded acceptance is not policy relaxation" begin
    cfg = Config(; allow_bounded_stages=true, stage_relative_gap=0.001)
    decision(status, feasible, incumbent, bound, coverage=false) =
        EL.accept_stage(status, feasible, incumbent, bound, coverage, cfg)
    @test !decision("TIME_LIMIT", true, 4436.0, 0.0, true)
    @test decision("TIME_LIMIT", true, 0.0, 0.0, true)
    @test !decision("TIME_LIMIT", false, 0.0, 0.0, true)
    @test !decision("TIME_LIMIT", true, 0.0, NaN, true)
    @test !decision("TIME_LIMIT", true, 1.0, 0.0, true)
    @test decision("TIME_LIMIT", true, 1000.0, 1000.5)
    @test !decision("TIME_LIMIT", true, 1000.0, 1010.0)
    @test !EL.accept_stage("TIME_LIMIT", true, 0.0, 0.0, true, Config())
end

@testset "Checkpoint roundtrip and independent verification" begin
    mktempdir() do dir
        write(joinpath(dir, "papers.csv"), "paper_id,num_authors\np1,1\np2,1\n")
        write(joinpath(dir, "reviewers.csv"), "reviewer_id,kind,cap_override\na,author,\nv,volunteer,\n")
        write(joinpath(dir, "authorships.csv"), "reviewer_id,paper_id\na,p1\ne,p2\n")
        write(joinpath(dir, "affinity.csv"), "reviewer_id,paper_id,score\na,p2,0.9\nv,p1,0.8\nv,p2,0.7\n")
        cfg = Config(n=1, volunteer_target=1, allow_bounded_stages=true)
        I = load_instance(dir, cfg)
        sol = solve_instance!(I, cfg)
        @test sol.status == "OPTIMAL"
        @test isempty(verify_solution(I, cfg, sol))
        # A status change models a returned incumbent, not a fabricated solver proof.
        timed = EL.Solution(copy(sol.x), copy(sol.z), copy(sol.s), sol.objective,
            "TIME_LIMIT", sol.build_time, sol.solve_time, copy(sol.metrics), copy(sol.unattributed))
        @test !isempty(verify_solution(I, cfg, timed))
        @test isempty(verify_solution(I, cfg, timed; require_certification=false))
        path = EL.write_incumbent_checkpoint(I, cfg, timed, joinpath(dir, "checkpoint"))
        @test occursin("certified = false", read(joinpath(dirname(path), "incumbent.toml"), String))
        cfg.warm_start_path = path
        again = solve_instance!(I, cfg)
        @test again.status == "OPTIMAL"
        @test again.metrics["warm_start_pairs"] == length(sol.x)
        @test isempty(verify_solution(I, cfg, again))
        @test again.metrics["affinity"] ≈ sol.metrics["affinity"]
        key = first(keys(timed.x))
        timed.x[key] = 0.5
        @test !isempty(verify_solution(I, cfg, timed; require_certification=false))
        @test_throws ErrorException EL.write_incumbent_checkpoint(I, cfg, timed, joinpath(dir, "bad"))
        timed.x[key] = 1.0
        timed.s[1] = NaN
        @test !isempty(verify_solution(I, cfg, timed; require_certification=false))
        timed.s[1] = 0.0
        timed.z[(1,1)] = -1.0
        @test !isempty(verify_solution(I, cfg, timed; require_certification=false))
        for rows in ("a,p1\n", "missing,p1\n", "a,p2\na,p2\n", "v,p9\n")
            write(path, "reviewer_id,paper_id\n" * rows)
            @test_throws ErrorException solve_instance!(I, cfg)
        end
    end
end
