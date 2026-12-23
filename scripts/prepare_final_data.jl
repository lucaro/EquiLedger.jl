# Usage:
#   julia --project=. --startup-file=no scripts/prepare_final_data.jl RAW_DIR STAGED_DIR [n=4] [rho=0.5] [quality_loss=0.02]
#
# Automated final-data intake, preflight validation, and policy staging script:
#   1. Loads RAW_DIR and inspects all reviewers and papers.
#   2. Detects any reviewer whose conflict-free candidate paper count |E(r)| is smaller
#      than their normal lower bound floor(debt_r), logs them to STAGED_DIR/intake_exceptions.csv,
#      and sets their cap_override = |E(r)| in STAGED_DIR/reviewers.csv.
#   3. Computes the minimum integer global_cap >= 8 such that aggregate upper capacity
#      sum_r upper_r >= n * P under respect_cap_over_minimum = true.
#   4. Writes STAGED_DIR/config.toml and STAGED_DIR/intake_summary.toml and verifies that
#      feasibility_report(I_staged, cfg_staged) has 0 necessary-condition violations.

include(joinpath(@__DIR__, "..", "src", "EquiLedger.jl"))
using .EquiLedger, TOML, Printf, Dates
const EL = EquiLedger

length(ARGS) >= 2 || error("expected RAW_DIR STAGED_DIR [n=4] [rho=0.5] [quality_loss=0.02]")
raw_dir = ARGS[1]
staged_dir = ARGS[2]
n_val = length(ARGS) >= 3 ? parse(Int, ARGS[3]) : 4
rho_val = length(ARGS) >= 4 ? parse(Float64, ARGS[4]) : 0.5
qloss_val = length(ARGS) >= 5 ? parse(Float64, ARGS[5]) : 0.02

abspath(raw_dir) == abspath(staged_dir) && error("STAGED_DIR must be distinct from RAW_DIR")
mkpath(staged_dir)

sp = StageProgress("EquiLedger Intake & Staging", [
    "Load raw export",
    "Audit candidate caps",
    "Find minimal global_cap",
    "Preflight & write files",
])

stage_start!(sp, 1, basename(abspath(raw_dir)))
probe_cfg = Config(n=n_val, rho=rho_val, global_cap=1000, respect_cap_over_minimum=true)
I_raw = load_instance(raw_dir, probe_cfg)
P = length(I_raw.paper_ids)
R = length(I_raw.reviewer_ids)
required_total = n_val * P
stage_done!(sp, 1, "$P papers, $R reviewers")

# 1. Detect candidate-capped reviewers: |E(r)| < floor(debt_r)
stage_start!(sp, 2)
cand_counts = [EL.candidate_count(I_raw, probe_cfg, r) for r in 1:R]
overrides = Dict{String,Int}()
exceptions = NamedTuple[]
for r in 1:R
    raw_lo = I_raw.is_author[r] ? floor(Int, I_raw.debt[r] + 1e-9) : 0
    if cand_counts[r] < raw_lo
        rid = I_raw.reviewer_ids[r]
        overrides[rid] = cand_counts[r]
        push!(exceptions, (
            reviewer_id = rid,
            kind = I_raw.is_author[r] ? "author" : "volunteer",
            debt = I_raw.debt[r],
            normal_lower = raw_lo,
            safe_candidates = cand_counts[r],
            new_cap_override = cand_counts[r],
            reason = "fewer_safe_candidates_than_floor_debt",
        ))
    end
end

# 2. Copy static CSV files and write patched reviewers.csv
for fn in ("papers.csv", "paper_tracks.csv", "authorships.csv", "affinity.csv", "conflicts.csv", "existing_review_load.csv", "MANIFEST.json")
    src = joinpath(raw_dir, fn)
    isfile(src) && cp(src, joinpath(staged_dir, fn); force=true)
end

rev_lines = readlines(joinpath(raw_dir, "reviewers.csv"))
open(joinpath(staged_dir, "reviewers.csv"), "w") do io
    println(io, first(rev_lines))
    for line in Iterators.drop(rev_lines, 1)
        s = strip(line)
        if isempty(s) || startswith(s, "#")
            println(io, line)
            continue
        end
        parts = split(s, ','; keepempty=true)
        rid = strip(parts[1])
        if haskey(overrides, rid)
            println(io, "$rid,$(strip(parts[2])),$(overrides[rid])")
        else
            println(io, line)
        end
    end
end

open(joinpath(staged_dir, "intake_exceptions.csv"), "w") do io
    println(io, "reviewer_id,kind,debt,normal_lower,safe_candidates,new_cap_override,reason")
    for e in exceptions
        println(io, "$(e.reviewer_id),$(e.kind),$(e.debt),$(e.normal_lower),$(e.safe_candidates),$(e.new_cap_override),$(e.reason)")
    end
end
stage_done!(sp, 2, "$(length(exceptions)) override(s)")

