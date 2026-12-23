# Targeted coverage repair over an existing constraint-verified incumbent.
# Supports:
# 1. Volunteer-rooted and credit-aware author-rooted alternating paths.
# 2. Bottleneck-first (most-constrained deficient paper) target ordering.
# 3. Unified coupled credit-and-load handoff (a credit-saturated spare-band author
#    takes a review on the deficient branch while a co-author above `lower` hands off
#    one of their assigned papers and transfers 1 unit of service credit).
# 4. Actionable bottleneck-cut diagnostic export (`write_bottleneck_cut`).

function _coupled_credit_and_load_step!(
    I::Instance,
    cfg::Config,
    selected::Vector{Set{Int}},
    assigned::Vector{Vector{Int}},
    loads::Vector{Int},
    z::Dict{Tuple{Int,Int},Float64},
    outside::Vector{Float64},
    owned::Vector{Vector{Int}},
    paper_totals::Vector{Float64},
    candidates::Dict{Int,Vector{Int}},
    reach::BitVector,
    credit_saturated::BitVector,
    paper_order::Vector{Int},
    deadline::Float64,
)
    P, R = npapers(I), nreviewers(I)
    can_drop = falses(R)
    for r in 1:R
        if I.is_author[r] && loads[r] > I.lower[r]
            can_drop[r] = true
        end
    end
    any(can_drop) || return false

    # Backward reachability from deficient papers (in bottleneck-first order):
    # find which reviewers `r_take` can reach a deficient paper via alternating paths,
    # and store the outgoing paper `next_p[r_take]` toward that deficient paper.
    next_p = zeros(Int, R)
    prev_r = zeros(Int, P)
    q_p = Int[]
    for p in paper_order
        if length(assigned[p]) + I.carried[p] < cfg.n
            prev_r[p] = -1 # marks deficient target
            push!(q_p, p)
        end
    end
    isempty(q_p) && return false

    # Build incoming eligible candidates per paper on demand
    incoming_cands = [Int[] for _ in 1:P]
    for r in 1:R
        edges = get!(candidates, r) do
            es = candidate_edges(I, cfg, r)
            sort!(es; by=last, rev=true)
            first.(es)
        end
        for p in edges
            p in selected[r] || push!(incoming_cands[p], r)
        end
    end

    head = 1
    while head <= length(q_p) && time() < deadline
        p = q_p[head]; head += 1
        for r in incoming_cands[p]
            next_p[r] != 0 && continue
            next_p[r] = p
            for p_held in selected[r]
                if prev_r[p_held] == 0
                    prev_r[p_held] = r
                    push!(q_p, p_held)
                end
            end
        end
    end

    # Forward reachability from credit-feasible spare roots to see which papers `p_held`
    # can be absorbed by a spare root without disturbing `r_take`:
    parent_r = zeros(Int, R)
    parent_p = zeros(Int, P)
    q_r = Int[]
    for r in 1:R
        loads[r] < I.upper[r] || continue
        if !I.is_author[r] || (!credit_saturated[r] && reach[r])
            parent_r[r] = -1 # root marker
            push!(q_r, r)
        end
    end
    isempty(q_r) && return false

    head = 1
    while head <= length(q_r) && time() < deadline
        r = q_r[head]; head += 1
        for p in candidates[r]
            (p in selected[r] || parent_p[p] != 0) && continue
            parent_p[p] = r
            for r2 in assigned[p]
                if parent_r[r2] == 0
                    parent_r[r2] = p
                    push!(q_r, r2)
                end
            end
        end
    end

    # Look for a credit-blocked spare-band author `r_take` who can reach a deficient paper
    # (`next_p[r_take] != 0`) and can shift 1 unit of credit to a co-author `r_drop`
    # (`can_drop[r_drop]`) who holds an assigned paper `p_held` reachable from a spare root
    # (`parent_p[p_held] != 0`), with vertex-disjoint paths.
    for r_take in 1:R
        time() >= deadline && break
        (I.is_author[r_take] && loads[r_take] < I.upper[r_take] && !reach[r_take] && next_p[r_take] != 0) || continue

        # Restrict `can_drop` to authors who have at least one assigned paper reachable from a root
        eligible_drop = falses(R)
        for r_d in 1:R
            can_drop[r_d] || continue
            r_d == r_take && continue
            for p_h in selected[r_d]
                if parent_p[p_h] != 0
                    eligible_drop[r_d] = true
                    break
                end
            end
        end
        any(eligible_drop) || continue

        shifted = shift_credit_to_coauthor(I, cfg, z, outside, owned, r_take, eligible_drop, deadline)
        shifted === nothing && continue
        z_after_shift, out_after_shift, r_drop = shifted

        # Pick `p_held` of `r_drop` with `parent_p[p_held] != 0` and trace both paths to verify disjointness
        for p_held in selected[r_drop]
            parent_p[p_held] != 0 || continue
            # Trace forward path from spare root to `p_held`
            fwd_p = Int[]
            fwd_r = Int[]
            cur_p = p_held
            ok = true
            while true
                r_prev = parent_p[cur_p]
                (r_prev == r_drop || r_prev == r_take || r_prev in fwd_r) && (ok = false; break)
                push!(fwd_p, cur_p)
                push!(fwd_r, r_prev)
                parent_r[r_prev] == -1 && break
                cur_p = parent_r[r_prev]
                cur_p in fwd_p && (ok = false; break)
            end
            ok || continue
            root_absorb = last(fwd_r)

            # Trace path from `r_take` to deficient target
            bwd_r = Int[r_take]
            bwd_p = Int[]
            cur_r = r_take
            while true
                p_next = next_p[cur_r]
                (p_next in fwd_p || p_next in bwd_p) && (ok = false; break)
                push!(bwd_p, p_next)
                prev_r[p_next] == -1 && break
                cur_r = prev_r[p_next]
                (cur_r == r_drop || cur_r in fwd_r || cur_r in bwd_r) && (ok = false; break)
                push!(bwd_r, cur_r)
            end
            ok || continue

            # If `root_absorb` is an author, also commit +1 service credit for `root_absorb`
            z_final, out_final = z_after_shift, out_after_shift
            if I.is_author[root_absorb]
                aug = augment_service_credit(I, cfg, z_final, out_final, owned, root_absorb, deadline)
                aug === nothing && continue
                z_final, out_final = aug
            end

            # Commit credit update
            empty!(z); merge!(z, z_final)
            copyto!(outside, out_final)
            fill!(paper_totals, 0.0)
            for ((_, p), v) in z; paper_totals[p] += v; end

            # 1. Remove `p_held` from `r_drop` (load decreases by 1)
            delete!(selected[r_drop], p_held)
            idx = searchsortedfirst(assigned[p_held], r_drop)
            idx <= length(assigned[p_held]) && assigned[p_held][idx] == r_drop && deleteat!(assigned[p_held], idx)
            loads[r_drop] -= 1

            # 2. Apply absorption path from `root_absorb` to `p_held`
            for k in eachindex(fwd_p)
                p_k = fwd_p[k]
                r_k = fwd_r[k]
                push!(selected[r_k], p_k)
                insert!(assigned[p_k], searchsortedfirst(assigned[p_k], r_k), r_k)
                if k < length(fwd_p)
                    p_old = fwd_p[k+1]
                    delete!(selected[r_k], p_old)
                    i_old = searchsortedfirst(assigned[p_old], r_k)
                    i_old <= length(assigned[p_old]) && assigned[p_old][i_old] == r_k && deleteat!(assigned[p_old], i_old)
                else
                    loads[r_k] += 1
                end
            end

            # 3. Apply path from `r_take` to deficient paper
            for k in eachindex(bwd_p)
                r_k = bwd_r[k]
                p_k = bwd_p[k]
                push!(selected[r_k], p_k)
                insert!(assigned[p_k], searchsortedfirst(assigned[p_k], r_k), r_k)
                if k == 1
                    loads[r_k] += 1
                end
                if k < length(bwd_p)
                    r_next = bwd_r[k+1]
                    delete!(selected[r_next], p_k)
                    i_old = searchsortedfirst(assigned[p_k], r_next)
                    i_old <= length(assigned[p_k]) && assigned[p_k][i_old] == r_next && deleteat!(assigned[p_k], i_old)
                end
            end
            return true
        end
    end
    return false
