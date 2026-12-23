# Included inside EquiLedger. The ledger records work already committed,
# not mere optimizer suggestions. New assignments remain movable until the chair
# explicitly records them as in_progress or completed.

function resume_pipeline(datadir::String, outdir::String; prev_dir::String,
                         prev_assignments::String, ledger::String,
                         config_path::String="")
    abspath(outdir) == abspath(prev_dir) && error("Resume output must not overwrite the previous input directory")
    cfg = isempty(config_path) ? Config() : Config(config_path)
    previous_config = joinpath(prev_dir, "config.toml")
    isfile(previous_config) && Config(previous_config).n != cfg.n &&
        error("Changing n between rounds requires an explicit debt migration")
    for input in (ledger, prev_assignments)
        dirname(abspath(input)) == abspath(outdir) && error("Resume output must not overwrite its inputs")
    end
    previous = load_instance(prev_dir, cfg)
    I = load_instance(datadir, cfg)
    entries = load_ledger(ledger)
    frozen_by_id = Dict{String,Float64}()
    for e in entries
        e.type == "debt" || continue
        isempty(e.paper) || error("debt rows must use an empty paper_id (cumulative withdrawn obligations)")
        frozen_by_id[e.reviewer] = parse(Float64, e.value)
    end
    # Add only newly withdrawn papers. Prior withdrawn debt is already in the
    # ledger; it must not be added again on subsequent resumes.
    for p in eachindex(previous.paper_ids)
        haskey(I.paper_index, previous.paper_ids[p]) && continue
        for r in previous.paper_authors[p]
            rid = previous.reviewer_ids[r]
            frozen_by_id[rid] = get(frozen_by_id, rid, 0.0) + cfg.n / previous.full_author_count[p]
        end
    end
    frozen = [get(frozen_by_id, rid, 0.0) for rid in I.reviewer_ids]
    committed = zeros(Int, nreviewers(I))
    audit = Dict{Symbol,Any}(
        :carried_valid => Tuple{String,String,String}[],
        :carried_invalid => NTuple{4,String}[],
        :carried_withdrawn => Tuple{String,String,String}[],
        :dropped_unavoidable => Tuple{String,String,String}[],
        :dropped_for_repair => Tuple{String,String,String}[],
        :added => Tuple{String,String,String}[],
        :stability_pairs => Set{Tuple{Int,Int}}())
    reviewed = Set{Tuple{String,String}}()
    for e in entries
        e.type == "review" || continue
        push!(reviewed, (e.reviewer, e.paper))
        r = get(I.reviewer_index, e.reviewer, 0)
        p = get(I.paper_index, e.paper, 0)
        r > 0 && (committed[r] += 1)
        if p == 0
            push!(audit[:carried_withdrawn], (e.reviewer, e.paper, e.value))
        elseif r == 0
            # Removed reviewers cannot be conflict-validated with current inputs.
            # Fail closed on coverage, retaining the ledger for chair inspection.
            push!(audit[:carried_invalid], (e.reviewer, e.paper, e.value, "reviewer_removed"))
        else
            # Block duplicates even when the existing service is invalid.
            push!(I.carried_pairs, (r,p))
            reason = (r,p) in I.conflicted ? "conflicted" :
                     r in I.paper_authors[p] ? "self_review" : ""
            if isempty(reason)
                I.carried[p] += 1
                push!(audit[:carried_valid], (e.reviewer, e.paper, e.value))
            else
                push!(audit[:carried_invalid], (e.reviewer, e.paper, e.value, reason))
            end
        end
    end
    any(I.carried .> cfg.n) && error("Ledger has more valid carried reviews than required coverage")
    for r in 1:nreviewers(I)
        frozen[r] > 0 && !I.is_author[r] && error("Reviewer $(I.reviewer_ids[r]) has frozen author debt but is marked volunteer")
    end
    build_derived!(I, cfg; frozen=frozen, committed=committed)
    h, rows = _read_csv(prev_assignments, 4, "previous assignments")
    h == ["reviewer_id", "paper_id", "score", "is_fallback"] || error("previous assignments header mismatch")
    old = Set{Tuple{String,String}}()
    eligible = [Set(first.(candidate_edges(I, cfg, r))) for r in 1:nreviewers(I)]
    for row in rows
        rid, pid = row[1:2]
        (rid,pid) in old && error("duplicate previous assignment $rid,$pid")
        push!(old, (rid,pid))
        (rid,pid) in reviewed && continue
        r = get(I.reviewer_index, rid, 0)
        p = get(I.paper_index, pid, 0)
        reason = p == 0 ? "paper_withdrawn" : r == 0 ? "reviewer_removed" :
                 (r,p) in I.conflicted ? "conflicted" :
                 r in I.paper_authors[p] ? "self_review" :
                 !(p in eligible[r]) ? "ineligible_affinity" : ""
        if isempty(reason)
            push!(audit[:stability_pairs], (r,p))
        else
            push!(audit[:dropped_unavoidable], (rid,pid,reason))
        end
    end
    sol = solve_instance!(I, cfg; stability_pairs=audit[:stability_pairs])
    errs = verify_solution(I, cfg, sol)
    # Never export a replacement plan or successor ledger from an unverified run.
    isempty(errs) || return (I, cfg, sol, errs, audit)
    for (r,p) in sort(collect(audit[:stability_pairs]))
        haskey(sol.x, (r,p)) || push!(audit[:dropped_for_repair],
            (I.reviewer_ids[r], I.paper_ids[p], "stability_optimum"))
    end
    for (r,p) in sort(collect(keys(sol.x)))
        pair = (I.reviewer_ids[r], I.paper_ids[p])
        pair in old || push!(audit[:added], (pair..., "new_assignment"))
    end
    write_reports(I, cfg, sol, outdir)
    open(joinpath(outdir, "config.toml"), "w") do io
        TOML.print(io, Dict(string(f) => getfield(cfg, f) for f in fieldnames(Config)))
    end
    open(joinpath(outdir, "changes.csv"), "w") do io
        println(io, "change,reviewer_id,paper_id,reason")
        for kind in (:carried_valid, :carried_invalid, :carried_withdrawn,
                     :dropped_unavoidable, :dropped_for_repair, :added)
            for row in audit[kind]
                println(io, "$kind,$(row[1]),$(row[2]),$(join(row[3:end], ":"))")
            end
        end
    end
    open(joinpath(outdir, "ledger.csv"), "w") do io
        println(io, "type,reviewer_id,paper_id,value")
        for rid in sort(collect(keys(frozen_by_id)))
            println(io, "debt,$rid,,$(frozen_by_id[rid])")
        end
        for e in entries
            e.type == "review" && println(io, "review,$(e.reviewer),$(e.paper),$(e.value)")
        end
    end
    return (I, cfg, sol, errs, audit)
end