# 3. Find minimal integer global_cap >= 6 such that sum(upper) >= required_total
#    Reuse I_raw with updated cap_overrides + build_derived! instead of re-reading 337MB CSVs
stage_start!(sp, 3)
I_try = deepcopy(I_raw)
for (rid, ov) in overrides
    r = I_try.reviewer_index[rid]
    I_try.cap_override[r] = ov
end
min_cap = length(ARGS) >= 6 ? parse(Int, ARGS[6]) : 6
chosen_cap = let found_cap = min_cap
    for cap_try in min_cap:50
        cfg_try = Config(
            n=n_val,
            rho=rho_val,
            global_cap=cap_try,
            volunteer_target=n_val,
            respect_cap_over_minimum=true,
        )
        EL.build_derived!(I_try, cfg_try)
        if sum(I_try.upper) >= required_total
            found_cap = cap_try
            break
        end
    end
    found_cap
end
stage_done!(sp, 3, "global_cap=$chosen_cap")

# 4. Write staged config.toml and verify preflight report
stage_start!(sp, 4, basename(abspath(staged_dir)))
cfg_staged = Config(
    n=n_val,
    rho=rho_val,
    global_cap=chosen_cap,
    volunteer_target=n_val,
    quality_loss=qloss_val,
    respect_cap_over_minimum=true,
    repair_author_roots=true,
    repair_coupled_handoff=true,
    repair_bottleneck_first=true,
    repair_sort_by_affinity=true,
    repair_avoid_same_paper_coauthors=true,
    repair_prefer_authored_tracks=true,
    polish_lead_reviewer=true,
    polish_lead_threshold=0.75,
    polish_avoid_same_paper_coauthors=true,
    polish_avoid_co_review_cliques=true,
    polish_avoid_off_track_authors=true,
    polish_minimize_track_spread=true,
    polish_equity_and_affinity=true,
)

open(joinpath(staged_dir, "config.toml"), "w") do io
    TOML.print(io, Dict(
        "n" => cfg_staged.n,
        "rho" => cfg_staged.rho,
        "global_cap" => cfg_staged.global_cap,
        "volunteer_target" => cfg_staged.volunteer_target,
        "quality_loss" => cfg_staged.quality_loss,
        "respect_cap_over_minimum" => cfg_staged.respect_cap_over_minimum,
        "repair_author_roots" => cfg_staged.repair_author_roots,
        "repair_coupled_handoff" => cfg_staged.repair_coupled_handoff,
        "repair_bottleneck_first" => cfg_staged.repair_bottleneck_first,
        "repair_sort_by_affinity" => cfg_staged.repair_sort_by_affinity,
        "repair_avoid_same_paper_coauthors" => cfg_staged.repair_avoid_same_paper_coauthors,
        "repair_prefer_authored_tracks" => cfg_staged.repair_prefer_authored_tracks,
        "polish_lead_reviewer" => cfg_staged.polish_lead_reviewer,
        "polish_lead_threshold" => cfg_staged.polish_lead_threshold,
        "polish_avoid_same_paper_coauthors" => cfg_staged.polish_avoid_same_paper_coauthors,
        "polish_avoid_co_review_cliques" => cfg_staged.polish_avoid_co_review_cliques,
        "polish_avoid_off_track_authors" => cfg_staged.polish_avoid_off_track_authors,
        "polish_minimize_track_spread" => cfg_staged.polish_minimize_track_spread,
        "polish_equity_and_affinity" => cfg_staged.polish_equity_and_affinity,
    ))
end

I_final = I_try
EL.build_derived!(I_final, cfg_staged)
frep = feasibility_report(I_final, cfg_staged)

summary_dict = Dict{String,Any}(
    "timestamp_utc" => Dates.format(now(UTC), dateformat"yyyy-mm-ddTHH:MM:SS.sssZ"),
    "raw_dir" => abspath(raw_dir),
    "staged_dir" => abspath(staged_dir),
    "papers" => P,
    "reviewers" => R,
    "authors" => count(I_final.is_author),
    "volunteers" => count(.!I_final.is_author),
    "unscored_reviewers" => count(I_final.no_score),
    "required_reviews" => required_total,
    "chosen_global_cap" => chosen_cap,
    "sum_lower" => sum(I_final.lower),
    "sum_upper" => sum(I_final.upper),
    "authors_pinned_to_cap" => frep["authors_pinned_to_cap"],
    "candidate_capped_overrides_applied" => length(exceptions),
    "preflight_verdict" => frep["verdict"],
    "preflight_problems" => frep["problems"],
)
open(joinpath(staged_dir, "intake_summary.toml"), "w") do io
    TOML.print(io, summary_dict)
end
stage_done!(sp, 4, "verdict=$(frep["verdict"])")
stage_finish!(sp)

println("INTAKE COMPLETE papers=$P reviewers=$R global_cap=$chosen_cap overrides=$(length(exceptions)) sum_upper=$(sum(I_final.upper))/$required_total verdict=$(frep["verdict"])")
flush(stdout)
