# Area Chair (AC) assignment extension:
# - No review debt or service-credit accounting
# - Tight load band around L* = n * P / A with L2 load balancing
# - Inferred primary track per AC from assigned papers / affinities
# - Single-track purity + track-track similarity optimization (track_affinities.csv)
# - Hard COI + self-authorship exclusion + soft avoidance of shared-author papers per AC

function _read_csv_flexible(path::String, allowed_cols::Tuple{Vararg{Int}}, what::String)
    isfile(path) || error("Missing file: $path ($what)")
    rows = Vector{Vector{String}}()
    for (i, line) in enumerate(eachline(path))
        line = strip(line)
        (isempty(line) || startswith(line, "#")) && continue
        parts = String.(strip.(split(line, ',')))
        length(parts) in allowed_cols ||
            error("$(what) line $i: expected $(allowed_cols) fields, got $(length(parts)): $line")
        push!(rows, parts)
    end
    isempty(rows) && error("$what file is empty: $path")
    return rows[1], rows[2:end]
end

"""Load an Area Chair assignment instance from `dir`.
Supports either `area_chairs.csv` (`ac_id[,cap_override]` or `ac_id,kind,cap_override`)
or `reviewers.csv` (`reviewer_id,kind,cap_override`), optional `paper_tracks.csv`,
optional `track_affinities.csv`, optional `authorships.csv`, and optional `conflicts.csv`."""
function load_ac_instance(dir::String, cfg::Config)::Instance
    I = Instance()

    # 1. papers.csv: paper_id[,num_authors][,track_id]
    p_path = joinpath(dir, "papers.csv")
    h, p_rows = _read_csv_flexible(p_path, (1, 2, 3), "papers")
    h in (["paper_id"],
          ["paper_id", "num_authors"],
          ["paper_id", "track_id"],
          ["paper_id", "num_authors", "track_id"]) ||
        error("papers.csv header must start with paper_id")
    for r in p_rows
        pid = r[1]
        haskey(I.paper_index, pid) && error("duplicate paper $pid")
        na = 1
        t_idx = 0
        if h == ["paper_id", "num_authors"]
            na = parse(Int, r[2])
        elseif h == ["paper_id", "track_id"]
            t_idx = _intern_track!(I, r[2])
        elseif h == ["paper_id", "num_authors", "track_id"]
            na = parse(Int, r[2])
            t_idx = _intern_track!(I, r[3])
        end
        I.paper_index[pid] = length(I.paper_ids) + 1
        push!(I.paper_ids, pid)
        push!(I.num_authors, na)
        push!(I.paper_authors, Int[])
        push!(I.paper_all_authors, String[])
        push!(I.full_author_count, 0)
        push!(I.paper_track, t_idx)
    end

    # 2. Optional paper_tracks.csv: paper_id,track_id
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

    # 3. Area Chairs pool: area_chairs.csv or reviewers.csv
    ac_path = isfile(joinpath(dir, "area_chairs.csv")) ?
              joinpath(dir, "area_chairs.csv") : joinpath(dir, "reviewers.csv")
    ah, arows = _read_csv_flexible(ac_path, (1, 2, 3), "area_chairs")
    ah in (["ac_id"],
           ["ac_id", "cap_override"],
           ["ac_id", "kind"],
           ["ac_id", "kind", "cap_override"],
           ["reviewer_id"],
           ["reviewer_id", "cap_override"],
           ["reviewer_id", "kind"],
           ["reviewer_id", "kind", "cap_override"]) ||
        error("area_chairs/reviewers header unexpected: $(join(ah, ","))")
    cap_col = findfirst(==("cap_override"), ah)
    for r in arows
        aid = r[1]
        haskey(I.reviewer_index, aid) && error("duplicate area chair $aid")
        cap_str = cap_col === nothing ? "" : r[cap_col]
        I.reviewer_index[aid] = length(I.reviewer_ids) + 1
        push!(I.reviewer_ids, aid)
        # In AC mode, no person has author review-debt obligations
        push!(I.is_author, false)
        push!(I.cap_override, isempty(cap_str) ? nothing : parse(Int, cap_str))
        push!(I.aff_edges_rev, Tuple{Int,Float64}[])
        push!(I.no_score, true)
    end

    # 4. Optional authorships.csv (blocks self-authored papers and tracks shared authors across papers)
    auth_path = joinpath(dir, "authorships.csv")
    if isfile(auth_path)
        uh, urows = _read_csv(auth_path, 2, "authorships")
        uh in (["reviewer_id", "paper_id"], ["author_id", "paper_id"], ["ac_id", "paper_id"],
               ["paper_id", "author_id"], ["paper_id", "reviewer_id"], ["paper_id", "ac_id"]) ||
            error("authorships.csv header must be (reviewer_id|author_id|ac_id,paper_id) or (paper_id,author_id|reviewer_id|ac_id)")
        paper_first = (uh[1] == "paper_id")
        author_seen = Set{Tuple{String,String}}()
        for r in urows
            aid, pid = paper_first ? (r[2], r[1]) : (r[1], r[2])
            key = (aid, pid)
            key in author_seen && error("duplicate authorship $key")
            push!(author_seen, key)
            pi = get(I.paper_index, pid, nothing)
            pi === nothing && continue
            I.full_author_count[pi] += 1
            push!(I.paper_all_authors[pi], aid)
            if haskey(I.reviewer_index, aid)
                push!(I.paper_authors[pi], I.reviewer_index[aid])
            end
        end
    end

    # 5. affinity.csv: ac_id/reviewer_id,paper_id,score
    aff_path = joinpath(dir, "affinity.csv")
    fh, frows = _read_csv(aff_path, 3, "affinity")
    fh in (["reviewer_id", "paper_id", "score"], ["ac_id", "paper_id", "score"]) ||
        error("affinity.csv header must be ac_id,paper_id,score or reviewer_id,paper_id,score")
    aff_seen = Set{Tuple{Int,Int}}()
    for r in frows
        aid, pid, sc = r[1], r[2], parse(Float64, r[3])
        ri = get(I.reviewer_index, aid, nothing)
        ri === nothing && continue
        pi = get(I.paper_index, pid, nothing)
        pi === nothing && error("affinity references unknown paper $pid")
        pair = (ri, pi)
        if sc == -Inf
            push!(I.conflicted, pair)
        else
            0.0 <= sc <= 1.0 || error("affinity score out of [0,1]: $sc for $aid,$pid")
            pair in aff_seen && error("duplicate finite affinity entry for $aid,$pid")
            push!(aff_seen, pair)
            I.no_score[ri] = false
            push!(I.aff_edges_rev[ri], (pi, sc))
        end
    end

    # 6. Optional conflicts.csv
    cpath = joinpath(dir, "conflicts.csv")
    if isfile(cpath)
        ch, crows = _read_csv(cpath, 2, "conflicts")
        ch in (["reviewer_id", "paper_id"], ["ac_id", "paper_id"]) ||
            error("conflicts.csv header must be ac_id,paper_id or reviewer_id,paper_id")
        for r in crows
            ri = get(I.reviewer_index, r[1], nothing)
            ri === nothing && continue
            pi = get(I.paper_index, r[2], nothing)
            pi === nothing && continue
            push!(I.conflicted, (ri, pi))
        end
    end

    _load_track_similarity!(I, dir)
    build_ac_derived!(I, cfg)
    return I
end

function build_ac_derived!(I::Instance, cfg::Config)
    R = nreviewers(I); P = npapers(I)
    I.frozen_debt = zeros(R)
    I.ledger_capacity = zeros(R)
    I.carried = zeros(Int, P)
    target = R > 0 ? (cfg.n * P) / R : 0.0
    # Store target load in I.debt / I.effective_debt for reporting and heatmap compatibility
    I.debt = fill(target, R)
    I.effective_debt = fill(target, R)

    half_band = max(0, round(Int, cfg.delta))
    default_hi = ceil(Int, target - 1e-9) + half_band
    default_lo = max(0, floor(Int, target + 1e-9) - half_band)
    eff_global_cap = max(cfg.global_cap, default_hi)

    I.cap = Vector{Int}(undef, R)
    for r in 1:R
        c = eff_global_cap
        if I.cap_override[r] !== nothing
            c = min(eff_global_cap, I.cap_override[r])
        end
        I.cap[r] = c
    end

    empty!(I.waived_minima)
    empty!(I.candidate_capped)
    I.lower = zeros(Int, R)
    I.upper = zeros(Int, R)
    for r in 1:R
        hi = min(I.cap[r], default_hi)
        lo = min(hi, default_lo)
        cands = candidate_count(I, cfg, r)
        if cands < lo
            push!(I.candidate_capped, r)
            if cfg.respect_cap_over_minimum
                lo = min(lo, cands)
                hi = min(hi, cands)
            end
        end
        I.lower[r] = lo
        I.upper[r] = hi
    end
    return I
