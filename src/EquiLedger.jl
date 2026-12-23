module EquiLedger

using JuMP, HiGHS, TOML, Printf
using DelimitedFiles, Dates

export Instance, Config, solve_instance!, verify_solution, write_reports,
       load_instance, run_pipeline, propose_exceptions,
       load_ledger, resume_pipeline, feasibility_report, run_feasibility_check,
       repair_coverage, write_bottleneck_cut, polish_assignments,
       initialize_feasible_assignment,
       load_ac_instance, solve_ac_instance!, verify_ac_solution,
       write_ac_reports, write_ac_pdf_report, run_ac_pipeline,
       StageProgress, set_progress_ui!, stage_start!, stage_update!,
       stage_done!, stage_skip!, stage_fail!, stage_finish!

include("ProgressUI.jl")

# ---------- Config ----------

Base.@kwdef mutable struct Config
    n::Int = 4
    tau::Float64 = 0.0
    delta::Float64 = 1.0
    rho::Float64 = 0.25
    global_cap::Int = 8
    volunteer_target::Int = 4
    author_upper_margin::Int = 0                  # extra reviews above ceil(debt) allowed per author
    fallback_score::Float64 = 0.0
    quality_loss::Float64 = 0.0  # Experimental relative affinity-loss budget.
    eta::Float64 = 0.0           # Experimental upward target shift.
    objective_tolerance::Float64 = 1e-7
    w_cov::Float64 = 1000.0
    w_aff::Float64 = 1.0
    w_up::Float64 = 0.05
    w_dev::Float64 = 0.01
    cap_conflict_policy::String = "respect_cap"   # v1 default; others: see DESIGN §3.3
    respect_cap_over_minimum::Bool = false        # debt>cap authors: load=cap, shortfall visible
    allow_bounded_stages::Bool = false            # explicit opt-in; never implies policy relaxation
    stage_relative_gap::Float64 = 0.001           # bound gap for affinity/fairness/balance
    coverage_absolute_gap::Int = 0               # integer missing-slot optimality budget
    warm_start_path::String = ""                 # reviewer_id,paper_id hints (not locks)
    solve_time_limit::Float64 = 600.0
    solver_threads::Int = 1                       # HiGHS threads; 0 uses all cores
    solver_log_file::String = ""                  # HiGHS log path; empty keeps solver silent
    progress_every::Int = 0                       # build prints every k reviewers; 0 disables
    direct_solver::Bool = false                   # direct_model handoff; skips JuMP cache copy
    string_names::Bool = true                     # variable/constraint name strings
    coverage_flow::Bool = false                    # opt-in guarded coverage-only circulation
    relax_integrality::Bool = false               # LP probe: x in [0,1] instead of binary
    solver_parallel::String = ""                  # HiGHS parallel: "on"/"choose"/"off"; empty leaves default
    # Methodological / ablation toggles for coverage repair and 2-swap polishing:
    repair_author_roots::Bool = false             # allow credit-feasible spare-band author roots in repair_coverage
    repair_coupled_handoff::Bool = true           # allow coupled credit-and-load handoff when direct roots stall
    repair_bottleneck_first::Bool = true          # prioritize lowest-degree deficient papers within shortest BFS hop
    repair_sort_by_affinity::Bool = true          # sort candidate edges by descending affinity during repair
    repair_avoid_same_paper_coauthors::Bool = true # soft preference against assigning co-authors to same paper in repair
    polish_lead_reviewer::Bool = true             # improve lead-reviewer coverage >= polish_lead_threshold in polisher
    polish_lead_threshold::Float64 = 0.75         # lead-reviewer affinity threshold
    polish_avoid_same_paper_coauthors::Bool = true # reduce same-paper conference co-author pairs in polisher
    polish_avoid_co_review_cliques::Bool = true   # reduce reviewer pairs sharing >= 2 papers in polisher
    polish_avoid_off_track_authors::Bool = true   # prefer author-reviewers reviewing within their authored tracks
    polish_minimize_track_spread::Bool = true     # minimize extra topical tracks per reviewer in polisher
    polish_equity_and_affinity::Bool = true       # improve worst-off paper min score and total affinity in polisher
    repair_prefer_authored_tracks::Bool = true    # prefer in-track target papers for author-reviewers during repair
end

Config(path::String) = begin
    c = Config()
    if isfile(path)
        d = TOML.parsefile(path)
        for (k, v) in d
            if hasproperty(c, Symbol(k))
                setproperty!(c, Symbol(k), v)
            else
                @warn "Unknown config key $k ignored"
            end
        end
    end
    c
end

# ---------- Instance ----------

mutable struct Instance
    paper_ids::Vector{String}
    paper_index::Dict{String,Int}
    num_authors::Vector{Int}                  # full author list size (audit)

    reviewer_ids::Vector{String}
    reviewer_index::Dict{String,Int}
    is_author::Vector{Bool}                   # kind == author
    cap_override::Vector{Union{Int,Nothing}}

    # authorship (paper -> list of authors as reviewer indices; only pool authors)
    paper_authors::Vector{Vector{Int}}
    # full authorship count per paper (from authorships.csv, incl. non-pool)
    full_author_count::Vector{Int}

    # affinity edges (eligible candidates), reviewer-major CSR-ish
    aff_edges_rev::Vector{Vector{Tuple{Int,Float64}}}   # per reviewer: (paper_idx, score)
    conflicted::Set{Tuple{Int,Int}}                     # (reviewer_idx, paper_idx)
    no_score::Vector{Bool}

    # derived
    debt::Vector{Float64}
    lower::Vector{Int}
    upper::Vector{Int}
    cap::Vector{Int}
    waived_minima::Vector{Int}          # deprecated: kept for report compatibility
    candidate_capped::Vector{Int}       # diagnostic: safe candidates below minimum
    # resume state (all zeros/empty for fresh runs)
    ledger_capacity::Vector{Float64}    # ledger review entries resolving to the reviewer
    carried::Vector{Int}                # valid in-progress/completed reviews on active papers
    carried_pairs::Set{Tuple{Int,Int}}  # (reviewer, paper) already served by the ledger
    effective_debt::Vector{Float64}     # gross debt minus committed service
    frozen_debt::Vector{Float64}        # obligations outside the active paper set
    # optional topical tracks (paper_tracks.csv or track_id column in papers.csv)
    track_ids::Vector{String}
    track_index::Dict{String,Int}
    paper_track::Vector{Int}            # 0 when no track is assigned to paper p
    track_similarity::Matrix{Float64}   # T x T similarity matrix in [0, 1] (diagonal = 1.0)
    paper_all_authors::Vector{Vector{String}} # all author IDs per paper (including non-pool authors)

    Instance() = new(String[], Dict{String,Int}(), Int[],
                     String[], Dict{String,Int}(), Bool[], Union{Int,Nothing}[],
                     Vector{Vector{Int}}(), Int[],
                     Vector{Vector{Tuple{Int,Float64}}}(), Set{Tuple{Int,Int}}(), Bool[],
                     Float64[], Int[], Int[], Int[], Int[], Int[],
                     Float64[], Int[], Set{Tuple{Int,Int}}(), Float64[], Float64[],
                     String[], Dict{String,Int}(), Int[], Matrix{Float64}(undef, 0, 0),
                     Vector{Vector{String}}())
end

npapers(I::Instance) = length(I.paper_ids)
nreviewers(I::Instance) = length(I.reviewer_ids)
ntracks(I::Instance) = length(I.track_ids)
has_tracks(I::Instance) = !isempty(I.track_ids) && any(>(0), I.paper_track)

# ---------- CSV loading ----------

function _read_csv(path::String, expected_cols::Int, what::String)
    isfile(path) || error("Missing file: $path ($what)")
    rows = Vector{Vector{String}}()
    for (i, line) in enumerate(eachline(path))
        line = strip(line)
        (isempty(line) || startswith(line, "#")) && continue
        parts = split(line, ',')
        length(parts) == expected_cols ||
            error("$(what) line $i: expected $expected_cols fields, got $(length(parts)): $line")
        push!(rows, String.(strip.(parts)))
    end
    isempty(rows) && error("$what file is empty: $path")
    header = rows[1]
    data = rows[2:end]
    return header, data
end

function _intern_track!(I::Instance, tid::AbstractString)::Int
    s = strip(String(tid))
    isempty(s) && return 0
    idx = get(I.track_index, s, 0)
    if idx == 0
        idx = length(I.track_ids) + 1
        I.track_index[s] = idx
        push!(I.track_ids, s)
    end
    return idx
