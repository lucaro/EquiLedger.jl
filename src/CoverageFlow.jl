# Coverage-only circulation. See specs/COVERAGE_FLOW.md for the equivalence
# proof. This does not establish integrality of later objective-stage locks.
function coverage_flow_eligibility(I::Instance, cfg::Config)
    capacities = vcat([(1+cfg.rho)*cfg.n], (1+cfg.rho).*I.frozen_debt,
                      I.ledger_capacity)
    all(c -> isfinite(c) && c >= 0 && isinteger(c), capacities) ||
        return "nonintegral or invalid credit capacity/committed count"
    all(p -> 0 <= I.carried[p] <= cfg.n, 1:npapers(I)) ||
        return "invalid carried coverage"
    all(r -> 0 <= I.lower[r] <= I.upper[r], 1:nreviewers(I)) ||
        return "contradictory load bounds"
    return nothing
end

# Independent linear-time checks of the extracted assignment and attribution;
# never trust rounded solver values without checking the original constraints.
function validate_coverage_flow(I, cfg, x, z, outside, shortfall)
    tol = 1e-6
    loads = zeros(Int, nreviewers(I)); incoming = zeros(Int, npapers(I))
    credit = zeros(npapers(I)); service = zeros(nreviewers(I))
    by_reviewer = [Set{Int}() for _ in 1:nreviewers(I)]
    for (r,p) in keys(x)
        1 <= r <= nreviewers(I) && 1 <= p <= npapers(I) || return false
        push!(by_reviewer[r], p)
    end
    for r in 1:nreviewers(I)
        selected = by_reviewer[r]
        isempty(selected) && continue
        eligible = Set(first.(candidate_edges(I, cfg, r)))
        issubset(selected, eligible) || return false
        for p in selected
            x[(r,p)] == 1.0 || return false
            loads[r] += 1; incoming[p] += 1
        end
    end
    for ((r,p), v) in z
        r in I.paper_authors[p] || return false
        isfinite(v) && v >= -tol || return false
        credit[p] += v; service[r] += v
    end
    for r in 1:nreviewers(I)
        I.lower[r] <= loads[r] <= I.upper[r] || return false
        isfinite(outside[r]) || return false
        cap = I.is_author[r] ? (1+cfg.rho)*I.frozen_debt[r] : 0.0
        -tol <= outside[r] <= cap+tol || return false
        if I.is_author[r]
            abs(service[r]+outside[r]-loads[r]-I.ledger_capacity[r]) <= tol || return false
        end
    end
    for p in 1:npapers(I)
        credit[p] <= (1+cfg.rho)*cfg.n+tol || return false
        shortfall[p] >= 0 || return false
        incoming[p]+I.carried[p]+shortfall[p] == cfg.n || return false
    end
    return true
end

