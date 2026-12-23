include(joinpath(@__DIR__, "..", "src", "EquiLedger.jl"))
using .EquiLedger
using Test, TOML

@testset "Unified coupled credit-and-load handoff" begin
    # Scenario where NO paper has spare credit capacity, so `a` (band [0,1], load 0)
    # appears credit-saturated under fixed loads — UNLESS co-author `b` (band [0,1], load 1)
    # on shared paper p1 (already at credit cap 1.0 via z[b,p1]=1.0) hands off their review
    # on p2 to volunteer `v` (who cannot review deficient p3 due to conflict, but CAN review p2),
    # releasing 1 unit of credit on p1 to `a` so `a` can review deficient p3!
    mktempdir() do dir
        write(joinpath(dir, "papers.csv"),
            "paper_id,num_authors\np1,2\np2,1\np3,1\n")
        write(joinpath(dir, "reviewers.csv"),
            "reviewer_id,kind,cap_override\na,author,\nb,author,\nv,volunteer,\n")
        write(joinpath(dir, "authorships.csv"),
            "reviewer_id,paper_id\na,p1\nb,p1\next1,p2\next2,p3\n")
        # a can only review p3; b reviews p2; v can only review p2 (conflicted on p3)
        write(joinpath(dir, "affinity.csv"),
            "reviewer_id,paper_id,score\na,p3,0.9\nb,p2,0.8\nv,p2,0.85\nv,p3,-Inf\n")
        write(joinpath(dir, "conflicts.csv"), "reviewer_id,paper_id\n")

        cfg = Config(n=1, rho=0.0) # p1 credit cap = 1.0!
        I = load_instance(dir, cfg)
        # Initial state: b reviews p2 (z[b,p1]=1.0, saturating p1's credit cap 1.0).
        # p1 is covered by v? Let's make n=1 on p2 and p3, and carry p1 so p1 needs 0 new reviews.
        I.carried[1] = 1
        # Wait: b has debt 0.5 -> band [0,1]; a has debt 0.5 -> band [0,1].
        # b is at load 1 (above lower=0); a is at load 0 (below upper=1, but p1 credit is full!).
        # v is at load 0 (volunteer, can review p2, cannot review p3).
        # Only way to cover p3: v takes p2 from b (b load 1->0), b releases z[b,p1]=1->0 to z[a,p1]=1,
        # and a takes p3 (a load 0->1)!
        src = EquiLedger.Solution(
            Dict((2,2)=>1),
            Dict((2,1)=>1.0),
            [0.0, 0.0, 1.0],
            NaN, "TIME_LIMIT", 0.0, 0.0, Dict{String,Float64}(), zeros(3),
        )
        @test isempty(verify_solution(I, cfg, src; require_certification=false))
        rep_vol = repair_coverage(I, cfg, src; seconds=5.0, author_roots=false)
        @test sum(rep_vol.s) == 1.0 # volunteer alone cannot reach p3 because b is at lower? Wait:
        # In volunteer-rooted BFS, v -> p2 -> b is traversed as an internal node (load preserved: b would need another paper, which b doesn't have!).
        # Even with author_roots=true without coupled load-drop, p1 has 0 spare credit capacity so `a` is not a credit-reachable root!
        rep = repair_coverage(I, cfg, src; seconds=5.0, author_roots=true)
        @test sum(rep.s) == 0.0
        @test haskey(rep.x, (3,2)) && haskey(rep.x, (1,3)) && !haskey(rep.x, (2,2))
        @test rep.z[(1,1)] ≈ 1.0
        @test isempty(verify_solution(I, cfg, rep; require_certification=false))
    end
end

@testset "Bottleneck-first ordering prioritizes thin deficient papers" begin
    mktempdir() do dir
        # Two deficient papers p1 (thin: only r1 eligible) and p2 (thick: r1 and r2 eligible).
        # Only r1 has spare capacity (r2 is at upper cap and has no augmenting path).
        # Wait: if r1 has capacity 1 and can review both p1 (score 0.8) and p2 (score 0.9),
        # and r2 has capacity 1 and can ONLY review p2 (score 0.85):
        # Greedy affinity from r1 would pick p2 (0.9 > 0.8), leaving r2 unable to cover p1!
        # Bottleneck-first (or backward augmenting path) covers BOTH p1 and p2.
        write(joinpath(dir, "papers.csv"), "paper_id,num_authors\np1,1\np2,1\n")
        write(joinpath(dir, "reviewers.csv"), "reviewer_id,kind,cap_override\nv1,volunteer,1\nv2,volunteer,1\n")
        write(joinpath(dir, "authorships.csv"), "reviewer_id,paper_id\ne1,p1\ne2,p2\n")
        write(joinpath(dir, "affinity.csv"),
            "reviewer_id,paper_id,score\nv1,p1,0.8\nv1,p2,0.95\nv2,p2,0.85\nv2,p1,-Inf\n")
        write(joinpath(dir, "conflicts.csv"), "reviewer_id,paper_id\n")
        cfg = Config(n=1)
        I = load_instance(dir, cfg)
        src = EquiLedger.Solution(
            Dict{Tuple{Int,Int},Int}(), Dict{Tuple{Int,Int},Float64}(),
            [1.0, 1.0], NaN, "TIME_LIMIT", 0.0, 0.0, Dict{String,Float64}(), zeros(2),
        )
        rep = repair_coverage(I, cfg, src; seconds=5.0, author_roots=true)
        @test sum(rep.s) == 0.0
        @test haskey(rep.x, (1,1)) && haskey(rep.x, (2,2))
    end