end

function _load_track_similarity!(I::Instance, dir::String)
    T = ntracks(I)
    I.track_similarity = zeros(Float64, T, T)
    for t in 1:T
        I.track_similarity[t, t] = 1.0
    end
    for fname in ("track_affinities.csv", "track_similarity.csv")
        ta_path = joinpath(dir, fname)
        isfile(ta_path) || continue
        th, trows = _read_csv(ta_path, 3, fname)
        th in (["track_1", "track_2", "similarity"],
               ["track_1", "track_2", "score"],
               ["track_id_1", "track_id_2", "similarity"],
               ["track_id_1", "track_id_2", "score"]) ||
            error("$fname header must be track_1,track_2,similarity")
        for r in trows
            t1 = _intern_track!(I, r[1])
            t2 = _intern_track!(I, r[2])
        end
        if ntracks(I) > T
            T_new = ntracks(I)
            M = zeros(Float64, T_new, T_new)
            M[1:T, 1:T] .= I.track_similarity
            for t in (T + 1):T_new; M[t, t] = 1.0; end
            I.track_similarity = M
            T = T_new
        end
        for r in trows
            t1 = I.track_index[r[1]]
            t2 = I.track_index[r[2]]
            sim = parse(Float64, r[3])
            0.0 <= sim <= 1.0 || error("$fname similarity out of [0,1]: $sim for $(r[1]),$(r[2])")
            I.track_similarity[t1, t2] = sim
            I.track_similarity[t2, t1] = sim
        end
        for t in 1:T
            I.track_similarity[t, t] = 1.0
        end
        break
    end
    return I
end

function load_instance(dir::String, cfg::Config)::Instance
    I = Instance()

    # papers.csv: paper_id,num_authors[,track_id]
    p_path = joinpath(dir, "papers.csv")
    isfile(p_path) || error("Missing file: $p_path (papers)")
    p_rows = Vector{Vector{String}}()
    for (i, line) in enumerate(eachline(p_path))
        line = strip(line)
        (isempty(line) || startswith(line, "#")) && continue
        parts = String.(strip.(split(line, ',')))
        (length(parts) == 2 || length(parts) == 3) ||
            error("papers line $i: expected 2 or 3 fields, got $(length(parts)): $line")
        push!(p_rows, parts)
    end
    isempty(p_rows) && error("papers file is empty: $p_path")
    h = p_rows[1]
    (h == ["paper_id", "num_authors"] || h == ["paper_id", "num_authors", "track_id"]) ||
        error("papers header must be paper_id,num_authors or paper_id,num_authors,track_id")
    has_inline_track = (length(h) == 3)
    for r in p_rows[2:end]
        pid = r[1]; na = parse(Int, r[2])
        haskey(I.paper_index, pid) && error("duplicate paper $pid")
        I.paper_index[pid] = length(I.paper_ids) + 1
        push!(I.paper_ids, pid); push!(I.num_authors, na)
        push!(I.paper_authors, Int[])
        push!(I.paper_all_authors, String[])
        push!(I.full_author_count, 0)
        t_idx = (has_inline_track && length(r) == 3) ? _intern_track!(I, r[3]) : 0
        push!(I.paper_track, t_idx)
    end

    # Optional paper_tracks.csv: paper_id,track_id (overrides or supplies track mapping)
    t_path = joinpath(dir, "paper_tracks.csv")
    if isfile(t_path)
        th, trows = _read_csv(t_path, 2, "paper_tracks")
        th in (["paper_id", "track_id"], ["paper_id", "track"]) ||
            error("paper_tracks.csv header must be paper_id,track_id")
        seen_tp = Set{Int}()
        for r in trows
            pi = get(I.paper_index, r[1], 0)
            pi == 0 && continue
            pi in seen_tp && error("duplicate paper $(r[1]) in paper_tracks.csv")
            push!(seen_tp, pi)
            I.paper_track[pi] = _intern_track!(I, r[2])
        end
    end

    # reviewers.csv: reviewer_id,kind,cap_override
    h, rows = _read_csv(joinpath(dir, "reviewers.csv"), 3, "reviewers")
    @assert h == ["reviewer_id", "kind", "cap_override"]
    rev_index_lc = Dict{String,Int}()
    for r in rows
        rid = r[1]; kind = lowercase(r[2])
        kind in ("author", "volunteer") || error("unknown kind '$kind' for $rid")
        haskey(I.reviewer_index, rid) && error("duplicate reviewer $rid")
        idx = length(I.reviewer_ids) + 1
        I.reviewer_index[rid] = idx
        rev_index_lc[lowercase(rid)] = idx
        push!(I.reviewer_ids, rid)
        push!(I.is_author, kind == "author")
        push!(I.cap_override, isempty(r[3]) ? nothing : parse(Int, r[3]))
        push!(I.aff_edges_rev, Tuple{Int,Float64}[])
        push!(I.no_score, true)
    end
    lookup_rev(id::AbstractString) = get(I.reviewer_index, id, get(rev_index_lc, lowercase(id), nothing))

    # authorships.csv: reviewer_id,paper_id  (includes non-pool authors)
    h, rows = _read_csv(joinpath(dir, "authorships.csv"), 2, "authorships")
    @assert h == ["reviewer_id", "paper_id"]
    author_seen = Set{Tuple{String,String}}()
    for r in rows
        aid, pid = r[1], r[2]
        key = (lowercase(aid), pid)
        key in author_seen && error("duplicate authorship $key")
        push!(author_seen, key)
        pi = get(I.paper_index, pid, nothing)
        pi === nothing && error("authorship references unknown paper $pid")
        I.full_author_count[pi] += 1
        push!(I.paper_all_authors[pi], aid)
        ri = lookup_rev(aid)
        if ri !== nothing
            push!(I.paper_authors[pi], ri)
        end
    end

    # affinity.csv: reviewer_id,paper_id,score
    # Scores are in [0,1]; -Inf marks a forbidden pair. A forbidden entry proves
    # the matrix covers this reviewer, so it does not clear the unscored flag.
    h, rows = _read_csv(joinpath(dir, "affinity.csv"), 3, "affinity")
    @assert h == ["reviewer_id", "paper_id", "score"]
    aff_seen = Set{Tuple{Int,Int}}()
    for r in rows
        aid, pid, sc = r[1], r[2], parse(Float64, r[3])
        ri = lookup_rev(aid)
        ri === nothing && continue          # affinity for non-pool reviewer: ignore
        pi = get(I.paper_index, pid, nothing)
        pi === nothing && error("affinity references unknown paper $pid")
        pair = (ri, pi)
        if sc == -Inf
            push!(I.conflicted, pair)       # forbidden pair overrides any finite score
        else
            0.0 <= sc <= 1.0 || error("affinity score out of [0,1]: $sc for $aid,$pid")
            pair in aff_seen && error("duplicate finite affinity entry for $aid,$pid")
            push!(aff_seen, pair)
            I.no_score[ri] = false          # only a finite entry proves coverage
            push!(I.aff_edges_rev[ri], (pi, sc))
        end
    end
    for p in 1:npapers(I)
        if I.full_author_count[p] > 0 && I.full_author_count[p] != I.num_authors[p]
            @warn "authorship count ($(I.full_author_count[p])) != declared num_authors ($(I.num_authors[p])) for paper $(I.paper_ids[p])" maxlog=5
        end
    end

    # conflicts.csv: reviewer_id,paper_id (optional when the matrix carries -Inf)
    cpath = joinpath(dir, "conflicts.csv")
    if isfile(cpath)
        h, rows = _read_csv(cpath, 2, "conflicts")
        @assert h == ["reviewer_id", "paper_id"]
        for r in rows
            ri = lookup_rev(r[1])
            ri === nothing && continue
            pi = get(I.paper_index, r[2], nothing)
            pi === nothing && continue
            push!(I.conflicted, (ri, pi))
        end
    end

    # existing_review_load.csv: optional cross-track prior load and debt
    # Supports 2 columns (profile_id,existing_load or reviewer_id,existing_load)
    # or 3 columns (...,existing_debt).
    R = nreviewers(I)
    frozen = zeros(Float64, R)
    committed = zeros(Int, R)
    expath = joinpath(dir, "existing_review_load.csv")
    if isfile(expath)
        h_ex, rows_ex = open(expath, "r") do f
            header = String[]
            rows_out = Vector{String}[]
            for (ln, raw) in enumerate(eachline(f))
                line = strip(raw)
                (isempty(line) || startswith(line, "#")) && continue
                parts = [strip(p) for p in split(line, ','; keepempty=true)]
                if isempty(header)
                    header = parts
                else
                    push!(rows_out, parts)
                end
            end
            header, rows_out
        end
        (length(h_ex) >= 2 && h_ex[1] in ("profile_id", "reviewer_id") && h_ex[2] == "existing_load") ||
            error("existing_review_load.csv header mismatch: $h_ex")
        has_ex_debt = length(h_ex) >= 3 && h_ex[3] in ("existing_debt", "frozen_debt", "prior_debt")
        seen_ex = Set{Int}()
        for r in rows_ex
            ri = lookup_rev(r[1])
            ri === nothing && continue
            ri in seen_ex && error("duplicate reviewer $(r[1]) in existing_review_load.csv")
            push!(seen_ex, ri)
            lv = parse(Int, r[2])
            lv >= 0 || error("negative existing_load $lv for $(r[1])")
            committed[ri] = lv
            if has_ex_debt && !isempty(r[3])
                dv = parse(Float64, r[3])
                (isfinite(dv) && dv >= 0.0) || error("invalid existing_debt $(r[3]) for $(r[1])")
                frozen[ri] = dv
            else
                frozen[ri] = Float64(lv)
            end
        end
    end

    _load_track_similarity!(I, dir)
    build_derived!(I, cfg; frozen=frozen, committed=committed)
    return I
