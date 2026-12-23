# Usage:
#   julia --project=. --startup-file=no -t auto scripts/run_ablation.jl INPUT HINT OUTPUT [repair_seconds] [polish_seconds] [config_path]
#
# Runs a structured 9-row ablation study over the coverage-repair and 2-swap polishing
# mechanisms starting from the same initial checkpoint, and writes:
#   - OUTPUT/ablation_summary.csv  (machine-readable table for plotting / LaTeX import)
#   - OUTPUT/ablation_summary.md   (ready-to-paste Markdown table for technical report)
#   - OUTPUT/ablation_summary.toml (full per-variant metrics and phase timing breakdown)

include(joinpath(@__DIR__, "..", "src", "EquiLedger.jl"))
using .EquiLedger, TOML, Printf, Dates
const EL = EquiLedger

length(ARGS) >= 3 || error("expected INPUT HINT OUTPUT [repair_seconds] [polish_seconds] [config_path]")
input_dir = ARGS[1]
hint_path = ARGS[2]
output_dir = ARGS[3]
repair_seconds = length(ARGS) >= 4 ? parse(Float64, ARGS[4]) : 180.0
polish_seconds = length(ARGS) >= 5 ? parse(Float64, ARGS[5]) : 30.0
cfg_path = length(ARGS) >= 6 ? ARGS[6] : joinpath(output_dir, "config.toml")

mkpath(output_dir)
base_cfg = isfile(cfg_path) ? Config(cfg_path) : Config(
    global_cap=11,
    respect_cap_over_minimum=true,
    rho=0.5,
    solve_time_limit=120.0,
    solver_threads=4,
    progress_every=0,
)

println("[ablation] loading instance from $input_dir | utc=$(Dates.format(now(UTC), dateformat"yyyy-mm-ddTHH:MM:SS.sss"))")
flush(stdout)
I = load_instance(input_dir, base_cfg)
P = length(I.paper_ids)
R = length(I.reviewer_ids)
required_reviews = sum(max(0, base_cfg.n - c) for c in I.carried)

# Load or initialize starting assignment (supports HINT = "none" for cold-start or migrating an older warm_start.csv)
credit_path = (lowercase(strip(hint_path)) == "none" || isempty(strip(hint_path))) ? "" : joinpath(dirname(hint_path), "credit_start.csv")
source = initialize_feasible_assignment(I, base_cfg; hint_path=hint_path, credit_path=credit_path, seconds=60.0)
println("[ablation] initialized starting assignment (assignments=$(length(source.x)) shortfall=$(sum(source.s)) init_s=$(round(source.metrics["init_seconds"],digits=2)))")
flush(stdout)
errs = verify_solution(I, base_cfg, source; require_certification=false)
isempty(errs) || error("invalid source checkpoint: " * join(errs, "; "))