end

function repair_coverage(
    I::Instance,
    cfg::Config,
    source::Solution;
    seconds::Real=60.0,
    author_roots::Bool=cfg.repair_author_roots,
    coupled_handoff::Bool=cfg.repair_coupled_handoff,
    bottleneck_first::Bool=cfg.repair_bottleneck_first,
    sort_by_affinity::Bool=cfg.repair_sort_by_affinity,
    avoid_same_paper_coauthors::Bool=cfg.repair_avoid_same_paper_coauthors,
    prefer_authored_tracks::Bool=cfg.repair_prefer_authored_tracks,
)
    seconds >= 0 && isfinite(seconds) || error("repair_coverage requires finite seconds >= 0")
    errs = verify_solution(I,cfg,source; require_certification=false)
    isempty(errs) || error("cannot repair an invalid assignment: $(first(errs))")

    t0 = time()
    deadline = t0 + Float64(seconds)
    P, R = npapers(I), nreviewers(I)
    selected = [Set{Int}() for _ in 1:R]
    assigned = [Int[] for _ in 1:P]
    loads = zeros(Int,R)
    for ((r,p),v) in source.x
        v == 1 || continue
        push!(selected[r],p)
        push!(assigned[p],r)
        loads[r] += 1
    end
    for p in 1:P
        sort!(assigned[p])
    end
    z = copy(source.z)
    outside = copy(source.unattributed)
    owned = [Int[] for _ in 1:R]
    for p in 1:P, r in I.paper_authors[p]
        push!(owned[r],p)
    end
    paper_totals = zeros(Float64, P)
    for ((_,p),v) in z
        paper_totals[p] += v
    end

    # Compute incoming candidate degree per paper for bottleneck-first ordering
    # and co-author neighbor sets for soft same-paper co-author avoidance.
    t_init0 = time()
    coauthor_neighbors = [Set{Int}() for _ in 1:R]
    authored_tracks = [Set{Int}() for _ in 1:R]
    tracks_present = has_tracks(I)
    for p in 1:P
        authors = I.paper_authors[p]
        len = length(authors)
        for i in 1:len-1, j in i+1:len
            a, b = authors[i], authors[j]
            push!(coauthor_neighbors[a], b)
            push!(coauthor_neighbors[b], a)
        end
        if tracks_present && I.paper_track[p] > 0
            t_p = I.paper_track[p]
            for a in authors
                push!(authored_tracks[a], t_p)
            end
        end
    end
    paper_degree = zeros(Int, P)
    candidates = Dict{Int,Vector{Int}}()
    for r in 1:R
        es = candidate_edges(I, cfg, r)
        sort_by_affinity && sort!(es; by=last, rev=true)
        cands = first.(es)
        candidates[r] = cands
        for p in cands
            paper_degree[p] += 1
        end
    end
    paper_order = bottleneck_first ? sortperm(paper_degree) : collect(1:P)
    t_init_sec = time() - t_init0

    t_reach_sec = 0.0
    t_bfs_sec = 0.0
    t_credit_sec = 0.0
    t_coupled_sec = 0.0
    t_apply_sec = 0.0
    coupled_paths = 0
    initial_shortfall_int = round(Int, sum(source.s))

    credit_saturated = falses(R)
    parent_r = zeros(Int, R)
    parent_p = zeros(Int, P)
    seen_r = zeros(Int, R)
    seen_p = zeros(Int, P)
    queue = sizehint!(Int[], R)
    token = 0
    paths, scanned = 0, 0
    reason = "time_budget"
    # Fast maximal length-1 pass: greedily assign the highest-affinity directly available edges
    # from spare roots to deficient papers before running multi-hop BFS.
    t_r0 = time()
    reach_init = author_roots ? credit_reachable(I,cfg,z,outside,owned,paper_totals) : falses(R)
    t_reach_sec += time() - t_r0
    root_order = Int[]
    for r in 1:R
        !I.is_author[r] && loads[r] < I.upper[r] && push!(root_order, r)
    end
    if author_roots
        for r in 1:R
            I.is_author[r] && loads[r] < I.upper[r] && reach_init[r] && push!(root_order, r)
        end
    end
    def_papers = [p for p in 1:P if length(assigned[p]) + I.carried[p] < cfg.n]
    if !isempty(def_papers) && !isempty(root_order)
        if bottleneck_first
            sort!(def_papers; by = p -> paper_degree[p])
        end
        score_map = [Dict(I.aff_edges_rev[r]) for r in 1:R]
        root_set = Set(root_order)
        for p in def_papers
            time() < deadline || break
            while length(assigned[p]) + I.carried[p] < cfg.n && time() < deadline
                best_r = 0
                best_key = (typemax(Int), typemax(Int), typemax(Int), Inf)
                t_p = tracks_present ? I.paper_track[p] : 0
                for r in root_order
                    loads[r] < I.upper[r] || continue
                    credit_saturated[r] && continue
                    p in selected[r] && continue
                    sc = I.no_score[r] ? cfg.fallback_score : get(score_map[r], p, -Inf)
                    (isfinite(sc) && sc >= cfg.tau && !((r, p) in I.conflicted) && !(r in I.paper_authors[p])) || continue
                    scanned += 1
                    co_r = coauthor_neighbors[r]
                    has_coauthor = (avoid_same_paper_coauthors && !isempty(co_r) &&
                        any(r2 in co_r for r2 in assigned[p])) ? 1 : 0
                    auth_tr = authored_tracks[r]
                    off_track = (prefer_authored_tracks && tracks_present && !isempty(auth_tr) &&
                        t_p > 0 && !(t_p in auth_tr)) ? 1 : 0
                    vol_rank = I.is_author[r] ? 1 : 0
                    cand_key = (vol_rank, has_coauthor, off_track, -(sort_by_affinity ? sc : 0.0))
                    if cand_key < best_key
                        best_key = cand_key
                        best_r = r
                    end
                end
                best_r == 0 && break
                if I.is_author[best_r]
                    t_c0 = time()
                    augmented = augment_service_credit(I,cfg,z,outside,owned,best_r,deadline)
                    t_credit_sec += time() - t_c0
                    if augmented === nothing
                        credit_saturated[best_r] = true
                        continue
                    end
                    z, outside = augmented
                    fill!(paper_totals, 0.0)
                    for ((_,p2),v) in z; paper_totals[p2] += v; end
                end
                t_a0 = time()
                push!(selected[best_r], p)
                insert!(assigned[p], searchsortedfirst(assigned[p], best_r), best_r)
                loads[best_r] += 1
                t_apply_sec += time() - t_a0
                paths += 1
                if paths == 1 || paths % 50 == 0 || paths == initial_shortfall_int
                    rem_sf = max(0, initial_shortfall_int - paths)
                    frac = initial_shortfall_int > 0 ? clamp(paths / initial_shortfall_int, 0.0, 1.0) : 1.0
                    _progress_tick!(; frac=frac, detail="1-hop filled=$paths remaining=$rem_sf")
                end
            end
        end
    end

    while time() < deadline
        token += 1
        empty!(queue)
        t_r0 = time()
        reach = author_roots ? credit_reachable(I,cfg,z,outside,owned,paper_totals) : falses(R)
        # Enqueue spare volunteers first (no credit BFS cost), then credit-reachable authors
        for r in 1:R
            !I.is_author[r] && loads[r] < I.upper[r] || continue
            seen_r[r] = token; parent_r[r] = 0; push!(queue,r)
        end
        if author_roots
            for r in 1:R
                I.is_author[r] && loads[r] < I.upper[r] && !credit_saturated[r] && reach[r] || continue
                seen_r[r] = token; parent_r[r] = 0; push!(queue,r)
            end
        end
        t_reach_sec += time() - t_r0
        target = 0
        if !isempty(queue)
            t_b0 = time()
            head = 1
            # Explore current BFS level-by-level, picking the most-constrained deficient paper
            # reached in the shortest number of hops, with a soft preference against assigning
            # two current-conference co-authors to the same paper when a co-author-free target exists.
            while head <= length(queue) && target == 0 && time() < deadline
                level_end = length(queue)
                best_key = (typemax(Int), typemax(Int), typemax(Int))
                while head <= level_end && time() < deadline
                    r = queue[head]; head += 1
                    co_r = coauthor_neighbors[r]
                    auth_tr = authored_tracks[r]
                    edges = candidates[r]
                    for p in edges
                        scanned += 1
                        scanned % 4096 == 0 && time() >= deadline && break
                        (p in selected[r] || seen_p[p] == token) && continue
                        seen_p[p] = token; parent_p[p] = r
                        if length(assigned[p]) + I.carried[p] < cfg.n
                            has_coauthor = (avoid_same_paper_coauthors && !isempty(co_r) &&
                                any(r2 in co_r for r2 in assigned[p])) ? 1 : 0
                            off_track = (prefer_authored_tracks && tracks_present && !isempty(auth_tr) &&
                                I.paper_track[p] > 0 && !(I.paper_track[p] in auth_tr)) ? 1 : 0
                            deg_rank = bottleneck_first ? paper_degree[p] : p
                            cand_key = (has_coauthor, off_track, deg_rank)
                            if cand_key < best_key
                                best_key = cand_key
                                target = p
                            end
                        else
                            for next_r in assigned[p]
                                if seen_r[next_r] != token
                                    seen_r[next_r] = token
                                    parent_r[next_r] = p
                                    push!(queue,next_r)
                                end
                            end
                        end
                    end
                end
            end
            t_bfs_sec += time() - t_b0
        end
        if target == 0
            if author_roots && coupled_handoff && time() < deadline
                t_cp0 = time()
                ok_cp = _coupled_credit_and_load_step!(
                    I, cfg, selected, assigned, loads, z, outside, owned,
                    paper_totals, candidates, reach, credit_saturated, paper_order, deadline,
                )
                t_coupled_sec += time() - t_cp0
                if ok_cp
                    fill!(credit_saturated, false)
                    paths += 1
                    coupled_paths += 1
                    continue
                end
            end
            if isempty(queue)
                reason = author_roots ? "no_spare_capacity" : "no_spare_volunteer_capacity"
            else
                reason = time() >= deadline ? "time_budget" : "no_augmenting_path"
            end
            break
        end
        root = parent_p[target]
        while parent_r[root] != 0
            root = parent_p[parent_r[root]]
        end
        if I.is_author[root]
            t_c0 = time()
            augmented = augment_service_credit(I,cfg,z,outside,owned,root,deadline)
            if augmented === nothing
                t_credit_sec += time() - t_c0
                time() < deadline || (reason = "time_budget"; break)
                credit_saturated[root] = true
                continue
            end
            z, outside = augmented
            fill!(paper_totals, 0.0)
            for ((_,p),v) in z; paper_totals[p] += v; end
            t_credit_sec += time() - t_c0
        end
        t_a0 = time()
        p = target
        while true
            r = parent_p[p]
            push!(selected[r],p)
            insert!(assigned[p], searchsortedfirst(assigned[p], r), r)
            old_p = parent_r[r]
            if old_p == 0
                loads[r] += 1
                break
            end
            delete!(selected[r],old_p)
            idx = searchsortedfirst(assigned[old_p], r)
            idx <= length(assigned[old_p]) && assigned[old_p][idx] == r && deleteat!(assigned[old_p], idx)
            p = old_p
        end
        t_apply_sec += time() - t_a0
        paths += 1
        if paths == 1 || paths % 25 == 0 || paths == initial_shortfall_int
            rem_sf = max(0, initial_shortfall_int - paths)
            frac = initial_shortfall_int > 0 ? clamp(paths / initial_shortfall_int, 0.0, 1.0) : 1.0
            _progress_tick!(; frac=frac, detail="paths=$paths remaining=$rem_sf")
        end
        if paths == 1 || paths % 100 == 0
            el = max(time() - t0, 1e-6)
            rem_sf = initial_shortfall_int - paths
            progress_stage(cfg,"coverage repair",
                "paths=$paths shortfall=$rem_sf rate=$(round(paths/el,digits=1))/s scanned=$scanned " *
                "t_init=$(round(t_init_sec,digits=2))s t_reach=$(round(t_reach_sec,digits=2))s " *
                "t_bfs=$(round(t_bfs_sec,digits=2))s t_cred=$(round(t_credit_sec,digits=2))s " *
                "t_coupled=$(round(t_coupled_sec,digits=2))s t_apply=$(round(t_apply_sec,digits=2))s")
        end
    end

    x = Dict{Tuple{Int,Int},Int}()
    for r in 1:R, p in selected[r]
        x[(r,p)] = 1
    end
    shortfall = [Float64(cfg.n - I.carried[p] - length(assigned[p])) for p in 1:P]
    elapsed = time() - t0
    progress_stage(cfg,"coverage repair",
        "done paths=$paths coupled=$coupled_paths shortfall=$(round(Int,sum(shortfall))) stop=$reason " *
        "elapsed=$(round(elapsed,digits=2))s (init=$(round(t_init_sec,digits=2))s " *
        "reach=$(round(t_reach_sec,digits=2))s bfs=$(round(t_bfs_sec,digits=2))s " *
        "credit=$(round(t_credit_sec,digits=2))s coupled=$(round(t_coupled_sec,digits=2))s " *
        "apply=$(round(t_apply_sec,digits=2))s)")
    metrics = copy(source.metrics)
    metrics["repair_paths"] = Float64(paths)
    metrics["repair_coupled_paths"] = Float64(coupled_paths)
    metrics["repair_edges_scanned"] = Float64(scanned)
    metrics["repair_initial_shortfall"] = sum(source.s)
    metrics["repair_final_shortfall"] = sum(shortfall)
    metrics["repair_seconds"] = elapsed
    metrics["repair_init_seconds"] = t_init_sec
    metrics["repair_reach_seconds"] = t_reach_sec
    metrics["repair_bfs_seconds"] = t_bfs_sec
    metrics["repair_credit_seconds"] = t_credit_sec
    metrics["repair_coupled_seconds"] = t_coupled_sec
    metrics["repair_apply_seconds"] = t_apply_sec
    result = Solution(
        x, z, shortfall, NaN, "HEURISTIC_FEASIBLE",
        source.build_time, source.solve_time + elapsed, metrics, outside,
    )
    post = verify_solution(I,cfg,result; require_certification=false)
    isempty(post) || error("coverage repair broke solution invariant: $(first(post))")
    return result