end

# ---------- Derived quantities ----------

function build_derived!(I::Instance, cfg::Config;
                        frozen=I.frozen_debt, committed=round.(Int, I.ledger_capacity))
    R = nreviewers(I); P = npapers(I)
    length(frozen) == R || (frozen = zeros(Float64, R))
    length(committed) == R || (committed = zeros(Int, R))

    # Gross obligations survive withdrawals; service and coverage are separate.
    I.frozen_debt = copy(Float64.(frozen))
    I.ledger_capacity = Float64.(committed)
    isempty(I.carried) && (I.carried = zeros(Int, P))
    I.debt = zeros(R)
    for p in 1:P, r in I.paper_authors[p]
        I.debt[r] += cfg.n / max(1, I.full_author_count[p])
    end
    I.debt .+= frozen
    I.effective_debt = max.(0.0, I.debt .- committed)

    I.cap = Vector{Int}(undef, R)
    for r in 1:R
        c = if I.is_author[r]
            min(cfg.global_cap, ceil(Int, I.debt[r]) + max(1, cfg.author_upper_margin))
        else
            min(cfg.volunteer_target, cfg.global_cap)
        end
        if I.cap_override[r] !== nothing
            c = min(cfg.global_cap, I.cap_override[r])
        end
        I.cap[r] = c
    end

    empty!(I.waived_minima)
    empty!(I.candidate_capped)
    I.lower = zeros(Int, R)
    I.upper = zeros(Int, R)
    # Bounds apply to NEW assignments; every ledger review consumes capacity.
    for r in 1:R
        if I.is_author[r]
            remaining = I.effective_debt[r]
            lo = floor(Int, remaining + 1e-9)
            hi = min(max(0, I.cap[r] - Int(committed[r])), ceil(Int, remaining - 1e-9) + cfg.author_upper_margin)
        else
            lo = 0
            hi = max(0, min(I.cap[r], cfg.volunteer_target)
                      - Int(committed[r]))
        end
        # Debt above the cap leaves an inverted band (floor(debt) > cap).
        # Default keeps it visible and infeasible; the explicit cap-wins policy
        # pins the author to the cap so under-delivery stays report-visible.
        if lo > hi && I.is_author[r] && cfg.respect_cap_over_minimum
            lo = hi
        end
        # Neither caps nor sparse candidates silently waive an obligation.
        # Contradictory bounds remain visible and make the normal solve infeasible.
        candidate_count(I, cfg, r) < lo && push!(I.candidate_capped, r)
        I.lower[r] = lo
        I.upper[r] = hi
    end
    return I
end

# ---------- Review ledger ----------

const LedgerEntry = NamedTuple{(:type, :reviewer, :paper, :value),
                               Tuple{String, String, String, String}}

"""Load the persistent service ledger. Review rows record completed or
in-progress reviews; debt rows record frozen obligations from earlier rounds;
exception rows are audit history. Duplicate entries are rejected."""
function load_ledger(path::String)::Vector{LedgerEntry}
    isfile(path) || error("Missing ledger file: $path")
    out = LedgerEntry[]
    seen = Set{Tuple{String, String, String}}()
    header_seen = false
    for (i, line) in enumerate(eachline(path))
        line = strip(line)
        (isempty(line) || startswith(line, "#")) && continue
        parts = strip.(split(line, ','))
        if !header_seen
            parts == ["type", "reviewer_id", "paper_id", "value"] ||
                error("ledger header mismatch: $line")
            header_seen = true
            continue
        end
        length(parts) == 4 || error("ledger line $i: expected 4 fields: $line")
        t, rid, pid, val = parts
        if t == "review"
            val in ("completed", "in_progress") ||
                error("ledger line $i: review value must be completed or in_progress")
            (isempty(rid) || isempty(pid)) &&
                error("ledger line $i: review rows need reviewer and paper")
        elseif t == "debt"
            v = tryparse(Float64, val)
            (v === nothing || !isfinite(v) || v < 0) && error("ledger line $i: debt value must be a nonnegative number")
            isempty(rid) && error("ledger line $i: debt rows need a reviewer")
        elseif t == "exception"
            error("ledger line $i: exception rows are not applied by this version")
        else
            error("ledger line $i: unknown type '$t'")
        end
        key = (t, rid, pid)
        key in seen && error("ledger line $i: duplicate entry $key")
        push!(seen, key)
        push!(out, (type=t, reviewer=rid, paper=pid, value=val))
    end
    header_seen || error("ledger file has no header")
    return out
end

# Eligible edges for reviewer r (used by model builder and fallback construction)
function candidate_edges(I::Instance, cfg::Config, r::Int)::Vector{Tuple{Int,Float64}}
    if !I.no_score[r]
        return [(p, s) for (p, s) in I.aff_edges_rev[r] if s >= cfg.tau && !((r, p) in I.conflicted) && !(r in I.paper_authors[p]) && !((r, p) in I.carried_pairs)]
    else
        # no-score reviewer: fallback edges to all non-conflicted, non-authored papers
        return [(p, cfg.fallback_score) for p in 1:npapers(I)
                if !((r, p) in I.conflicted) && !(r in I.paper_authors[p]) && !((r, p) in I.carried_pairs)]
    end
end

# Number of eligible candidate edges, without materializing them (O(degree) or O(P)
# for no-score reviewers; the latter is bounded by the small no-score population).
function candidate_count(I::Instance, cfg::Config, r::Int)::Int
    if !I.no_score[r]
        return count(e -> e[2] >= cfg.tau && !((r, e[1]) in I.conflicted) &&
                        !(r in I.paper_authors[e[1]]) && !((r, e[1]) in I.carried_pairs),
                     I.aff_edges_rev[r])
    else
        cnt = 0
        for p in 1:npapers(I)
            ((r, p) in I.conflicted || r in I.paper_authors[p] || (r, p) in I.carried_pairs) || (cnt += 1)
        end
        return cnt
    end
end

# ---------- Progress reporting ----------

function progress_stage(cfg::Config, name::String, detail::String="start")
    cfg.progress_every > 0 || return
    println("[STAGE] ", name, " | ", detail, " | utc=", Dates.now(Dates.UTC))
    flush(stdout)
end

# Pure decision rule: a feasible point is not necessarily a certified optimum.
function accept_stage(status::String, feasible::Bool, incumbent::Real, bound::Real,
                      coverage::Bool, cfg::Config; minimize::Bool=coverage)
    feasible && isfinite(incumbent) || return false
    status == "OPTIMAL" && return true
    cfg.allow_bounded_stages && status == "TIME_LIMIT" && isfinite(bound) || return false
    gap = minimize ? incumbent - bound : bound - incumbent
    gap >= -cfg.objective_tolerance || return false
    if coverage
        # Shortfall is integer: ceil(lower bound) is itself a valid lower bound.
        return round(Int, incumbent) - ceil(Int, bound - cfg.objective_tolerance) <= cfg.coverage_absolute_gap
    end
    return gap <= cfg.stage_relative_gap * max(abs(incumbent), 1.0) + cfg.objective_tolerance
end