end

@testset "2-swap polisher improves worst-off paper equity and co-reviewer diversity" begin
    mktempdir() do dir
        # 2 papers p1, p2, n=2; 4 volunteers v1..v4 (cap 2).
        # Initial assignment:
        #   p1 has v1 (0.95), v2 (0.95) -> min=0.95, lead=0.95
        #   p2 has v1 (0.50), v2 (0.55) -> min=0.50, lead=0.55 (and v1,v2 co-review BOTH p1 and p2 -> overlap=1!)
        # Wait: if v3 has (p1: 0.90, p2: 0.85) and v1 has (p1: 0.95, p2: 0.50),
        # swapping (v1, p2) with (v3, p1)? No, 2-swap preserves loads:
        # Suppose initial is:
        #   v1 -> p1 (0.95), p2 (0.50)
        #   v2 -> p1 (0.95), p2 (0.85)
        #   v3 -> p3 (0.85), p4 (0.85)
        # Let's make a clean 2-paper 2-swap first:
        #   p1 has v1 (0.90), v3 (0.90)
        #   p2 has v2 (0.50), v4 (0.50)
        # Cross affinities:
        #   v1 -> p2 is 0.85; v2 -> p1 is 0.85.
        # Swapping (v1,p1)+(v2,p2) -> (v1,p2)+(v2,p1):
        #   Before: p1=(0.90, 0.90) [max=0.90, min=0.90], p2=(0.50, 0.50) [max=0.50 < lead 0.75, min=0.50]; total = 2.80
        #   After:  p1=(0.85, 0.90) [max=0.90, min=0.85], p2=(0.85, 0.50) [max=0.85 >= lead 0.75!, min=0.50]; total = 3.10!
        # Also test co-reviewer overlap reduction when quality is preserved within (1 - quality_loss):
        #   Suppose p1 has (v1, v2) and p2 has (v1, v2) [pair (v1,v2) co-reviews 2 papers],
        #   and p3 has (v3, v4) with equal scores so swapping v2<->v3 between p2 and p3 breaks the (v1,v2) clique!
        write(joinpath(dir, "papers.csv"), "paper_id,num_authors\np1,1\np2,1\np3,1\n")
        write(joinpath(dir, "reviewers.csv"),
            "reviewer_id,kind,cap_override\nv1,volunteer,2\nv2,volunteer,2\nv3,volunteer,2\nv4,volunteer,2\n")
        write(joinpath(dir, "authorships.csv"), "reviewer_id,paper_id\ne1,p1\ne2,p2\ne3,p3\n")
        write(joinpath(dir, "affinity.csv"), """
reviewer_id,paper_id,score
v1,p1,0.90
v1,p2,0.85
v1,p3,0.85
v2,p1,0.85
v2,p2,0.50
v2,p3,0.85
v3,p1,0.90
v3,p2,0.85
v3,p3,0.85
v4,p2,0.55
v4,p3,0.85
""")
        write(joinpath(dir, "conflicts.csv"), "reviewer_id,paper_id\n")
        cfg = Config(n=2, quality_loss=0.02)
        I = load_instance(dir, cfg)
        # Initial:
        # p1: v1 (0.90), v2 (0.85)
        # p2: v2 (0.50), v4 (0.55)  <- worst-off paper (max score 0.55 < 0.75)
        # p3: v1 (0.85), v3 (0.85)  <- note v1,v2 only share p1 so far; let's make v1,v2 share p1 and p3:
        # Better initial:
        # p1: v1 (0.90), v3 (0.90)
        # p2: v2 (0.50), v4 (0.55)  <- max score 0.55 (no lead reviewer >= 0.75)
        # p3: v1 (0.85), v3 (0.85)  <- v1,v3 co-review BOTH p1 and p3!
        src = EquiLedger.Solution(
            Dict((1,1)=>1, (3,1)=>1, (2,2)=>1, (4,2)=>1, (1,3)=>1, (3,3)=>1),
            Dict{Tuple{Int,Int},Float64}(),
            [0.0, 0.0, 0.0],
            NaN, "HEURISTIC_FEASIBLE", 0.0, 0.0, Dict{String,Float64}(), zeros(4),
        )
        @test isempty(verify_solution(I, cfg, src; require_certification=false))
        polished = polish_assignments(I, cfg, src; lead_threshold=0.75, seconds=5.0)
        @test isempty(verify_solution(I, cfg, polished; require_certification=false))
        # p2 must now have a lead reviewer with score >= 0.75 (v1 or v3 swapped in for v2)
        p2_scores = [ s for (r,p) in keys(polished.x) if p == 2 for (pp,s) in I.aff_edges_rev[r] if pp == 2 ]
        @test maximum(p2_scores) >= 0.75
        # Co-reviewer overlap (v1,v3 shared both p1 and p3 initially) must be reduced to 0
        @test polished.metrics["co_review_overlaps"] < polished.metrics["initial_co_review_overlaps"]
        for k in ("polish_setup_seconds", "polish_scan_seconds", "polish_apply_seconds", "polish_pairs_checked", "lead_deficit")
            @test haskey(polished.metrics, k)
        end
    end