end

"""Infer primary track index (1..T, or 0 if no tracks) for an AC given track counts
and track affinity sums. Prefers the track with the most assigned papers, breaking
ties by highest total affinity in that track, then lowest track index."""
function _infer_ac_primary_track(track_counts::Vector{Int}, track_aff_sums::Vector{Float64})::Int
    best_t = 0
    best_cnt = 0
    best_aff = -1.0
    for t in eachindex(track_counts)
        cnt = track_counts[t]
        cnt > 0 || continue
        aff = track_aff_sums[t]
        if cnt > best_cnt || (cnt == best_cnt && aff > best_aff + 1e-12)
            best_t = t
            best_cnt = cnt
            best_aff = aff
        end
    end
    return best_t
end

"""Compute AC-specific track cost for an AC's multiset of papers:
returns `(extra_tracks::Int, off_primary_papers::Int, dissimilarity::Float64, primary_track::Int)`."""
function _ac_track_profile(I::Instance, papers::AbstractVector{Int}, score_lookup::Function)
    T = ntracks(I)
    T == 0 && return (0, 0, 0.0, 0)
    counts = zeros(Int, T)
    aff_sums = zeros(Float64, T)
    for p in papers
        t = I.paper_track[p]
        if t > 0
            counts[t] += 1
            aff_sums[t] += score_lookup(p)
        end
    end
    t_star = _infer_ac_primary_track(counts, aff_sums)
    t_star == 0 && return (0, 0, 0.0, 0)
    distinct_t = count(>(0), counts)
    extra_t = max(0, distinct_t - 1)
    off_papers = 0
    dissim = 0.0
    sim_mat = I.track_similarity
    for t in 1:T
        cnt = counts[t]
        (cnt == 0 || t == t_star) && continue
        off_papers += cnt
        sim = (size(sim_mat, 1) >= max(t_star, t)) ? sim_mat[t_star, t] : 0.0
        dissim += cnt * (1.0 - sim)
    end
    return (extra_t, off_papers, dissim, t_star)
end

"""Count unordered pairs of assigned papers `(p1, p2)` for one AC that share at least one author."""
function _ac_shared_author_pairs(papers::AbstractVector{Int}, share_author::Vector{Set{Int}})::Int
    m = length(papers)
    m <= 1 && return 0
    cnt = 0
    for i in 1:(m - 1)
        p1 = papers[i]
        s1 = share_author[p1]
        isempty(s1) && continue
        for j in (i + 1):m
            (papers[j] in s1) && (cnt += 1)
        end
    end
    return cnt
end

"""Solve the Area Chair assignment problem in 4 stages:
1. Track-seeded balanced initialization (inferring each AC's best home track from
   candidate affinities or previous assignment hint and assigning papers within `[lower, upper]`).
2. Alternating-path coverage & load-balance repair (achieving 100% coverage and
   minimizing L2 load variance `sum((L_a - L*)^2)` via 1-paper transfers).
3. Track-purity, track-similarity, author-diversification, and affinity 2-swap
   and 1-move local search (with stability-preserving tie-breaking when `hint_path` is provided).
4. Verification of all hard constraints."""
function _load_ac_pinned_pairs(I::Instance, pinned_path::String)
    pinned_pairs = Set{Tuple{Int,Int}}()
    pinned_by_r = [Int[] for _ in 1:nreviewers(I)]
    if !isempty(pinned_path) && lowercase(pinned_path) != "none" && isfile(pinned_path)
        for (i, line) in enumerate(eachline(pinned_path))
            line = strip(line)
            (isempty(line) || startswith(line, "#")) && continue
            parts = String.(strip.(split(line, ',')))
            i == 1 && parts[1] in ("ac_id", "reviewer_id") && continue
            length(parts) >= 2 || continue
            r = get(I.reviewer_index, parts[1], 0)
            p = get(I.paper_index, parts[2], 0)
            (r > 0 && p > 0) || continue
            pair = (r, p)
            pair in pinned_pairs && continue
            push!(pinned_pairs, pair)
            push!(pinned_by_r[r], p)
        end
    end
    return pinned_pairs, pinned_by_r
end

