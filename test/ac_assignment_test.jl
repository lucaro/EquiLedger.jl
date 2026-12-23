include(joinpath(@__DIR__, "..", "src", "EquiLedger.jl"))
using .EquiLedger
using Test, TOML

@testset "Area Chair (AC) assignment: load balance, track purity, track similarity, and author diversification" begin
    d = mktempdir()
    # 6 papers across 3 tracks:
    # Track T1: p1, p2
    # Track T2: p3, p4 (highly similar to T1: 0.9)
    # Track T3: p5, p6 (dissimilar to T1/T2: 0.1)
    # 2 Area Chairs: ac1, ac2 (target load = 6 / 2 = 3.0 each)
    open(joinpath(d, "papers.csv"), "w") do io
        println(io, "paper_id,num_authors,track_id")
        println(io, "p1,1,T1")
        println(io, "p2,1,T1")
        println(io, "p3,1,T2")
        println(io, "p4,1,T2")
        println(io, "p5,1,T3")
        println(io, "p6,1,T3")
    end
    open(joinpath(d, "area_chairs.csv"), "w") do io
        println(io, "ac_id,cap_override")
        println(io, "ac1,")
        println(io, "ac2,")
    end
    # authorships: author_x wrote both p3 and p4; ac1 authored p6 (so ac1 cannot take p6)
    open(joinpath(d, "authorships.csv"), "w") do io
        println(io, "reviewer_id,paper_id")
        println(io, "author_a,p1")
        println(io, "author_b,p2")
        println(io, "author_x,p3")
        println(io, "author_x,p4")
        println(io, "author_c,p5")
        println(io, "ac1,p6")
    end
    # track_affinities.csv: T1 <-> T2 = 0.9, T2 <-> T3 = 0.85, T1 <-> T3 = 0.05
    open(joinpath(d, "track_affinities.csv"), "w") do io
        println(io, "track_1,track_2,similarity")
        println(io, "T1,T2,0.90")
        println(io, "T2,T3,0.85")
        println(io, "T1,T3,0.05")
    end
    # Affinities:
    # ac1 is strong on T1 (p1, p2) and decent on T2 (p3, p4) and T3 (p5), self-authored p6
    # ac2 is strong on T3 (p5, p6) and decent on T2 (p3, p4) and T1 (p1, p2)
    # Because each AC needs 3 papers and each track only has 2 papers:
    # - ac1 should take T1 (p1, p2) + 1 paper from T2 (similarity 0.90 to T1, NOT T3 which is 0.05)
    # - ac2 should take T3 (p5, p6) + the other 1 paper from T2 (similarity 0.85 to T3)
    # - Doing so also splits p3 and p4 (both by author_x) across ac1 and ac2, so shared_author_pairs == 0!
    open(joinpath(d, "affinity.csv"), "w") do io
        println(io, "ac_id,paper_id,score")
        println(io, "ac1,p1,0.95")
        println(io, "ac1,p2,0.94")
        println(io, "ac1,p3,0.82")
        println(io, "ac1,p4,0.80")
        println(io, "ac1,p5,0.88")
        println(io, "ac2,p1,0.75")
        println(io, "ac2,p2,0.75")
        println(io, "ac2,p3,0.80")
        println(io, "ac2,p4,0.81")
        println(io, "ac2,p5,0.93")
        println(io, "ac2,p6,0.96")
    end

    cfg = Config(n=1, delta=0.0, global_cap=5, quality_loss=0.05)
    I, sol, errs = run_ac_pipeline(d, joinpath(d, "out"); cfg=cfg, repair_seconds=5.0, polish_seconds=5.0)
    @test isempty(errs)
    @test sum(sol.s) == 0.0
    @test length(sol.x) == 6
    # ac1 cannot be assigned p6 (self-authored)
    @test !haskey(sol.x, (1, 6))
    # Both ACs get exactly 3 papers (balanced load)
    loads = [count(k -> k[1] == r, keys(sol.x)) for r in 1:2]
    @test loads == [3, 3]
    # ac1 gets p1, p2 (T1) and one of {p3, p4} (T2), NOT p5 (T3, dissimilarity 0.95 vs 0.10)
    @test haskey(sol.x, (1, 1)) && haskey(sol.x, (1, 2))
    @test !haskey(sol.x, (1, 5))
    # ac2 gets p5, p6 (T3) and the other of {p3, p4} (T2)
    @test haskey(sol.x, (2, 5)) && haskey(sol.x, (2, 6))
    # Because p3 and p4 are split between ac1 and ac2, no AC has 2 papers by author_x
    @test sol.metrics["ac_shared_author_pairs"] == 0.0
    @test sol.metrics["ac_extra_tracks"] == 2.0
    @test isapprox(sol.metrics["ac_track_dissimilarity"], (1.0 - 0.90) + (1.0 - 0.85); atol=1e-6)

    # Check output files exist and are populated
    out = joinpath(d, "out")
    for fname in ("assignments.csv", "ac_loads.csv", "paper_quality.csv", "track_summary.csv", "summary.txt", "report.pdf")
        @test isfile(joinpath(out, fname))
        @test filesize(joinpath(out, fname)) > 0
    end
