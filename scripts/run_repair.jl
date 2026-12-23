# Usage: julia --project=. -t 4 scripts/run_repair.jl INPUT HINT_OR_NONE OUTPUT [repair_seconds] [author_roots] [polish_seconds] [config_path]
include(joinpath(@__DIR__,"..","src","EquiLedger.jl"))
using .EquiLedger, TOML
const EL = EquiLedger
length(ARGS) >= 3 || error("expected INPUT HINT_OR_NONE OUTPUT [repair_seconds] [author_roots] [polish_seconds] [config_path]")
cfg_path = length(ARGS) >= 7 ? ARGS[7] : joinpath(ARGS[3], "config.toml")
cfg = isfile(cfg_path) ? Config(cfg_path) : Config(global_cap=11,respect_cap_over_minimum=true,rho=0.5,
           solve_time_limit=120.0,solver_threads=4,progress_every=100)
I = load_instance(ARGS[1], cfg)

hint_arg = ARGS[2]
credit_path = (lowercase(strip(hint_arg)) == "none" || isempty(strip(hint_arg))) ? "" : joinpath(dirname(hint_arg), "credit_start.csv")
source = initialize_feasible_assignment(I, cfg; hint_path=hint_arg, credit_path=credit_path, seconds=60.0)
println("[repair] initialized assignments=$(length(source.x)) shortfall=$(sum(source.s)) init_s=$(round(source.metrics["init_seconds"],digits=2))"); flush(stdout)
errors = verify_solution(I, cfg, source; require_certification=false)
isempty(errors) || error(join(errors, "; "))

seconds = length(ARGS) >= 4 ? parse(Float64, ARGS[4]) : 180.0
author_roots = length(ARGS) >= 5 ? (lowercase(ARGS[5]) in ("true", "1", "author_roots")) : cfg.repair_author_roots
polish_seconds = length(ARGS) >= 6 ? parse(Float64, ARGS[6]) : 30.0

sol = EL.repair_coverage(I, cfg, source; seconds, author_roots)
if sum(sol.s) > 0
    cut_rows = EL.write_bottleneck_cut(I, cfg, sol, joinpath(ARGS[3], "bottleneck_cut.csv"))
    println("[repair] exported bottleneck_cut.csv rows=$(length(cut_rows))"); flush(stdout)
end
if polish_seconds > 0
    sol = EL.polish_assignments(I, cfg, sol; seconds=polish_seconds)
    println("[polish] swaps=$(Int(sol.metrics["polish_swaps"])) affinity=$(round(sol.metrics["affinity"],digits=2)) coauthor_pairs=$(Int(sol.metrics["coauthor_same_paper_pairs"])) overlaps=$(Int(sol.metrics["co_review_overlaps"]))"); flush(stdout)
end

# Smooth paper service credits via the standalone convex QP (falling back to the combinatorial witness on timeout)
loads = zeros(Int, length(I.reviewer_ids))
for (r, _) in keys(sol.x); loads[r] += 1; end
t_qp0 = time()
z_smooth, st_qp, qp_obj, out_smooth = EL.balance_credits(I, cfg, loads; credit_time_limit=min(30.0, cfg.solve_time_limit), feasibility_only=false)
if z_smooth !== nothing && st_qp == "OPTIMAL"
    sol.metrics["paper_squared_balance"] = qp_obj
    sol.metrics["credit_qp_seconds"] = time() - t_qp0
    sol = EL.Solution(sol.x, z_smooth, sol.s, sol.objective, sol.status, sol.build_time, sol.solve_time, sol.metrics, out_smooth)
    println("[credit] smoothed paper balances via QP in $(round(time()-t_qp0,digits=2))s (sq_balance=$(round(qp_obj,digits=2)))"); flush(stdout)
end

EL.write_incumbent_checkpoint(I, cfg, sol, ARGS[3])
write_reports(I, cfg, sol, ARGS[3])
println("REPAIR VERIFIED before=$(sum(source.s)) after=$(sum(sol.s)) gained=$(length(sol.x)-length(source.x))")
flush(stdout)
