# Warm starts are hints only. They never constrain a variable or remove an edge.
function load_credit_checkpoint(I::Instance, path::String)
    isfile(path) || return nothing
    z = Dict{Tuple{Int,Int},Float64}()
    outside = zeros(nreviewers(I))
    open(path) do io
        eof(io) && return nothing
        strip(readline(io)) == "reviewer_id,paper_id,credit" || error("invalid credit-start header")
        for line in eachline(io)
            isempty(strip(line)) && continue
            parts = split(strip(line), ',')
            length(parts) == 3 || error("invalid credit-start row")
            r = get(I.reviewer_index, strip(parts[1]), 0)
            r > 0 || error("unknown credit-start reviewer")
            val = parse(Float64, strip(parts[3]))
            if isempty(strip(parts[2]))
                outside[r] = val
            else
                p = get(I.paper_index, strip(parts[2]), 0)
                p > 0 || error("unknown credit-start paper")
                z[(r,p)] = val
            end
        end
    end
    return z, outside
end

function apply_warm_start!(x, I::Instance, path::String; s=nothing, z=nothing, outside=nothing, cfg=nothing)
    isempty(path) && return 0
    seen = Set{Tuple{Int,Int}}()
    open(path) do io
        eof(io) && error("empty warm-start file")
        strip(readline(io)) == "reviewer_id,paper_id" || error("invalid warm-start header")
        for line in eachline(io)
            isempty(strip(line)) && continue
            parts = split(strip(line), ',')
            length(parts) == 2 || error("invalid warm-start row")
            r = get(I.reviewer_index, strip(parts[1]), 0)
            p = get(I.paper_index, strip(parts[2]), 0)
            r > 0 && p > 0 || error("unknown warm-start ID")
            key = (r,p)
            key in seen && error("duplicate warm-start pair")
            haskey(x, key) || error("ineligible warm-start pair")
            push!(seen, key)
        end
    end
    for (key, var) in x
        set_start_value(var, key in seen ? 1.0 : 0.0)
    end
    if s !== nothing && cfg !== nothing
        incoming = zeros(Int, npapers(I))
        for (_, p) in seen; incoming[p] += 1; end
        for p in 1:npapers(I)
            set_start_value(s[p], Float64(max(0, cfg.n - I.carried[p] - incoming[p])))
        end
    end
    credit_path = joinpath(dirname(path), "credit_start.csv")
    loaded = (z !== nothing && isfile(credit_path)) ? load_credit_checkpoint(I, credit_path) : nothing
    if loaded !== nothing
        z_start, out_start = loaded
        for (key, var) in z
            set_start_value(var, get(z_start, key, 0.0))
        end
        if outside !== nothing
            for r in 1:nreviewers(I)
                set_start_value(outside[r], out_start[r])
            end
        end
    end
    return length(seen)
end

function write_incumbent_checkpoint(I::Instance, cfg::Config, sol::Solution, outdir::String)
    errors = verify_solution(I, cfg, sol; require_certification=false)
    isempty(errors) || error("invalid incumbent checkpoint: " * join(errors, "; "))
    mkpath(outdir)
    path = joinpath(outdir, "warm_start.csv")
    open(path * ".tmp", "w") do io
        println(io, "reviewer_id,paper_id")
        for (r,p) in sort(collect(keys(sol.x)))
            println(io, I.reviewer_ids[r], ',', I.paper_ids[p])
        end
    end
    mv(path * ".tmp", path; force=true)
    cpath = joinpath(outdir, "credit_start.csv")
    open(cpath * ".tmp", "w") do io
        println(io, "reviewer_id,paper_id,credit")
        for ((r,p),v) in sort(collect(sol.z); by=first)
            println(io, I.reviewer_ids[r], ',', I.paper_ids[p], ',', v)
        end
        for r in 1:nreviewers(I)
            sol.unattributed[r] > 1e-9 || continue
            println(io, I.reviewer_ids[r], ",,", sol.unattributed[r])
        end
    end
    mv(cpath * ".tmp", cpath; force=true)
    open(joinpath(outdir, "incumbent.toml"), "w") do io
        TOML.print(io, Dict("status"=>sol.status, "constraint_verified"=>true,
            "certified"=>sol.status in ("OPTIMAL", "BOUNDED_FEASIBLE"),
            "shortfall"=>sum(sol.s), "assignments"=>length(sol.x),
            "purpose"=>"warm-start hint; not a conference assignment export",
            "metrics"=>sol.metrics))
    end
    return path
end
