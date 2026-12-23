# Multi-objective 2-swap local-search polisher for feasible/repaired assignments.
# Preserves every reviewer's load L[r] and every paper's coverage count, so all
# load bands and service-credit witnesses `z` remain valid by invariant.

function _score_lookup(I::Instance, cfg::Config)
    R = nreviewers(I)
    lookup = [Dict{Int,Float64}() for _ in 1:R]
    for r in 1:R
        if !I.no_score[r]
            for (p, s) in I.aff_edges_rev[r]
                lookup[r][p] = s
            end
        end
    end
    return lookup
end

@inline function _edge_score(I::Instance, cfg::Config, lookup::Vector{Dict{Int,Float64}}, r::Int, p::Int)
    (r, p) in I.conflicted && return -Inf
    r in I.paper_authors[p] && return -Inf
    if I.no_score[r]
        return cfg.fallback_score
    end
    s = get(lookup[r], p, -Inf)
    return s >= cfg.tau ? s : -Inf
end

function polish_assignments(
    I::Instance,
    cfg::Config,
    source::Solution;
    lead_threshold::Float64=cfg.polish_lead_threshold,
    seconds::Real=30.0,
    lead_reviewer::Bool=cfg.polish_lead_reviewer,
    avoid_same_paper_coauthors::Bool=cfg.polish_avoid_same_paper_coauthors,
    avoid_co_review_cliques::Bool=cfg.polish_avoid_co_review_cliques,
    avoid_off_track_authors::Bool=cfg.polish_avoid_off_track_authors,
    minimize_track_spread::Bool=cfg.polish_minimize_track_spread,
    equity_and_affinity::Bool=cfg.polish_equity_and_affinity,
)
    seconds >= 0 && isfinite(seconds) || error("polish_assignments requires finite seconds >= 0")
    errs = verify_solution(I, cfg, source; require_certification=false)
    isempty(errs) || error("cannot polish an invalid assignment: $(first(errs))")

    t0 = time()
    deadline = t0 + Float64(seconds)
    P, R = npapers(I), nreviewers(I)
    t_setup0 = time()
    lookup = _score_lookup(I, cfg)

    assigned = [Int[] for _ in 1:P]
    selected = [Set{Int}() for _ in 1:R]
    total_aff = 0.0
    for ((r, p), v) in source.x
        v == 1 || continue
        push!(assigned[p], r)
        push!(selected[r], p)
        total_aff += _edge_score(I, cfg, lookup, r, p)
    end
    for p in 1:P
        sort!(assigned[p])
    end
    initial_aff = total_aff
    aff_floor = (1.0 - cfg.quality_loss) * initial_aff - 1e-9

    # Build co-author neighbor sets: two reviewers are conference co-authors if they
    # co-authored at least one submission in the current conference.
    # Also build per-reviewer authored track sets and assigned track counts when tracks exist.
    coauthor_neighbors = [Set{Int}() for _ in 1:R]
    authored_tracks = [Set{Int}() for _ in 1:R]
    tracks_present = has_tracks(I)
    T = ntracks(I)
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

    rev_track_counts = [zeros(Int, T) for _ in 1:R]
    total_off_track = 0
    if tracks_present
        for p in 1:P
            t_p = I.paper_track[p]
            t_p > 0 || continue
            for r in assigned[p]
                rev_track_counts[r][t_p] += 1
                if !isempty(authored_tracks[r]) && !(t_p in authored_tracks[r])
                    total_off_track += 1
                end
            end
        end
    end
    reviewer_extra_tracks(r::Int) = max(0, count(>(0), rev_track_counts[r]) - 1)
    total_track_spread = tracks_present ? sum(reviewer_extra_tracks(r) for r in 1:R; init=0) : 0
    initial_off_track = total_off_track
    initial_track_spread = total_track_spread

    # Track co-reviewer pair counts: pair (min(r1,r2), max(r1,r2)) -> count of shared papers
    # and count pairs of conference co-authors assigned to the same paper.
    pair_counts = Dict{Tuple{Int,Int},Int}()
    total_coauthor_pairs = 0
    for p in 1:P
        revs = assigned[p]
        len = length(revs)
        for i in 1:len-1, j in i+1:len
            ra, rb = revs[i], revs[j]
            key = (ra, rb)
            pair_counts[key] = get(pair_counts, key, 0) + 1
            rb in coauthor_neighbors[ra] && (total_coauthor_pairs += 1)
        end
    end
    overlap_excess(cnt::Int) = max(0, cnt - 1)
    total_overlaps = sum(overlap_excess(v) for v in values(pair_counts); init=0)
    initial_overlaps = total_overlaps
    initial_coauthor_pairs = total_coauthor_pairs

    # Adaptive per-paper lead threshold: on datasets whose maximum available score for a paper
    # is below lead_threshold (e.g. Short papers where scores have median ~0.21 and max ~0.57),
    # a fixed 0.75 threshold causes every paper to remain below threshold and equates
    # `def_after - def_before` to `-delta_best`, blocking co-author/overlap/track swaps whenever
    # a paper's top score changes slightly while still staying well above its realistic ceiling.
    # Capping each paper's target at `min(lead_threshold, 0.90 * max_possible_score(p))` ensures
    # lead-reviewer deficit only fires when a paper truly lacks a strong available lead reviewer.
    paper_lead_target = fill(Float64(lead_threshold), P)
    for r in 1:R
        for (p, sc) in I.aff_edges_rev[r]
            isfinite(sc) || continue
            # accumulate max available score in negative slot first or compute max_avail
        end
    end
    max_avail = zeros(Float64, P)
    for r in 1:R
        for (p, sc) in I.aff_edges_rev[r]
            if isfinite(sc) && sc > max_avail[p]
                max_avail[p] = sc
            end
        end
    end
    for p in 1:P
        if max_avail[p] > 0.0
            paper_lead_target[p] = min(Float64(lead_threshold), 0.85 * max_avail[p])
        end
    end

    paper_lead_deficit(p::Int) = begin
        revs = assigned[p]
        isempty(revs) && return 0.0
        best = maximum(_edge_score(I, cfg, lookup, r, p) for r in revs)
        max(0.0, paper_lead_target[p] - best)
    end
    paper_min_score(p::Int) = begin
        revs = assigned[p]
        isempty(revs) && return 0.0
        minimum(_edge_score(I, cfg, lookup, r, p) for r in revs)
    end
    total_lead_def = sum(paper_lead_deficit(p) for p in 1:P; init=0.0)
    initial_lead_def = total_lead_def

    # Pre-sort each reviewer's candidate papers by descending score so the inner loop
    # only visits eligible candidate papers p2 of r1 (O(P * n * K) instead of O(P^2 * n^2)).
    cand_lists = Vector{Vector{Tuple{Int,Float64}}}(undef, R)
    for r in 1:R
        es = candidate_edges(I, cfg, r)
        sort!(es; by=last, rev=true)
        cand_lists[r] = es
    end
    t_setup_sec = time() - t_setup0

    t_scan_sec = 0.0
    t_apply_sec = 0.0
    pairs_checked = 0
    swaps = 0
    improved = true
    progress_stage(cfg, "polish assignments",
        "start initial_aff=$(round(initial_aff,digits=2)) lead_deficit=$(round(initial_lead_def,digits=2)) " *
        "coauthor_pairs=$initial_coauthor_pairs overlaps=$initial_overlaps t_setup=$(round(t_setup_sec,digits=2))s")
    while improved && time() < deadline
        improved = false
        for p1 in 1:P
            time() >= deadline && break
            revs1 = assigned[p1]
            isempty(revs1) && continue
            for r1 in copy(revs1)
                time() >= deadline && break
                (p1 in selected[r1]) || continue
                s_r1_p1 = _edge_score(I, cfg, lookup, r1, p1)
                found_pair = false
                for (p2, s_r1_p2) in cand_lists[r1]
                    p2 == p1 && continue
                    p2 in selected[r1] && continue
                    t_sc0 = time()
                    revs2 = assigned[p2]
                    if isempty(revs2)
                        t_scan_sec += time() - t_sc0
                        continue
                    end
                    def_before = paper_lead_deficit(p1) + paper_lead_deficit(p2)
                    min_before = min(paper_min_score(p1), paper_min_score(p2))
                    for r2 in revs2
                        r1 == r2 && continue
                        p1 in selected[r2] && continue
                        pairs_checked += 1
                        s_r2_p1 = _edge_score(I, cfg, lookup, r2, p1)
                        isfinite(s_r2_p1) || continue
                        s_r2_p2 = _edge_score(I, cfg, lookup, r2, p2)

                        delta_aff = (s_r1_p2 + s_r2_p1) - (s_r1_p1 + s_r2_p2)
                        new_aff = total_aff + delta_aff
                        new_aff >= aff_floor || continue

                        # Compute lead deficit and worst-off min score after swap
                        best1_after = s_r2_p1
                        min1_after = s_r2_p1
                        for r in revs1
                            r == r1 && continue
                            sc = _edge_score(I, cfg, lookup, r, p1)
                            best1_after = max(best1_after, sc)
                            min1_after = min(min1_after, sc)
                        end
                        best2_after = s_r1_p2
                        min2_after = s_r1_p2
                        for r in revs2
                            r == r2 && continue
                            sc = _edge_score(I, cfg, lookup, r, p2)
                            best2_after = max(best2_after, sc)
                            min2_after = min(min2_after, sc)
                        end
                        def_after = max(0.0, paper_lead_target[p1] - best1_after) + max(0.0, paper_lead_target[p2] - best2_after)
                        min_after = min(min1_after, min2_after)

                        # Compute change in co-reviewer overlap excess and same-paper co-author pairs
                        delta_overlap = 0
                        delta_coauthor = 0
                        co_r1 = coauthor_neighbors[r1]
                        co_r2 = coauthor_neighbors[r2]
                        for r in revs1
                            r == r1 && continue
                            r in co_r1 && (delta_coauthor -= 1)
                            r in co_r2 && (delta_coauthor += 1)
                            k_old = r < r1 ? (r, r1) : (r1, r)
                            c_old = get(pair_counts, k_old, 0)
                            delta_overlap += overlap_excess(c_old - 1) - overlap_excess(c_old)
                            k_new = r < r2 ? (r, r2) : (r2, r)
                            c_new = get(pair_counts, k_new, 0)
                            delta_overlap += overlap_excess(c_new + 1) - overlap_excess(c_new)
                        end
                        for r in revs2
                            r == r2 && continue
                            r in co_r2 && (delta_coauthor -= 1)
                            r in co_r1 && (delta_coauthor += 1)
                            k_old = r < r2 ? (r, r2) : (r2, r)
                            c_old = get(pair_counts, k_old, 0)
                            delta_overlap += overlap_excess(c_old - 1) - overlap_excess(c_old)
                            k_new = r < r1 ? (r, r1) : (r1, r)
                            c_new = get(pair_counts, k_new, 0)
                            delta_overlap += overlap_excess(c_new + 1) - overlap_excess(c_new)
                        end

                        better_lead = lead_reviewer && (def_after < def_before - 1e-9)
                        same_lead = !lead_reviewer || (abs(def_after - def_before) <= 1e-9)
                        better_coauthor = same_lead && avoid_same_paper_coauthors && (delta_coauthor < 0)
                        same_coauthor = same_lead && (!avoid_same_paper_coauthors || delta_coauthor == 0)
                        better_overlap = same_coauthor && avoid_co_review_cliques && (delta_overlap < 0)
                        same_overlap = same_coauthor && (!avoid_co_review_cliques || delta_overlap == 0)

                        delta_off_track = 0
                        delta_spread = 0
                        if tracks_present
                            t1 = I.paper_track[p1]
                            t2 = I.paper_track[p2]
                            if t1 != t2
                                if !isempty(authored_tracks[r1])
                                    old_off1 = (t1 > 0 && !(t1 in authored_tracks[r1])) ? 1 : 0
                                    new_off1 = (t2 > 0 && !(t2 in authored_tracks[r1])) ? 1 : 0
                                    delta_off_track += (new_off1 - old_off1)
                                end
                                if !isempty(authored_tracks[r2])
                                    old_off2 = (t2 > 0 && !(t2 in authored_tracks[r2])) ? 1 : 0
                                    new_off2 = (t1 > 0 && !(t1 in authored_tracks[r2])) ? 1 : 0
                                    delta_off_track += (new_off2 - old_off2)
                                end
                                # Change in distinct tracks for r1 (drops t1, gains t2) and r2 (drops t2, gains t1)
                                distinct_delta1 = (t1 > 0 && rev_track_counts[r1][t1] == 1 ? -1 : 0) +
                                                  (t2 > 0 && rev_track_counts[r1][t2] == 0 ? 1 : 0)
                                distinct_delta2 = (t2 > 0 && rev_track_counts[r2][t2] == 1 ? -1 : 0) +
                                                  (t1 > 0 && rev_track_counts[r2][t1] == 0 ? 1 : 0)
                                delta_spread = distinct_delta1 + distinct_delta2
                            end
                        end

                        better_off_track = same_overlap && tracks_present && avoid_off_track_authors && (delta_off_track < 0)
                        same_off_track = same_overlap && (!tracks_present || !avoid_off_track_authors || delta_off_track == 0)
                        better_spread = same_off_track && tracks_present && minimize_track_spread && (delta_spread < 0)
                        same_spread = same_off_track && (!tracks_present || !minimize_track_spread || delta_spread == 0)

                        better_aff = same_spread && equity_and_affinity && (
                            (min_after > min_before + 1e-9 && delta_aff >= -1e-9) ||
                            (min_after >= min_before - 1e-9 && delta_aff > 1e-9)
                        )
                        if better_lead || better_coauthor || better_overlap || better_off_track || better_spread || better_aff
                            t_scan_sec += time() - t_sc0
                            t_ap0 = time()
                            for r in revs1
                                r == r1 && continue
                                k_old = r < r1 ? (r, r1) : (r1, r)
                                pair_counts[k_old] = get(pair_counts, k_old, 0) - 1
                                k_new = r < r2 ? (r, r2) : (r2, r)
                                pair_counts[k_new] = get(pair_counts, k_new, 0) + 1
                            end
                            for r in revs2
                                r == r2 && continue
                                k_old = r < r2 ? (r, r2) : (r2, r)
                                pair_counts[k_old] = get(pair_counts, k_old, 0) - 1
                                k_new = r < r1 ? (r, r1) : (r1, r)
                                pair_counts[k_new] = get(pair_counts, k_new, 0) + 1
                            end
                            if tracks_present
                                t1 = I.paper_track[p1]
                                t2 = I.paper_track[p2]
                                if t1 != t2
                                    t1 > 0 && (rev_track_counts[r1][t1] -= 1; rev_track_counts[r2][t1] += 1)
                                    t2 > 0 && (rev_track_counts[r1][t2] += 1; rev_track_counts[r2][t2] -= 1)
                                end
                            end
                            delete!(selected[r1], p1); push!(selected[r1], p2)
                            delete!(selected[r2], p2); push!(selected[r2], p1)
                            deleteat!(revs1, searchsortedfirst(revs1, r1))
                            insert!(revs1, searchsortedfirst(revs1, r2), r2)
                            deleteat!(revs2, searchsortedfirst(revs2, r2))
                            insert!(revs2, searchsortedfirst(revs2, r1), r1)
                            total_aff = new_aff
                            total_overlaps += delta_overlap
                            total_coauthor_pairs += delta_coauthor
                            total_off_track += delta_off_track
                            total_track_spread += delta_spread
                            total_lead_def += (def_after - def_before)
                            swaps += 1
                            improved = true
                            found_pair = true
                            t_apply_sec += time() - t_ap0
                            if swaps == 1 || swaps % 250 == 0
                                frac = seconds > 0 ? clamp((time() - t0) / Float64(seconds), 0.0, 0.999) : 1.0
                                _progress_tick!(; frac=frac,
                                    detail="swaps=$swaps aff=$(round(total_aff,digits=1)) coauth=$total_coauthor_pairs cliq=$total_overlaps")
                            end
                            if swaps == 1 || swaps % 5000 == 0
                                progress_stage(cfg, "polish assignments",
                                    "swaps=$swaps aff=$(round(total_aff,digits=2)) lead_deficit=$(round(total_lead_def,digits=2)) " *
                                    "coauthor_pairs=$total_coauthor_pairs overlaps=$total_overlaps checked=$pairs_checked " *
                                    "t_scan=$(round(t_scan_sec,digits=2))s t_apply=$(round(t_apply_sec,digits=2))s")
                            end
                            break
                        end
                    end
                    if found_pair
                        break
                    else
                        t_scan_sec += time() - t_sc0
                    end
                end
            end
        end
    end

    x = Dict{Tuple{Int,Int},Int}()
    for p in 1:P, r in assigned[p]
        x[(r, p)] = 1
    end
    elapsed = time() - t0
    progress_stage(cfg, "polish assignments",
        "done swaps=$swaps aff=$(round(total_aff,digits=2)) lead_deficit=$(round(total_lead_def,digits=2)) " *
        "coauthor_pairs=$total_coauthor_pairs overlaps=$total_overlaps checked=$pairs_checked elapsed=$(round(elapsed,digits=2))s " *
        "(setup=$(round(t_setup_sec,digits=2))s scan=$(round(t_scan_sec,digits=2))s apply=$(round(t_apply_sec,digits=2))s)")
    metrics = copy(source.metrics)
    metrics["polish_swaps"] = Float64(swaps)
    metrics["polish_pairs_checked"] = Float64(pairs_checked)
    metrics["initial_affinity"] = initial_aff
    metrics["affinity"] = total_aff
    metrics["initial_lead_deficit"] = initial_lead_def
    metrics["lead_deficit"] = total_lead_def
    metrics["initial_coauthor_same_paper_pairs"] = Float64(initial_coauthor_pairs)
    metrics["coauthor_same_paper_pairs"] = Float64(total_coauthor_pairs)
    metrics["initial_co_review_overlaps"] = Float64(initial_overlaps)
    metrics["co_review_overlaps"] = Float64(total_overlaps)
    metrics["initial_off_track_author_assignments"] = Float64(initial_off_track)
    metrics["off_track_author_assignments"] = Float64(total_off_track)
    metrics["initial_reviewer_extra_tracks"] = Float64(initial_track_spread)
    metrics["reviewer_extra_tracks"] = Float64(total_track_spread)
    metrics["polish_seconds"] = elapsed
    metrics["polish_setup_seconds"] = t_setup_sec
    metrics["polish_scan_seconds"] = t_scan_sec
    metrics["polish_apply_seconds"] = t_apply_sec

    result = Solution(
        x, copy(source.z), copy(source.s), total_aff,
        source.status, source.build_time, source.solve_time + elapsed,
        metrics, copy(source.unattributed),
    )
    post = verify_solution(I, cfg, result; require_certification=false)
    isempty(post) || error("polish_assignments broke solution invariant: $(first(post))")
    return result
end