function solve_ac_instance!(I::Instance, cfg::Config;
                            repair_seconds::Float64=60.0,
                            polish_seconds::Float64=30.0,
                            hint_path::String="none",
                            pinned_path::String="none")
    t_start = time()
    P = npapers(I); R = nreviewers(I); T = ntracks(I)
    target = R > 0 ? (cfg.n * P) / R : 0.0

    # Precompute candidate edges and score lookup per AC
    cand_edges = [candidate_edges(I, cfg, r) for r in 1:R]
    for r in 1:R
        sort!(cand_edges[r]; by=last, rev=true)
    end
    score_maps = [Dict{Int,Float64}(e[1] => e[2] for e in cand_edges[r]) for r in 1:R]
    cand_lists = [first.(cand_edges[r]) for r in 1:R]
    cand_sets  = [Set{Int}(cand_lists[r]) for r in 1:R]

    # Load optional hard-pinned AC-paper assignments (must never be moved/removed)
    pinned_pairs, pinned_by_r = _load_ac_pinned_pairs(I, pinned_path)
    for (r, p) in pinned_pairs
        ((r, p) in I.conflicted || r in I.paper_authors[p]) &&
            error("Pinned AC assignment ($(I.reviewer_ids[r]), $(I.paper_ids[p])) violates conflict or authorship")
        if !(p in cand_sets[r])
            push!(cand_sets[r], p)
            push!(cand_lists[r], p)
            score_maps[r][p] = get(score_maps[r], p, cfg.fallback_score)
        end
    end
    for r in 1:R
        n_pin = length(pinned_by_r[r])
        n_pin > I.upper[r] &&
            error("AC $(I.reviewer_ids[r]) has $n_pin pinned papers exceeding upper bound $(I.upper[r])")
        I.lower[r] = max(I.lower[r], n_pin)
    end
    has_pinned = !isempty(pinned_pairs)

    # Load optional previous AC assignment hint
    hint_pairs = Set{Tuple{Int,Int}}()
    hint_by_r = [Int[] for _ in 1:R]
    prev_total_load = zeros(Int, R)
    hint_surviving_eligible = 0
    if !isempty(hint_path) && lowercase(hint_path) != "none" && isfile(hint_path)
        seen_raw = Set{Tuple{Int,String}}()
        for (i, line) in enumerate(eachline(hint_path))
            line = strip(line)
            (isempty(line) || startswith(line, "#")) && continue
            parts = String.(strip.(split(line, ',')))
            i == 1 && parts[1] in ("ac_id", "reviewer_id") && continue
            length(parts) >= 2 || continue
            r = get(I.reviewer_index, parts[1], 0)
            r > 0 || continue
            raw_pair = (r, parts[2])
            if !(raw_pair in seen_raw)
                push!(seen_raw, raw_pair)
                prev_total_load[r] += 1
            end
            p = get(I.paper_index, parts[2], 0)
            p > 0 || continue
            p in cand_sets[r] || continue
            pair = (r, p)
            pair in hint_pairs && continue
            push!(hint_pairs, pair)
            push!(hint_by_r[r], p)
            hint_surviving_eligible += 1
        end
        # Hard constraint when warm-starting: no existing AC may receive more papers
        # than they held in the previous assignment (`loads[r] <= prev_total_load[r]`)
        for r in 1:R
            prev_total_load[r] > 0 || continue
            I.upper[r] = min(I.upper[r], prev_total_load[r])
            n_pin = length(pinned_by_r[r])
            n_pin > I.upper[r] &&
                error("AC $(I.reviewer_ids[r]) has $n_pin pinned papers exceeding capped upper bound $(I.upper[r])")
            I.lower[r] = clamp(I.lower[r], n_pin, I.upper[r])
        end
    end
    has_hint = !isempty(hint_pairs)

    # Precompute shared-author paper adjacency: share_author[p1] contains p2 if p1 and p2 share >= 1 author
    author_to_papers = Dict{String,Vector{Int}}()
    for p in 1:P, aid in I.paper_all_authors[p]
        push!(get!(author_to_papers, aid, Int[]), p)
    end
    share_author = [Set{Int}() for _ in 1:P]
    for (_, plist) in author_to_papers
        length(plist) <= 1 && continue
        for i in 1:length(plist), j in (i + 1):length(plist)
            p1, p2 = plist[i], plist[j]
            push!(share_author[p1], p2)
            push!(share_author[p2], p1)
        end
    end

    # Infer each AC's home track by proportional track-quota matching so that each track `t`
    # with `P_t` papers receives a balanced share `q_t` of ACs (`sum_t q_t = R`, with
    # `q_t * min_lower <= P_t <= q_t * max_upper` whenever feasible) maximizing total AC-track affinity.
    preferred_track = zeros(Int, R)
    if T > 0
        k_top = max(1, ceil(Int, target))
        track_papers = [count(==(t), I.paper_track) for t in 1:T]
        ac_track_score = zeros(Float64, R, T)
        for r in 1:R
            by_t = [Float64[] for _ in 1:T]
            for (p, s) in cand_edges[r]
                t = I.paper_track[p]
                t > 0 && push!(by_t[t], s)
            end
            for t in 1:T
                vals = by_t[t]
                isempty(vals) && continue
                needed_t = min(track_papers[t], k_top)
                base_sc = sum(@view vals[1:min(length(vals), needed_t)])
                # Penalize assigning an AC to a small single-AC track when they lack enough
                # eligible candidate papers to cover that track's papers (e.g. a 10-paper track
                # where the AC is missing 1 candidate edge).
                shortfall_pen = max(0, needed_t - length(vals)) * 10.0
                ac_track_score[r, t] = base_sc - shortfall_pen
            end
        end

        min_lo = R > 0 ? max(1, minimum(I.lower)) : 1
        max_hi = R > 0 ? max(1, maximum(I.upper)) : 1

        locked_from_hint = falses(R)
        ex_count = zeros(Int, T)
        ex_cap_lo = zeros(Int, T)
        ex_cap_hi = zeros(Int, T)
        if has_hint || has_pinned
            # Preserve existing ACs' primary tracks from pinned papers or previous assignment
            for r in 1:R
                seed_papers = !isempty(hint_by_r[r]) ? hint_by_r[r] : pinned_by_r[r]
                isempty(seed_papers) && continue
                _, _, _, t_prev = _ac_track_profile(I, seed_papers, p -> get(score_maps[r], p, cfg.fallback_score))
                if t_prev > 0
                    preferred_track[r] = t_prev
                    locked_from_hint[r] = true
                    ex_count[t_prev] += 1
                    ex_cap_lo[t_prev] += I.lower[r]
                    ex_cap_hi[t_prev] += I.upper[r]
                end
            end
        end

        unassigned_acs = [r for r in 1:R if preferred_track[r] == 0]
        new_lo = isempty(unassigned_acs) ? min_lo : max(1, minimum(I.lower[unassigned_acs]))
        new_hi = isempty(unassigned_acs) ? max_hi : max(1, maximum(I.upper[unassigned_acs]))

        q_lo = zeros(Int, T)
        q_hi = zeros(Int, T)
        quotas = zeros(Int, T)
        for t in 1:T
            req_t = cfg.n * track_papers[t]
            rem_min = max(0, req_t - ex_cap_hi[t])
            rem_max = max(0, req_t - ex_cap_lo[t])
            add_lo = rem_min == 0 ? 0 : ceil(Int, rem_min / new_hi)
            add_hi = max(add_lo, floor(Int, rem_max / new_lo))
            q_lo[t] = ex_count[t] + add_lo
            q_hi[t] = ex_count[t] + add_hi
            eff_req = req_t + sum(max(0.0, target - I.upper[r]) for r in 1:R if preferred_track[r] == t; init=0.0)
            quotas[t] = clamp(round(Int, eff_req / max(target, 1e-9)), q_lo[t], q_hi[t])
        end
        while sum(quotas) > R
            best_t = 0; best_excess = -Inf
            for t in 1:T
                quotas[t] > q_lo[t] || continue
                eff_req = cfg.n * track_papers[t] + sum(max(0.0, target - I.upper[r]) for r in 1:R if preferred_track[r] == t; init=0.0)
                ex = quotas[t] - eff_req / max(target, 1e-9)
                if ex > best_excess; best_excess = ex; best_t = t; end
            end
            best_t == 0 && (best_t = argmax(quotas .- ex_count))
            quotas[best_t] = max(ex_count[best_t], quotas[best_t] - 1)
        end
        while sum(quotas) < R
            best_t = 0; best_def = -Inf
            for t in 1:T
                quotas[t] < q_hi[t] || continue
                eff_req = cfg.n * track_papers[t] + sum(max(0.0, target - I.upper[r]) for r in 1:R if preferred_track[r] == t; init=0.0)
                df = eff_req / max(target, 1e-9) - quotas[t]
                if df > best_def; best_def = df; best_t = t; end
            end
            best_t == 0 && (best_t = argmax(track_papers))
            quotas[best_t] += 1
        end

        rem_q = [max(0, quotas[t] - ex_count[t]) for t in 1:T]

        # Assign remaining (new or unlocked) ACs to tracks respecting `rem_q[t]` via regret-ordered greedy + 2-swap
        ac_order = sortperm(unassigned_acs; by = r -> begin
            row = sort(ac_track_score[r, :]; rev=true)
            length(row) >= 2 ? (row[1] - row[2]) : row[1]
        end, rev=true)
        for idx in ac_order
            r = unassigned_acs[idx]
            best_t = 0; best_sc = -Inf
            for t in 1:T
                rem_q[t] > 0 || continue
                if ac_track_score[r, t] > best_sc
                    best_sc = ac_track_score[r, t]
                    best_t = t
                end
            end
            if best_t == 0
                best_t = argmax(ac_track_score[r, :])
            else
                rem_q[best_t] -= 1
            end
            preferred_track[r] = best_t
        end
        # Polish AC-to-track assignment among non-locked ACs by 2-swaps to maximize total `ac_track_score[r, preferred_track[r]]`
        improved_tr = true
        while improved_tr
            improved_tr = false
            for i in 1:length(unassigned_acs), j in (i + 1):length(unassigned_acs)
                r1, r2 = unassigned_acs[i], unassigned_acs[j]
                t1, t2 = preferred_track[r1], preferred_track[r2]
                t1 == t2 && continue
                if ac_track_score[r1, t2] + ac_track_score[r2, t1] > ac_track_score[r1, t1] + ac_track_score[r2, t2] + 1e-9
                    preferred_track[r1] = t2
                    preferred_track[r2] = t1
                    improved_tr = true
                end
            end
        end
    end

    # Compute exact target load per AC within each track so that `sum_{r in track t} ac_target_load[r] == P_t`
    ac_target_load = fill(clamp(round(Int, target), minimum(I.lower; init=0), maximum(I.upper; init=0)), R)
    if T > 0
        for t in 1:T
            acs_t = [r for r in 1:R if preferred_track[r] == t]
            isempty(acs_t) && continue
            pt = count(==(t), I.paper_track)
            base_l = clamp(div(cfg.n * pt, length(acs_t)), minimum(I.lower[acs_t]), maximum(I.upper[acs_t]))
            for r in acs_t
                ac_target_load[r] = clamp(base_l, I.lower[r], I.upper[r])
            end
            rem_p = cfg.n * pt - sum(ac_target_load[r] for r in acs_t)
            # When warm-starting, prefer giving the +1 remainder slots to ACs that already held more papers
            sort!(acs_t; by = r -> (-length(hint_by_r[r]), r))
            while rem_p > 0
                progressed = false
                for r in acs_t
                    rem_p > 0 || break
                    if ac_target_load[r] < I.upper[r]
                        ac_target_load[r] += 1
                        rem_p -= 1
                        progressed = true
                    end
                end
                progressed || break
            end
        end
    end

    # Stage 1: Seed hard-pinned assignments first (never moved or removed), then seed from hint
    # up to `ac_target_load[r]` (shedding excess non-pinned papers onto new ACs), then track-seeded greedy fill.
    selected = [Set{Int}() for _ in 1:R]
    assigned = [Int[] for _ in 1:P]
    loads = zeros(Int, R)

    if has_pinned
        for r in 1:R, p in pinned_by_r[r]
            p in selected[r] && continue
            length(assigned[p]) < cfg.n || error("Paper $(I.paper_ids[p]) has more pinned ACs than cfg.n=$(cfg.n)")
            push!(selected[r], p)
            insert!(assigned[p], searchsortedfirst(assigned[p], r), r)
            loads[r] += 1
        end
    end

    if has_hint
        for r in 1:R
            papers_h = copy(hint_by_r[r])
            isempty(papers_h) && continue
            t_pref = preferred_track[r]
            cap_r = min(I.upper[r], ac_target_load[r])
            # Sort hint papers so we keep primary-track, non-shared-author, highest-affinity papers,
            # while shedding the lowest-affinity / off-track excess papers above `ac_target_load[r]` to new ACs
            sort!(papers_h; by = p -> (
                (T > 0 && t_pref > 0 && I.paper_track[p] != t_pref) ? 1 : 0,
                -get(score_maps[r], p, cfg.fallback_score),
                p
            ))
            for p in papers_h
                loads[r] < cap_r || break
                length(assigned[p]) < cfg.n || continue
                p in selected[r] && continue
                push!(selected[r], p)
                insert!(assigned[p], searchsortedfirst(assigned[p], r), r)
                loads[r] += 1
            end
        end
    end

    # Order papers by lowest candidate degree (bottleneck-first)
    paper_deg = zeros(Int, P)
    for r in 1:R, p in cand_lists[r]
        paper_deg[p] += 1
    end
    paper_order = sortperm(paper_deg)

    # Pass 1a: assign each paper to an AC whose preferred_track matches paper_track[p]
    # and who is below `ac_target_load[r]` (or `upper[r]`) with highest affinity
    for p in paper_order
        t_p = I.paper_track[p]
        while length(assigned[p]) < cfg.n
            best_r = 0
            best_key = (typemax(Int), typemax(Int), typemax(Int), typemax(Int), typemax(Int), Inf)
            for r in 1:R
                loads[r] < I.upper[r] || continue
                p in cand_sets[r] || continue
                p in selected[r] && continue
                tr_mismatch = (T > 0 && t_p > 0 && preferred_track[r] > 0) ?
                    (preferred_track[r] == t_p ? 0 : 1) : 0
                above_target = loads[r] < ac_target_load[r] ? 0 : 1
                need_lo = loads[r] < I.lower[r] ? 0 : 1
                not_hint = (r, p) in hint_pairs ? 0 : 1
                shared_cnt = count(p2 -> p2 in share_author[p], selected[r])
                sc = get(score_maps[r], p, cfg.fallback_score)
                key = (tr_mismatch, above_target, need_lo, not_hint, shared_cnt * 100 + loads[r], -sc)
                if key < best_key
                    best_key = key
                    best_r = r
                end
            end
            best_r == 0 && break
            push!(selected[best_r], p)
            insert!(assigned[p], searchsortedfirst(assigned[p], best_r), best_r)
            loads[best_r] += 1
        end
    end

    # Stage 2: Alternating-path repair for any remaining shortfall or lower-bound deficit
    t_rep0 = time()
    rep_deadline = t_rep0 + repair_seconds
    # First satisfy any AC with loads[r] < I.lower[r] via augmenting path to deficient paper or AC with loads[r2] > I.lower[r2]
    for r_low in 1:R
        while loads[r_low] < I.lower[r_low] && time() < rep_deadline
            # BFS from r_low to either a deficient paper or a paper held by r2 with loads[r2] > lower[r2]
            parent_p = zeros(Int, P)
            parent_r = zeros(Int, R)
            seen_r = falses(R)
            seen_p = falses(P)
            queue = Int[r_low]
            seen_r[r_low] = true
            found_p = 0
            found_holder = 0
            q_idx = 1
            while q_idx <= length(queue) && found_p == 0
                r = queue[q_idx]; q_idx += 1
                for p in cand_lists[r]
                    (p in selected[r] || seen_p[p]) && continue
                    seen_p[p] = true
                    parent_p[p] = r
                    if length(assigned[p]) < cfg.n
                        found_p = p
                        found_holder = 0
                        break
                    end
                    for r2 in assigned[p]
                        (r2, p) in pinned_pairs && continue
                        if loads[r2] > I.lower[r2]
                            found_p = p
                            found_holder = r2
                            break
                        elseif !seen_r[r2]
                            seen_r[r2] = true
                            parent_r[r2] = p
                            push!(queue, r2)
                        end
                    end
                end
            end
            found_p == 0 && break
            if found_holder > 0
                delete!(selected[found_holder], found_p)
                deleteat!(assigned[found_p], searchsortedfirst(assigned[found_p], found_holder))
                loads[found_holder] -= 1
            end
            p_cur = found_p
            while p_cur != 0
                r_cur = parent_p[p_cur]
                p_prev = parent_r[r_cur]
                if p_prev != 0
                    delete!(selected[r_cur], p_prev)
                    deleteat!(assigned[p_prev], searchsortedfirst(assigned[p_prev], r_cur))
                    loads[r_cur] -= 1
                end
                push!(selected[r_cur], p_cur)
                insert!(assigned[p_cur], searchsortedfirst(assigned[p_cur], r_cur), r_cur)
                loads[r_cur] += 1
                p_cur = p_prev
            end
        end
    end

    # Next, repair any remaining paper coverage shortfall from spare ACs (loads[r] < upper[r])
    while time() < rep_deadline
        any_def = any(p -> length(assigned[p]) < cfg.n, 1:P)
        any_def || break
        parent_p = zeros(Int, P)
        parent_r = zeros(Int, R)
        seen_r = falses(R)
        seen_p = falses(P)
        queue = Int[]
        for r in sortperm(loads)
            loads[r] < I.upper[r] || continue
            seen_r[r] = true
            push!(queue, r)
        end
        isempty(queue) && break
        found_p = 0
        q_idx = 1
        while q_idx <= length(queue) && found_p == 0
            r = queue[q_idx]; q_idx += 1
            for p in cand_lists[r]
                (p in selected[r] || seen_p[p]) && continue
                seen_p[p] = true
                parent_p[p] = r
                if length(assigned[p]) < cfg.n
                    found_p = p
                    break
                end
                for r2 in assigned[p]
                    (r2, p) in pinned_pairs && continue
                    seen_r[r2] && continue
                    seen_r[r2] = true
                    parent_r[r2] = p
                    push!(queue, r2)
                end
            end
        end
        found_p == 0 && break
        p_cur = found_p
        while p_cur != 0
            r_cur = parent_p[p_cur]
            p_prev = parent_r[r_cur]
            if p_prev != 0
                delete!(selected[r_cur], p_prev)
                deleteat!(assigned[p_prev], searchsortedfirst(assigned[p_prev], r_cur))
                loads[r_cur] -= 1
            end
            push!(selected[r_cur], p_cur)
            insert!(assigned[p_cur], searchsortedfirst(assigned[p_cur], r_cur), r_cur)
            loads[r_cur] += 1
            p_cur = p_prev
        end
    end
    repair_elapsed = time() - t_rep0

    # Stage 3: Joint 1-paper transfer (load-balancing + track-consolidating) and 2-swap polishing
    t_pol0 = time()
    pol_deadline = t_pol0 + polish_seconds
    ac_papers = [sort!(collect(selected[r])) for r in 1:R]

    function ac_cost_tuple(r::Int, papers_r::AbstractVector{Int})
        extra_t, off_p, dissim, _ = _ac_track_profile(I, papers_r, p -> get(score_maps[r], p, cfg.fallback_score))
        shared_a = _ac_shared_author_pairs(papers_r, share_author)
        aff = sum(get(score_maps[r], p, cfg.fallback_score) for p in papers_r; init=0.0)
        return (extra_t, dissim, off_p, shared_a, aff)
    end
    cached_cost = [ac_cost_tuple(r, ac_papers[r]) for r in 1:R]

    swaps_applied = 0
    transfers_applied = 0
    improved = true
    while improved && time() < pol_deadline
        improved = false

        # Pass A: 1-paper transfers r1 -> r2 that strictly reduce L2 load variance
        # `(loads[r1] - loads[r2] >= 2)` without worsening single-track purity when already pure,
        # OR improve single-track purity / similarity within `[lower, upper]`!
        # Order source ACs so multi-track ACs (`et > 0`) are cleaned up first before affinity transfers.
        r1_order = sortperm(1:R; by = r -> (cached_cost[r][1] > 0 ? 0 : 1, -cached_cost[r][1], -loads[r], r))
        for r1 in r1_order
            time() < pol_deadline || break
            loads[r1] > I.lower[r1] || continue
            for p in copy(ac_papers[r1])
                loads[r1] > I.lower[r1] || break
                (r1, p) in pinned_pairs && continue
                et1_b, dis1_b, off1_b, sh1_b, aff1_b = cached_cost[r1]
                for r2 in 1:R
                    r1 == r2 && continue
                    loads[r2] < I.upper[r2] || continue
                    p in cand_sets[r2] || continue
                    p in selected[r2] && continue

                    load_diff = loads[r1] - loads[r2]
                    et2_b, dis2_b, off2_b, sh2_b, aff2_b = cached_cost[r2]

                    # Fast check before allocating: if load_diff < 1 and neither AC has extra tracks, skip
                    (load_diff >= 1 || et1_b + et2_b > 0) || continue

                    new_p1 = [q for q in ac_papers[r1] if q != p]
                    new_p2 = vcat(ac_papers[r2], [p])
                    et1_a, dis1_a, off1_a, sh1_a, aff1_a = ac_cost_tuple(r1, new_p1)
                    et2_a, dis2_a, off2_a, sh2_a, aff2_a = ac_cost_tuple(r2, new_p2)

                    d_et = (et1_a + et2_a) - (et1_b + et2_b)
                    d_dis = (dis1_a + dis2_a) - (dis1_b + dis2_b)
                    d_off = (off1_a + off2_a) - (off1_b + off2_b)
                    d_sh = (sh1_a + sh2_a) - (sh1_b + sh2_b)
                    d_aff = (aff1_a + aff2_a) - (aff1_b + aff2_b)
                    d_hint = ((r2, p) in hint_pairs ? 1 : 0) - ((r1, p) in hint_pairs ? 1 : 0)

                    accept = if d_et < 0
                        # Strictly improves single-track purity within [lower, upper]
                        true
                    elseif d_et == 0 && et1_b + et2_b > 0 && (d_dis < -1e-9 || (abs(d_dis) <= 1e-9 && d_off < 0))
                        # Reduces off-primary track overflow / dissimilarity on a multi-track AC within [lower, upper]
                        true
                    elseif load_diff >= 2 && d_et <= 0
                        # Strictly reduces sum of squared loads by 2*(load_diff - 1) >= 2 without breaking track purity
                        true
                    elseif load_diff == 1 && d_et == 0
                        # Preserves multiset of loads {L, L-1} -> {L-1, L} and track purity while improving secondary objectives
                        (d_dis < -1e-9) ||
                        (abs(d_dis) <= 1e-9 && d_off < 0) ||
                        (abs(d_dis) <= 1e-9 && d_off == 0 && d_sh < 0) ||
                        (abs(d_dis) <= 1e-9 && d_off == 0 && d_sh == 0 && (!has_hint || d_hint >= 0) && d_aff > 1e-9)
                    else
                        false
                    end

                    if accept
                        delete!(selected[r1], p)
                        push!(selected[r2], p)
                        deleteat!(ac_papers[r1], searchsortedfirst(ac_papers[r1], p))
                        insert!(ac_papers[r2], searchsortedfirst(ac_papers[r2], p), p)
                        deleteat!(assigned[p], searchsortedfirst(assigned[p], r1))
                        insert!(assigned[p], searchsortedfirst(assigned[p], r2), r2)
                        loads[r1] -= 1
                        loads[r2] += 1
                        cached_cost[r1] = (et1_a, dis1_a, off1_a, sh1_a, aff1_a)
                        cached_cost[r2] = (et2_a, dis2_a, off2_a, sh2_a, aff2_a)
                        transfers_applied += 1
                        improved = true
                        break
                    end
                end
            end
        end

        # Pass B: Load-preserving 2-swaps (r1, p1) <-> (r2, p2)
        # Order source ACs so multi-track ACs (`et > 0`) are swapped into single-track purity first!
        r1_swap_order = sortperm(1:R; by = r -> (cached_cost[r][1] > 0 ? 0 : 1, -cached_cost[r][1], r))
        for r1 in r1_swap_order
            time() < pol_deadline || break
            et1_b, dis1_b, off1_b, sh1_b, aff1_b = cached_cost[r1]
            for p1 in copy(ac_papers[r1])
                p1 in selected[r1] || continue
                (r1, p1) in pinned_pairs && continue
                t_p1 = I.paper_track[p1]
                sc_r1_p1 = get(score_maps[r1], p1, cfg.fallback_score)
                for p2 in cand_lists[r1]
                    p1 == p2 && continue
                    p2 in selected[r1] && continue
                    t_p2 = I.paper_track[p2]
                    sc_r1_p2 = get(score_maps[r1], p2, cfg.fallback_score)
                    for r2 in assigned[p2]
                        r1 == r2 && continue
                        (r2, p2) in pinned_pairs && continue
                        p1 in cand_sets[r2] || continue
                        p1 in selected[r2] && continue
                        et2_b, dis2_b, off2_b, sh2_b, aff2_b = cached_cost[r2]

                        # Fast path when both papers are in the SAME track and both ACs are already single-track
                        if t_p1 == t_p2 && et1_b == 0 && et2_b == 0 && sh1_b == 0 && sh2_b == 0
                            if has_hint
                                h_before = ((r1, p1) in hint_pairs ? 1 : 0) + ((r2, p2) in hint_pairs ? 1 : 0)
                                h_after  = ((r1, p2) in hint_pairs ? 1 : 0) + ((r2, p1) in hint_pairs ? 1 : 0)
                                h_after < h_before && continue
                            end
                            sc_r2_p2 = get(score_maps[r2], p2, cfg.fallback_score)
                            sc_r2_p1 = get(score_maps[r2], p1, cfg.fallback_score)
                            (sc_r1_p2 + sc_r2_p1 > sc_r1_p1 + sc_r2_p2 + 1e-9) || continue
                        elseif t_p1 != t_p2 && et1_b == 0 && et2_b == 0
                            # Swapping two papers of DIFFERENT tracks between two pure single-track ACs
                            # would turn both ACs into multi-track ACs (since loads >= 2); skip!
                            if loads[r1] >= 2 && loads[r2] >= 2
                                continue
                            end
                        end

                        new_p1 = [q == p1 ? p2 : q for q in ac_papers[r1]]
                        new_p2 = [q == p2 ? p1 : q for q in ac_papers[r2]]
                        et1_a, dis1_a, off1_a, sh1_a, aff1_a = ac_cost_tuple(r1, new_p1)
                        et2_a, dis2_a, off2_a, sh2_a, aff2_a = ac_cost_tuple(r2, new_p2)

                        d_et = (et1_a + et2_a) - (et1_b + et2_b)
                        d_dis = (dis1_a + dis2_a) - (dis1_b + dis2_b)
                        d_off = (off1_a + off2_a) - (off1_b + off2_b)
                        d_sh = (sh1_a + sh2_a) - (sh1_b + sh2_b)
                        d_aff = (aff1_a + aff2_a) - (aff1_b + aff2_b)
                        d_hint = (((r1, p2) in hint_pairs ? 1 : 0) + ((r2, p1) in hint_pairs ? 1 : 0)) -
                                 (((r1, p1) in hint_pairs ? 1 : 0) + ((r2, p2) in hint_pairs ? 1 : 0))

                        better = (d_et < 0) ||
                                 (d_et == 0 && d_dis < -1e-9) ||
                                 (d_et == 0 && abs(d_dis) <= 1e-9 && d_off < 0) ||
                                 (d_et == 0 && abs(d_dis) <= 1e-9 && d_off == 0 && d_sh < 0) ||
                                 (d_et == 0 && abs(d_dis) <= 1e-9 && d_off == 0 && d_sh == 0 && has_hint && d_hint > 0) ||
                                 (d_et == 0 && abs(d_dis) <= 1e-9 && d_off == 0 && d_sh == 0 && (!has_hint || d_hint >= 0) && d_aff > 1e-9)

                        if better
                            delete!(selected[r1], p1); push!(selected[r1], p2)
                            delete!(selected[r2], p2); push!(selected[r2], p1)
                            deleteat!(ac_papers[r1], searchsortedfirst(ac_papers[r1], p1))
                            insert!(ac_papers[r1], searchsortedfirst(ac_papers[r1], p2), p2)
                            deleteat!(ac_papers[r2], searchsortedfirst(ac_papers[r2], p2))
                            insert!(ac_papers[r2], searchsortedfirst(ac_papers[r2], p1), p1)
                            deleteat!(assigned[p1], searchsortedfirst(assigned[p1], r1))
                            insert!(assigned[p1], searchsortedfirst(assigned[p1], r2), r2)
                            deleteat!(assigned[p2], searchsortedfirst(assigned[p2], r2))
                            insert!(assigned[p2], searchsortedfirst(assigned[p2], r1), r1)
                            cached_cost[r1] = (et1_a, dis1_a, off1_a, sh1_a, aff1_a)
                            cached_cost[r2] = (et2_a, dis2_a, off2_a, sh2_a, aff2_a)
                            et1_b, dis1_b, off1_b, sh1_b, aff1_b = cached_cost[r1]
                            swaps_applied += 1
                            improved = true
                            break
                        end
                    end
                    p1 in selected[r1] || break
                end
            end
        end
    end
    polish_elapsed = time() - t_pol0

    # Build Solution struct
    xval = Dict{Tuple{Int,Int},Float64}()
    total_aff = 0.0
    for r in 1:R, p in ac_papers[r]
        xval[(r, p)] = 1.0
        total_aff += get(score_maps[r], p, cfg.fallback_score)
    end
    sval = [ Float64(max(0, cfg.n - length(assigned[p]))) for p in 1:P ]

    total_extra_tracks = 0
    total_off_primary = 0
    total_dissim = 0.0
    total_shared_authors = 0
    single_track_acs = 0
    active_acs = 0
    for r in 1:R
        isempty(ac_papers[r]) && continue
        active_acs += 1
        et, off_p, dis, _ = _ac_track_profile(I, ac_papers[r], p -> get(score_maps[r], p, cfg.fallback_score))
        et == 0 && (single_track_acs += 1)
        total_extra_tracks += et
        total_off_primary += off_p
        total_dissim += dis
        total_shared_authors += _ac_shared_author_pairs(ac_papers[r], share_author)
    end
    l2_load_var = sum((loads[r] - target)^2 for r in 1:R; init=0.0)
    hint_kept = has_hint ? count(pair -> haskey(xval, pair), hint_pairs) : 0
    pinned_kept = has_pinned ? count(pair -> haskey(xval, pair), pinned_pairs) : 0

    metrics = Dict{String,Float64}(
        "affinity" => total_aff,
        "ac_target_load" => target,
        "ac_load_squared_deviation" => l2_load_var,
        "ac_extra_tracks" => Float64(total_extra_tracks),
        "ac_off_primary_papers" => Float64(total_off_primary),
        "ac_track_dissimilarity" => total_dissim,
        "ac_shared_author_pairs" => Float64(total_shared_authors),
        "ac_single_track_count" => Float64(single_track_acs),
        "ac_active_count" => Float64(active_acs),
        "ac_transfers" => Float64(transfers_applied),
        "ac_swaps" => Float64(swaps_applied),
        "ac_hint_surviving_eligible" => Float64(hint_surviving_eligible),
        "ac_hint_kept" => Float64(hint_kept),
        "ac_pinned_total" => Float64(length(pinned_pairs)),
        "ac_pinned_kept" => Float64(pinned_kept),
        "repair_seconds" => repair_elapsed,
        "polish_seconds" => polish_elapsed,
    )
    sol = Solution(
        xval,
        Dict{Tuple{Int,Int},Float64}(),
        sval,
        total_aff,
        "HEURISTIC_FEASIBLE",
        0.0,
        time() - t_start,
        metrics,
        zeros(R),
    )
    return sol