end

@testset "Actionable bottleneck cut diagnostic export" begin
    mktempdir() do dir
        # p1 needs 2 reviews, only v1 (cap 1) can review p1; v1 is already assigned to p2 (which has no other candidates)
        write(joinpath(dir, "papers.csv"), "paper_id,num_authors\np1,1\np2,1\n")
        write(joinpath(dir, "reviewers.csv"), "reviewer_id,kind,cap_override\nv1,volunteer,1\n")
        write(joinpath(dir, "authorships.csv"), "reviewer_id,paper_id\next1,p1\next2,p2\n")
        write(joinpath(dir, "affinity.csv"), "reviewer_id,paper_id,score\nv1,p1,0.9\nv1,p2,0.95\n")
        write(joinpath(dir, "conflicts.csv"), "reviewer_id,paper_id\n")
        cfg = Config(n=2, rho=0.0)
        I = load_instance(dir, cfg)
        src = EquiLedger.Solution(
            Dict((1,2)=>1),
            Dict{Tuple{Int,Int},Float64}(),
            [2.0, 1.0],
            NaN, "HEURISTIC_FEASIBLE", 0.0, 0.0, Dict{String,Float64}(), zeros(1),
        )
        rep = repair_coverage(I, cfg, src; seconds=5.0, author_roots=true)
        for k in ("repair_init_seconds", "repair_reach_seconds", "repair_bfs_seconds",
                  "repair_credit_seconds", "repair_coupled_seconds", "repair_apply_seconds")
            @test haskey(rep.metrics, k)
        end
        cut_path = joinpath(dir, "bottleneck_cut.csv")
        rows = write_bottleneck_cut(I, cfg, rep, cut_path)
        @test isfile(cut_path)
        @test !isempty(rows)
        txt = read(cut_path, String)
        @test occursin("reviewer_id,kind,load,lower,upper,cap,blocker", txt)
        @test occursin("v1,volunteer,1,0,1,1,reviewer_cap", txt)
    end
end

