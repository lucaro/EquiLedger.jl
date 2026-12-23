using Test
include(joinpath(@__DIR__, "..", "src", "EquiLedger.jl"))
using .EquiLedger

# Each test owns its inputs and outputs; no dependency on /tmp/ra_small.
function small_fixture(dir; block_unscored=false)
    files = Dict(
        "papers.csv" => "paper_id,num_authors\np1,2\np2,2\np3,2\np4,2\n",
        "reviewers.csv" => "reviewer_id,kind,cap_override\nv1,volunteer,\nv2,volunteer,\nv3,volunteer,\na1,author,\na2,author,\na3,author,\n",
        "authorships.csv" => "reviewer_id,paper_id\na1,p1\ne1,p1\na2,p2\ne2,p2\na3,p3\ne3,p3\ne4,p4\ne5,p4\n",
        "affinity.csv" => "reviewer_id,paper_id,score\nv1,p1,0.9\nv1,p2,0.5\nv1,p3,0.4\nv1,p4,0.3\nv2,p1,0.6\nv2,p2,0.8\nv2,p3,0.2\nv2,p4,0.1\nv3,p1,0.4\nv3,p2,0.3\nv3,p3,0.7\na1,p2,0.6\na1,p3,0.5\na1,p4,0.4\na2,p1,0.4\na2,p3,0.4\na2,p4,0.6\n",
        "conflicts.csv" => "reviewer_id,paper_id\nv3,p4\n" *
            (block_unscored ? "a3,p1\na3,p2\na3,p4\n" : ""),
    )
    for (name, contents) in files
        write(joinpath(dir, name), contents)
    end
end

@testset "Affinity conflict sentinel" begin
    mktempdir() do dir
        small_fixture(dir)
        open(joinpath(dir, "affinity.csv"), "a") do io
            write(io, "v3,p4,-Inf\na3,p1,-Inf\nv1,p1,-Inf\n")
        end
        rm(joinpath(dir, "conflicts.csv"))  # Sentinel input is sufficient.
        cfg = Config()
        I = load_instance(dir, cfg)
        @test I.no_score[6]  # Only forbidden entries is still unscored.
        @test !I.no_score[1]
        @test all(k in I.conflicted for k in [(3,4), (6,1), (1,1)])
        sol = solve_instance!(I, cfg)
        @test sol.status == "OPTIMAL"
        @test isempty(verify_solution(I, cfg, sol))
        @test all(!haskey(sol.x, k) for k in I.conflicted)
    end
    for score in ["NaN", "Inf", "-0.1", "1.1"]
        mktempdir() do dir
            small_fixture(dir)
            open(joinpath(dir, "affinity.csv"), "a") do io
                write(io, "a3,p1,$score\n")
            end
            @test_throws ErrorException load_instance(dir, Config())
        end
    end
end

@testset "Unscored reviewer minima" begin
    mktempdir() do dir
        small_fixture(dir)  # a3 (idx 6): debt 2, only three safe fallback papers
        cfg = Config()
        I = load_instance(dir, cfg)
        @test I.no_score[6] && I.debt[6] == 2.0
        @test isempty(I.waived_minima)   # import never silently drops minima
        @test I.lower[6] == 2 && I.upper[6] == 2
        sol = solve_instance!(I, cfg)
        @test sol.status == "OPTIMAL"
        @test isempty(verify_solution(I, cfg, sol))
        loads = [count(k -> k[1] == r, keys(sol.x)) for r in 1:6]
        @test loads[4:6] == [2, 2, 2]  # Integer debts are exact in the normal regime.
        @test all(!haskey(sol.x, (r,p)) for (r,p) in [(4,1), (5,2), (6,3)])
    end
end

@testset "Coverage is a hard optimization priority" begin
    mktempdir() do dir
        small_fixture(dir)
        # Legacy weights must not defeat maximum coverage.
        cfg = Config(w_cov=0.0, w_aff=0.0, w_up=-100.0, w_dev=0.0)
        I = load_instance(dir, cfg)
        sol = solve_instance!(I, cfg)
        @test sol.status == "OPTIMAL"
        @test length(sol.x) == 16
        @test all(iszero, sol.s)
        @test isempty(verify_solution(I, cfg, sol))
    end