end

"""Verify an Area Chair assignment solution against coverage, eligibility/conflicts,
hard-pinned assignments, and AC load bands."""
function verify_ac_solution(I::Instance, cfg::Config, sol::Solution; pinned_path::String="none")
    errs = String[]
    P = npapers(I); R = nreviewers(I)
    length(sol.s) == P || return ["invalid shortfall dimension"]

    pinned_pairs, _ = _load_ac_pinned_pairs(I, pinned_path)
    incoming = zeros(Int, P)
    loads = zeros(Int, R)
    for ((r, p), v) in sol.x
        (1 <= r <= R && 1 <= p <= P) || return ["invalid assignment index ($r,$p)"]
        (isfinite(v) && abs(v - 1.0) <= 1e-6) || push!(errs, "nonbinary assignment ($r,$p)")
        incoming[p] += 1
        loads[r] += 1
        (r, p) in I.conflicted && push!(errs, "conflicted AC assignment ($r,$p)")
        r in I.paper_authors[p] && push!(errs, "AC self-review ($r,$p)")
        if !I.no_score[r] && !((r, p) in pinned_pairs)
            found = findfirst(e -> e[1] == p, I.aff_edges_rev[r])
            (found === nothing || I.aff_edges_rev[r][found][2] < cfg.tau) &&
                push!(errs, "AC assignment without eligible affinity ($r,$p)")
        end
    end
    for (r, p) in pinned_pairs
        get(sol.x, (r, p), 0.0) > 0.5 ||
            push!(errs, "pinned AC assignment dropped ($(I.reviewer_ids[r]),$(I.paper_ids[p]))")
    end
    for p in 1:P
        incoming[p] + sol.s[p] ≈ cfg.n || push!(errs, "AC coverage mismatch paper $p")
        incoming[p] <= cfg.n || push!(errs, "AC over-coverage paper $p")
    end
    for r in 1:R
        (I.lower[r] <= loads[r] <= I.upper[r]) ||
            push!(errs, "AC load band violation $(I.reviewer_ids[r]): $(loads[r]) ∉ [$(I.lower[r]),$(I.upper[r])]")
    end
    return errs