@testset "Soft preference against assigning same-conference co-authors to the same paper" begin
    mktempdir() do dir
        # p0 is co-authored by a1 and a2 (so a1 and a2 are conference co-authors).
        # p1 and p2 are authored by external authors (ext1, ext2), n=2.
        # Initial assignment puts a1 and a2 together on p1, and v1 and v2 on p2.
        # Swapping a2 (on p1) with v1 (on p2) separates co-authors a1 and a2 onto different papers
        # so they can shift load between each other if needed!
        write(joinpath(dir, "papers.csv"), "paper_id,num_authors\np0,2\np1,1\np2,1\n")
        write(joinpath(dir, "reviewers.csv"),
            "reviewer_id,kind,cap_override\na1,author,2\na2,author,2\nv1,volunteer,2\nv2,volunteer,2\n")
        write(joinpath(dir, "authorships.csv"),
            "reviewer_id,paper_id\na1,p0\na2,p0\next1,p1\next2,p2\n")
        write(joinpath(dir, "affinity.csv"), """
reviewer_id,paper_id,score
a1,p1,0.85
a1,p2,0.85
a2,p1,0.85
a2,p2,0.85
v1,p0,0.90
v1,p1,0.85
v1,p2,0.85
v2,p0,0.90
v2,p1,0.85
v2,p2,0.85
""")
        write(joinpath(dir, "conflicts.csv"), "reviewer_id,paper_id\n")
        cfg = Config(n=2, quality_loss=0.02)
        I = load_instance(dir, cfg)
        # Initial: p0 covered by v1,v2; p1 covered by a1,a2 (co-authors on same paper!); p2 covered by v1,v2
        src = EquiLedger.Solution(
            Dict((3,1)=>1, (4,1)=>1, (1,2)=>1, (2,2)=>1, (3,3)=>1, (4,3)=>1),
            Dict((1,1)=>1.0, (2,1)=>1.0),
            [0.0, 0.0, 0.0],
            NaN, "HEURISTIC_FEASIBLE", 0.0, 0.0, Dict{String,Float64}(), zeros(4),
        )
        @test isempty(verify_solution(I, cfg, src; require_certification=false))
        polished = polish_assignments(I, cfg, src; seconds=5.0)
        @test isempty(verify_solution(I, cfg, polished; require_certification=false))
        @test polished.metrics["initial_coauthor_same_paper_pairs"] == 1.0
        @test polished.metrics["coauthor_same_paper_pairs"] == 0.0
        # Ensure a1 and a2 no longer review the same paper
        @test !(haskey(polished.x, (1,2)) && haskey(polished.x, (2,2)))
        @test !(haskey(polished.x, (1,3)) && haskey(polished.x, (2,3)))
    end

    mktempdir() do dir
        # Also verify that when co-authors are the ONLY available reviewers for a paper,
        # the condition is soft (coverage is still achieved rather than blocked).
        write(joinpath(dir, "papers.csv"), "paper_id,num_authors\np0,2\np1,1\n")
        write(joinpath(dir, "reviewers.csv"),
            "reviewer_id,kind,cap_override\na1,author,2\na2,author,2\n")
        write(joinpath(dir, "authorships.csv"),
            "reviewer_id,paper_id\na1,p0\na2,p0\next1,p1\n")
        write(joinpath(dir, "affinity.csv"), "reviewer_id,paper_id,score\na1,p1,0.9\na2,p1,0.9\n")
        write(joinpath(dir, "conflicts.csv"), "reviewer_id,paper_id\n")
        cfg = Config(n=2)
        I = load_instance(dir, cfg)
        I.carried[1] = 2 # p0 already covered
        src = EquiLedger.Solution(
            Dict((1,2)=>1),
            Dict((1,1)=>1.0, (2,1)=>0.0),
            [0.0, 1.0],
            NaN, "HEURISTIC_FEASIBLE", 0.0, 0.0, Dict{String,Float64}(), zeros(2),
        )
        # a2 has lower=1, so give a2 lower=0 via carried or n=1? Wait: if n=2 on p0 (2 authors), debt=1.0 -> lower=1.
        # So let's set I.lower[2] = 0 for the starting partial state, then repair must still assign a2 to p1!
        I.lower[2] = 0
        rep = repair_coverage(I, cfg, src; seconds=5.0, author_roots=true)
        @test sum(rep.s) == 0.0
        @test haskey(rep.x, (1,2)) && haskey(rep.x, (2,2))
    end

    mktempdir() do dir
        # Verify that every ablation toggle can be configured via Config / TOML and disables its mechanism cleanly:
        # 1) polish_avoid_same_paper_coauthors=false leaves co-author pairs untouched when affinity is tied
        write(joinpath(dir, "papers.csv"), "paper_id,num_authors\np0,2\np1,1\np2,1\n")
        write(joinpath(dir, "reviewers.csv"),
            "reviewer_id,kind,cap_override\na1,author,2\na2,author,2\nv1,volunteer,2\nv2,volunteer,2\n")
        write(joinpath(dir, "authorships.csv"),
            "reviewer_id,paper_id\na1,p0\na2,p0\next1,p1\next2,p2\n")
        write(joinpath(dir, "affinity.csv"), """
reviewer_id,paper_id,score
a1,p1,0.85
a1,p2,0.85
a2,p1,0.85
a2,p2,0.85
v1,p0,0.90
v1,p1,0.85
v1,p2,0.85
v2,p0,0.90
v2,p1,0.85
v2,p2,0.85
""")
        write(joinpath(dir, "conflicts.csv"), "reviewer_id,paper_id\n")
        cfg_path = joinpath(dir, "ablation.toml")
        write(cfg_path, """
n = 2
quality_loss = 0.02
repair_author_roots = true
repair_coupled_handoff = false
repair_bottleneck_first = false
repair_sort_by_affinity = false
repair_avoid_same_paper_coauthors = false
polish_lead_reviewer = false
polish_lead_threshold = 0.80
polish_avoid_same_paper_coauthors = false
polish_avoid_co_review_cliques = false
polish_equity_and_affinity = false
""")
        cfg = Config(cfg_path)
        @test cfg.repair_author_roots == true
        @test cfg.repair_coupled_handoff == false
        @test cfg.repair_bottleneck_first == false
        @test cfg.repair_sort_by_affinity == false
        @test cfg.repair_avoid_same_paper_coauthors == false
        @test cfg.polish_lead_reviewer == false
        @test cfg.polish_lead_threshold == 0.80
        @test cfg.polish_avoid_same_paper_coauthors == false
        @test cfg.polish_avoid_co_review_cliques == false
        @test cfg.polish_equity_and_affinity == false

        I = load_instance(dir, cfg)
        src = EquiLedger.Solution(
            Dict((3,1)=>1, (4,1)=>1, (1,2)=>1, (2,2)=>1, (3,3)=>1, (4,3)=>1),
            Dict((1,1)=>1.0, (2,1)=>1.0),
            [0.0, 0.0, 0.0],
            NaN, "HEURISTIC_FEASIBLE", 0.0, 0.0, Dict{String,Float64}(), zeros(4),
        )
        # With all polisher criteria disabled via Config, 0 swaps should occur
        polished_off = polish_assignments(I, cfg, src; seconds=5.0)
        @test polished_off.metrics["polish_swaps"] == 0.0
        @test polished_off.metrics["coauthor_same_paper_pairs"] == 1.0
        @test polished_off.metrics["co_review_overlaps"] == 1.0

        # Enabling ONLY polish_avoid_same_paper_coauthors separates (a1,a2) on p1 (and incidentally breaks (v1,v2))
        cfg.polish_avoid_same_paper_coauthors = true
        polished_co = polish_assignments(I, cfg, src; seconds=5.0)
        @test polished_co.metrics["coauthor_same_paper_pairs"] == 0.0
    end
