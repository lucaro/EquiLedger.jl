# Usage: julia --project=. -t 4 scripts/run_repair.jl INPUT HINT_OR_NONE OUTPUT [repair_seconds] [author_roots] [polish_seconds] [config_path]
include(joinpath(@__DIR__, "..", "src", "EquiLedger.jl"))
using .EquiLedger, TOML
const EL = EquiLedger

length(ARGS) >= 3 || error("expected INPUT HINT_OR_NONE OUTPUT [repair_seconds] [author_roots] [polish_seconds] [config_path]")
cfg_path = length(ARGS) >= 7 ? ARGS[7] : joinpath(ARGS[3], "config.toml")
cfg = isfile(cfg_path) ? Config(cfg_path) : Config(
    global_cap=6, respect_cap_over_minimum=true, rho=0.5,
    solve_time_limit=120.0, solver_threads=4, progress_every=0,
)

hint_arg = ARGS[2]
seconds = length(ARGS) >= 4 ? parse(Float64, ARGS[4]) : 180.0
author_roots = length(ARGS) >= 5 ? (lowercase(ARGS[5]) in ("true", "1", "author_roots")) : cfg.repair_author_roots
polish_seconds = length(ARGS) >= 6 ? parse(Float64, ARGS[6]) : 30.0

sp = StageProgress("EquiLedger Assignment Pipeline", [
    "Load instance",
    "Initialize & check",
    "Coverage repair",
    "2-swap polisher",
    "QP credit smoothing",
    "Verify & write output",
])

stage_start!(sp, 1, basename(abspath(ARGS[1])))
I = load_instance(ARGS[1], cfg)
P = length(I.paper_ids)
R = length(I.reviewer_ids)
req = cfg.n * P
stage_done!(sp, 1, "$P papers, $R reviewers ($req slots)")

stage_start!(sp, 2, lowercase(strip(hint_arg)) == "none" ? "cold-start lower bounds" : "migrating warm-start hint")
credit_path = (lowercase(strip(hint_arg)) == "none" || isempty(strip(hint_arg))) ? "" : joinpath(dirname(hint_arg), "credit_start.csv")
source = initialize_feasible_assignment(I, cfg; hint_path=hint_arg, credit_path=credit_path, seconds=60.0)
errors = verify_solution(I, cfg, source; require_certification=false)
if !isempty(errors)
    stage_fail!(sp, 2, first(errors))
    stage_finish!(sp)
    error(join(errors, "; "))
end
sf_init = round(Int, sum(source.s))
stage_done!(sp, 2, "assigned=$(length(source.x)) shortfall=$sf_init")

if sf_init == 0
    sol = source
    stage_skip!(sp, 3, "already 100% covered")
else
    stage_start!(sp, 3, "shortfall=$sf_init, budget=$(round(seconds; digits=0))s"; frac=0.0)
    sol = EL.repair_coverage(I, cfg, source; seconds, author_roots)
    sf_after = round(Int, sum(sol.s))
    if sf_after > 0
        cut_rows = EL.write_bottleneck_cut(I, cfg, sol, joinpath(ARGS[3], "bottleneck_cut.csv"))
        stage_done!(sp, 3, "filled=$(sf_init - sf_after)/$sf_init, bottleneck_cut=$(length(cut_rows)) rows")
    else
        stage_done!(sp, 3, "100.0% coverage ($(length(sol.x))/$req)")
    end
end

if polish_seconds > 0
    stage_start!(sp, 4, "budget=$(round(polish_seconds; digits=1))s"; frac=0.0)
    sol = EL.polish_assignments(I, cfg, sol; seconds=polish_seconds)
    swaps = Int(get(sol.metrics, "polish_swaps", 0))
    coauth = Int(get(sol.metrics, "coauthor_same_paper_pairs", 0))
    cliq = Int(get(sol.metrics, "co_review_overlaps", 0))
    aff = round(get(sol.metrics, "affinity", 0.0); digits=1)
    stage_done!(sp, 4, "swaps=$swaps aff=$aff coauth=$coauth cliques=$cliq")
else
    stage_skip!(sp, 4, "polish_seconds=0")
end

stage_start!(sp, 5, "HiGHS convex QP")
loads = zeros(Int, R)
for (r, _) in keys(sol.x); loads[r] += 1; end
t_qp0 = time()
z_smooth, st_qp, qp_obj, out_smooth = EL.balance_credits(
    I, cfg, loads; credit_time_limit=min(30.0, cfg.solve_time_limit), feasibility_only=false,
)
if z_smooth !== nothing && st_qp == "OPTIMAL"
    sol.metrics["paper_squared_balance"] = qp_obj
    sol.metrics["credit_qp_seconds"] = time() - t_qp0
    sol = EL.Solution(sol.x, z_smooth, sol.s, sol.objective, sol.status, sol.build_time, sol.solve_time, sol.metrics, out_smooth)
    stage_done!(sp, 5, "OPTIMAL sq_balance=$(round(qp_obj; digits=2))")
else
    stage_done!(sp, 5, "kept combinatorial credit witness ($st_qp)")
end

stage_start!(sp, 6, basename(abspath(ARGS[3])))
final_errs = verify_solution(I, cfg, sol; require_certification=false)
if !isempty(final_errs)
    stage_fail!(sp, 6, "$(length(final_errs)) error(s)")
    stage_finish!(sp)
    error(join(final_errs, "; "))
end
EL.write_incumbent_checkpoint(I, cfg, sol, ARGS[3])
write_reports(I, cfg, sol, ARGS[3])
stage_done!(sp, 6, "0 errors, CSVs + report.pdf")
stage_finish!(sp)

println("REPAIR VERIFIED before=$(sum(source.s)) after=$(sum(sol.s)) gained=$(length(sol.x)-length(source.x))")
flush(stdout)