end

@testset "Quality-budget author fairness" begin
    mktempdir() do dir
        write(joinpath(dir, "papers.csv"), "paper_id,num_authors\np1,3\np2,1\n")
        write(joinpath(dir, "reviewers.csv"), "reviewer_id,kind,cap_override\na,author,\nb,author,\nc,author,\nv,volunteer,\nw1,volunteer,\nw2,volunteer,\n")
        write(joinpath(dir, "authorships.csv"), "reviewer_id,paper_id\na,p1\nb,p1\nc,p1\ne,p2\n")
        write(joinpath(dir, "affinity.csv"), "reviewer_id,paper_id,score\na,p2,0.9\nb,p2,0.9\nc,p2,0.9\nv,p2,1.0\nw1,p1,1.0\nw2,p1,1.0\n")
        solutions = []
        for loss in [0.0, 0.03]
            cfg = Config(n=2, quality_loss=loss, eta=0.0)
            I = load_instance(dir, cfg)
            sol = solve_instance!(I, cfg)
            @test sol.status == "OPTIMAL"
            @test isempty(verify_solution(I, cfg, sol))
            @test length(sol.x) == 4
            loads = [count(k -> k[1] == r, keys(sol.x)) for r in 1:6]
            @test sum(loads[1:3]) == (loss == 0 ? 1 : 2)
            @test sol.metrics["affinity_baseline"] ≈ 3.9
            @test sol.metrics["affinity"] >= (1-loss)*3.9 - 1e-7
            push!(solutions, sol)
        end
        @test solutions[2].metrics["author_fairness"] < solutions[1].metrics["author_fairness"]
        @test solutions[1].metrics["affinity"] ≈ 3.9
        @test solutions[2].metrics["affinity"] ≈ 3.8
    end
end

@testset "Volunteer balancing is a later tie-break" begin
    mktempdir() do dir
        write(joinpath(dir, "papers.csv"), "paper_id,num_authors\np1,1\np2,1\n")
        write(joinpath(dir, "reviewers.csv"), "reviewer_id,kind,cap_override\nv1,volunteer,\nv2,volunteer,\n")
        write(joinpath(dir, "authorships.csv"), "reviewer_id,paper_id\ne1,p1\ne2,p2\n")
        write(joinpath(dir, "affinity.csv"), "reviewer_id,paper_id,score\nv1,p1,1\nv1,p2,1\nv2,p1,1\nv2,p2,1\n")
        cfg = Config(n=1)
        I = load_instance(dir, cfg)
        sol = solve_instance!(I, cfg)
        @test sol.status == "OPTIMAL"
        @test isempty(verify_solution(I, cfg, sol))
        @test [count(k -> k[1] == r, keys(sol.x)) for r in 1:2] == [1,1]
        @test sol.metrics["volunteer_squared_load"] ≈ 2
        @test sol.metrics["affinity"] ≈ 2
    end
end