end

@testset "Ablation study runner produces CSV, Markdown, and TOML summaries" begin
    mktempdir() do dir
        in_dir = joinpath(dir, "in")
        out_dir = joinpath(dir, "out")
        mkpath(in_dir); mkpath(out_dir)
        write(joinpath(in_dir, "papers.csv"), "paper_id,num_authors\np0,2\np1,1\np2,1\n")
        write(joinpath(in_dir, "reviewers.csv"),
            "reviewer_id,kind,cap_override\na1,author,2\na2,author,2\nv1,volunteer,2\nv2,volunteer,2\n")
        write(joinpath(in_dir, "authorships.csv"),
            "reviewer_id,paper_id\na1,p0\na2,p0\next1,p1\next2,p2\n")
        write(joinpath(in_dir, "affinity.csv"), """
reviewer_id,paper_id,score
a1,p1,0.85
a1,p2,0.85
a2,p1,0.85
a2,p2,0.85
v1,p0,0.90
v1,p1,0.85
v1,p2,0.85
v2,p0,0.90
v2,p1,0.85
v2,p2,0.85
""")
        write(joinpath(in_dir, "conflicts.csv"), "reviewer_id,paper_id\n")
        hint_path = joinpath(dir, "warm_start.csv")
        # Initial checkpoint leaves p2 missing v2 (shortfall 1) and puts a1,a2 together on p1
        write(hint_path, "reviewer_id,paper_id\nv1,p0\nv2,p0\na1,p1\na2,p1\nv1,p2\n")
        write(joinpath(out_dir, "config.toml"), "n = 2\nquality_loss = 0.02\n")

        script = joinpath(@__DIR__, "..", "scripts", "run_ablation.jl")
        run(`$(Base.julia_cmd()) --project=$(joinpath(@__DIR__, "..")) --startup-file=no $script $in_dir $hint_path $out_dir 5.0 5.0`)
        @test isfile(joinpath(out_dir, "ablation_summary.csv"))
        @test isfile(joinpath(out_dir, "ablation_summary.md"))
        @test isfile(joinpath(out_dir, "ablation_summary.toml"))
        csv_txt = read(joinpath(out_dir, "ablation_summary.csv"), String)
        @test occursin("variant,description,shortfall,coverage_pct,assignments,affinity", csv_txt)
        @test occursin("0_checkpoint", csv_txt)
        @test occursin("11_full_pipeline", csv_txt)
        toml_data = TOML.parsefile(joinpath(out_dir, "ablation_summary.toml"))
        @test length(toml_data["variants"]) == 12
        @test all(v["verified"] == true for v in toml_data["variants"])
    end
end