function solve_coverage_flow(I::Instance, cfg::Config; feasibility_only=false)
    reason = coverage_flow_eligibility(I, cfg)
    reason === nothing || return (; status="UNSUPPORTED", reason)
    started = time()
    P, R = npapers(I), nreviewers(I)
    S, T = 1, 2
    O = 2; A = O+P; G = A+R; D = G+R
    model = Model(HiGHS.Optimizer)
    set_string_names_on_creation(model, false)
    # HiGHS's global scheduler is process-wide; never pass a different value
    # than any other solve in this process (see balance_credits).
    cfg.solver_threads >= 0 && set_attribute(model, "threads", cfg.solver_threads)
    set_attribute(model, "solver", "simplex")
    set_attribute(model, "time_limit", cfg.solve_time_limit)
    if isempty(cfg.solver_log_file)
        set_silent(model)
    else
        set_attribute(model, "log_to_console", false)
        set_attribute(model, "log_file", cfg.solver_log_file * ".coverage-flow")
    end
    balance = [AffExpr(0.0) for _ in 1:D+P]
    function arc(u, v, lo, hi)
        f = @variable(model, lower_bound=lo, upper_bound=hi)
        add_to_expression!(balance[u], -1.0, f)
        add_to_expression!(balance[v], 1.0, f)
        return f
    end
    progress_stage(cfg, "coverage flow build", "start")
    z = Dict{Tuple{Int,Int},VariableRef}()
    for p in 1:P
        arc(S, O+p, 0, (1+cfg.rho)*cfg.n)
        for r in I.paper_authors[p]
            z[(r,p)] = arc(O+p, A+r, 0, Inf)
        end
        demand = cfg.n-I.carried[p]
        arc(D+p, T, feasibility_only ? demand : 0, demand)
    end
    progress_stage(cfg, "coverage flow build", "paper arcs done elapsed=$(round(time()-started; digits=2))s")
    outside = Dict{Int,VariableRef}()
    x = Dict{Tuple{Int,Int},VariableRef}()
    for r in 1:R
        if I.is_author[r]
            outside[r] = arc(S, A+r, 0, (1+cfg.rho)*I.frozen_debt[r])
            arc(A+r, T, I.ledger_capacity[r], I.ledger_capacity[r])
        else
            arc(S, A+r, 0, I.upper[r])
        end
        arc(A+r, G+r, I.lower[r], I.upper[r])
        for (p, _) in candidate_edges(I, cfg, r)
            x[(r,p)] = arc(G+r, D+p, 0, 1)
        end
    end
    progress_stage(cfg, "coverage flow build", "reviewer arcs done elapsed=$(round(time()-started; digits=2))s")
    arc(T, S, 0, Inf)
    @constraint(model, [i in eachindex(balance)], balance[i] == 0)
    progress_stage(cfg, "coverage flow build", "balance constraints done elapsed=$(round(time()-started; digits=2))s")
    if feasibility_only
        # Feasibility gate: any feasible flow settles the question; a zero
        # objective lets the solver stop at the first feasible basis.
        @objective(model, Min, 0.0)
    else
        # Generic sum(...; init=AffExpr(...)) copies the growing expression.
        # Accumulate in place so objective construction is linear in edge count.
        coverage_objective = AffExpr(0.0)
        for variable in values(x)
            add_to_expression!(coverage_objective, 1.0, variable)
        end
        @objective(model, Max, coverage_objective)
    end
    build_seconds = time()-started
    progress_stage(cfg, "coverage flow build", "done elapsed=$(round(build_seconds; digits=2))s")
    st = optimize_stage!(model, cfg, "coverage flow")
    if feasibility_only
        st == JuMP.MOI.OPTIMAL &&
            return (; status="FEASIBLE", reason="feasible coverage flow exists")
        st == JuMP.MOI.INFEASIBLE &&
            return (; status="INFEASIBLE", reason="flow infeasibility proved")
        return (; status=string(st),
                reason="feasibility not settled: no optimal or infeasible proof")
    end
    if st != JuMP.MOI.OPTIMAL || primal_status(model) != JuMP.MOI.FEASIBLE_POINT
        return (; status=string(st), reason="no optimal flow witness")
    end
    chosen = Dict{Tuple{Int,Int},Float64}()
    for (k,v) in x
        val = value(v)
        isfinite(val) && abs(val-round(val)) <= 1e-7 && -1e-7 <= val <= 1+1e-7 ||
            return (; status="INVALID", reason="nonintegral assignment witness")
        val > 0.5 && (chosen[k] = 1.0)
    end
    credits = Dict(k=>value(v) for (k,v) in z)
    frozen = [haskey(outside,r) ? value(outside[r]) : 0.0 for r in 1:R]
    shortfall = cfg.n .- I.carried
    for (_,p) in keys(chosen); shortfall[p] -= 1; end
    validate_coverage_flow(I,cfg,chosen,credits,frozen,shortfall) ||
        return (; status="INVALID", reason="original coverage constraints failed verification")
    abs(objective_value(model)-length(chosen)) <= 1e-6 ||
        return (; status="INVALID", reason="coverage objective does not match witness")
    return (; status="OPTIMAL", reason="verified integral flow", x=chosen, z=credits,
            outside=frozen, shortfall, build_seconds, seconds=time()-started)
end