# Helper to evaluate any Solution uniformly on all report metrics
function evaluate_solution(I::Instance, cfg::Config, sol::EL.Solution)
    P, R = length(I.paper_ids), length(I.reviewer_ids)
    lookup = EL._score_lookup(I, cfg)
    coauthor_neighbors = [Set{Int}() for _ in 1:R]
    authored_tracks = [Set{Int}() for _ in 1:R]
    tracks_present = EL.has_tracks(I)
    for p in 1:P
        authors = I.paper_authors[p]
        tp = tracks_present ? I.paper_track[p] : 0
        len = length(authors)
        if tp > 0
            for a in authors
                push!(authored_tracks[a], tp)
            end
        end
        for i in 1:len-1, j in i+1:len
            a, b = authors[i], authors[j]
            push!(coauthor_neighbors[a], b)
            push!(coauthor_neighbors[b], a)
        end
    end
    assigned = [Int[] for _ in 1:P]
    rev_tracks = [Set{Int}() for _ in 1:R]
    off_track_author_assignments = 0
    total_aff = 0.0
    for ((r, p), v) in sol.x
        v == 1 || continue
        push!(assigned[p], r)
        total_aff += EL._edge_score(I, cfg, lookup, r, p)
        if tracks_present
            tp = I.paper_track[p]
            if tp > 0
                push!(rev_tracks[r], tp)
                if I.is_author[r] && !isempty(authored_tracks[r]) && !(tp in authored_tracks[r])
                    off_track_author_assignments += 1
                end
            end
        end
    end
    reviewer_extra_tracks = tracks_present ? sum(max(0, length(rev_tracks[r]) - 1) for r in 1:R; init=0) : 0
    for p in 1:P
        sort!(assigned[p])
    end
    pair_counts = Dict{Tuple{Int,Int},Int}()
    coauthor_pairs = 0
    lead_deficit = 0.0
    worst_paper_min = Inf
    for p in 1:P
        revs = assigned[p]
        len = length(revs)
        if len > 0
            scores = [EL._edge_score(I, cfg, lookup, r, p) for r in revs]
            lead_deficit += max(0.0, cfg.polish_lead_threshold - maximum(scores))
            worst_paper_min = min(worst_paper_min, minimum(scores))
        end
        for i in 1:len-1, j in i+1:len
            ra, rb = revs[i], revs[j]
            key = (ra, rb)
            pair_counts[key] = get(pair_counts, key, 0) + 1
            rb in coauthor_neighbors[ra] && (coauthor_pairs += 1)
        end
    end
    isfinite(worst_paper_min) || (worst_paper_min = 0.0)
    overlaps = sum(max(0, cnt - 1) for cnt in values(pair_counts); init=0)
    sf = sum(sol.s)
    asgn = count(v -> v == 1, values(sol.x))
    cov_pct = required_reviews > 0 ? 100.0 * (required_reviews - sf) / required_reviews : 100.0
    v_errs = verify_solution(I, cfg, sol; require_certification=false)
    return (
        shortfall = sf,
        coverage_pct = cov_pct,
        assignments = asgn,
        affinity = total_aff,
        mean_affinity = asgn > 0 ? total_aff / asgn : 0.0,
        lead_deficit = lead_deficit,
        coauthor_same_paper_pairs = coauthor_pairs,
        co_review_overlaps = overlaps,
        off_track_author_assignments = off_track_author_assignments,
        reviewer_extra_tracks = reviewer_extra_tracks,
        worst_paper_min_score = worst_paper_min,
        repair_paths = Int(get(sol.metrics, "repair_paths", 0.0)),
        repair_coupled_paths = Int(get(sol.metrics, "repair_coupled_paths", 0.0)),
        repair_seconds = get(sol.metrics, "repair_seconds", 0.0),
        polish_swaps = Int(get(sol.metrics, "polish_swaps", 0.0)),
        polish_seconds = get(sol.metrics, "polish_seconds", 0.0),
        verified = isempty(v_errs),
    )
end