function stage_accepted(model, cfg, metrics, name; coverage=false)
    feasible = primal_status(model) == JuMP.MOI.FEASIBLE_POINT
    incumbent = feasible ? objective_value(model) : NaN
    bound = try objective_bound(model) catch; NaN end
    metrics[name * "_incumbent"] = incumbent
    metrics[name * "_bound"] = bound
    status = string(termination_status(model))
    accepted = accept_stage(status, feasible, incumbent, bound, coverage, cfg;
                            minimize=objective_sense(model) == JuMP.MOI.MIN_SENSE)
    metrics[name * "_accepted"] = accepted ? 1.0 : 0.0
    metrics[name * "_proven"] = status == "OPTIMAL" ? 1.0 : 0.0
    return accepted
end

# Capture before modifying the model: JuMP invalidates result access on mutation.
function snapshot_start!(model)
    primal_status(model) == JuMP.MOI.FEASIBLE_POINT || return
    vars = all_variables(model)
    vals = value.(vars)
    set_start_value.(vars, vals)
end

function optimize_stage!(model, cfg::Config, name::String)
    progress_stage(cfg, name, "start; ETA unavailable; limit=$(cfg.solve_time_limit)s")
    started = time()
    JuMP.optimize!(model)
    status = termination_status(model)
    detail = "status=$status elapsed=$(round(time()-started; digits=2))s primal=$(primal_status(model))"
    # These attributes are optional across LP/MIP/QP backends. Never let a
    # diagnostic query change the solve result or invent a missing measurement.
    for (label, attribute) in (("solver_seconds", JuMP.MOI.SolveTimeSec()),
                               ("nodes", JuMP.MOI.NodeCount()),
                               ("simplex_iterations", JuMP.MOI.SimplexIterations()),
                               ("objective_bound", JuMP.MOI.ObjectiveBound()))
        # HiGHS may expose an unusable ObjectiveBound for continuous QPs.
        # Count integrality constraints without traversing millions of variables.
        if label == "objective_bound" &&
           num_constraints(model, VariableRef, JuMP.MOI.ZeroOne) == 0 &&
           num_constraints(model, VariableRef, JuMP.MOI.Integer) == 0
            continue
        end
        value = try
            JuMP.MOI.get(model, attribute)
        catch
            nothing
        end
        value === nothing || (detail *= " $label=$value")
    end
    if primal_status(model) == JuMP.MOI.FEASIBLE_POINT
        detail *= " objective=$(objective_value(model))"
    end
    progress_stage(cfg, name, detail)
    return status
end

# ---------- Continuous credit attribution ----------

# Assignments and integer loads are inputs, not decisions in this subproblem.
# The assignment MILP already enforced credit feasibility under the same caps.
function balance_credits(I::Instance, cfg::Config, loads::Vector{Int};
                         credit_time_limit=cfg.solve_time_limit, feasibility_only::Bool=false)
    has_pool_credit = any(!isempty(I.paper_authors[p]) for p in 1:npapers(I))
    if !has_pool_credit
        # Degenerate case: no pool author holds credit. Every balance stays at n.
        outside = [I.is_author[r] ? loads[r] + I.ledger_capacity[r] : 0.0 for r in 1:nreviewers(I)]
        return Dict{Tuple{Int,Int},Float64}(), "OPTIMAL", feasibility_only ? 0.0 : sum(cfg.n^2 for _ in 1:npapers(I)), outside
    end
    model = Model(HiGHS.Optimizer)
    set_silent(model)
    set_attribute(model, "time_limit", credit_time_limit)
    # HiGHS's global scheduler is process-wide. Never pass a different value
    # than any other solve in this process, or the second solve errors with
    # "Option 'threads' is set to N but global scheduler has already been
    # initialized to use M threads".
    cfg.solver_threads >= 0 && set_attribute(model, "threads", cfg.solver_threads)
    credit = Dict{Tuple{Int,Int},VariableRef}()
    by_reviewer = [VariableRef[] for _ in I.reviewer_ids]
    by_paper = [VariableRef[] for _ in I.paper_ids]
    for p in 1:npapers(I), r in I.paper_authors[p]
        v = @variable(model, lower_bound=0.0)
        credit[(r,p)] = v
        push!(by_reviewer[r], v)
        push!(by_paper[p], v)
    end
    outside = @variable(model, [r in 1:nreviewers(I)], lower_bound=0.0,
                        upper_bound=I.is_author[r] ? max(ceil(I.frozen_debt[r] - 1e-9), (1+cfg.rho)*I.frozen_debt[r], I.ledger_capacity[r]) : 0.0)
    for r in 1:nreviewers(I)
        I.is_author[r] || continue
        @constraint(model, sum(by_reviewer[r]; init=AffExpr(0.0)) + outside[r] == loads[r] + I.ledger_capacity[r])
    end
    # Cap rows only where credit variables exist; constant rows can be rejected
    # as invalid models by the solver backend.
    for p in 1:npapers(I)
        isempty(by_paper[p]) && continue
        @constraint(model, sum(by_paper[p]) <= (1+cfg.rho)*cfg.n)
    end
    if feasibility_only
        # Repair needs a valid credit witness, not the optimal balance QP.
        # Keep every conservation/cap constraint and only remove the objective.
        @objective(model, Min, 0.0)
    else
        @objective(model, Min, sum((cfg.n - sum(by_paper[p]; init=AffExpr(0.0)))^2 for p in 1:npapers(I)))
    end
    stage = feasibility_only ? "credit feasibility (fixed assignments)" : "credit attribution (fixed assignments)"
    optimize_stage!(model, cfg, stage)
    st = string(termination_status(model))
    if termination_status(model) != JuMP.MOI.OPTIMAL
        return nothing, st, NaN, zeros(nreviewers(I))
    end
    values = Dict(k => value(v) for (k,v) in credit if value(v) > 1e-9)
    return values, st, objective_value(model), value.(outside)
end

# ---------- Model ----------

mutable struct Solution
    x::Dict{Tuple{Int,Int},Float64}
    z::Dict{Tuple{Int,Int},Float64}         # (reviewer, paper) credit
    s::Vector{Float64}                       # shortfall per paper
    objective::Float64
    status::String
    build_time::Float64
    solve_time::Float64
    metrics::Dict{String,Float64}
    unattributed::Vector{Float64}            # per-reviewer service outside active credit scope
end