end

"""Write Area Chair assignment CSVs, summary.txt, and report.pdf to `outdir`."""
function write_ac_reports(I::Instance, cfg::Config, sol::Solution, outdir::String; hint_path::String="none")
    mkpath(outdir)
    P = npapers(I); R = nreviewers(I); T = ntracks(I)
    target = R > 0 ? (cfg.n * P) / R : 0.0

    score_maps = [Dict{Int,Float64}(e[1] => e[2] for e in I.aff_edges_rev[r]) for r in 1:R]
    ac_papers = [Int[] for _ in 1:R]
    paper_acs = [Int[] for _ in 1:P]
    for (r, p) in sort(collect(keys(sol.x)))
        sol.x[(r, p)] > 0.5 || continue
        push!(ac_papers[r], p)
        push!(paper_acs[p], r)
    end
    loads = length.(ac_papers)

    # Precompute shared-author adjacency
    author_to_papers = Dict{String,Vector{Int}}()
    for p in 1:P, aid in I.paper_all_authors[p]
        push!(get!(author_to_papers, aid, Int[]), p)
    end
    share_author = [Set{Int}() for _ in 1:P]
    for (_, plist) in author_to_papers
        length(plist) <= 1 && continue
        for i in 1:length(plist), j in (i + 1):length(plist)
            p1, p2 = plist[i], plist[j]
            push!(share_author[p1], p2)
            push!(share_author[p2], p1)
        end
    end

    # Infer primary track per AC
    primary_tr = zeros(Int, R)
    extra_tr = zeros(Int, R)
    off_cnt = zeros(Int, R)
    dissim_r = zeros(Float64, R)
    shared_auth_r = zeros(Int, R)
    for r in 1:R
        et, off_p, dis, t_star = _ac_track_profile(I, ac_papers[r], p -> get(score_maps[r], p, cfg.fallback_score))
        primary_tr[r] = t_star
        extra_tr[r] = et
        off_cnt[r] = off_p
        dissim_r[r] = dis
        shared_auth_r[r] = _ac_shared_author_pairs(ac_papers[r], share_author)
    end

    # 1. assignments.csv
    open(joinpath(outdir, "assignments.csv"), "w") do f
        println(f, "ac_id,paper_id,score,paper_track,ac_primary_track,track_similarity")
        for r in 1:R, p in ac_papers[r]
            sc = I.no_score[r] ? cfg.fallback_score : get(score_maps[r], p, cfg.fallback_score)
            t_p = I.paper_track[p]
            t_a = primary_tr[r]
            tp_str = t_p > 0 ? I.track_ids[t_p] : ""
            ta_str = t_a > 0 ? I.track_ids[t_a] : ""
            sim = (t_p > 0 && t_a > 0 && size(I.track_similarity, 1) >= max(t_p, t_a)) ?
                  I.track_similarity[t_a, t_p] : 1.0
            println(f, "$(I.reviewer_ids[r]),$(I.paper_ids[p]),$sc,$tp_str,$ta_str,$sim")
        end
    end

    # 2. ac_loads.csv
    open(joinpath(outdir, "ac_loads.csv"), "w") do f
        println(f, "ac_id,lower,upper,cap,load,target_load,load_deviation,primary_track,num_assigned_tracks,assigned_tracks,primary_track_papers,secondary_track_papers,min_track_similarity,mean_track_similarity,shared_author_pairs")
        for r in 1:R
            t_a = primary_tr[r]
            ta_str = t_a > 0 ? I.track_ids[t_a] : ""
            tr_set = sort(unique([I.paper_track[p] for p in ac_papers[r] if I.paper_track[p] > 0]))
            tr_names = join([I.track_ids[t] for t in tr_set], ";")
            n_tr = length(tr_set)
            prim_p = length(ac_papers[r]) - off_cnt[r]
            sec_p = off_cnt[r]
            sims = Float64[]
            for p in ac_papers[r]
                t_p = I.paper_track[p]
                if t_a > 0 && t_p > 0 && size(I.track_similarity, 1) >= max(t_a, t_p)
                    push!(sims, I.track_similarity[t_a, t_p])
                else
                    push!(sims, 1.0)
                end
            end
            min_sim = isempty(sims) ? 1.0 : minimum(sims)
            mean_sim = isempty(sims) ? 1.0 : sum(sims) / length(sims)
            dev = loads[r] - target
            println(f, "$(I.reviewer_ids[r]),$(I.lower[r]),$(I.upper[r]),$(I.cap[r]),$(loads[r]),$(round(target; digits=4)),$(round(dev; digits=4)),$ta_str,$n_tr,$tr_names,$prim_p,$sec_p,$(round(min_sim; digits=4)),$(round(mean_sim; digits=4)),$(shared_auth_r[r])")
        end
    end

    # 3. paper_quality.csv
    open(joinpath(outdir, "paper_quality.csv"), "w") do f
        println(f, "paper_id,track_id,coverage,shortfall,assigned_acs,min_score,max_score,mean_score,num_fallback_acs")
        for p in 1:P
            acs = paper_acs[p]
            cov = length(acs)
            tp_str = I.paper_track[p] > 0 ? I.track_ids[I.paper_track[p]] : ""
            acs_str = join([I.reviewer_ids[r] for r in acs], ";")
            scores = Float64[]
            n_fb = 0
            for r in acs
                if I.no_score[r]
                    n_fb += 1
                elseif haskey(score_maps[r], p)
                    push!(scores, score_maps[r][p])
                end
            end
            min_s = isempty(scores) ? NaN : minimum(scores)
            max_s = isempty(scores) ? NaN : maximum(scores)
            mean_s = isempty(scores) ? NaN : sum(scores) / length(scores)
            println(f, "$(I.paper_ids[p]),$tp_str,$cov,$(sol.s[p]),$acs_str,$min_s,$max_s,$mean_s,$n_fb")
        end
    end

    # 4. track_summary.csv
    if T > 0
        open(joinpath(outdir, "track_summary.csv"), "w") do f
            println(f, "track_id,num_papers,required_assignments,assigned_acs,shortfall,distinct_primary_acs,distinct_assigned_acs,primary_track_assignments,secondary_track_assignments")
            for t in 1:T
                t_papers = [p for p in 1:P if I.paper_track[p] == t]
                req = cfg.n * length(t_papers)
                ass = sum(length(paper_acs[p]) for p in t_papers; init=0)
                sh = sum(sol.s[p] for p in t_papers; init=0.0)
                prim_acs = count(==(t), primary_tr)
                dist_acs = Set{Int}()
                prim_ass = 0
                sec_ass = 0
                for p in t_papers, r in paper_acs[p]
                    push!(dist_acs, r)
                    if primary_tr[r] == t
                        prim_ass += 1
                    else
                        sec_ass += 1
                    end
                end
                println(f, "$(I.track_ids[t]),$(length(t_papers)),$req,$ass,$sh,$prim_acs,$(length(dist_acs)),$prim_ass,$sec_ass")
            end
        end
    end

    # 5. summary.txt
    active_acs = count(>(0), loads)
    single_tr_acs = count(r -> loads[r] > 0 && extra_tr[r] == 0, 1:R)
    tot_ass = length(sol.x)
    prim_ass_total = tot_ass - sum(off_cnt)
    open(joinpath(outdir, "summary.txt"), "w") do f
        println(f, "role: Area Chair (AC) assignment")
        println(f, "status: $(sol.status)")
        println(f, "papers: $P, area chairs: $R, required per paper: $(cfg.n)")
        println(f, "total assignments: $tot_ass / $(cfg.n * P)")
        println(f, "total shortfall: $(sum(sol.s))")
        println(f, "target AC load (n*P/A): $(round(target; digits=2)), load range: [$(minimum(loads)), $(maximum(loads))]")
        println(f, "active area chairs (>=1 paper): $active_acs / $R ($(round(100.0 * active_acs / max(1, R); digits=1))%), unassigned (0 papers): $(R - active_acs)")
        if T > 0 && active_acs > 0
            println(f, "topical tracks: $T")
            println(f, "active area chairs assigned to 1 track: $single_tr_acs / $active_acs ($(round(100.0 * single_tr_acs / active_acs; digits=1))%), multi-track ACs: $(active_acs - single_tr_acs)")
            println(f, "primary-track paper assignments: $prim_ass_total / $tot_ass ($(round(100.0 * prim_ass_total / max(1, tot_ass); digits=1))%), secondary-track overflow: $(sum(off_cnt))")
            println(f, "total track-track dissimilarity penalty: $(round(sum(dissim_r); digits=4))")
        end
        println(f, "same-author paper pairs assigned to same AC: $(sum(shared_auth_r))")
        for (k, v) in sort(collect(sol.metrics); by=first)
            println(f, "metric.$k: $v")
        end
    end

    # 6. Optional changes.csv when warm-started from a previous AC assignment
    if !isempty(hint_path) && lowercase(hint_path) != "none" && isfile(hint_path)
        prev_pairs = Tuple{String,String}[]
        prev_set = Set{Tuple{String,String}}()
        for (i, line) in enumerate(eachline(hint_path))
            line = strip(line)
            (isempty(line) || startswith(line, "#")) && continue
            parts = String.(strip.(split(line, ',')))
            i == 1 && parts[1] in ("ac_id", "reviewer_id") && continue
            length(parts) >= 2 || continue
            pair = (parts[1], parts[2])
            pair in prev_set && continue
            push!(prev_set, pair)
            push!(prev_pairs, pair)
        end
        new_set = Set{Tuple{String,String}}()
        for (r, p) in sort(collect(keys(sol.x)))
            sol.x[(r, p)] > 0.5 || continue
            push!(new_set, (I.reviewer_ids[r], I.paper_ids[p]))
        end
        open(joinpath(outdir, "changes.csv"), "w") do f
            println(f, "action,ac_id,paper_id,reason")
            for (aid, pid) in prev_pairs
                (aid, pid) in new_set && continue
                ri = get(I.reviewer_index, aid, 0)
                pi = get(I.paper_index, pid, 0)
                if pi == 0
                    println(f, "dropped_unavoidable,$aid,$pid,paper_withdrawn")
                elseif ri == 0
                    println(f, "dropped_unavoidable,$aid,$pid,ac_removed")
                elseif (ri, pi) in I.conflicted || ri in I.paper_authors[pi]
                    println(f, "dropped_unavoidable,$aid,$pid,conflict_or_authorship")
                else
                    println(f, "reassigned_for_load_spread,$aid,$pid,load_balancing")
                end
            end
            for (r, p) in sort(collect(keys(sol.x)))
                sol.x[(r, p)] > 0.5 || continue
                aid, pid = I.reviewer_ids[r], I.paper_ids[p]
                (aid, pid) in prev_set && continue
                println(f, "added,$aid,$pid,new_assignment")
            end
        end
    end

    write_ac_pdf_report(I, cfg, sol, joinpath(outdir, "report.pdf"))
    return outdir