@testset "Continuous paper-credit balancing with fixed assignments" begin
    mktempdir() do dir
        write(joinpath(dir, "papers.csv"), "paper_id,num_authors\np1,3\np2,3\np3,1\n")
        write(joinpath(dir, "reviewers.csv"), "reviewer_id,kind,cap_override\na,author,\nv1,volunteer,\nv2,volunteer,\nv3,volunteer,\n")
        write(joinpath(dir, "authorships.csv"), "reviewer_id,paper_id\na,p1\ne1,p1\ne2,p1\na,p2\ne3,p2\ne4,p2\ne5,p3\n")
        write(joinpath(dir, "affinity.csv"), "reviewer_id,paper_id,score\na,p3,1\nv1,p1,1\nv1,p2,1\nv2,p1,1\nv2,p2,1\nv3,p1,1\nv3,p2,1\n")
        cfg = Config(n=1)
        I = load_instance(dir, cfg)
        sol = solve_instance!(I, cfg)
        @test sol.status == "OPTIMAL"
        @test isempty(verify_solution(I, cfg, sol))
        @test haskey(sol.x, (1,3))
        @test length(sol.x) == 3
        # One unit of a's service should split equally between their two papers.
        # Integer credit would give 1/0 and the strictly worse objective 2.
        @test get(sol.z, (1,1), 0.0) ≈ 0.5 atol=1e-6
        @test get(sol.z, (1,2), 0.0) ≈ 0.5 atol=1e-6
        @test sol.metrics["paper_squared_balance"] ≈ 1.5 atol=1e-6
        @test sol.metrics["credit_status_optimal"] == 1.0
        @test sol.metrics["affinity"] ≈ 3
    end
end

@testset "Exception proposals need chair approval" begin
    mktempdir() do dir
        # 3 papers, each needing n=2; only one qualified author-reviewer exists.
        write(joinpath(dir, "papers.csv"), "paper_id,num_authors\np1,1\np2,1\np3,1\n")
        write(joinpath(dir, "reviewers.csv"), "reviewer_id,kind,cap_override\na,author,\nb,volunteer,\n")
        write(joinpath(dir, "authorships.csv"), "reviewer_id,paper_id\na,p1\ne1,p2\ne2,p3\n")
        write(joinpath(dir, "affinity.csv"), "reviewer_id,paper_id,score\na,p2,0.9\na,p3,0.9\nb,p1,0.5\nb,p2,0.4\nb,p3,0.4\n")
        cfg = Config(n=2, global_cap=4)
        I = load_instance(dir, cfg)
        @test I.debt[1] == 2.0
        @test I.lower[1] == 2 && I.upper[1] == 2
        sol = solve_instance!(I, cfg)
        @test sol.status == "OPTIMAL"  # Soft shortfall permits a feasible normal solve.
        prop = propose_exceptions(I, cfg)
        @test prop.feasible
        @test prop.proposal === nothing  # Author has only two eligible papers.
    end
    for mode in (:repair, :gain, :impossible, :joint)
        mktempdir() do dir
            write(joinpath(dir, "papers.csv"), "paper_id,num_authors\np1,1\np2,1\np3,1\np4,1\n")
            reviewers = mode == :joint ? "a,author,\nb,author,\n" : "a,author,\nv,volunteer,\n"
            write(joinpath(dir, "reviewers.csv"), "reviewer_id,kind,cap_override\n" * reviewers)
            authors = mode == :joint ? "a,p1\nb,p2\ne3,p3\ne4,p4\n" : "a,p1\ne2,p2\ne3,p3\ne4,p4\n"
            write(joinpath(dir, "authorships.csv"), "reviewer_id,paper_id\n" * authors)
            edges = mode == :gain ? "a,p2,0.9\na,p3,0.8\na,p4,0.7\nv,p1,1\nv,p2,1\nv,p3,1\nv,p4,1\n" :
                    mode == :joint ? "a,p3,1\na,p4,1\nb,p3,1\nb,p4,1\n" :
                    mode == :repair ? "a,p2,1\nv,p1,1\n" : "a,p1,1\nv,p2,1\n"
            write(joinpath(dir, "affinity.csv"), "reviewer_id,paper_id,score\n" * edges)
            # Joint case: each author has two candidates but both require the same
            # two unit-capacity papers. Normal minima cannot be met together.
            cfg = Config(n=mode == :joint ? 1 : 2, volunteer_target=mode == :joint ? 1 : 2, rho=0.5)
            if mode == :joint
                write(joinpath(dir, "authorships.csv"), "reviewer_id,paper_id\na,p1\na,p2\nb,p1\nb,p2\ne3,p3\ne4,p4\n")
                # Debt two per author from four sole-authored origin papers is
                # represented below instead of inconsistent author counts.
                write(joinpath(dir, "papers.csv"), "paper_id,num_authors\np1,1\np2,1\np3,1\np4,1\np5,1\np6,1\n")
                write(joinpath(dir, "authorships.csv"), "reviewer_id,paper_id\na,p1\na,p2\ne3,p3\ne4,p4\nb,p5\nb,p6\n")
            end
            I = load_instance(dir, cfg)
            before = (copy(I.lower), copy(I.upper), copy(I.debt))
            prop = propose_exceptions(I, cfg)
            @test (I.lower, I.upper, I.debt) == before
            if mode == :impossible
                @test !prop.feasible
                @test prop.proposal === nothing
                @test occursin("wider", prop.reason)
            else
                @test prop.feasible
                p = prop.proposal
                @test p isa Dict
                if p isa Dict
                    @test p["requires_approval"]
                    @test p["total_departure"] == (mode == :joint ? 2 : 1)
                    @test p["normal_coverage"] === (mode == :gain ? 4 : nothing)
                    @test p["proposal_coverage"] == (mode == :gain ? 5 : 2)
                    @test p["normal_status"] == (mode == :gain ? "OPTIMAL" : "INFEASIBLE")
                    @test !isempty(p["exceptions"])
                    @test p["solution"].status == "OPTIMAL"
                    @test p["solution"].metrics["departure_optimum"] == p["total_departure"]
                    @test all(b -> I.is_author[I.reviewer_index[b[1]]] || (b[2],b[3]) == (b[4],b[5]), p["reviewer_bands"])
                    @test all(k -> !(k in I.conflicted), keys(p["solution"].x))
                end
            end
        end
    end