# Define the 9-row ablation matrix:
#   0. Initial MILP checkpoint (no repair, no polish)
#   1. Volunteer-rooted repair only
#   2. + Credit-aware author roots (no affinity sort, no bottleneck order, no co-author target filter)
#   3. + Descending affinity edge sort during repair
#   4. + Bottleneck-first target paper ordering during repair
#   5. + Soft same-paper co-author target avoidance during repair (Full repair, no polish)
#   6. + Polisher Stage A: Lead-reviewer deficit reduction only
#   7. + Polisher Stage B: Same-paper conference co-author separation
#   8. + Polisher Stage C & D: Co-reviewer clique separation + equity/affinity swaps (Full pipeline)
variants_spec = [
    ("0_checkpoint", "Initial starting assignment (unrepaired)", :none, NamedTuple(), false, NamedTuple()),
    ("1_repair_volunteer_only", "Repair: volunteer roots only", :repair,
        (author_roots=false, coupled_handoff=false, sort_by_affinity=false, bottleneck_first=false, avoid_same_paper_coauthors=false, prefer_authored_tracks=false),
        false, NamedTuple()),
    ("2_repair_author_roots", "+ Credit-aware author roots & coupled handoff", :repair,
        (author_roots=true, coupled_handoff=true, sort_by_affinity=false, bottleneck_first=false, avoid_same_paper_coauthors=false, prefer_authored_tracks=false),
        false, NamedTuple()),
    ("3_repair_affinity_sorted", "+ Affinity-sorted candidate edges", :repair,
        (author_roots=true, coupled_handoff=true, sort_by_affinity=true, bottleneck_first=false, avoid_same_paper_coauthors=false, prefer_authored_tracks=false),
        false, NamedTuple()),
    ("4_repair_bottleneck_first", "+ Bottleneck-first target ordering", :repair,
        (author_roots=true, coupled_handoff=true, sort_by_affinity=true, bottleneck_first=true, avoid_same_paper_coauthors=false, prefer_authored_tracks=false),
        false, NamedTuple()),
    ("5_repair_coauthor_filter", "+ Soft same-paper co-author target filter", :repair,
        (author_roots=true, coupled_handoff=true, sort_by_affinity=true, bottleneck_first=true, avoid_same_paper_coauthors=true, prefer_authored_tracks=false),
        false, NamedTuple()),
    ("6_repair_full_with_tracks", "+ Soft author-track preference (Full repair, no polish)", :repair,
        (author_roots=true, coupled_handoff=true, sort_by_affinity=true, bottleneck_first=true, avoid_same_paper_coauthors=true, prefer_authored_tracks=true),
        false, NamedTuple()),
    ("7_polish_lead_only", "+ Polish: lead-reviewer coverage only", :reuse_full_repair, NamedTuple(),
        true, (lead_reviewer=true, avoid_same_paper_coauthors=false, avoid_co_review_cliques=false, avoid_off_track_authors=false, minimize_track_spread=false, equity_and_affinity=false)),
    ("8_polish_lead_and_coauthor", "+ Polish: same-paper co-author separation", :reuse_full_repair, NamedTuple(),
        true, (lead_reviewer=true, avoid_same_paper_coauthors=true, avoid_co_review_cliques=false, avoid_off_track_authors=false, minimize_track_spread=false, equity_and_affinity=false)),
    ("9_polish_add_cliques", "+ Polish: co-reviewer clique separation", :reuse_full_repair, NamedTuple(),
        true, (lead_reviewer=true, avoid_same_paper_coauthors=true, avoid_co_review_cliques=true, avoid_off_track_authors=false, minimize_track_spread=false, equity_and_affinity=false)),
    ("10_polish_add_tracks", "+ Polish: topical track alignment & concentration", :reuse_full_repair, NamedTuple(),
        true, (lead_reviewer=true, avoid_same_paper_coauthors=true, avoid_co_review_cliques=true, avoid_off_track_authors=true, minimize_track_spread=true, equity_and_affinity=false)),
    ("11_full_pipeline", "+ Polish: worst-off paper equity & affinity (Full pipeline)", :reuse_full_repair, NamedTuple(),
        true, (lead_reviewer=true, avoid_same_paper_coauthors=true, avoid_co_review_cliques=true, avoid_off_track_authors=true, minimize_track_spread=true, equity_and_affinity=true)),
]

results = Vector{Dict{String,Any}}()
full_repaired_sol = nothing

for (id, desc, mode, rep_kw, do_polish, pol_kw) in variants_spec
    println("[ablation] running $id ($desc) | utc=$(Dates.format(now(UTC), dateformat"yyyy-mm-ddTHH:MM:SS.sss"))")
    flush(stdout)
    cfg = deepcopy(base_cfg)
    sol = if mode === :none
        source
    elseif mode === :repair
        s = EL.repair_coverage(I, cfg, source; seconds=repair_seconds, rep_kw...)
        if id == "6_repair_full_no_polish" || id == "6_repair_full_with_tracks"
            global full_repaired_sol = s
        end
        s
    elseif mode === :reuse_full_repair
        full_repaired_sol === nothing && error("full_repaired_sol missing")
        full_repaired_sol
    else
        error("unknown mode $mode")
    end

    if do_polish && polish_seconds > 0
        sol = EL.polish_assignments(I, cfg, sol; seconds=polish_seconds, pol_kw...)
    end

    ev = evaluate_solution(I, cfg, sol)
    ev.verified || error("verification failed on ablation variant $id")
    row = Dict{String,Any}(
        "variant" => id,
        "description" => desc,
        "shortfall" => ev.shortfall,
        "coverage_pct" => ev.coverage_pct,
        "assignments" => ev.assignments,
        "affinity" => ev.affinity,
        "mean_affinity" => ev.mean_affinity,
        "lead_deficit" => ev.lead_deficit,
        "coauthor_same_paper_pairs" => ev.coauthor_same_paper_pairs,
        "co_review_overlaps" => ev.co_review_overlaps,
        "off_track_author_assignments" => ev.off_track_author_assignments,
        "reviewer_extra_tracks" => ev.reviewer_extra_tracks,
        "worst_paper_min_score" => ev.worst_paper_min_score,
        "repair_paths" => ev.repair_paths,
        "repair_coupled_paths" => ev.repair_coupled_paths,
        "repair_seconds" => ev.repair_seconds,
        "polish_swaps" => ev.polish_swaps,
        "polish_seconds" => ev.polish_seconds,
        "verified" => ev.verified,
        "metrics" => copy(sol.metrics),
    )
    push!(results, row)
    @printf("[ablation] done %s: shortfall=%.0f (%.2f%%) aff=%.2f lead_def=%.2f coauthor=%d overlaps=%d off_track=%d extra_tracks=%d rep_s=%.2fs pol_s=%.2fs\n",
        id, ev.shortfall, ev.coverage_pct, ev.affinity, ev.lead_deficit,
        ev.coauthor_same_paper_pairs, ev.co_review_overlaps,
        ev.off_track_author_assignments, ev.reviewer_extra_tracks,
        ev.repair_seconds, ev.polish_seconds)
    flush(stdout)