function build_assignment_model(I::Instance, cfg::Config; departure_bounds=nothing,
                                direct::Bool=cfg.direct_solver,
                                string_names::Bool=cfg.string_names,
                                relax::Bool=cfg.relax_integrality)
    R = nreviewers(I); P = npapers(I)
    0 <= cfg.quality_loss <= 1 || error("quality_loss must be in [0,1]")
    isfinite(cfg.stage_relative_gap) && 0 <= cfg.stage_relative_gap <= 1 || error("stage_relative_gap must be in [0,1]")
    cfg.coverage_absolute_gap >= 0 || error("coverage_absolute_gap must be nonnegative")
    0 <= cfg.eta <= 1 || error("eta must be in [0,1]")
    0 <= cfg.fallback_score <= 1 || error("fallback_score must be in [0,1]")
    cfg.objective_tolerance >= 0 || error("objective_tolerance must be nonnegative")
    t_build = time()
    metrics = Dict{String,Float64}()

    # direct_model hands variables straight to HiGHS and skips JuMP's cached
    # copy at first optimize!; string names are per-variable strings that large
    # models never read back. Both preserve the mathematical model.
    model = direct ? direct_model(HiGHS.Optimizer()) : Model(HiGHS.Optimizer)
    string_names || set_string_names_on_creation(model, false)
    if isempty(cfg.solver_log_file)
        set_silent(model)
    else
        # Keep the console silent while writing the log the runner tails.
        set_attribute(model, "log_to_console", false)
        set_attribute(model, "log_file", cfg.solver_log_file)
    end
    set_attribute(model, "time_limit", cfg.solve_time_limit)
    cfg.solver_threads >= 0 && set_attribute(model, "threads", cfg.solver_threads)
    # HiGHS keeps parallel search OFF even when threads>1; without this the big
    # run logged "Using 1 max workers. Parallel search off" despite -t auto.
    cfg.solver_parallel == "" || set_attribute(model, "parallel", cfg.solver_parallel)

    progress_stage(cfg, "model construction", "start; variable ETA excludes constraints and objectives")
    core = build_assignment_core!(model, I, cfg, r -> (I.lower[r], I.upper[r]);
        progress=cfg.progress_every > 0 ? (cfg.progress_every, R) : nothing, relax=relax)
    x, z, s, L = core.x, core.z, core.s, core.L
    edge_per_reviewer = core.edge_per_reviewer
    edge_score_per_reviewer = core.edge_score_per_reviewer

    progress_stage(cfg, "build objectives")
    # Exact squared error on integer loads, including the wider proposal band.
    # Two-point bands use a chord; larger bands need all supporting chords.
    fairness = AffExpr(0.0)
    for r in 1:R
        I.is_author[r] || continue
        lo = I.lower[r]; hi = I.upper[r]
        target = I.effective_debt[r]
        f = target - floor(target)
        target += cfg.eta * f * (1-f)
        if hi > lo + 1
            q = @variable(model, lower_bound=0.0)
            for k in lo:hi-1
                @constraint(model, q >= (k-target)^2 + (2*(k-target)+1)*(L[r]-k))
            end
            add_to_expression!(fairness, q)
        elseif hi > lo
            # In-place accumulation: += copies the whole expression per term
            # (measured O(n²) time and bytes on this profile).
            slope = ((hi-target)^2 - (lo-target)^2) / (hi-lo)
            add_to_expression!(fairness, (lo-target)^2 - slope*lo)
            add_to_expression!(fairness, slope, L[r])
        else
            add_to_expression!(fairness, (lo-target)^2)
        end
    end

    departure = AffExpr(0.0)
    if departure_bounds !== nothing
        normal_lower, normal_upper = departure_bounds
        for r in 1:R
            I.is_author[r] || continue
            below = @variable(model, lower_bound=0.0)
            above = @variable(model, lower_bound=0.0)
            @constraint(model, below >= normal_lower[r] - L[r])
            @constraint(model, above >= L[r] - normal_upper[r])
            departure += below + above
        end
    end

    # Exact squared volunteer loads at integer L via supporting chords.
    # This epigraph adds O(sum volunteer caps) rows, not assignment-edge copies.
    volunteer_balance = AffExpr(0.0)
    for r in 1:R
        I.is_author[r] && continue
        q = @variable(model, lower_bound=0.0)
        for k in 0:max(0, I.upper[r]-1)
            @constraint(model, q >= (2k+1)*L[r] - k*(k+1))
        end
        add_to_expression!(volunteer_balance, q)
    end

    # Affinity is independent of legacy weighted-objective settings.
    aff_obj = AffExpr(0.0)
    for r in 1:R
        for (i, p) in enumerate(edge_per_reviewer[r])
            add_to_expression!(aff_obj, edge_score_per_reviewer[r][i], x[(r, p)])
        end
    end

    # Stage 1: maximize coverage, independent of legacy weights.
    @objective(model, Min, sum(s))

    build_time = time() - t_build
    progress_stage(cfg, "model construction", "done elapsed=$(round(build_time; digits=2))s variables=$(num_variables(model))")
    return (; model, core, fairness, departure, volunteer_balance, aff_obj, build_time)
end

include("CoverageFlow.jl")
include("Feasibility.jl")

function solve_instance!(I::Instance, cfg::Config; verbose=false, departure_bounds=nothing,
                         stability_pairs=nothing)::Solution
    R = nreviewers(I); P = npapers(I)
    flow = cfg.coverage_flow ? solve_coverage_flow(I, cfg) : nothing
    flow_used = flow !== nothing && flow.status == "OPTIMAL"
    if flow !== nothing && !flow_used
        progress_stage(cfg, "coverage flow fallback", "$(flow.status): $(flow.reason); using original MILP")
    end
    built = build_assignment_model(I, cfg; departure_bounds=departure_bounds)
    model, core = built.model, built.core
    x, z, s, L = core.x, core.z, core.s, core.L
    start_count = apply_warm_start!(x, I, cfg.warm_start_path; s=s, z=z, outside=core.outside, cfg=cfg)
    fairness, departure = built.fairness, built.departure
    volunteer_balance, aff_obj = built.volunteer_balance, built.aff_obj
    build_time = built.build_time
    metrics = Dict{String,Float64}()
    verbose && (println(model); flush(stdout))
    t_solve = time()
    metrics["warm_start_pairs"] = start_count
    metrics["coverage_flow_used"] = flow_used ? 1.0 : 0.0
    if flow_used
        metrics["coverage_flow_seconds"] = flow.seconds
    else
        optimize_stage!(model, cfg, "coverage")
    end
    # The verified flow proof locks ONLY total coverage. All individual
    # assignments remain free in the binary model for subsequent stages.
    coverage_ok = flow_used || stage_accepted(model, cfg, metrics, "coverage"; coverage=true)
    all_proven = flow_used || get(metrics, "coverage_proven", 0.0) == 1.0
    pipeline_complete = false
    if coverage_ok
        best_shortfall = flow_used ? sum(flow.shortfall) : round(Int, value(sum(s)))
        flow_used || snapshot_start!(model)
        @constraint(model, sum(s) == best_shortfall)
        # Stage 2: affinity among ALL maximum-coverage patterns. Do not freeze
        # the first stage's arbitrary per-paper shortfall distribution.
        metrics[all_proven ? "shortfall_optimum" : "shortfall_accepted"] = best_shortfall
        ready_for_affinity = true  # coverage was proved optimal before adding its lock
        if departure_bounds !== nothing
            @objective(model, Min, departure)
            optimize_stage!(model, cfg, "exception departure")
            ready_for_affinity = termination_status(model) == JuMP.MOI.OPTIMAL
            if ready_for_affinity
                best_departure = round(Int, value(departure))
                metrics["departure_optimum"] = best_departure
                snapshot_start!(model)
                @constraint(model, departure == best_departure)
            end
        end
        if ready_for_affinity && stability_pairs !== nothing
            kept = sum((x[k] for k in stability_pairs if haskey(x, k)); init=AffExpr(0.0))
            @objective(model, Max, kept)
            optimize_stage!(model, cfg, "resume stability")
            ready_for_affinity = termination_status(model) == JuMP.MOI.OPTIMAL
            if ready_for_affinity
                best_kept = round(Int, value(kept))
                metrics["stability_kept"] = best_kept
                snapshot_start!(model)
                @constraint(model, kept == best_kept)
            end
        end
        if ready_for_affinity
            @objective(model, Max, aff_obj)
            optimize_stage!(model, cfg, "affinity")
        end
        if ready_for_affinity && stage_accepted(model, cfg, metrics, "affinity")
            all_proven &= get(metrics, "affinity_proven", 0.0) == 1.0
            baseline = value(aff_obj)
            metrics["affinity_baseline"] = baseline
            floor_quality = (1-cfg.quality_loss)*baseline
            metrics["affinity_floor"] = floor_quality
            snapshot_start!(model)
            @constraint(model, aff_obj >= floor_quality - cfg.objective_tolerance)
            @objective(model, Min, fairness)
            optimize_stage!(model, cfg, "author fairness")
            if stage_accepted(model, cfg, metrics, "author_fairness")
                all_proven &= get(metrics, "author_fairness_proven", 0.0) == 1.0
                best_fairness = value(fairness)
                metrics[get(metrics, "author_fairness_proven", 0.0) == 1.0 ? "author_fairness_optimum" : "author_fairness_accepted"] = best_fairness
                snapshot_start!(model)
                @constraint(model, fairness <= best_fairness + cfg.objective_tolerance)
                @objective(model, Min, volunteer_balance)
                optimize_stage!(model, cfg, "volunteer balance")
                pipeline_complete = stage_accepted(model, cfg, metrics, "volunteer_balance")
                all_proven &= get(metrics, "volunteer_balance_proven", 0.0) == 1.0
            end
        end
    end
    solve_time = time() - t_solve + (flow_used ? flow.seconds : 0.0)
    st = termination_status(model)
    status = pipeline_complete ? (all_proven ? "OPTIMAL" : "BOUNDED_FEASIBLE") : string(st)

    # Guard: never extract values without a feasible primal point.
    if primal_status(model) != JuMP.MOI.FEASIBLE_POINT
        return Solution(Dict{Tuple{Int,Int},Float64}(), Dict{Tuple{Int,Int},Float64}(),
                        fill(NaN, P), NaN, status, build_time, solve_time, metrics,
                        zeros(R))
    end

    xval = Dict{Tuple{Int,Int},Float64}()
    for (k, v) in x
        xv = value(v)
        xv > 0.5 && (xval[k] = 1.0)
    end
    zval = Dict{Tuple{Int,Int},Float64}()
    for (k, v) in z
        zv = value(v)
        abs(zv) > 1e-9 && (zval[k] = zv)
    end
    sval = value.(s)

    metrics["affinity"] = value(aff_obj)
    metrics["author_fairness"] = value(fairness)
    loads = [round(Int, value(L[r])) for r in 1:R]
    metrics["volunteer_squared_load"] = sum(loads[r]^2 for r in 1:R if !I.is_author[r]; init=0.0)
    # Attribution depends on authored obligations, NOT the reviewed destination.
    unattributed = value.(core.outside)
    if pipeline_complete
        t_credit = time()
        balanced, credit_status, credit_objective, outside = balance_credits(I, cfg, loads)
        metrics["credit_seconds"] = time() - t_credit
        solve_time += metrics["credit_seconds"]
        metrics["credit_status_optimal"] = balanced === nothing ? 0.0 : 1.0
        if balanced === nothing
            # Keep the feasible MILP attribution, but never label the full
            # pipeline optimal if the final attribution stage failed.
            status = "CREDIT_" * credit_status
        else
            zval = balanced
            unattributed = outside
            metrics["paper_squared_balance"] = credit_objective
        end
    end
    Solution(xval, zval, sval, objective_value(model), status, build_time, solve_time, metrics, unattributed)