end

@testset "Reviewer assignment regression" begin
    @testset "Full coverage and linked credit accounts" begin
        mktempdir() do dir
            small_fixture(dir)
            I, cfg, sol, errs = run_pipeline(dir, joinpath(dir, "reports"))
            @test sol.status == "OPTIMAL"
            @test isempty(errs)
            @test length(sol.x) == 16
            @test all(iszero, sol.s)
            @test I.debt == [0, 0, 0, 2, 2, 2]
            @test I.lower == [0, 0, 0, 2, 2, 2]
            @test isempty(I.waived_minima)
            loads = [count(k -> k[1] == r, keys(sol.x)) for r in 1:6]
            @test all(I.lower .<= loads .<= I.upper)
            @test loads[6] >= 1  # Missing scores do not automatically waive debt.
            @test !haskey(sol.x, (3, 4))
            @test all(!haskey(sol.x, (r, p)) for (r, p) in [(4, 1), (5, 2), (6, 3)])
            for r in 4:6
                @test sum(v for ((a, _), v) in sol.z if a == r; init=0.0) ≈ loads[r]
            end
            credit = [sum(v for ((_, q), v) in sol.z if q == p; init=0.0) for p in 1:4]
            @test all(0 .<= credit .<= (1 + cfg.rho) * cfg.n + 1e-6)
            @test sum(cfg.n .- credit) ≈ sum(loads[1:3]) + sum(sol.s)
            @test isfinite(sol.objective)
            for name in ["assignments.csv", "reviewer_loads.csv", "paper_service.csv", "summary.txt", "report.pdf", "credit_attribution.csv"]
                @test isfile(joinpath(dir, "reports", name))
            end
            pdf = read(joinpath(dir, "reports", "report.pdf"))
            @test String(pdf[1:5]) == "%PDF-"
            @test length(pdf) > 1000  # Cover page alone is smaller.
            data = EquiLedger.report_data(I, cfg, sol)
            @test data.unknown_count == loads[6]
            @test length(data.known_scores) + data.unknown_count == length(sol.x)
            @test data.author_errors == Float64.(loads[4:6]) .- I.debt[4:6]
            EquiLedger.write_pdf_report(I, cfg, sol, joinpath(dir, "advisory.pdf"); advisory=true)
            @test isfile(joinpath(dir, "advisory.pdf"))
        end
    end

    @testset "Blocked fallback cannot revive conflicts" begin
        mktempdir() do dir
            small_fixture(dir; block_unscored=true)
            cfg = Config()
            I = load_instance(dir, cfg)
            @test I.debt[6] == 2
            @test isempty(I.waived_minima)
            @test I.candidate_capped == [6]
            @test I.lower[6] == 2
            sol = solve_instance!(I, cfg)
            @test sol.status == "INFEASIBLE"
            @test !isempty(verify_solution(I, cfg, sol))
            @test isempty(sol.x)
            @test all(isnan, sol.s)
            write_reports(I, cfg, sol, joinpath(dir, "failed"))
            pdf = read(joinpath(dir, "failed", "report.pdf"))
            @test String(pdf[1:5]) == "%PDF-"
            @test !EquiLedger.report_data(I, cfg, sol).verified
        end
    end
