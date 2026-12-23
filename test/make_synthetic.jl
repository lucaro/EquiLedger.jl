# Deterministic scale fixture, not a model of real conference expertise.
# Usage: julia test/make_synthetic.jl [P] [R] [seed] [outdir]
using Random, Printf

P = parse(Int, length(ARGS) >= 1 ? ARGS[1] : "8100")
R = parse(Int, length(ARGS) >= 2 ? ARGS[2] : "14600")
seed = parse(Int, length(ARGS) >= 3 ? ARGS[3] : "42")
outdir = length(ARGS) >= 4 ? ARGS[4] : "/tmp/ra_scale"
P >= 2 && R >= 2 || error("P and R must be at least 2")
rng = MersenneTwister(seed)
mkpath(outdir)
K = min(400, P)
kinds = [rand(rng) < 0.12 ? "volunteer" : "author" for _ in 1:R]
kinds[1] = "author"
kinds[end] = "volunteer"
ids = ["r$r" for r in 1:R]
authors = findall(==("author"), kinds)
no_score = rand(rng, R) .< 0.02
# Unique authorship rows, full lists consistent with declared author counts.
# Unscored authors retain their authorships and debt.
counts = [clamp(round(Int, 3.5 + randn(rng)), 1, min(7, R)) for _ in 1:P]
open(joinpath(outdir, "papers.csv"), "w") do f
    println(f, "paper_id,num_authors")
    for p in 1:P; println(f, "p$p,$(counts[p])"); end
end
open(joinpath(outdir, "reviewers.csv"), "w") do f
    println(f, "reviewer_id,kind,cap_override")
    for r in 1:R; println(f, "$(ids[r]),$(kinds[r]),"); end
end
# Personal debt must stay within global_cap, or the load band becomes
# contradictory (floor(debt) > cap) and the solve is infeasible by design.
# Real chairs would resolve such cases as exceptions; a smoke fixture must
# remain feasible by construction instead.
DEBT_LIMIT = 8.0
n_per_paper = 4.0
debt = zeros(Float64, R)
open(joinpath(outdir, "authorships.csv"), "w") do f
    println(f, "reviewer_id,paper_id")
    for p in 1:P
        used = Set{Int}()
        for a in 1:counts[p]
            if rand(rng) < 0.85 && length(used) < length(authors)
                share = n_per_paper / counts[p]
                r = 0
                for _ in 1:100
                    cand = rand(rng, authors)
                    (cand in used || debt[cand] + share > DEBT_LIMIT) && continue
                    r = cand
                    break
                end
                if r == 0
                    println(f, "excluded_p$(p)_a$a,p$p")
                else
                    push!(used, r)
                    debt[r] += share
                    println(f, "$(ids[r]),p$p")
                end
            else
                println(f, "excluded_p$(p)_a$a,p$p")
            end
        end
    end
end
maximum(debt) <= DEBT_LIMIT || error("generator produced debt above the cap: $(maximum(debt))")
# Gamma shape-integer draws give Beta(2,5) scores without another dependency.
open(joinpath(outdir, "affinity.csv"), "w") do f
    println(f, "reviewer_id,paper_id,score")
    for r in 1:R
        no_score[r] && continue
        for p in randperm(rng, P)[1:K]
            g2 = -sum(log(rand(rng)) for _ in 1:2)
            g5 = -sum(log(rand(rng)) for _ in 1:5)
            println(f, "$(ids[r]),p$p,$(round(g2/(g2+g5), digits=4))")
        end
    end
end
open(joinpath(outdir, "conflicts.csv"), "w") do f
    println(f, "reviewer_id,paper_id")
    for r in 1:R
        # Also cover unscored reviewers. Self-conflicts derive from authorships.
        println(f, "$(ids[r]),p$(rand(rng, 1:P))")
        rand(rng) < 0.1 && println(f, "$(ids[r]),p$(rand(rng, 1:P))")
    end
end
println("seed=$seed papers=$P reviewers=$R scored=$(count(!, no_score)) unscored=$(count(no_score)) scored_edges=$(count(!, no_score)*K) required_reviews=$(4P) max_debt=$(round(maximum(debt); digits=3))")