end

function write_ac_pdf_report(I::Instance, cfg::Config, sol::Solution, path::String)
    P = npapers(I); R = nreviewers(I); T = ntracks(I)
    target = R > 0 ? (cfg.n * P) / R : 0.0
    errs = verify_ac_solution(I, cfg, sol)
    verified = isempty(errs)

    score_maps = [Dict{Int,Float64}(e[1] => e[2] for e in I.aff_edges_rev[r]) for r in 1:R]
    ac_papers = [Int[] for _ in 1:R]
    for (r, p) in keys(sol.x)
        sol.x[(r, p)] > 0.5 && push!(ac_papers[r], p)
    end
    loads = length.(ac_papers)
    active_acs = count(>(0), loads)

    fig = Figure(size=(1350, T > 0 ? 1850 : 1550), fontsize=14, figure_padding=28)
    Label(fig[1, 1:2], "Area Chair (AC) Assignment Report: $(sol.status) — verified assignment report";
          fontsize=22, font=:bold, tellwidth=false)
    if !verified
        Label(fig[2, 1:2], "Unverified AC assignment:\n" * join(errs, "\n");
              tellwidth=false, color=:firebrick)
        resize_to_layout!(fig)
        save(path, fig)
        return path
    end

    cov = zeros(Int, P)
    for (_, p) in keys(sol.x); cov[p] += 1; end
    known_scores = Float64[]
    for (r, p) in keys(sol.x)
        !I.no_score[r] && haskey(score_maps[r], p) && push!(known_scores, score_maps[r][p])
    end
    mean_aff = isempty(known_scores) ? 0.0 : round(sum(known_scores) / length(known_scores); digits=4)
    min_aff = isempty(known_scores) ? 0.0 : round(minimum(known_scores); digits=4)

    tr_counts_per_ac = Int[]
    primary_tr = zeros(Int, R)
    sims_all = Float64[]
    shared_pairs_per_ac = Int[]

    # Build share_author sets to report per-AC shared-author pairs
    author_to_papers = Dict{String,Vector{Int}}()
    for p in 1:P, aid in I.paper_all_authors[p]
        push!(get!(author_to_papers, aid, Int[]), p)
    end
    share_author = [Set{Int}() for _ in 1:P]
    for (_, plist) in author_to_papers
        length(plist) <= 1 && continue
        for i in 1:length(plist), j in (i + 1):length(plist)
            p1, p2 = plist[i], plist[j]
            push!(share_author[p1], p2)
            push!(share_author[p2], p1)
        end
    end

    for r in 1:R
        push!(shared_pairs_per_ac, _ac_shared_author_pairs(ac_papers[r], share_author))
        isempty(ac_papers[r]) && continue
        et, _, _, t_star = _ac_track_profile(I, ac_papers[r], p -> get(score_maps[r], p, cfg.fallback_score))
        primary_tr[r] = t_star
        push!(tr_counts_per_ac, et + 1)
        for p in ac_papers[r]
            t_p = I.paper_track[p]
            if t_star > 0 && t_p > 0 && size(I.track_similarity, 1) >= max(t_star, t_p)
                push!(sims_all, I.track_similarity[t_star, t_p])
            else
                push!(sims_all, 1.0)
            end
        end
    end
    single_pct = isempty(tr_counts_per_ac) ? 100.0 :
        round(100.0 * count(==(1), tr_counts_per_ac) / length(tr_counts_per_ac); digits=1)

    settings_str = @sprintf(
        "Config: n_ac=%d   delta=%.1f   global_cap=%d   |   Pool utilization: Active ACs = %d / %d (%.1f%%), Unassigned = %d   |   Load range: [%d, %d] (Target L* = %.2f)",
        cfg.n, cfg.delta, cfg.global_cap, active_acs, R, 100.0 * active_acs / max(1, R), R - active_acs,
        isempty(loads) ? 0 : minimum(loads), isempty(loads) ? 0 : maximum(loads), target
    )
    Label(fig[2, 1:2], settings_str; tellwidth=false, fontsize=13)

    quality_str = @sprintf(
        "Coverage: Assigned = %d / %d (Shortfall = %.0f)   |   Single-track ACs = %d / %d (%.1f%%)   |   Same-author pairs = %d   |   Mean affinity = %.4f (Min = %.4f)",
        length(sol.x), cfg.n * P, sum(sol.s), count(==(1), tr_counts_per_ac), length(tr_counts_per_ac),
        single_pct, sum(shared_pairs_per_ac), mean_aff, min_aff
    )
    Label(fig[3, 1:2], quality_str; tellwidth=false, fontsize=13)

    # Row 4: Paper AC coverage & AC load distribution
    report_discrete_bars(fig[4, 1], cov, "Paper AC Coverage (target n = $(cfg.n))", "Assigned ACs per paper";
                         min_x=0, max_x=max(cfg.n, isempty(cov) ? 1 : maximum(cov)), color=(:steelblue, 0.88))
    lo_band = isempty(I.lower) ? 0 : minimum(I.lower)
    hi_band = isempty(I.upper) ? 1 : maximum(I.upper)
    report_discrete_bars(fig[4, 2], loads, "Area Chair Load Distribution (target L* = $(round(target; digits=2)))",
                         "Assigned papers per AC (band [$lo_band, $hi_band])";
                         min_x=lo_band, max_x=hi_band, color=(:teal, 0.88))

    # Row 5: Known AC-paper affinity & Distinct tracks per AC
    report_histogram(fig[5, 1], known_scores, "Assigned AC-Paper Affinity (mean = $mean_aff)", "Affinity score";
                     bins=28, color=(:steelblue, 0.85))
    report_discrete_bars(fig[5, 2], tr_counts_per_ac, "Assigned Tracks per Area Chair ($single_pct% single-track)",
                         "Distinct tracks per active AC";
                         min_x=1, max_x=max(2, isempty(tr_counts_per_ac) ? 1 : maximum(tr_counts_per_ac)),
                         color=(:darkslateblue, 0.88))

    # Row 6: Per-track AC & paper breakdown (when tracks present) & Track-similarity / Shared-author distribution
    if T > 0
        ax_tr = Axis(fig[6, 1]; title="Dedicated Area Chairs per Topical Track ($T tracks)",
                     xlabel="Track", ylabel="Assigned Area Chairs")
        _style_axis!(ax_tr)
        t_order = sortperm([count(==(t), I.paper_track) for t in 1:T]; rev=true)
        t_counts = [count(==(t), primary_tr) for t in t_order]
        p_counts = [count(==(t), I.paper_track) for t in t_order]
        t_names  = [I.track_ids[t] for t in t_order]
        xs = collect(1:T)
        ymax_tr = max(maximum(t_counts; init=1), 1)
        barplot!(ax_tr, xs, t_counts; color=(:steelblue, 0.88), strokecolor=:white, strokewidth=1.0, width=0.72)
        ax_tr.xticks = (xs, t_names)
        ax_tr.xticklabelrotation = pi / 6
        limits!(ax_tr, 0.35, T + 0.65, 0, ymax_tr * 1.22)
        for (i, (ac_c, p_c)) in enumerate(zip(t_counts, p_counts))
            text!(ax_tr, float(i), float(ac_c + ymax_tr * 0.02);
                  text="$(ac_c)\n($(p_c)p)", align=(:center, :bottom), fontsize=10, color=:gray20)
        end

        if !isempty(sims_all) && minimum(sims_all) < 0.9999
            report_histogram(fig[6, 2], sims_all, "Track-Track Similarity to AC Primary Track",
                             "Similarity S(primary_track, paper_track)";
                             bins=collect(0.30:0.05:1.05), xlim=(0.30, 1.05), color=(:slateblue3, 0.85))
        else
            # All assignments are 100% pure single-track (S = 1.0 everywhere): plot mean affinity per AC
            ac_mean_affs = Float64[]
            for r in 1:R
                isempty(ac_papers[r]) && continue
                vals = [score_maps[r][p] for p in ac_papers[r] if haskey(score_maps[r], p)]
                !isempty(vals) && push!(ac_mean_affs, sum(vals) / length(vals))
            end
            report_histogram(fig[6, 2], ac_mean_affs,
                             "Mean Assigned Affinity per Area Chair (100% single-track, S = 1.0)",
                             "Mean paper affinity across AC's assigned batch";
                             bins=24, color=(:slateblue3, 0.85))
        end
    else
        report_discrete_bars(fig[6, 1], shared_pairs_per_ac,
                             "Same-Author Paper Pairs per Area Chair", "Shared-author paper pairs";
                             min_x=0, max_x=max(1, isempty(shared_pairs_per_ac) ? 1 : maximum(shared_pairs_per_ac)))
        devs = Float64.(loads) .- target
        report_histogram(fig[6, 2], devs, "AC Load Minus Target Load (L_a - L*)",
                         "Load deviation from target"; bins=15, vline_at=0.0)
    end

    if !isempty(sol.metrics)
        items = ["$k: $(round(v; digits=4))" for (k, v) in sort(collect(sol.metrics); by=first)]
        mid = cld(length(items), 2)
        col1 = join(items[1:mid], "\n")
        col2 = join(items[(mid + 1):end], "\n")
        Label(fig[7, 1], col1; tellwidth=false, fontsize=11, halign=:left, color=:gray25)
        Label(fig[7, 2], col2; tellwidth=false, fontsize=11, halign=:left, color=:gray25)
    end

    colsize!(fig.layout, 1, Relative(0.5))
    colsize!(fig.layout, 2, Relative(0.5))
    colgap!(fig.layout, 28)
    rowgap!(fig.layout, 18)
    resize_to_layout!(fig)
    save(path, fig)
    return path