end

@testset "Resume repair with ledger" begin
    @testset "Ledger validation" begin
        mktempdir() do d
            write(joinpath(d, "ledger.csv"),
                  "type,reviewer_id,paper_id,value\nreview,a,p,bogus\n")
            @test_throws ErrorException EquiLedger.load_ledger(joinpath(d, "ledger.csv"))
            write(joinpath(d, "ledger.csv"),
                  "type,reviewer_id,paper_id,value\nreview,a,p,completed\nreview,a,p,completed\n")
            @test_throws ErrorException EquiLedger.load_ledger(joinpath(d, "ledger.csv"))
            for value in ("NaN", "Inf", "-1")
                write(joinpath(d, "ledger.csv"), "type,reviewer_id,paper_id,value\ndebt,a,,$value\n")
                @test_throws ErrorException EquiLedger.load_ledger(joinpath(d, "ledger.csv"))
            end
            write(joinpath(d, "ledger.csv"), "# comment\n\ntype,reviewer_id,paper_id,value\n")
            @test isempty(EquiLedger.load_ledger(joinpath(d, "ledger.csv")))
        end
    end

    function resume_fixtures(prev, newdir)
        # Previous round: p1 (sole author a1, frozen debt 2.0 at n=2),
        # p2 (two non-pool authors), p3 (non-pool author). New round: only p3.
        write(joinpath(prev, "papers.csv"), "paper_id,num_authors\np1,1\np2,2\np3,1\n")
        write(joinpath(prev, "reviewers.csv"),
              "reviewer_id,kind,cap_override\na1,author,\nv1,volunteer,\nv2,volunteer,\n")
        write(joinpath(prev, "authorships.csv"),
              "reviewer_id,paper_id\na1,p1\ne2,p2\ne3,p2\ne4,p3\n")
        write(joinpath(prev, "affinity.csv"),
              "reviewer_id,paper_id,score\na1,p2,0.9\na1,p3,0.9\nv1,p1,1\nv1,p2,0.8\nv1,p3,0.9\n" *
              "v2,p1,0.9\nv2,p2,0.7\nv2,p3,0.9\n")
        write(joinpath(prev, "conflicts.csv"), "reviewer_id,paper_id\n")
        write(joinpath(prev, "assignments.csv"),
              "reviewer_id,paper_id,score,is_fallback\na1,p2,0.9,false\nv1,p1,1.0,false\n" *
              "v1,p3,0.9,false\nv2,p1,0.9,false\nv2,p3,0.9,false\n")
        write(joinpath(newdir, "papers.csv"), "paper_id,num_authors\np3,1\n")
        write(joinpath(newdir, "reviewers.csv"),
              "reviewer_id,kind,cap_override\na1,author,\nv1,volunteer,\nv2,volunteer,\n")
        write(joinpath(newdir, "authorships.csv"), "reviewer_id,paper_id\ne4,p3\n")
        write(joinpath(newdir, "affinity.csv"),
              "reviewer_id,paper_id,score\na1,p3,0.9\nv1,p3,0.9\nv2,p3,0.9\n")
        write(joinpath(newdir, "conflicts.csv"), "reviewer_id,paper_id\n")
        write(joinpath(newdir, "config.toml"), "n = 2\nvolunteer_target = 2\n")
    end

    @testset "Frozen debt and service credit for withdrawn papers" begin
        mktempdir() do prev
            mktempdir() do newdir
                resume_fixtures(prev, newdir)
                write(joinpath(prev, "ledger.csv"),
                      "type,reviewer_id,paper_id,value\nreview,a1,p2,completed\n")
                out = joinpath(newdir, "out")
                I, cfg, sol, errs, audit = EquiLedger.resume_pipeline(newdir, out;
                    prev_dir=prev, prev_assignments=joinpath(prev, "assignments.csv"),
                    ledger=joinpath(prev, "ledger.csv"), config_path=joinpath(newdir, "config.toml"))
                @test sol.status == "OPTIMAL"
                @test isempty(errs)
                ai = I.reviewer_index["a1"]
                @test I.debt[ai] == 2.0                     # gross: frozen from withdrawn p1
                @test I.ledger_capacity[ai] == 1
                @test I.carried == [0]
                @test I.lower[ai] == 1 && I.upper[ai] == 1  # remaining 2.0 - 1 completed
                loads = [count(k -> k[1] == r, keys(sol.x)) for r in 1:3]
                @test loads[ai] == 1                        # remaining debt must be repaid
                @test haskey(sol.x, (ai, 1))
                @test count(k -> k[2] == 1, keys(sol.x)) + I.carried[1] == 2
                @test audit[:carried_withdrawn] == [("a1", "p2", "completed")]
                @test audit[:dropped_unavoidable] ==
                      [("v1", "p1", "paper_withdrawn"), ("v2", "p1", "paper_withdrawn")]
                @test audit[:stability_pairs] == Set([(2, 1), (3, 1)])
                @test sol.metrics["stability_kept"] == 1
                changes = read(joinpath(out, "changes.csv"), String)
                @test occursin("dropped_unavoidable,v1,p1,paper_withdrawn", changes)
                @test occursin("carried_withdrawn,a1,p2,completed", changes)
                @test occursin("dropped_for_repair,", changes)
                updated = read(joinpath(out, "ledger.csv"), String)
                @test occursin("debt,a1,,2.0", updated)
                @test occursin("review,a1,p2,completed", updated)
                # A second resume must not charge the withdrawn paper twice or
                # silently commit assignments that the chair has not started.
                I2, _, sol2, errors2, _ = EquiLedger.resume_pipeline(newdir,
                    joinpath(newdir, "out2"); prev_dir=newdir,
                    prev_assignments=joinpath(out, "assignments.csv"),
                    ledger=joinpath(out, "ledger.csv"), config_path=joinpath(newdir, "config.toml"))
                @test isempty(errors2)
                @test I2.debt == I.debt
                @test I2.ledger_capacity == I.ledger_capacity
                @test sol2.x == sol.x
                @test sol2.unattributed[ai] ≈ 2.0 # total service on frozen obligations
                @test EquiLedger.report_data(I, cfg, sol).author_loads == [2]
            end
        end
    end

    @testset "Carried review counts as coverage" begin
        mktempdir() do prev
            mktempdir() do newdir
                resume_fixtures(prev, newdir)
                write(joinpath(prev, "ledger.csv"),
                      "type,reviewer_id,paper_id,value\nreview,a1,p2,completed\nreview,v1,p3,in_progress\n")
                out = joinpath(newdir, "out")
                I, cfg, sol, errs, audit = EquiLedger.resume_pipeline(newdir, out;
                    prev_dir=prev, prev_assignments=joinpath(prev, "assignments.csv"),
                    ledger=joinpath(prev, "ledger.csv"), config_path=joinpath(newdir, "config.toml"))
                @test sol.status == "OPTIMAL"
                @test isempty(errs)
                @test I.carried == [1]
                @test audit[:carried_valid] == [("v1", "p3", "in_progress")]
                ai = I.reviewer_index["a1"]
                @test I.lower[ai] == 1 && I.upper[ai] == 1
                loads = [count(k -> k[1] == r, keys(sol.x)) for r in 1:3]
                @test loads == [1, 0, 0]     # the carried slot already covers p3 once
                @test haskey(sol.x, (ai, 1))
                @test sol.metrics["stability_kept"] == 0   # (v2,p3) cannot fit
                @test sol.unattributed[ai] ≈ 2.0           # one completed + one new, both repay frozen debt
            end
        end
    end

    @testset "Invalid carried review keeps service, not coverage" begin
        mktempdir() do prev
            mktempdir() do newdir
                resume_fixtures(prev, newdir)
                write(joinpath(newdir, "conflicts.csv"), "reviewer_id,paper_id\nv1,p3\n")
                write(joinpath(prev, "ledger.csv"),
                      "type,reviewer_id,paper_id,value\nreview,a1,p2,completed\nreview,v1,p3,in_progress\n")
                out = joinpath(newdir, "out")
                I, cfg, sol, errs, audit = EquiLedger.resume_pipeline(newdir, out;
                    prev_dir=prev, prev_assignments=joinpath(prev, "assignments.csv"),
                    ledger=joinpath(prev, "ledger.csv"), config_path=joinpath(newdir, "config.toml"))
                @test sol.status == "OPTIMAL"
                @test isempty(errs)
                @test I.carried == [0]
                @test audit[:carried_invalid] == [("v1", "p3", "in_progress", "conflicted")]
                vi = I.reviewer_index["v1"]
                @test I.ledger_capacity[vi] == 1 && I.lower[vi] == 0 && I.upper[vi] == 1
                loads = [count(k -> k[1] == r, keys(sol.x)) for r in 1:3]
                @test loads == [1, 0, 1]    # v2 replaces the invalid carried slot
            end
        end
    end
