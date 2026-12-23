function credit_reachable(I, cfg, z, outside, owned, paper_totals; allow_load_decrease=nothing)
    P, R = npapers(I), nreviewers(I)
    tol = 1e-9
    reach_r = falses(R)
    reach_p = falses(P)
    queue_r = Int[]
    queue_p = Int[]
    for r in 1:R
        if I.is_author[r] && (max(ceil(I.frozen_debt[r] - 1e-9), (1+cfg.rho)*I.frozen_debt[r], I.ledger_capacity[r]) - outside[r] > tol ||
                              (allow_load_decrease !== nothing && allow_load_decrease[r]))
            reach_r[r] = true; push!(queue_r, r)
        end
    end
    for p in 1:P
        if (1+cfg.rho)*cfg.n - paper_totals[p] > tol
            reach_p[p] = true; push!(queue_p, p)
        end
    end
    hr, hp = 1, 1
    while hr <= length(queue_r) || hp <= length(queue_p)
        while hp <= length(queue_p)
            p = queue_p[hp]; hp += 1
            for r in I.paper_authors[p]
                if !reach_r[r]
                    reach_r[r] = true; push!(queue_r, r)
                end
            end
        end
        while hr <= length(queue_r)
            r = queue_r[hr]; hr += 1
            for p in owned[r]
                if !reach_p[p] && get(z, (r,p), 0.0) > tol
                    reach_p[p] = true; push!(queue_p, p)
                end
            end
        end
    end
    return reach_r
end
function augment_service_credit(I, cfg, z, outside, owned, root, deadline)
    trial = copy(z)
    frozen = copy(outside)
    P, R = npapers(I), nreviewers(I)
    totals = zeros(P)
    for ((_,p),v) in trial
        totals[p] += v
    end
    remaining = 1.0
    tolerance = 1e-9
    while remaining > tolerance && time() < deadline
        parent_r = fill(-1,R)
        parent_p = zeros(Int,P)
        parent_r[root] = 0
        queue = [root]
        head, sink_p, sink_r = 1, 0, 0
        while head <= length(queue) && sink_p == 0 && sink_r == 0 && time() < deadline
            r = queue[head]; head += 1
            if max(ceil(I.frozen_debt[r] - 1e-9), (1+cfg.rho)*I.frozen_debt[r], I.ledger_capacity[r]) - frozen[r] > tolerance
                sink_r = r
                break
            end
            for p in owned[r]
                time() >= deadline && return nothing
                parent_p[p] != 0 && continue
                parent_p[p] = r
                if (1+cfg.rho)*cfg.n - totals[p] > tolerance
                    sink_p = p
                    break
                end
                for next_r in I.paper_authors[p]
                    if parent_r[next_r] == -1 && get(trial,(next_r,p),0.0) > tolerance
                        parent_r[next_r] = p
                        push!(queue,next_r)
                    end
                end
            end
        end
        sink_p == 0 && sink_r == 0 && return nothing
        amount = min(remaining, sink_p != 0 ? (1+cfg.rho)*cfg.n-totals[sink_p] :
                     max(ceil(I.frozen_debt[sink_r] - 1e-9), (1+cfg.rho)*I.frozen_debt[sink_r], I.ledger_capacity[sink_r])-frozen[sink_r])
        r = sink_p != 0 ? parent_p[sink_p] : sink_r
        while parent_r[r] != 0
            p = parent_r[r]
            amount = min(amount, get(trial,(r,p),0.0))
            r = parent_p[p]
        end
        time() >= deadline && return nothing
        if sink_p != 0
            r = parent_p[sink_p]
            trial[(r,sink_p)] = get(trial,(r,sink_p),0.0) + amount
            totals[sink_p] += amount
        else
            r = sink_r
            frozen[r] += amount
        end
        while parent_r[r] != 0
            p = parent_r[r]
            trial[(r,p)] -= amount
            prev_r = parent_p[p]
            trial[(prev_r,p)] = get(trial,(prev_r,p),0.0) + amount
            r = prev_r
        end
        remaining -= amount
    end
    remaining <= tolerance || return nothing
    return trial, frozen
end

# Release one unit of credit from root toward a coauthor r_sink in `can_drop`
# (who is decreasing their load by 1). Returns (trial_z, frozen, r_sink) or nothing.
function shift_credit_to_coauthor(I, cfg, z, outside, owned, root, can_drop, deadline)
    trial = copy(z)
    frozen = copy(outside)
    P, R = npapers(I), nreviewers(I)
    tolerance = 1e-9
    parent_r = fill(-1, R)
    parent_p = zeros(Int, P)
    parent_r[root] = 0
    queue = [root]
    head, sink_r = 1, 0
    while head <= length(queue) && sink_r == 0 && time() < deadline
        r = queue[head]; head += 1
        if r != root && can_drop[r]
            sink_r = r
            break
        end
        for p in owned[r]
            time() >= deadline && return nothing
            parent_p[p] != 0 && continue
            parent_p[p] = r
            for next_r in I.paper_authors[p]
                if parent_r[next_r] == -1 && get(trial, (next_r, p), 0.0) >= 1.0 - tolerance
                    parent_r[next_r] = p
                    push!(queue, next_r)
                end
            end
        end
    end
    sink_r == 0 && return nothing
    r = sink_r
    while parent_r[r] != 0
        p = parent_r[r]
        trial[(r, p)] -= 1.0
        prev_r = parent_p[p]
        trial[(prev_r, p)] = get(trial, (prev_r, p), 0.0) + 1.0
        r = prev_r
    end
    return trial, frozen, sink_r
end