end

# ---------- Verification ----------

function verify_solution(I::Instance, cfg::Config, sol::Solution; require_certification=true)
    errs = String[]
    if require_certification && !(sol.status in ("OPTIMAL", "BOUNDED_FEASIBLE"))
        push!(errs, "solver status $(sol.status): no certified solution to verify")
        return errs
    end
    P = npapers(I); R = nreviewers(I)
    length(sol.s) == P && length(sol.unattributed) == R || return ["invalid solution dimensions"]
    all(v -> isfinite(v) && v >= -1e-6, sol.s) || push!(errs, "invalid shortfall")
    all(isfinite, sol.unattributed) || push!(errs, "invalid frozen credit")
    for ((r,p),v) in sol.x
        1 <= r <= R && 1 <= p <= P || return ["invalid assignment index"]
        isfinite(v) && abs(v - 1.0) <= 1e-6 || push!(errs, "nonbinary assignment ($r,$p)")
    end
    for ((r,p),v) in sol.z
        1 <= r <= R && 1 <= p <= P || return ["invalid credit index"]
        I.is_author[r] && r in I.paper_authors[p] || push!(errs, "unauthorized credit ($r,$p)")
        isfinite(v) && v >= -1e-6 || push!(errs, "invalid credit ($r,$p)")
    end
    isempty(errs) || return errs

    # 1. coverage
    incoming = zeros(Int, P)
    for (_, p) in keys(sol.x); incoming[p] += 1; end
    for p in 1:P
        c = incoming[p] + I.carried[p]
        c + sol.s[p] ≈ cfg.n || push!(errs, "coverage mismatch paper $p")
        c <= cfg.n || push!(errs, "over-coverage paper $p")
    end

    # 2. eligibility / conflicts
    for (r, p) in keys(sol.x)
        (r, p) in I.carried_pairs && push!(errs, "duplicate ledger assignment ($r,$p)")
        (r, p) in I.conflicted && push!(errs, "conflicted assignment ($r,$p)")
        r in I.paper_authors[p] && push!(errs, "self-review ($r,$p)")
        if !I.no_score[r]
            found = findfirst(e -> e[1] == p, I.aff_edges_rev[r])
            (found === nothing || I.aff_edges_rev[r][found][2] < cfg.tau) &&
                push!(errs, "assignment without eligible affinity ($r,$p)")
        end
    end

    # 3. load bands
    loads = zeros(Int, R)
    for (r, p) in keys(sol.x); loads[r] += 1; end
    for r in 1:R
        (I.lower[r] <= loads[r] <= I.upper[r]) ||
            push!(errs, "load band violation reviewer $(I.reviewer_ids[r]): $(loads[r]) ∉ [$(I.lower[r]),$(I.upper[r])]")
    end

    # 4. credit conservation
    cred = zeros(P)
    for ((r, p), v) in sol.z
        cred[p] += v
    end
    # total credit per reviewer == load
    zr = zeros(R)
    for ((r, p), v) in sol.z; zr[r] += v; end
    for r in 1:R
        I.is_author[r] || continue
        (-1e-6 <= sol.unattributed[r] <= max(ceil(I.frozen_debt[r] - 1e-9), (1+cfg.rho)*I.frozen_debt[r], I.ledger_capacity[r])+1e-6) ||
            push!(errs, "frozen credit bound violation reviewer $(I.reviewer_ids[r])")
        abs(zr[r] + sol.unattributed[r] - loads[r] - I.ledger_capacity[r]) > 1e-6 &&
            push!(errs, "credit conservation violation reviewer $(I.reviewer_ids[r]): Σz=$(zr[r]) vs load=$(loads[r])")
    end

    # 5. paper credit bound
    for p in 1:P
        cred[p] <= (1 + cfg.rho) * cfg.n + 1e-6 ||
            push!(errs, "paper credit bound violation paper $(I.paper_ids[p]): C=$(cred[p])")
    end

    # 6. accounting identity: Σ_p (n − C_p) == volunteer_load + Σ_p s_p.
    # Derivation: Σ_p B(p) = n·P − Σ_p C_p; conservation (check 4) gives
    # Σ_p C_p = total author load; and total assignments = n·P − Σ s_p =
    # author load + volunteer load. Substituting yields the identity above.
    total_vol_load = sum((loads[r] for r in 1:R if !I.is_author[r]); init=0)
    ΣB = sum(cfg.n - cred[p] for p in 1:P)
    Σs = sum(sol.s)
    # New coverage + carried = nP-shortfall. Author service includes ALL
    # committed reviews, even those not contributing to active coverage.
    committed_author = sum(I.ledger_capacity[I.is_author]; init=0.0)
    identity = ΣB - (total_vol_load + sum(I.carried) + Σs - committed_author + sum(sol.unattributed))
    abs(identity) > 1e-4 && push!(errs, "accounting identity off by $identity (ΣB should equal volunteer load + shortfall)")

    return errs
end

include("CreditRepair.jl")
include("CoverageRepair.jl")
include("Polisher.jl")
include("Incumbents.jl")
include("Reporting.jl")

# ---------- Reports ----------