@testset "Final-data preparation suite: cold-start/migrated init, HEURISTIC_FEASIBLE reports, paper_quality.csv, and intake script" begin
    mktempdir() do dir
        in_dir = joinpath(dir, "in")
        out_dir = joinpath(dir, "out")
        mkpath(in_dir); mkpath(out_dir)
        write(joinpath(in_dir, "papers.csv"), "paper_id,num_authors\np0,2\np1,1\np2,1\n")
        write(joinpath(in_dir, "reviewers.csv"),
            "reviewer_id,kind,cap_override\na1,author,2\na2,author,2\nv1,volunteer,2\nv2,volunteer,2\n")
        write(joinpath(in_dir, "authorships.csv"),
            "reviewer_id,paper_id\na1,p0\na2,p0\next1,p1\next2,p2\n")
        write(joinpath(in_dir, "affinity.csv"), """
reviewer_id,paper_id,score
a1,p1,0.85
a1,p2,0.85
a2,p1,0.85
a2,p2,0.85
v1,p0,0.90
v1,p1,0.85
v1,p2,0.85
v2,p0,0.90
v2,p1,0.85
v2,p2,0.85
""")
        write(joinpath(in_dir, "conflicts.csv"), "reviewer_id,paper_id\n")
        cfg = Config(n=2, quality_loss=0.02, repair_author_roots=true)
        I = load_instance(in_dir, cfg)

        # 1) Cold-start initialization (hint_path = "none") satisfies all author lower bounds and credit caps
        init_cold = initialize_feasible_assignment(I, cfg; hint_path="none")
        @test isempty(verify_solution(I, cfg, init_cold; require_certification=false))

        # 2) Migrated hint containing a withdrawn paper (p_gone), a removed reviewer (r_gone),
        #    and a newly conflicted pair (v1, p1) filters them cleanly and still builds a valid starting state
        I_conf = deepcopy(I)
        push!(I_conf.conflicted, (3, 2)) # v1 conflicted with p1
        hint_mig = joinpath(dir, "stale_warm_start.csv")
        write(hint_mig, "reviewer_id,paper_id\nv1,p_gone\nr_gone,p1\nv1,p1\nv1,p0\nv2,p0\n")
        init_mig = initialize_feasible_assignment(I_conf, cfg; hint_path=hint_mig)
        @test isempty(verify_solution(I_conf, cfg, init_mig; require_certification=false))
        @test !haskey(init_mig.x, (3, 2))

        # 3) Repair + polish from cold start produces 0 shortfall and exports full deliverables
        rep = repair_coverage(I, cfg, init_cold; seconds=5.0, author_roots=true)
        pol = polish_assignments(I, cfg, rep; seconds=5.0)
        @test sum(pol.s) == 0.0
        rdata = EquiLedger.report_data(I, cfg, pol)
        @test rdata.verified == true

        write_reports(I, cfg, pol, out_dir)
        for fn in ("assignments.csv", "reviewer_loads.csv", "paper_service.csv",
                   "paper_quality.csv", "credit_attribution.csv", "ledger.csv", "report.pdf")
            @test isfile(joinpath(out_dir, fn))
        end
        pq_txt = read(joinpath(out_dir, "paper_quality.csv"), String)
        @test occursin("paper_id,coverage,shortfall,min_score,max_score,mean_score,num_fallback_reviewers,has_lead_reviewer,coauthor_pairs_on_paper", pq_txt)
    end

    mktempdir() do dir
        # 4) Automated final-data intake script detects candidate-capped authors and writes patched dataset + intake_exceptions.csv
        raw_dir = joinpath(dir, "raw")
        staged_dir = joinpath(dir, "staged")
        mkpath(raw_dir)
        # p0 has 1 author a_stuck (so debt = 2 at n=2, lower = 2), but a_stuck only has 1 candidate paper (p1) because p2 is conflicted
        write(joinpath(raw_dir, "papers.csv"), "paper_id,num_authors\np0,1\np1,1\np2,1\n")
        write(joinpath(raw_dir, "reviewers.csv"),
            "reviewer_id,kind,cap_override\na_stuck,author,\nv1,volunteer,2\nv2,volunteer,2\nv3,volunteer,2\n")
        write(joinpath(raw_dir, "authorships.csv"), "reviewer_id,paper_id\na_stuck,p0\next1,p1\next2,p2\n")
        write(joinpath(raw_dir, "affinity.csv"), """
reviewer_id,paper_id,score
a_stuck,p1,0.90
v1,p0,0.90
v1,p1,0.90
v2,p0,0.90
v2,p2,0.90
v3,p1,0.90
v3,p2,0.90
""")
        write(joinpath(raw_dir, "conflicts.csv"), "reviewer_id,paper_id\na_stuck,p2\n")
        prep_script = joinpath(@__DIR__, "..", "scripts", "prepare_final_data.jl")
        run(`$(Base.julia_cmd()) --project=$(joinpath(@__DIR__, "..")) --startup-file=no $prep_script $raw_dir $staged_dir 2`)
        @test isfile(joinpath(staged_dir, "intake_exceptions.csv"))
        @test isfile(joinpath(staged_dir, "intake_summary.toml"))
        exc_txt = read(joinpath(staged_dir, "intake_exceptions.csv"), String)
        @test occursin("a_stuck", exc_txt)
        # Verify the staged dataset loads with 0 candidate_capped bottlenecks under respect_cap_over_minimum=true
        cfg_staged = Config(joinpath(staged_dir, "config.toml"))
        I_staged = load_instance(staged_dir, cfg_staged)
        @test isempty(I_staged.candidate_capped)
        @test count(I_staged.lower .> I_staged.upper) == 0

        # 5) Test unified ./equiledger CLI `full` subcommand end-to-end
        full_out = joinpath(dir, "full_out")
        wrapper = joinpath(@__DIR__, "..", "equiledger")
        run(`$wrapper full $raw_dir $full_out --n 2 --repair-seconds 5 --polish-seconds 5`)
        for fn in ("assignments.csv", "reviewer_loads.csv", "paper_service.csv",
                   "paper_quality.csv", "credit_attribution.csv", "ledger.csv", "report.pdf")
            @test isfile(joinpath(full_out, fn))
        end
        @test isfile(joinpath(full_out, "staged_input", "intake_summary.toml"))
    end
end