end

@testset "Area Chair single-track purity and CLI `./equiledger ac`" begin
    d = mktempdir()
    # 4 papers: 2 in T1 (p1, p2), 2 in T2 (p3, p4), 2 ACs (ac1, ac2), target load = 2 each
    # Craft affinities where greedy / unpolished assignment might mix tracks,
    # and verify the AC solver achieves 100% single-track purity (0 extra tracks).
    open(joinpath(d, "papers.csv"), "w") do io
        println(io, "paper_id,num_authors,track_id")
        println(io, "p1,1,T1")
        println(io, "p2,1,T1")
        println(io, "p3,1,T2")
        println(io, "p4,1,T2")
    end
    open(joinpath(d, "reviewers.csv"), "w") do io
        println(io, "reviewer_id,kind,cap_override")
        println(io, "ac1,volunteer,")
        println(io, "ac2,volunteer,")
    end
    open(joinpath(d, "authorships.csv"), "w") do io
        println(io, "reviewer_id,paper_id")
        println(io, "ext1,p1")
        println(io, "ext2,p2")
        println(io, "ext3,p3")
        println(io, "ext4,p4")
    end
    open(joinpath(d, "affinity.csv"), "w") do io
        println(io, "reviewer_id,paper_id,score")
        println(io, "ac1,p1,0.95")
        println(io, "ac1,p2,0.88")
        println(io, "ac1,p3,0.91")
        println(io, "ac1,p4,0.85")
        println(io, "ac2,p1,0.86")
        println(io, "ac2,p2,0.90")
        println(io, "ac2,p3,0.92")
        println(io, "ac2,p4,0.94")
    end

    out = joinpath(d, "ac_cli_out")
    cli = joinpath(@__DIR__, "..", "equiledger")
    run(`$cli ac $d $out --n 1 --repair-seconds 3 --polish-seconds 3`)
    @test isfile(joinpath(out, "assignments.csv"))
    @test isfile(joinpath(out, "ac_loads.csv"))
    @test isfile(joinpath(out, "report.pdf"))
    summary_str = read(joinpath(out, "summary.txt"), String)
    @test occursin("active area chairs assigned to 1 track: 2 / 2 (100.0%)", summary_str)

    # Now add a 3rd AC (ac3 in T1) and 2 more papers (p5, p6 in T2) or spread load across 4 papers with 4 ACs:
    # Let's test adding 2 new ACs (ac3 in T1, ac4 in T2) so 4 papers / 4 ACs -> target load 1 each:
    # Existing ac1 (who held p1, p2) should keep 1 of {p1, p2} and shed 1 to ac3,
    # and existing ac2 (who held p3, p4) should keep 1 of {p3, p4} and shed 1 to ac4!
    d2 = mktempdir()
    cp(joinpath(d, "papers.csv"), joinpath(d2, "papers.csv"))
    cp(joinpath(d, "authorships.csv"), joinpath(d2, "authorships.csv"))
    open(joinpath(d2, "reviewers.csv"), "w") do io
        println(io, "reviewer_id,kind,cap_override")
        println(io, "ac1,volunteer,")
        println(io, "ac2,volunteer,")
        println(io, "ac3,volunteer,")
        println(io, "ac4,volunteer,")
    end
    open(joinpath(d2, "affinity.csv"), "w") do io
        println(io, "reviewer_id,paper_id,score")
        println(io, "ac1,p1,0.95")
        println(io, "ac1,p2,0.88")
        println(io, "ac2,p3,0.92")
        println(io, "ac2,p4,0.94")
        println(io, "ac3,p1,0.90")
        println(io, "ac3,p2,0.91")
        println(io, "ac4,p3,0.93")
        println(io, "ac4,p4,0.89")
    end
    out2 = joinpath(d2, "ac_warm_out")
    prev_hint = joinpath(out, "assignments.csv")
    run(`$cli ac $d2 $out2 --n 1 --delta 0.0 --hint $prev_hint --repair-seconds 3 --polish-seconds 3`)
    @test isfile(joinpath(out2, "changes.csv"))
    changes_str = read(joinpath(out2, "changes.csv"), String)
    @test occursin("reassigned_for_load_spread", changes_str)
    summary2_str = read(joinpath(out2, "summary.txt"), String)
    @test occursin("metric.ac_hint_kept: 2.0", summary2_str)
    @test occursin("load range: [1, 1]", summary2_str)

    # Also verify that if an existing AC held only 1 paper in the previous hint while the new target load is 2,
    # their upper bound is strictly capped at their previous load (1), so they never get more papers than they had!
    prev_1paper = joinpath(d2, "prev_1paper.csv")
    open(prev_1paper, "w") do io
        println(io, "ac_id,paper_id")
        println(io, "ac1,p1")
        println(io, "ac2,p2")
        println(io, "ac2,p3")
        println(io, "ac2,p4")
    end
    I_cap = load_ac_instance(d, Config(n=1, delta=1.0, global_cap=25))
    sol_cap = solve_ac_instance!(I_cap, Config(n=1, delta=1.0, global_cap=25);
                                 hint_path=prev_1paper, repair_seconds=3.0, polish_seconds=3.0)
    @test isempty(verify_ac_solution(I_cap, Config(n=1, delta=1.0, global_cap=25), sol_cap))
    @test I_cap.upper[I_cap.reviewer_index["ac1"]] == 1
    ac1_load = count(k -> k[1] == I_cap.reviewer_index["ac1"], keys(sol_cap.x))
    @test ac1_load <= 1

    # Hard-pinned assignments: even when ac1 has lower affinity on p2 than ac3,
    # pinning (ac1, p2) forces (ac1, p2) to remain unchanged across rebalancing and polishing!
    open(joinpath(d2, "pinned_assignments.csv"), "w") do io
        println(io, "reviewer_id,paper_id")
        println(io, "ac1,p2")
    end
    # Also test 2-column area_chairs.csv (reviewer_id,kind) and paper_id,author_id header order
    open(joinpath(d2, "area_chairs.csv"), "w") do io
        println(io, "reviewer_id,kind")
        println(io, "ac1,author")
        println(io, "ac2,author")
        println(io, "ac3,volunteer")
        println(io, "ac4,volunteer")
    end
    open(joinpath(d2, "authorships.csv"), "w") do io
        println(io, "paper_id,author_id")
        println(io, "p1,ext_author_1")
    end
    out3 = joinpath(d2, "ac_pinned_out")
    I_pin, sol_pin, errs_pin = run_ac_pipeline(d2, out3;
                                               cfg=Config(n=1, delta=0.0, global_cap=25),
                                               hint_path=prev_hint,
                                               repair_seconds=3.0, polish_seconds=3.0)
    @test isempty(errs_pin)
    @test get(sol_pin.x, (I_pin.reviewer_index["ac1"], I_pin.paper_index["p2"]), 0.0) > 0.5
    @test sol_pin.metrics["ac_pinned_total"] == 1.0
    @test sol_pin.metrics["ac_pinned_kept"] == 1.0
    # Verify verifier catches a dropped pinned edge
    bad_x = copy(sol_pin.x)
    delete!(bad_x, (I_pin.reviewer_index["ac1"], I_pin.paper_index["p2"]))
    bad_sol = EquiLedger.Solution(bad_x, sol_pin.z, sol_pin.s, sol_pin.objective, sol_pin.status,
                       sol_pin.build_time, sol_pin.solve_time, sol_pin.metrics, sol_pin.unattributed)
    @test !isempty(verify_ac_solution(I_pin, Config(n=1, delta=0.0, global_cap=25), bad_sol;
                                      pinned_path=joinpath(d2, "pinned_assignments.csv")))
end