function write_reports(I::Instance, cfg::Config, sol::Solution, outdir::String)
    mkpath(outdir)
    R = nreviewers(I); P = npapers(I)

    loads = zeros(Int, R)
    for (r, p) in keys(sol.x); loads[r] += 1; end
    cred = zeros(P)
    for ((r, p), v) in sol.z; cred[p] += v; end

    open(joinpath(outdir, "assignments.csv"), "w") do f
        println(f, "reviewer_id,paper_id,score,is_fallback")
        for (r, p) in sort(collect(keys(sol.x)))
            sc = if I.no_score[r]; cfg.fallback_score
            else
                idx = findfirst(e -> e[1] == p, I.aff_edges_rev[r])
                idx === nothing ? error("missing edge in report: $(I.reviewer_ids[r]),$(I.paper_ids[p])") :
                    I.aff_edges_rev[r][idx][2]
            end
            println(f, "$(I.reviewer_ids[r]),$(I.paper_ids[p]),$sc,$(I.no_score[r])")
        end
    end

    open(joinpath(outdir, "reviewer_loads.csv"), "w") do f
        println(f, "reviewer_id,kind,debt,lower,upper,cap,load")
        for r in 1:R
            println(f, "$(I.reviewer_ids[r]),$(I.is_author[r] ? "author" : "volunteer"),$(I.debt[r]),$(I.lower[r]),$(I.upper[r]),$(I.cap[r]),$(loads[r])")
        end
    end

    incoming = zeros(Int, P)
    paper_revs = [Int[] for _ in 1:P]
    for (r, p) in keys(sol.x)
        incoming[p] += 1
        push!(paper_revs[p], r)
    end
    open(joinpath(outdir, "paper_service.csv"), "w") do f
        println(f, "paper_id,n_authors,coverage,shortfall,credit_C,balance_B")
        for p in 1:P
            cov = incoming[p] + I.carried[p]
            println(f, "$(I.paper_ids[p]),$(I.num_authors[p]),$cov,$(sol.s[p]),$(cred[p]),$(cfg.n - cred[p])")
        end
    end

    score_lookup = [Dict(I.aff_edges_rev[r]) for r in 1:R]
    coauthor_neighbors = [Set{Int}() for _ in 1:R]
    for p in 1:P
        authors = I.paper_authors[p]
        na = length(authors)
        for i in 1:na-1, j in i+1:na
            push!(coauthor_neighbors[authors[i]], authors[j])
            push!(coauthor_neighbors[authors[j]], authors[i])
        end
    end
    max_avail = zeros(Float64, P)
    for r in 1:R, (p, sc) in I.aff_edges_rev[r]
        if isfinite(sc) && sc > max_avail[p]
            max_avail[p] = sc
        end
    end
    open(joinpath(outdir, "paper_quality.csv"), "w") do f
        println(f, "paper_id,coverage,shortfall,min_score,max_score,mean_score,num_fallback_reviewers,has_lead_reviewer,coauthor_pairs_on_paper")
        for p in 1:P
            cov = incoming[p] + I.carried[p]
            revs = paper_revs[p]
            scores = Float64[]
            num_fb = 0
            for r in revs
                if I.no_score[r]
                    num_fb += 1
                    push!(scores, cfg.fallback_score)
                else
                    push!(scores, get(score_lookup[r], p, cfg.fallback_score))
                end
            end
            min_s = isempty(scores) ? NaN : minimum(scores)
            max_s = isempty(scores) ? NaN : maximum(scores)
            mean_s = isempty(scores) ? NaN : sum(scores) / length(scores)
            lead_tgt = max_avail[p] > 0.0 ? min(cfg.polish_lead_threshold, 0.85 * max_avail[p]) : cfg.polish_lead_threshold
            has_lead = !isempty(scores) && (max_s >= lead_tgt - 1e-12)
            co_pairs = 0
            nr = length(revs)
            for i in 1:nr-1, j in i+1:nr
                (revs[j] in coauthor_neighbors[revs[i]]) && (co_pairs += 1)
            end
            println(f, "$(I.paper_ids[p]),$cov,$(sol.s[p]),$min_s,$max_s,$mean_s,$num_fb,$has_lead,$co_pairs")
        end
    end

    open(joinpath(outdir, "summary.txt"), "w") do f
        println(f, "status: $(sol.status)")
        println(f, "objective: $(sol.objective)")
        println(f, "assignments: $(length(sol.x)) / required $(cfg.n * P)")
        println(f, "total shortfall: $(sum(sol.s))")
        println(f, "total credit: $(sum(cred))")
        total_loads = loads .+ round.(Int, I.ledger_capacity)
        active_total = count(>(0), total_loads)
        active_authors = count(r -> I.is_author[r] && total_loads[r] > 0, 1:R)
        active_vols = count(r -> !I.is_author[r] && total_loads[r] > 0, 1:R)
        n_auth_pool = count(I.is_author)
        n_vol_pool = R - n_auth_pool
        println(f, "active reviewers (>=1 review): $active_total / $R ($(round(100.0*active_total/max(1,R); digits=1))%), unassigned (0 reviews): $(R - active_total)")
        println(f, "  author-reviewers assigned: $active_authors / $n_auth_pool ($(round(100.0*active_authors/max(1,n_auth_pool); digits=1))%), unassigned: $(n_auth_pool - active_authors)")
        println(f, "  volunteers assigned: $active_vols / $n_vol_pool ($(round(100.0*active_vols/max(1,n_vol_pool); digits=1))%), unassigned: $(n_vol_pool - active_vols)")
        isempty(I.candidate_capped) || println(f, "reviewers with fewer safe candidates than their unchanged minimum: ",
            join([I.reviewer_ids[r] for r in sort(I.candidate_capped)], ", "))
        if has_tracks(I)
            authored_tr = [Set{Int}() for _ in 1:R]
            assigned_tr = [Set{Int}() for _ in 1:R]
            in_tr = 0; off_tr = 0
            for p in 1:P
                t_p = I.paper_track[p]; t_p > 0 || continue
                for r in I.paper_authors[p]; push!(authored_tr[r], t_p); end
            end
            for ((r, p), v) in sol.x
                v == 1 || continue
                t_p = I.paper_track[p]; t_p > 0 || continue
                push!(assigned_tr[r], t_p)
                if !isempty(authored_tr[r])
                    (t_p in authored_tr[r]) ? (in_tr += 1) : (off_tr += 1)
                end
            end
            auth_counts = [length(authored_tr[r]) for r in 1:R if I.is_author[r] && !isempty(authored_tr[r])]
            ass_counts = [length(assigned_tr[r]) for r in 1:R if !isempty(assigned_tr[r])]
            println(f, "topical tracks: $(ntracks(I))")
            if !isempty(auth_counts)
                single_auth = count(==(1), auth_counts)
                println(f, "authors submitting in 1 track: $single_auth / $(length(auth_counts)) ($(round(100.0*single_auth/length(auth_counts); digits=1))%), mean authored tracks=$(round(sum(auth_counts)/length(auth_counts); digits=2))")
            end
            if !isempty(ass_counts)
                single_ass = count(==(1), ass_counts)
                println(f, "active reviewers assigned to 1 track: $single_ass / $(length(ass_counts)) ($(round(100.0*single_ass/length(ass_counts); digits=1))%), mean assigned tracks=$(round(sum(ass_counts)/length(ass_counts); digits=2))")
            end
            tot_a = in_tr + off_tr
            tot_a > 0 && println(f, "author-reviewer in-track assignments: $in_tr / $tot_a ($(round(100.0*in_tr/tot_a; digits=1))%), off-track: $off_tr")
        end
    end
    if has_tracks(I)
        T = ntracks(I)
        authored_tr = [Set{Int}() for _ in 1:R]
        assigned_tr = [Set{Int}() for _ in 1:R]
        in_tr_rev = zeros(Int, R)
        off_tr_rev = zeros(Int, R)
        track_papers = zeros(Int, T)
        track_req = zeros(Int, T)
        track_ass = zeros(Int, T)
        track_short = zeros(Float64, T)
        track_authors = [Set{Int}() for _ in 1:T]
        track_reviewers = [Set{Int}() for _ in 1:T]
        track_in_reviews = zeros(Int, T)
        track_off_reviews = zeros(Int, T)
        for p in 1:P
            t_p = I.paper_track[p]; t_p > 0 || continue
            track_papers[t_p] += 1
            track_req[t_p] += cfg.n
            track_ass[t_p] += incoming[p] + I.carried[p]
            track_short[t_p] += sol.s[p]
            for r in I.paper_authors[p]
                push!(authored_tr[r], t_p)
                push!(track_authors[t_p], r)
            end
        end
        for ((r, p), v) in sol.x
            v == 1 || continue
            t_p = I.paper_track[p]; t_p > 0 || continue
            push!(assigned_tr[r], t_p)
            push!(track_reviewers[t_p], r)
            if !isempty(authored_tr[r])
                if t_p in authored_tr[r]
                    in_tr_rev[r] += 1
                    track_in_reviews[t_p] += 1
                else
                    off_tr_rev[r] += 1
                    track_off_reviews[t_p] += 1
                end
            end
        end
        open(joinpath(outdir, "reviewer_tracks.csv"), "w") do f
            println(f, "reviewer_id,kind,load,num_authored_tracks,authored_tracks,num_assigned_tracks,assigned_tracks,in_track_reviews,off_track_reviews")
            for r in 1:R
                kind = I.is_author[r] ? "author" : "volunteer"
                a_str = join(sort([I.track_ids[t] for t in authored_tr[r]]), ";")
                s_str = join(sort([I.track_ids[t] for t in assigned_tr[r]]), ";")
                println(f, "$(I.reviewer_ids[r]),$kind,$(loads[r]),$(length(authored_tr[r])),$a_str,$(length(assigned_tr[r])),$s_str,$(in_tr_rev[r]),$(off_tr_rev[r])")
            end
        end
        open(joinpath(outdir, "track_summary.csv"), "w") do f
            println(f, "track_id,num_papers,required_reviews,assigned_reviews,shortfall,distinct_submitting_authors,distinct_assigned_reviewers,in_track_author_reviews,off_track_author_reviews")
            for t in 1:T
                println(f, "$(I.track_ids[t]),$(track_papers[t]),$(track_req[t]),$(track_ass[t]),$(track_short[t]),$(length(track_authors[t])),$(length(track_reviewers[t])),$(track_in_reviews[t]),$(track_off_reviews[t])")
            end
        end
    end
    open(joinpath(outdir, "resume_accounting.csv"), "w") do f
        println(f, "reviewer_id,gross_debt,remaining_debt,committed,new_load,frozen_credit")
        for r in 1:R
            println(f, "$(I.reviewer_ids[r]),$(I.debt[r]),$(I.effective_debt[r]),$(I.ledger_capacity[r]),$(loads[r]),$(sol.unattributed[r])")
        end
    end
    open(joinpath(outdir, "credit_attribution.csv"), "w") do f
        println(f, "reviewer_id,paper_id,credit")
        for ((r,p),v) in sort(collect(sol.z); by=first)
            println(f, "$(I.reviewer_ids[r]),$(I.paper_ids[p]),$v")
        end
    end
    ledger_path = joinpath(outdir, "ledger.csv")
    if !isfile(ledger_path)
        open(ledger_path, "w") do f
            println(f, "type,reviewer_id,paper_id,value")
            for r in 1:R
                I.frozen_debt[r] > 0 && println(f, "debt,$(I.reviewer_ids[r]),,$(I.frozen_debt[r])")
            end
        end
    end
    write_pdf_report(I, cfg, sol, joinpath(outdir, "report.pdf"))
    return outdir