end

function write_bottleneck_cut(I::Instance, cfg::Config, sol::Solution, path::AbstractString)
    P, R = npapers(I), nreviewers(I)
    assigned = [Int[] for _ in 1:P]
    selected = [Set{Int}() for _ in 1:R]
    loads = zeros(Int, R)
    for ((r, p), v) in sol.x
        v == 1 || continue
        push!(assigned[p], r)
        push!(selected[r], p)
        loads[r] += 1
    end
    owned = [Int[] for _ in 1:R]
    for p in 1:P, r in I.paper_authors[p]
        push!(owned[r], p)
    end
    paper_totals = zeros(Float64, P)
    for ((_, p), v) in sol.z
        paper_totals[p] += v
    end
    reach = credit_reachable(I, cfg, sol.z, sol.unattributed, owned, paper_totals)

    # Backward BFS from all deficient papers to identify the exact saturated Hall/credit cut
    incoming = [Int[] for _ in 1:P]
    for r in 1:R
        for (p, _) in candidate_edges(I, cfg, r)
            p in selected[r] || push!(incoming[p], r)
        end
    end
    seen_p = falses(P)
    seen_r = falses(R)
    def_reach_count = zeros(Int, R)
    q_p = Int[]
    for p in 1:P
        if length(assigned[p]) + I.carried[p] < cfg.n
            seen_p[p] = true
            push!(q_p, p)
        end
    end
    head = 1
    while head <= length(q_p)
        p = q_p[head]; head += 1
        for r in incoming[p]
            def_reach_count[r] += 1
            seen_r[r] && continue
            seen_r[r] = true
            for p_held in selected[r]
                if !seen_p[p_held]
                    seen_p[p_held] = true
                    push!(q_p, p_held)
                end
            end
        end
    end

    cap_limit = (1.0 + cfg.rho) * cfg.n
    rows = NamedTuple[]
    for r in 1:R
        seen_r[r] || continue
        blocker = if loads[r] >= I.upper[r]
            I.upper[r] >= I.cap[r] ? "reviewer_cap" : "author_upper_band"
        elseif I.is_author[r] && (!reach[r] || augment_service_credit(I, cfg, sol.z, sol.unattributed, owned, r, time() + 1.0) === nothing)
            "paper_credit_cap"
        else
            "unblocked"
        end
        sat_papers = String[
            I.paper_ids[p] for p in owned[r] if paper_totals[p] >= cap_limit - 1e-7
        ]
        push!(rows, (
            reviewer_id = I.reviewer_ids[r],
            kind = I.is_author[r] ? "author" : "volunteer",
            load = loads[r],
            lower = I.lower[r],
            upper = I.upper[r],
            cap = I.cap[r],
            blocker = blocker,
            authored_saturated_papers = join(sat_papers, ";"),
            reachable_deficient_count = def_reach_count[r],
        ))
    end
    sort!(rows; by = x -> (-x.reachable_deficient_count, x.reviewer_id))

    mkpath(dirname(abspath(path)))
    open(path, "w") do io
        println(io, "reviewer_id,kind,load,lower,upper,cap,blocker,authored_saturated_papers,reachable_deficient_count")
        for row in rows
            println(io, "$(row.reviewer_id),$(row.kind),$(row.load),$(row.lower),$(row.upper),$(row.cap),$(row.blocker),$(row.authored_saturated_papers),$(row.reachable_deficient_count)")
        end
    end
    return rows
