# Feasibility gate: cheap necessary conditions first, optional verified
# feasibility via a zero-objective coverage flow. A failing necessary condition
# proves impossibility with the given parameters; passing them does not prove
# feasibility -- only the flow witness does.

"""Necessary-condition battery over a loaded instance. Returns a Dict report;
`verdict` is "IMPOSSIBLE" when any necessary condition fails, otherwise
"NOT_PROVED" (solver verification can still settle it)."""
function feasibility_report(I::Instance, cfg::Config)
    P, R = EquiLedger.npapers(I), EquiLedger.nreviewers(I)
    required = P * cfg.n
    problems = String[]
    lo_sum, hi_sum = sum(I.lower), sum(I.upper)
    aggregate_ok = hi_sum >= required && lo_sum <= required
    aggregate_ok || push!(problems,
        "aggregate load band cannot cover $required reviews: max possible $hi_sum, min forced $lo_sum")
    contradictions = findall(r -> I.lower[r] > I.upper[r], 1:R)
    isempty(contradictions) || push!(problems,
        "$(length(contradictions)) reviewer(s) have lower bound above upper bound")
    capped = collect(I.candidate_capped)
    isempty(capped) || push!(problems,
        "$(length(capped)) reviewer(s) cannot reach their minimum with available candidates")
    tally = zeros(Int, P)
    for r in 1:R, (p, _) in EquiLedger.candidate_edges(I, cfg, r)
        tally[p] += 1
    end
    short_papers = findall(<(cfg.n), tally)
    isempty(short_papers) || push!(problems,
        "$(length(short_papers)) paper(s) have fewer than n eligible candidates")
    zero_papers = count(iszero, tally)
    pinned = count(r -> I.is_author[r] && I.lower[r] == I.upper[r] &&
                        I.lower[r] < floor(Int, I.effective_debt[r] + 1e-9), 1:R)
    return Dict{String,Any}(
        "verdict" => isempty(problems) ? "NOT_PROVED" : "IMPOSSIBLE",
        "problems" => problems,
        "papers" => P, "reviewers" => R, "n" => cfg.n,
        "required_coverage" => required,
        "sum_lower" => lo_sum, "sum_upper" => hi_sum,
        "aggregate_ok" => aggregate_ok,
        "contradictory_bands" => [Dict("reviewer_id" => I.reviewer_ids[r],
            "debt" => I.debt[r], "lower" => I.lower[r], "upper" => I.upper[r],
            "cap" => I.cap[r]) for r in contradictions],
        "candidate_capped" => [Dict("reviewer_id" => I.reviewer_ids[r],
            "lower" => I.lower[r],
            "candidates" => EquiLedger.candidate_count(I, cfg, r)) for r in capped],
        "papers_with_fewer_than_n_candidates" => length(short_papers),
        "papers_with_zero_candidates" => zero_papers,
        "authors_pinned_to_cap" => pinned,
        "no_score_reviewers" => count(I.no_score))
end

"""Load an instance, run the feasibility gate, and (unless a necessary
condition already failed and `verify` is set) look for a verified feasible
coverage flow with a zero objective. Writes `feasibility.toml` and a readable
`feasibility.txt` into `outdir`; returns the report Dict."""
function run_feasibility_check(datadir::String, outdir::String; cfg::Config=Config(),
                               verify::Bool=true)
    mkpath(outdir)
    cfg.respect_cap_over_minimum &&
        @info "respect_cap_over_minimum=true: debt>cap authors are pinned to the cap; under-delivery stays report-visible"
    I = load_instance(datadir, cfg)
    report = feasibility_report(I, cfg)
    report["verify_requested"] = verify
    if verify && report["verdict"] == "NOT_PROVED"
        flow = solve_coverage_flow(I, cfg; feasibility_only=true)
        report["flow_status"] = flow.status
        report["flow_reason"] = flow.reason
        if flow.status == "FEASIBLE"
            report["verdict"] = "FEASIBLE"
        elseif flow.status in ("INFEASIBLE", "INVALID")
            report["verdict"] = "IMPOSSIBLE"
            push!(report["problems"], "coverage flow: $(flow.status) (reason=$(flow.reason))")
        else  # solver time limit or similar leaves the question open
            report["verdict"] = "NOT_PROVED"
        end
    end
    open(joinpath(outdir, "feasibility.toml"), "w") do io
        TOML.print(io, report)
    end
    open(joinpath(outdir, "feasibility.txt"), "w") do io
        println(io, "Feasibility check (n=$(cfg.n), global_cap=$(cfg.global_cap), ",
                    "volunteer_target=$(cfg.volunteer_target), rho=$(cfg.rho))")
        println(io, "papers=$(report["papers"]) reviewers=$(report["reviewers"]) ",
                    "required=$(report["required_coverage"])")
        println(io, "verdict: ", report["verdict"])
        for problem in report["problems"]
            println(io, "  - ", problem)
        end
        haskey(report, "flow_status") &&
            println(io, "flow verification: ", report["flow_status"], " (", report["flow_reason"], ")")
    end
    return report
end