@testset "Topical track soft preferences, author-vs-assigned statistics, and reports" begin
    mktempdir() do dir
        # 4 papers across 2 tracks (T_NLP: p1,p2; T_SYS: p3,p4)
        # a1 authored p1 (T_NLP); a2 authored p3 (T_SYS); v1 is volunteer
        write(joinpath(dir, "papers.csv"), "paper_id,num_authors\np1,2\np2,2\np3,2\np4,2\n")
        write(joinpath(dir, "paper_tracks.csv"), "paper_id,track_id\np1,T_NLP\np2,T_NLP\np3,T_SYS\np4,T_SYS\n")
        write(joinpath(dir, "reviewers.csv"),
            "reviewer_id,kind,cap_override\na1,author,\na2,author,\nv1,volunteer,\nv2,volunteer,\n")
        write(joinpath(dir, "authorships.csv"),
            "reviewer_id,paper_id\na1,p1\next1,p1\next2,p2\next3,p2\na2,p3\next4,p3\next5,p4\next6,p4\n")
        write(joinpath(dir, "affinity.csv"),
            "reviewer_id,paper_id,score\n" *
            "a1,p2,0.90\na1,p4,0.90\n" *
            "a2,p2,0.90\na2,p4,0.90\n" *
            "v1,p1,0.90\nv1,p2,0.90\nv1,p3,0.90\nv1,p4,0.90\n" *
            "v2,p1,0.90\nv2,p2,0.90\nv2,p3,0.90\nv2,p4,0.90\n")
        write(joinpath(dir, "conflicts.csv"), "reviewer_id,paper_id\n")

        cfg = Config(n=1, rho=0.5, quality_loss=0.05)
        I = load_instance(dir, cfg)
        @test EquiLedger.has_tracks(I)
        @test EquiLedger.ntracks(I) == 2
        @test I.paper_track == [1, 1, 2, 2]

        # Start with a cross-track assignment: a1->p4 (T_SYS, off-track) and a2->p2 (T_NLP, off-track),
        # plus v1->p1 (T_NLP) and v2->p3 (T_SYS)
        x0 = Dict((1, 4) => 1, (2, 2) => 1, (3, 1) => 1, (4, 3) => 1)
        z0 = Dict((1, 1) => 1.0, (2, 3) => 1.0)
        s0 = zeros(Float64, 4)
        base = EquiLedger.Solution(x0, z0, s0, 3.6, "HEURISTIC_FEASIBLE", 0.0, 0.0, Dict{String,Float64}(), zeros(4))

        # Polisher should swap (a1,p4) and (a2,p2) -> (a1,p2) and (a2,p4) so both authors review in-track
        pol = polish_assignments(I, cfg, base; seconds=5.0)
        @test pol.metrics["initial_off_track_author_assignments"] == 2.0
        @test pol.metrics["off_track_author_assignments"] == 0.0
        @test haskey(pol.x, (1, 2))
        @test haskey(pol.x, (2, 4))

        # Now test minimizing reviewer track spread when n=2:
        # Suppose v1 holds p1 (T_NLP) + p3 (T_SYS) [2 tracks] and v2 holds p2 (T_NLP) + p4 (T_SYS) [2 tracks]
        # while a1 holds p2 (T_NLP) and a2 holds p4 (T_SYS), and v1/v2 also hold p1/p3.
        # Specifically: p1 has (v1,v2), p2 has (a1,v1), p3 has (v1,v2) -- wait: each paper needs 2 reviews:
        # Let's check reports on `pol` first:
        out = joinpath(dir, "out")
        write_reports(I, cfg, pol, out)
        @test isfile(joinpath(out, "reviewer_tracks.csv"))
        @test isfile(joinpath(out, "track_summary.csv"))
        @test isfile(joinpath(out, "report.pdf"))
        summary_txt = read(joinpath(out, "summary.txt"), String)
        @test occursin("topical tracks: 2", summary_txt)
        @test occursin("author-reviewer in-track assignments: 2 / 2 (100.0%)", summary_txt)

        # Test minimizing reviewer track spread:
        # v1 holds p1 (T_NLP) + p3 (T_SYS) [2 tracks -> 1 extra track]
        # v2 holds p2 (T_NLP) + p4 (T_SYS) [2 tracks -> 1 extra track]
        # Swapping (v1,p3) and (v2,p2) puts v1 on (p1,p2) [1 track] and v2 on (p3,p4) [1 track]
        write(joinpath(dir, "papers.csv"), "paper_id,num_authors,track_id\np1,1,T_NLP\np2,1,T_NLP\np3,1,T_SYS\np4,1,T_SYS\n")
        rm(joinpath(dir, "paper_tracks.csv"); force=true)
        write(joinpath(dir, "reviewers.csv"), "reviewer_id,kind,cap_override\nv1,volunteer,\nv2,volunteer,\n")
        write(joinpath(dir, "authorships.csv"), "reviewer_id,paper_id\ne1,p1\ne2,p2\ne3,p3\ne4,p4\n")
        write(joinpath(dir, "affinity.csv"),
            "reviewer_id,paper_id,score\n" *
            "v1,p1,0.90\nv1,p2,0.90\nv1,p3,0.90\nv1,p4,0.90\n" *
            "v2,p1,0.90\nv2,p2,0.90\nv2,p3,0.90\nv2,p4,0.90\n")
        cfg2 = Config(n=2, volunteer_target=2, rho=0.5, quality_loss=0.05)
        I2 = load_instance(dir, cfg2)
        # p1:(v1), p2:(v2), p3:(v1), p4:(v2) with shortfall 1 on each paper
        x_spread = Dict((1, 1) => 1, (1, 3) => 1, (2, 2) => 1, (2, 4) => 1)
        sol_spread = EquiLedger.Solution(
            x_spread, Dict{Tuple{Int,Int},Float64}(), [1.0, 1.0, 1.0, 1.0],
            3.6, "HEURISTIC_FEASIBLE", 0.0, 0.0, Dict{String,Float64}(), zeros(2),
        )
        pol2 = polish_assignments(I2, cfg2, sol_spread; seconds=5.0)
        @test pol2.metrics["initial_reviewer_extra_tracks"] == 2.0
        @test pol2.metrics["reviewer_extra_tracks"] == 0.0
    end

    # Test that cap_override is strictly bounded above by global_cap
    mktempdir() do d
        write(joinpath(d, "papers.csv"), "paper_id,num_authors\np1,1\np2,1\n")
        write(joinpath(d, "reviewers.csv"), "reviewer_id,kind,cap_override\na1,author,18\nv1,volunteer,10\n")
        write(joinpath(d, "authorships.csv"), "reviewer_id,paper_id\na1,p1\na1,p2\n")
        write(joinpath(d, "affinity.csv"), "reviewer_id,paper_id,score\nv1,p1,0.9\nv1,p2,0.9\n")
        write(joinpath(d, "conflicts.csv"), "reviewer_id,paper_id\n")
        cfg_strict = Config(n=4, global_cap=6, respect_cap_over_minimum=true)
        I_strict = load_instance(d, cfg_strict)
        @test I_strict.cap[1] == 6
        @test I_strict.cap[2] == 6
        @test I_strict.upper[1] == 6
        @test I_strict.lower[1] == 6
    end

    # Test existing_review_load.csv (2-col and 3-col cross-track debt/load prevents double rounding)
    mktempdir() do d
        # p1 has 3 authors (a1 + 2 non-pool), p2 has 3 authors (a2 + 2 non-pool); n=2 -> Short debt = 2/3 each
        write(joinpath(d, "papers.csv"), "paper_id,num_authors\np1,3\np2,3\n")
        write(joinpath(d, "reviewers.csv"), "reviewer_id,kind,cap_override\n~Alice_One1,author,\na2,author,\nv1,volunteer,\n")
        # Test case-insensitive matching (~alice_one1 in authorships vs ~Alice_One1 in reviewers.csv)
        write(joinpath(d, "authorships.csv"), "reviewer_id,paper_id\n~alice_one1,p1\ne1,p1\ne2,p1\na2,p2\ne3,p2\ne4,p2\n")
        write(joinpath(d, "affinity.csv"), "reviewer_id,paper_id,score\n~Alice_One1,p2,0.9\na2,p1,0.9\nv1,p1,0.9\nv1,p2,0.9\n")
        write(joinpath(d, "conflicts.csv"), "reviewer_id,paper_id\n")
        # In Long track, Alice had debt 0.67 and was rounded up to existing_load = 1.
        # Combined debt = 0.67 + 2/3 = 1.3333 -> remaining debt = 0.3333 -> Short band [0, 1] (total load <= 2, NOT 1 + ceil(2/3) = 2 fixed!)
        # a2 had Long debt 1.8 and was rounded down to existing_load = 1.
        # Combined debt = 1.8 + 2/3 = 2.4667 -> remaining debt = 1.4667 -> Short band [1, 2].
        write(joinpath(d, "existing_review_load.csv"),
            "profile_id,existing_load,existing_debt\n~Alice_One1,1,0.6666666667\na2,1,1.8\nv1,1,0.0\n")
        cfg_ex = Config(n=2, global_cap=6, volunteer_target=2, rho=0.5, respect_cap_over_minimum=true)
        I_ex = load_instance(d, cfg_ex)
        @test I_ex.lower[1] == 0
        @test I_ex.upper[1] == 1
        @test I_ex.lower[2] == 1
        @test I_ex.upper[2] == 2
        @test I_ex.upper[3] == 1 # volunteer target 2 minus existing_load 1 = 1
        init_ex = initialize_feasible_assignment(I_ex, cfg_ex; hint_path="none")
        rep_ex = repair_coverage(I_ex, cfg_ex, init_ex; seconds=5.0, author_roots=true)
        @test isempty(verify_solution(I_ex, cfg_ex, rep_ex; require_certification=false))
    end
end