end

"""Run the end-to-end Area Chair assignment pipeline from `datadir` to `outdir`."""
function run_ac_pipeline(datadir::String, outdir::String;
                         cfg::Union{Config,Nothing}=nothing,
                         config_path::String="",
                         repair_seconds::Float64=60.0,
                         polish_seconds::Float64=30.0,
                         hint_path::String="none",
                         pinned_path::String="auto")
    if cfg === nothing
        cfg = !isempty(config_path) ? Config(config_path) :
              (isfile(joinpath(datadir, "config.toml")) ? Config(joinpath(datadir, "config.toml")) : Config(n=1, delta=1.0, global_cap=25))
    end
    eff_pinned = if lowercase(pinned_path) == "auto"
        cand = joinpath(datadir, "pinned_assignments.csv")
        isfile(cand) ? cand : "none"
    else
        pinned_path
    end
    sp = StageProgress("EquiLedger AC Pipeline", [
        "Load AC instance",
        "Solve & polish ACs",
        "Verify invariants",
        "Write CSV & PDF",
    ])
    stage_start!(sp, 1, basename(abspath(datadir)))
    I = load_ac_instance(datadir, cfg)
    stage_done!(sp, 1, "$(npapers(I)) papers, $(nreviewers(I)) ACs")

    stage_start!(sp, 2, "polish=$(round(polish_seconds; digits=1))s")
    sol = solve_ac_instance!(I, cfg; repair_seconds=repair_seconds, polish_seconds=polish_seconds,
                             hint_path=hint_path, pinned_path=eff_pinned)
    stage_done!(sp, 2, "assigned=$(length(sol.x)) shortfall=$(round(Int, sum(sol.s)))")

    stage_start!(sp, 3)
    errs = verify_ac_solution(I, cfg, sol; pinned_path=eff_pinned)
    if isempty(errs)
        stage_done!(sp, 3, "0 errors")
    else
        stage_fail!(sp, 3, "$(length(errs)) error(s)")
        println(stderr, "AC VERIFICATION ERRORS:\n", join(errs, "\n"))
    end

    stage_start!(sp, 4, basename(abspath(outdir)))
    write_ac_reports(I, cfg, sol, outdir; hint_path=hint_path)
    stage_done!(sp, 4, "report.pdf + CSVs")
    stage_finish!(sp)
    println("AC status=$(sol.status) assignments=$(length(sol.x)) shortfall=$(sum(sol.s)) errors=$(length(errs))")
    return (I, sol, errs)
end
