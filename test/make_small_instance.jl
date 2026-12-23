# Generate tiny synthetic instance in /tmp/ra_small: 4 papers, 6 reviewers.
# Design notes: each pool author authors exactly 1 paper with a non-pool co-author,
# so debt = n/2 = 2 → band [1,3]; enough eligible papers remain for feasibility.
using Random

Random.seed!(7)
dir = "/tmp/ra_small"
mkpath(dir)

open(joinpath(dir, "papers.csv"), "w") do f
    println(f, "paper_id,num_authors")
    for i in 1:4
        println(f, "p$i,2")
    end
end

open(joinpath(dir, "reviewers.csv"), "w") do f
    println(f, "reviewer_id,kind,cap_override")
    println(f, "v1,volunteer,")
    println(f, "v2,volunteer,")
    println(f, "v3,volunteer,")
    println(f, "a1,author,")
    println(f, "a2,author,")
    println(f, "a3,author,")
end

# authorships: each pool author on one paper + non-pool co-authors (p4 has none in pool)
open(joinpath(dir, "authorships.csv"), "w") do f
    println(f, "reviewer_id,paper_id")
    println(f, "a1,p1"); println(f, "a10,p1")
    println(f, "a2,p2"); println(f, "a11,p2")
    println(f, "a3,p3"); println(f, "a12,p3")
    println(f, "a13,p4"); println(f, "a14,p4")
end

# affinity: scored edges for volunteers and a1,a2; a3 has no scores (no-score author)
open(joinpath(dir, "affinity.csv"), "w") do f
    println(f, "reviewer_id,paper_id,score")
    println(f, "v1,p1,0.9"); println(f, "v1,p2,0.5"); println(f, "v1,p3,0.4"); println(f, "v1,p4,0.3")
    println(f, "v2,p1,0.6"); println(f, "v2,p2,0.8"); println(f, "v2,p3,0.2"); println(f, "v2,p4,0.1")
    println(f, "v3,p1,0.4"); println(f, "v3,p2,0.3"); println(f, "v3,p3,0.7")
    println(f, "a1,p2,0.6"); println(f, "a1,p3,0.5"); println(f, "a1,p4,0.4")
    println(f, "a2,p1,0.4"); println(f, "a2,p3,0.4"); println(f, "a2,p4,0.6")
    # a3: no rows -> no-score author (fallback edges, waived minimum)
end

# conflicts: v3 conflicted with p4 (their best-scoring remaining paper)
open(joinpath(dir, "conflicts.csv"), "w") do f
    println(f, "reviewer_id,paper_id")
    println(f, "v3,p4")
end

println("small instance written to $dir")