end

# Write CSV summary
csv_path = joinpath(output_dir, "ablation_summary.csv")
open(csv_path, "w") do io
    println(io, "variant,description,shortfall,coverage_pct,assignments,affinity,mean_affinity,lead_deficit,coauthor_same_paper_pairs,co_review_overlaps,off_track_author_assignments,reviewer_extra_tracks,worst_paper_min_score,repair_paths,repair_coupled_paths,repair_seconds,polish_swaps,polish_seconds,verified")
    for r in results
        @printf(io, "%s,\"%s\",%.1f,%.4f,%d,%.4f,%.6f,%.4f,%d,%d,%d,%d,%.4f,%d,%d,%.4f,%d,%.4f,%s\n",
            r["variant"], r["description"], r["shortfall"], r["coverage_pct"],
            r["assignments"], r["affinity"], r["mean_affinity"], r["lead_deficit"],
            r["coauthor_same_paper_pairs"], r["co_review_overlaps"],
            r["off_track_author_assignments"], r["reviewer_extra_tracks"],
            r["worst_paper_min_score"],
            r["repair_paths"], r["repair_coupled_paths"], r["repair_seconds"],
            r["polish_swaps"], r["polish_seconds"], r["verified"] ? "true" : "false")
    end
end

# Write Markdown summary table
md_path = joinpath(output_dir, "ablation_summary.md")
open(md_path, "w") do io
    println(io, "# Ablation Study Summary\n")
    println(io, "| Variant | Description | Shortfall | Coverage (%) | Total Affinity | Mean Affinity | Lead Deficit | Co-Author Same-Paper Pairs | Co-Review Overlaps | Off-Track Author Reviews | Reviewer Extra Tracks | Repair (s) | Polish Swaps | Polish (s) |")
    println(io, "|---|---|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|---:|")
    for r in results
        @printf(io, "| `%s` | %s | %.0f | %.2f%% | %.2f | %.4f | %.2f | %d | %d | %d | %d | %.2f | %d | %.2f |\n",
            r["variant"], r["description"], r["shortfall"], r["coverage_pct"],
            r["affinity"], r["mean_affinity"], r["lead_deficit"],
            r["coauthor_same_paper_pairs"], r["co_review_overlaps"],
            r["off_track_author_assignments"], r["reviewer_extra_tracks"],
            r["repair_seconds"], r["polish_swaps"], r["polish_seconds"])
    end
end

# Write TOML summary
toml_path = joinpath(output_dir, "ablation_summary.toml")
open(toml_path, "w") do io
    TOML.print(io, Dict(
        "input_dir" => input_dir,
        "hint_path" => hint_path,
        "papers" => P,
        "reviewers" => R,
        "required_reviews" => required_reviews,
        "repair_budget_seconds" => repair_seconds,
        "polish_budget_seconds" => polish_seconds,
        "variants" => results,
    ))
end

println("ABLATION COMPLETE variants=$(length(results)) csv=$csv_path md=$md_path toml=$toml_path")
flush(stdout)