end

# ---------- Approval-gated exception proposals ----------

"""Explore a wider author band max(0, floor(d)-1)..min(cap, ceil(d)+1) when the
normal band is infeasible or misses coverage, then propose the best repair.
Ranking: most coverage, then least total departure from normal bounds.
Returns a proposal dict; nothing is applied without chair approval."""
function propose_exceptions(I::Instance, cfg::Config)
    R = nreviewers(I); P = npapers(I)

    normal = Model(HiGHS.Optimizer)
    set_silent(normal)
    set_attribute(normal, "time_limit", cfg.solve_time_limit)
    nx = build_assignment_core!(normal, I, cfg, r -> (I.lower[r], I.upper[r]))
    @objective(normal, Min, sum(nx.s))
    optimize!(normal)
    normal_status = termination_status(normal)
    normal_status in (JuMP.MOI.OPTIMAL, JuMP.MOI.INFEASIBLE) ||
        return (feasible=false, reason="normal band status unresolved: $normal_status", proposal=nothing)
    normal_cov = normal_status == JuMP.MOI.OPTIMAL ? round(Int, cfg.n * P - value(sum(nx.s))) : nothing
    normal_cov == cfg.n * P &&
        return (feasible=true, reason="normal band achieves full coverage", proposal=nothing)

    # Work on a copy: exploration cannot authorize changes to the normal regime.
    explored = deepcopy(I)
    for r in 1:R
        I.is_author[r] || continue
        explored.lower[r] = max(0, floor(Int, I.debt[r]+1e-9)-1)
        explored.upper[r] = min(I.cap[r], ceil(Int, I.debt[r]-1e-9)+1)
    end
    sol = solve_instance!(explored, cfg; departure_bounds=(I.lower, I.upper))
    sol.status == "OPTIMAL" ||
        return (feasible=false, reason="wider band solve stopped: $(sol.status); not relaxing further", proposal=nothing)
    errors = verify_solution(explored, cfg, sol)
    isempty(errors) || return (feasible=false, reason="wider band verification failed: $(join(errors, "; "))", proposal=nothing)
    wide_cov = length(sol.x)
    if normal_cov !== nothing && wide_cov <= normal_cov
        return (feasible=true, reason="normal band already achieves best coverage", proposal=nothing)
    end
    loads = zeros(Int, R)
    for (r,p) in keys(sol.x); loads[r] += 1; end
    exceptions = [(reviewer_id=I.reviewer_ids[r], debt=I.debt[r],
                   lower=I.lower[r], upper=I.upper[r], proposed_load=loads[r],
                   departure=max(0,I.lower[r]-loads[r])+max(0,loads[r]-I.upper[r]))
                  for r in 1:R if !(I.lower[r] <= loads[r] <= I.upper[r])]
    proposal = Dict{String,Any}(
        "normal_status" => string(normal_status),
        "normal_coverage" => normal_cov,
        "proposal_coverage" => wide_cov,
        "total_departure" => sum(e.departure for e in exceptions; init=0),
        "requires_approval" => true,
        "exceptions" => exceptions,
        "solution" => sol,
        "reviewer_bands" => [(I.reviewer_ids[r], I.lower[r], I.upper[r],
                              explored.lower[r], explored.upper[r]) for r in 1:R],
    )
    return (feasible=true, reason="advisory proposal; chair approval required", proposal=proposal)
end

# Shared model core: variables and structural constraints with reviewer bands
# supplied by a policy callback, so normal and exploratory solves stay identical
# except for the deliberate band change.
function build_assignment_core!(model, I::Instance, cfg::Config, band::Function;
                                progress=nothing, relax=false)
    R = nreviewers(I); P = npapers(I)
    x = Dict{Tuple{Int,Int},VariableRef}()
    edge_per_reviewer = Vector{Vector{Int}}(undef, R)
    edge_score_per_reviewer = Vector{Vector{Float64}}(undef, R)
    t0 = time()
    for r in 1:R
        edges = candidate_edges(I, cfg, r)
        edge_per_reviewer[r] = first.(edges)
        edge_score_per_reviewer[r] = last.(edges)
        for p in edge_per_reviewer[r]
            # LP probe mode: unit bounds instead of binary; every consumer treats
            # x as a plain variable, so downstream code is unchanged.
            x[(r,p)] = relax ? @variable(model, lower_bound=0.0, upper_bound=1.0) :
                               @variable(model, binary=true)
        end
        if progress !== nothing
            every, total = progress
            if r % every == 0
                rate = r / max(1e-9, time() - t0)   # reviewers per second
                println("[build variables only] reviewer $r/$total ",
                    "(rate=$(round(rate; digits=1))/s) ",
                    "eta=$(round(max(0.0, (total - r) / rate); digits=1))s")
                flush(stdout)
            end
        end
    end
    progress_stage(cfg, "build credit variables")
    z = Dict{Tuple{Int,Int},VariableRef}()
    for p in 1:P, r in I.paper_authors[p]
        z[(r,p)] = @variable(model, lower_bound=0.0)
    end
    s = @variable(model, [1:P], lower_bound=0.0)
    progress_stage(cfg, "build coverage constraints")
    incoming = [VariableRef[] for _ in 1:P]
    for ((r,p), v) in x; push!(incoming[p], v); end
    @constraint(model, [p in 1:P], sum(incoming[p]; init=0.0) + I.carried[p] + s[p] == cfg.n)
    progress_stage(cfg, "build load constraints")
    L = [AffExpr(0.0) for _ in 1:R]
    for ((r,p), v) in x; add_to_expression!(L[r], v); end
    for r in 1:R
        lo, hi = band(r)
        (isempty(L[r].terms) && lo == 0) && continue
        @constraint(model, lo <= L[r] <= hi)
    end
    progress_stage(cfg, "build service-credit constraints")
    z_per_reviewer = Dict{Int,Vector{VariableRef}}()
    for ((r,p), v) in z; push!(get!(z_per_reviewer, r, VariableRef[]), v); end
    outside = @variable(model, [r in 1:R], lower_bound=0.0,
                        upper_bound=I.is_author[r] ? max(ceil(I.frozen_debt[r] - 1e-9), (1+cfg.rho)*I.frozen_debt[r], I.ledger_capacity[r]) : 0.0)
    for r in 1:R
        I.is_author[r] || continue
        zs = get(z_per_reviewer, r, VariableRef[])
        @constraint(model, sum(zs; init=0.0) + outside[r] == L[r] + I.ledger_capacity[r])
    end
    z_per_paper = Dict{Int,Vector{VariableRef}}()
    for ((r,p), v) in z; push!(get!(z_per_paper, p, VariableRef[]), v); end
    for p in 1:P
        zs = get(z_per_paper, p, VariableRef[])
        isempty(zs) && continue
        @constraint(model, sum(zs) <= (1+cfg.rho)*cfg.n)
    end
    return (x=x, z=z, s=s, L=L, outside=outside, edge_per_reviewer=edge_per_reviewer,
            edge_score_per_reviewer=edge_score_per_reviewer)
end

# ---------- Pipeline ----------

function run_pipeline(datadir::String, outdir::String; config_path::String="")
    cfg = isempty(config_path) ? Config() : Config(config_path)
    I = load_instance(datadir, cfg)
    sol = solve_instance!(I, cfg)
    errs = verify_solution(I, cfg, sol)
    isempty(errs) || println(stderr, "VERIFICATION ERRORS:\n", join(errs, "\n"))
    write_reports(I, cfg, sol, outdir)
    println("status=$(sol.status) assignments=$(length(sol.x)) shortfall=$(sum(sol.s)) errors=$(length(errs))")
    return (I, cfg, sol, errs)
end

include("Resume.jl")
include("AreaChairAssignment.jl")

end # module