end

"""Construct a constraint-verified starting `Solution` either from scratch (`hint_path = "none"`)
or by migrating an existing `warm_start.csv` checkpoint across dataset updates (filtering out
withdrawn papers, removed reviewers, and newly conflicted pairs), then satisfying every
reviewer's minimum obligation `I.lower[r]` and recovering a valid service-credit witness."""
function initialize_feasible_assignment(
    I::Instance,
    cfg::Config;
    hint_path::AbstractString="none",
    credit_path::AbstractString="",
    seconds::Real=60.0,
)
    t0 = time()
    deadline = t0 + Float64(seconds)
    P, R = npapers(I), nreviewers(I)
    selected = [Set{Int}() for _ in 1:R]
    assigned = [Int[] for _ in 1:P]
    loads = zeros(Int, R)

    cand_sets = [Set{Int}() for _ in 1:R]
    candidates = Vector{Vector{Tuple{Int,Float64}}}(undef, R)
    for r in 1:R
        es = candidate_edges(I, cfg, r)
        sort!(es; by=last, rev=true)
        candidates[r] = es
        for (p, _) in es
            push!(cand_sets[r], p)
        end
    end

    # 1. Load and filter surviving eligible edges from optional hint_path,
    #    keeping only edges that are also credit-feasible under the current paper set.
    owned = [Int[] for _ in 1:R]
    for p in 1:P, r in I.paper_authors[p]
        push!(owned[r], p)
    end
    z = Dict{Tuple{Int,Int},Float64}()
    outside = zeros(Float64, R)
    for r in 1:R
        I.is_author[r] || continue
        needed_cap = round(Int, I.ledger_capacity[r])
        for _ in 1:needed_cap
            aug = augment_service_credit(I, cfg, z, outside, owned, r, deadline)
            aug !== nothing && ((z, outside) = aug)
        end
    end

    dropped_withdrawn_or_removed = 0
    dropped_ineligible = 0
    dropped_capacity = 0
    if !isempty(hint_path) && lowercase(strip(hint_path)) != "none" && isfile(hint_path)
        lines = readlines(hint_path)
        isempty(lines) && error("warm-start hint file is empty: $hint_path")
        strip(first(lines)) == "reviewer_id,paper_id" || error("warm-start header must be reviewer_id,paper_id")
        for line in Iterators.drop(lines, 1)
            s = strip(line)
            (isempty(s) || startswith(s, "#")) && continue
            parts = split(s, ',')
            length(parts) == 2 || continue
            r = get(I.reviewer_index, strip(parts[1]), 0)
            p = get(I.paper_index, strip(parts[2]), 0)
            if r == 0 || p == 0
                dropped_withdrawn_or_removed += 1
                continue
            end
            if !(p in cand_sets[r]) || (p in selected[r])
                dropped_ineligible += 1
                continue
            end
            if loads[r] >= I.upper[r] || (length(assigned[p]) + I.carried[p] >= cfg.n)
                dropped_capacity += 1
                continue
            end
            if I.is_author[r]
                aug = augment_service_credit(I, cfg, z, outside, owned, r, deadline)
                if aug === nothing
                    dropped_capacity += 1
                    continue
                end
                z, outside = aug
            end
            push!(selected[r], p)
            insert!(assigned[p], searchsortedfirst(assigned[p], r), r)
            loads[r] += 1
        end
    end

    # 2. Satisfy any remaining reviewer lower bounds `loads[r] < I.lower[r]`
    #    First pass: fast greedy high-affinity picks onto under-covered papers.
    for r in 1:R
        while loads[r] < I.lower[r]
            picked = 0
            for (p, _) in candidates[r]
                p in selected[r] && continue
                if length(assigned[p]) + I.carried[p] < cfg.n
                    picked = p
                    break
                end
            end
            picked == 0 && break
            if I.is_author[r]
                aug = augment_service_credit(I, cfg, z, outside, owned, r, deadline)
                aug === nothing && break
                z, outside = aug
            end
            push!(selected[r], picked)
            insert!(assigned[picked], searchsortedfirst(assigned[picked], r), r)
            loads[r] += 1
        end
    end

    #    Second pass: augmenting paths rooted at any still-under-minimum reviewers,
    #    only displacing reviewers with `loads[r2] > I.lower[r2]`.
    parent_r = zeros(Int, R)
    parent_p = zeros(Int, P)
    seen_r = zeros(Int, R)
    seen_p = zeros(Int, P)
    token = 0
    for r_need in 1:R
        while loads[r_need] < I.lower[r_need]
            token += 1
            parent_r[r_need] = 0
            seen_r[r_need] = token
            q = Int[r_need]
            head = 1
            target = 0
            while head <= length(q) && target == 0
                r = q[head]; head += 1
                for (p, _) in candidates[r]
                    p in selected[r] && continue
                    seen_p[p] == token && continue
                    seen_p[p] = token
                    parent_p[p] = r
                    if length(assigned[p]) + I.carried[p] < cfg.n
                        if I.is_author[r_need]
                            aug = augment_service_credit(I, cfg, z, outside, owned, r_need, deadline)
                            if aug !== nothing
                                z, outside = aug
                                target = p
                                break
                            end
                        else
                            target = p
                            break
                        end
                    end
                    for r2 in assigned[p]
                        if seen_r[r2] != token
                            seen_r[r2] = token
                            parent_r[r2] = p
                            push!(q, r2)
                        end
                    end
                end
            end
            # Fallback if all reachable papers are already at full coverage: displace a reviewer r_drop with loads[r_drop] > I.lower[r_drop]
            drop_r = 0
            if target == 0
                for p in 1:P
                    seen_p[p] == token || continue
                    for r2 in assigned[p]
                        if loads[r2] > I.lower[r2]
                            target = p
                            drop_r = r2
                            break
                        end
                    end
                    target != 0 && break
                end
            end
            target == 0 && cfg.respect_cap_over_minimum && (I.lower[r_need] = loads[r_need]; break)
            target == 0 && error("initialize_feasible_assignment cannot satisfy lower bound for reviewer $(I.reviewer_ids[r_need]) (load=$(loads[r_need]) < lower=$(I.lower[r_need]))")
            if drop_r != 0
                delete!(selected[drop_r], target)
                idx_d = searchsortedfirst(assigned[target], drop_r)
                idx_d <= length(assigned[target]) && assigned[target][idx_d] == drop_r && deleteat!(assigned[target], idx_d)
                loads[drop_r] -= 1
            end
            p = target
            while true
                r = parent_p[p]
                push!(selected[r], p)
                insert!(assigned[p], searchsortedfirst(assigned[p], r), r)
                old_p = parent_r[r]
                if old_p == 0
                    loads[r] += 1
                    break
                end
                delete!(selected[r], old_p)
                idx = searchsortedfirst(assigned[old_p], r)
                idx <= length(assigned[old_p]) && assigned[old_p][idx] == r && deleteat!(assigned[old_p], idx)
                p = old_p
            end
        end
    end

    # 3. Verify or re-solve the service-credit witness (z, outside) for the final author loads
    credit_ok = true
    paper_t = zeros(Float64, P)
    for ((_, p), v) in z
        paper_t[p] += v
    end
    for p in 1:P
        paper_t[p] <= (1.0 + cfg.rho) * cfg.n + 1e-6 || (credit_ok = false; break)
    end
    if credit_ok
        for r in 1:R
            I.is_author[r] || continue
            s_r = outside[r] + sum(get(z, (r, p), 0.0) for p in owned[r]; init=0.0)
            abs(s_r - (loads[r] + I.ledger_capacity[r])) <= 1e-6 || (credit_ok = false; break)
        end
    end
    if !credit_ok
        z_lp, st_lp, _, out_lp = balance_credits(I, cfg, loads; credit_time_limit=max(10.0, seconds), feasibility_only=true)
        if z_lp !== nothing
            z, outside = z_lp, out_lp
            credit_ok = true
        else
            empty!(z)
            fill!(outside, 0.0)
            comb_ok = true
            for r in 1:R
                I.is_author[r] || continue
                needed = round(Int, loads[r] + I.ledger_capacity[r])
                for _ in 1:needed
                    aug = augment_service_credit(I, cfg, z, outside, owned, r, deadline)
                    if aug === nothing
                        comb_ok = false
                        break
                    end
                    z, outside = aug
                end
                comb_ok || break
            end
            comb_ok || error("initialize_feasible_assignment could not find feasible service credit: $st_lp")
            credit_ok = true
        end
    end

    x = Dict{Tuple{Int,Int},Int}()
    for r in 1:R, p in selected[r]
        x[(r, p)] = 1
    end
    shortfall = [Float64(cfg.n - I.carried[p] - length(assigned[p])) for p in 1:P]
    elapsed = time() - t0
    metrics = Dict{String,Float64}(
        "init_seconds" => elapsed,
        "init_dropped_withdrawn_or_removed" => Float64(dropped_withdrawn_or_removed),
        "init_dropped_ineligible" => Float64(dropped_ineligible),
        "init_dropped_capacity" => Float64(dropped_capacity),
    )
    sol = Solution(x, z, shortfall, NaN, "HEURISTIC_FEASIBLE", 0.0, elapsed, metrics, outside)
    errs = verify_solution(I, cfg, sol; require_certification=false)
    isempty(errs) || error("initialize_feasible_assignment produced invalid state: $(first(errs))")
    return sol
end