end

@testset "Coverage flow integration" begin
    # Reconstruct the resume fixture inline (the original lives inside the
    # "Resume repair with ledger" testset's local scope).
    function flow_resume_fixtures(prev, newdir)
        mkpath(prev); mkpath(newdir)
        write(joinpath(prev, "papers.csv"), "paper_id,num_authors\np1,1\np2,2\np3,1\n")
        write(joinpath(prev, "reviewers.csv"),
              "reviewer_id,kind,cap_override\na1,author,\nv1,volunteer,\nv2,volunteer,\n")
        write(joinpath(prev, "authorships.csv"),
              "reviewer_id,paper_id\na1,p1\ne2,p2\ne3,p2\ne4,p3\n")
        write(joinpath(prev, "affinity.csv"),
              "reviewer_id,paper_id,score\nv1,p1,0.9\nv1,p3,0.8\nv2,p3,0.7\na1,p3,0.6\n")
        write(joinpath(prev, "conflicts.csv"), "reviewer_id,paper_id\n")
        # assignments.csv in this repo carries score+is_fallback columns.
        write(joinpath(prev, "assignments.csv"),
              "reviewer_id,paper_id,score,is_fallback\na1,p2,0.6,false\nv1,p1,0.9,false\n" *
              "v1,p3,0.8,false\nv2,p1,0.6,false\nv2,p3,0.7,false\n")
        mkpath(newdir)
        write(joinpath(newdir, "papers.csv"), "paper_id,num_authors\np3,1\n")
        write(joinpath(newdir, "reviewers.csv"),
              "reviewer_id,kind,cap_override\na1,author,\nv1,volunteer,\nv2,volunteer,\n")
        write(joinpath(newdir, "authorships.csv"), "reviewer_id,paper_id\ne4,p3\n")
        write(joinpath(newdir, "affinity.csv"),
              "reviewer_id,paper_id,score\nv1,p3,0.8\nv2,p3,0.7\na1,p3,0.6\n")
        write(joinpath(newdir, "conflicts.csv"), "reviewer_id,paper_id\n")
        # rho=0.5 keeps (1+rho)*n integral (3.0) at n=2; default rho=0.25 gives
        # 2.5 and the guard would correctly refuse the flow path.
        write(joinpath(newdir, "config.toml"), "n = 2\nrho = 0.5\ncoverage_flow = true\n")
    end

    # 1. Same coverage and identical verified optimum with flow enabled.
    mktempdir() do dir
        small_fixture(dir)
        I0 = load_instance(dir, Config())
        base = solve_instance!(I0, Config())
        cfg = Config(coverage_flow=true)
        I = load_instance(dir, cfg)
        sol = solve_instance!(I, cfg)
        @test sol.status == "OPTIMAL"
        @test sol.metrics["coverage_flow_used"] == 1.0
        @test isempty(verify_solution(I, cfg, sol))
        @test sum(sol.s) == sum(base.s)
        # affinity baseline must equal the pure-MILP one: the flow lock only
        # fixes TOTAL coverage, leaving every assignment free to re-optimize.
        @test sol.metrics["affinity_baseline"] ≈ base.metrics["affinity_baseline"] atol=1e-6
        @test sol.metrics["affinity"] ≈ base.metrics["affinity"] atol=1e-6
    end

    # 2. Frozen fractional capacity falls back to the MILP, never rounds.
    mktempdir() do dir
        small_fixture(dir)
        # a1/a2/a3 debts are 2.0 here; fabricate a fractional frozen credit by
        # resuming with an odd ledger: completed review with n=5 full authors
        # is not constructible from this fixture, so exercise the guard
        # directly through an instance-level check instead.
        cfg = Config(coverage_flow=true)
        I = load_instance(dir, cfg)
        I.frozen_debt[4] = 0.5
        result = EquiLedger.solve_coverage_flow(I, cfg)
        @test result.status == "UNSUPPORTED"
        @test occursin("nonintegral", result.reason)
        # The guarded pipeline must still produce a verified optimum via MILP.
        sol = solve_instance!(I, cfg)
        @test sol.status == "OPTIMAL"
        @test sol.metrics["coverage_flow_used"] == 0.0
        @test isempty(verify_solution(I, cfg, sol))
    end

    # 3. Flow-path infeasible bands fall back and report honestly.
    mktempdir() do dir
        small_fixture(dir)
        cfg = Config(coverage_flow=true)
        I = load_instance(dir, cfg)
        I.lower[1] = 10; I.upper[1] = 10   # impossible band (cap is 8)
        sol = solve_instance!(I, cfg)
        @test sol.status == "INFEASIBLE"
        @test sol.metrics["coverage_flow_used"] == 0.0
    end

    # 4. Resume accounting flows through the network and verifies.
    mktempdir() do dir
        prev = joinpath(dir, "prev"); newdir = joinpath(dir, "new")
        flow_resume_fixtures(prev, newdir)
        write(joinpath(prev, "ledger.csv"),
              "type,reviewer_id,paper_id,value\nreview,a1,p2,completed\nreview,v1,p3,in_progress\n")
        out = joinpath(newdir, "out")
        I, cfg, sol, errs, audit = EquiLedger.resume_pipeline(newdir, out;
            prev_dir=prev, prev_assignments=joinpath(prev, "assignments.csv"),
            ledger=joinpath(prev, "ledger.csv"), config_path=joinpath(newdir, "config.toml"))
        @test sol.status == "OPTIMAL"
        @test isempty(errs)
        @test sol.metrics["coverage_flow_used"] == 1.0
        @test I.carried == [1]                      # valid in-progress review counts
        # a1 owes 1 more after the completed p2 review and must cover p3; the
        # carried p3 slot supplies the second unit, so volunteers rest.
        loads = [count(k -> k[1] == r, keys(sol.x)) for r in 1:3]
        @test loads == [1, 0, 0]
        @test audit[:carried_valid] == [("v1", "p3", "in_progress")]
    end
end
println("suite complete")
