# Included inside EquiLedger after Solution and verification definitions.
using CairoMakie

"""Derive plotting data in one pass over selected assignments; unknown quality
is deliberately excluded from measured affinity distributions."""
function report_data(I::Instance, cfg::Config, sol::Solution)
    R = nreviewers(I); P = npapers(I)
    verified = sol.status in ("OPTIMAL", "BOUNDED_FEASIBLE", "HEURISTIC_FEASIBLE") &&
        isempty(verify_solution(I, cfg, sol; require_certification = (sol.status != "HEURISTIC_FEASIBLE")))
    loads = Int.(I.ledger_capacity); coverage = copy(I.carried); credit = zeros(P)
    known = Float64[]; by_paper = [Float64[] for _ in 1:P]
    unknown_count = 0
    scores = [Dict(edges) for edges in I.aff_edges_rev]
    for (r,p) in keys(sol.x)
        loads[r] += 1; coverage[p] += 1
        if I.no_score[r]
            unknown_count += 1
        else
            score = scores[r][p]
            push!(known, score); push!(by_paper[p], score)
        end
    end
    for ((r,p),v) in sol.z; credit[p] += v; end
    authors = findall(I.is_author)
    volunteers = findall(.!I.is_author)

    authored_tracks = [Set{Int}() for _ in 1:R]
    assigned_tracks = [Set{Int}() for _ in 1:R]
    tracks_present = has_tracks(I)
    in_track_author_assignments = 0
    off_track_author_assignments = 0
    if tracks_present
        for p in 1:P
            t_p = I.paper_track[p]
            t_p > 0 || continue
            for r in I.paper_authors[p]
                push!(authored_tracks[r], t_p)
            end
        end
        for (r, p) in keys(sol.x)
            t_p = I.paper_track[p]
            t_p > 0 || continue
            push!(assigned_tracks[r], t_p)
            if !isempty(authored_tracks[r])
                if t_p in authored_tracks[r]
                    in_track_author_assignments += 1
                else
                    off_track_author_assignments += 1
                end
            end
        end
    end
    authored_track_counts = [length(authored_tracks[r]) for r in authors if !isempty(authored_tracks[r])]
    assigned_track_counts = [length(assigned_tracks[r]) for r in 1:R if !isempty(assigned_tracks[r])]

    gross_debts = I.debt .+ I.frozen_debt
    return (verified=verified, loads=loads, coverage=coverage,
            author_loads=loads[authors], volunteer_loads=loads[volunteers],
            author_debts=gross_debts[authors], author_errors=loads[authors] .- gross_debts[authors],
            balances=cfg.n .- credit, known_scores=known, unknown_count=unknown_count,
            paper_minima=[minimum(v) for v in by_paper if !isempty(v)],
            tracks_present=tracks_present,
            authored_track_counts=authored_track_counts,
            assigned_track_counts=assigned_track_counts,
            in_track_author_assignments=in_track_author_assignments,
            off_track_author_assignments=off_track_author_assignments)
end

function _style_axis!(ax)
    ax.topspinevisible = false
    ax.rightspinevisible = false
    ax.xgridcolor = (:gray80, 0.45)
    ax.ygridcolor = (:gray80, 0.45)
    ax.titlesize = 15
    ax.xlabelsize = 13
    ax.ylabelsize = 13
    return ax
end

function report_discrete_bars(cell, values::AbstractVector{<:Integer}, title, xlabel;
                              min_x::Union{Nothing,Int}=nothing,
                              max_x::Union{Nothing,Int}=nothing,
                              color=(:steelblue, 0.88))
    ax = Axis(cell; title=title, xlabel=xlabel, ylabel="Count")
    _style_axis!(ax)
    if isempty(values)
        text!(ax, 0.5, 0.5; text="No observations", align=(:center,:center))
        limits!(ax, 0, 1, 0, 1)
        return ax
    end
    lo = min_x === nothing ? minimum(values) : min(min_x, minimum(values))
    hi = max_x === nothing ? maximum(values) : max(max_x, maximum(values))
    xs = collect(lo:hi)
    counts = [count(==(k), values) for k in xs]
    ymax = max(maximum(counts), 1)
    barplot!(ax, xs, counts; color=color, strokecolor=:white, strokewidth=1.0, width=0.72)
    ax.xticks = xs
    limits!(ax, lo - 0.65, hi + 0.65, 0, ymax * 1.16)
    for (x, c) in zip(xs, counts)
        c == 0 && length(xs) > 8 && continue
        lbl = length(xs) <= 8 ? "$c" : (c > 0 ? "$c" : "")
        isempty(lbl) && continue
        text!(ax, float(x), float(c + ymax * 0.02); text=lbl, align=(:center, :bottom), fontsize=11, color=:gray20)
    end
    return ax
end

function report_histogram(cell, values, title, xlabel;
                          bins=24, color=(:steelblue, 0.85),
                          xlim::Union{Nothing,Tuple{Float64,Float64}}=nothing,
                          vline_at::Union{Nothing,Float64}=nothing)
    ax = Axis(cell; title=title, xlabel=xlabel, ylabel="Count")
    _style_axis!(ax)
    if isempty(values)
        text!(ax, 0.5, 0.5; text="No observations", align=(:center,:center))
        limits!(ax, 0, 1, 0, 1)
    else
        filtered = if xlim !== nothing
            Float64[clamp(Float64(v), xlim[1], xlim[2]) for v in values]
        else
            Float64.(values)
        end
        hist!(ax, filtered; bins=bins, color=color, strokecolor=:white, strokewidth=0.6)
        if vline_at !== nothing
            vlines!(ax, [vline_at]; color=:firebrick, linestyle=:dash, linewidth=1.6)
        end
        if xlim !== nothing
            xlims!(ax, xlim[1], xlim[2])
        end
    end
    return ax
end

function report_debt_load_heatmap(cell, debts::AbstractVector{<:Real}, loads::AbstractVector{<:Integer}, cfg::Config)
    sub = GridLayout(cell)
    max_load_axis = max(cfg.global_cap, 6)
    max_debt_bin = max(cfg.global_cap + 2, 8)
    edges = collect(0.0:1.0:Float64(max_debt_bin + 1))
    nbins_x = length(edges) - 1
    nbins_y = max_load_axis + 1
    xlabels = [i < nbins_x ? "$(i-1)–$i" : "$(max_debt_bin)+" for i in 1:nbins_x]
    ylabels = [y < max_load_axis ? string(y) : (maximum(loads; init=0) > max_load_axis ? "$(max_load_axis)+" : string(y)) for y in 0:max_load_axis]

    ax = Axis(sub[1, 1];
        title="Author debt vs. assigned load (2D heatmap, log10 scale)",
        xlabel="Original review debt (binned; last column = $(max_debt_bin)+)",
        ylabel="Assigned reviews",
        xticks=(1:nbins_x, xlabels),
        yticks=(1:nbins_y, ylabels))
    _style_axis!(ax)

    if isempty(debts)
        text!(ax, 0.5, 0.5; text="No observations", align=(:center, :center))
        return ax
    end

    mat = zeros(Int, nbins_x, nbins_y)
    for (d, l) in zip(debts, loads)
        bx = clamp(floor(Int, max(0.0, Float64(d)) - 1e-12) + 1, 1, nbins_x)
        by = clamp(Int(l) + 1, 1, nbins_y)
        mat[bx, by] += 1
    end

    zmat = [c > 0 ? log10(Float64(c) + 1.0) : NaN for c in mat]
    hm = heatmap!(ax, 1:nbins_x, 1:nbins_y, zmat; colormap=:YlGnBu, nan_color=(:gray95, 0.5))
    Colorbar(sub[1, 2], hm; label="log10(count + 1)", width=14, labelsize=11, ticklabelsize=10)

    # Diagonal y = x reference line in bin coordinates: debt d corresponds to x = d + 0.5, load l to y = l + 1
    d_max_line = min(Float64(max_debt_bin), Float64(max_load_axis))
    lines!(ax, [0.5, d_max_line + 0.5], [1.0, d_max_line + 1.0];
           color=:firebrick, linestyle=:dash, linewidth=1.8)

    zmax = maximum(mat)
    for ix in 1:nbins_x, iy in 1:nbins_y
        c = mat[ix, iy]
        c > 0 || continue
        txt_color = log10(c + 1.0) > 0.58 * log10(max(zmax, 1) + 1.0) ? :white : :gray15
        text!(ax, float(ix), float(iy); text=string(c), align=(:center, :center), fontsize=10, color=txt_color)
    end
    return ax
end

"""Write a headless vector PDF. Status and approval labels are always prominent.
A diagnostic-only page replaces plots if no verified optimum is available."""
function write_pdf_report(I::Instance, cfg::Config, sol::Solution, path::String; advisory=false)
    data = report_data(I, cfg, sol)
    fig = Figure(size=(1300, data.tracks_present ? 2150 : 1820), fontsize=14, figure_padding=24)
    approval = advisory ? " — CHAIR APPROVAL REQUIRED" : " — verified assignment report"
    Label(fig[1,1:2], "Reviewer Assignment Report: $(sol.status)$approval"; fontsize=22, font=:bold)

    R = nreviewers(I); P = npapers(I)
    n_auth = count(I.is_author); n_vol = R - n_auth
    act_total = count(>(0), data.loads)
    act_auth = count(>(0), data.author_loads)
    act_vol = count(>(0), data.volunteer_loads)

    settings = "Config: n=$(cfg.n)   global_cap=$(cfg.global_cap)   rho=$(cfg.rho)   quality_loss=$(cfg.quality_loss)   eta=$(cfg.eta)   " *
               "Build=$(round(sol.build_time; digits=2))s   Solve=$(round(sol.solve_time; digits=2))s\n" *
               "Pool utilization: Active reviewers=$(act_total)/$(R) ($(round(100*act_total/max(1,R); digits=1))%), Unassigned=$(R - act_total)   |   " *
               "Authors active=$(act_auth)/$(n_auth) ($(round(100*act_auth/max(1,n_auth); digits=1))%)   |   " *
               "Volunteers active=$(act_vol)/$(n_vol) ($(round(100*act_vol/max(1,n_vol); digits=1))%)"
    Label(fig[2,1:2], settings; tellwidth=false, fontsize=13)
    if !data.verified
        errs = verify_solution(I, cfg, sol; require_certification = (sol.status != "HEURISTIC_FEASIBLE"))
        Label(fig[3,1:2], "No verified assignment. Plots suppressed.\nStatus: $(sol.status)\n" *
              join(errs, "\n"); tellwidth=false, color=:firebrick)
        resize_to_layout!(fig)
        save(path, fig)
        return path
    end
    mean_aff = isempty(data.known_scores) ? 0.0 : round(sum(data.known_scores) / length(data.known_scores); digits=4)
    min_paper_aff = isempty(data.paper_minima) ? 0.0 : round(minimum(data.paper_minima); digits=4)
    Label(fig[3,1:2],
          "Coverage: Assigned=$(length(sol.x)) + Carried=$(sum(I.carried)) / Required=$(cfg.n*P)   Shortfall=$(round(sum(sol.s); digits=2))   |   " *
          "Mean known affinity=$(mean_aff)   Worst paper min-affinity=$(min_paper_aff)   Fallback assignments=$(data.unknown_count)";
          tellwidth=false, fontsize=13)

    report_discrete_bars(fig[4,1], data.coverage,
        "Paper coverage (target n = $(cfg.n))", "Assigned reviews per paper";
        min_x=0, max_x=cfg.n)
    bal_lo = isempty(data.balances) ? -2.0 : floor(minimum(data.balances))
    bal_hi = isempty(data.balances) ?  4.0 : ceil(maximum(data.balances))
    bal_bins = bal_hi > bal_lo ? collect((bal_lo - 0.25):0.5:(bal_hi + 0.25)) : 15
    report_histogram(fig[4,2], data.balances,
        "Paper service balance B(p) = n - C(p)", "Original paper debt minus service credit (negative = net donor)";
        bins=bal_bins, vline_at=0.0)

    report_discrete_bars(fig[5,1], data.author_loads,
        "Author-reviewer loads (active: $(act_auth)/$(n_auth), 0-load: $(n_auth - act_auth))",
        "Assigned reviews per author-reviewer";
        min_x=0, max_x=max(cfg.global_cap, isempty(data.author_loads) ? 0 : maximum(data.author_loads)))
    report_discrete_bars(fig[5,2], data.volunteer_loads,
        "Volunteer loads (active: $(act_vol)/$(n_vol), 0-load: $(n_vol - act_vol))",
        "Assigned reviews per volunteer";
        min_x=0, max_x=max(cfg.n, isempty(data.volunteer_loads) ? 0 : maximum(data.volunteer_loads)),
        color=(:teal, 0.85))

    report_debt_load_heatmap(fig[6,1], data.author_debts, data.author_loads, cfg)

    err_lo = isempty(data.author_errors) ? -2.0 : max(-4.0, floor( minimum(data.author_errors) ) - 0.5)
    err_hi = isempty(data.author_errors) ?  2.0 : min( 3.0, ceil( maximum(data.author_errors) ) + 0.5)
    n_pinned_outliers = count(<(err_lo), data.author_errors)
    err_sub = n_pinned_outliers > 0 ? " ($n_pinned_outliers prolific-author outliers < $(Int(round(err_lo))) clamped)" : ""
    report_histogram(fig[6,2], data.author_errors,
        "Author load minus original debt$err_sub", "L_r - d_r (clamped to [$(round(err_lo; digits=1)), $(round(err_hi; digits=1))])";
        bins=28, xlim=(err_lo, err_hi), vline_at=0.0)

    report_histogram(fig[7,1], data.known_scores,
        "Assigned reviewer-paper affinity (mean = $mean_aff)", "Affinity score";
        bins=28)
    report_histogram(fig[7,2], data.paper_minima,
        "Worst-off reviewer score per paper (min = $min_paper_aff)", "Minimum scored reviewer on paper";
        bins=28, color=(:slateblue3, 0.85))

    next_row = 8
    if data.tracks_present
        tot_auth_assign = data.in_track_author_assignments + data.off_track_author_assignments
        in_pct = tot_auth_assign > 0 ? round(100.0 * data.in_track_author_assignments / tot_auth_assign; digits=1) : 100.0
        max_tr = max(
            isempty(data.authored_track_counts) ? 1 : maximum(data.authored_track_counts),
            isempty(data.assigned_track_counts) ? 1 : maximum(data.assigned_track_counts),
        )
        report_discrete_bars(fig[8,1], data.authored_track_counts,
            "Author submission track spread ($(ntracks(I)) tracks)", "Distinct authored tracks per author";
            min_x=1, max_x=max_tr)
        report_discrete_bars(fig[8,2], data.assigned_track_counts,
            "Reviewer assigned track spread ($in_pct% in-track for authors)", "Distinct assigned tracks per active reviewer";
            min_x=1, max_x=max_tr, color=(:teal, 0.85))
        next_row = 9
    end

    # Compact two-column metrics summary footer
    sorted_m = sort(collect(sol.metrics); by=first)
    if !isempty(sorted_m)
        mid = cld(length(sorted_m), 2)
        col1 = join(["$k: $(round(v; digits=4))" for (k, v) in sorted_m[1:mid]], "\n")
        col2 = join(["$k: $(round(v; digits=4))" for (k, v) in sorted_m[mid+1:end]], "\n")
        Label(fig[next_row, 1], col1; tellwidth=false, fontsize=11, halign=:left, color=:gray25)
        Label(fig[next_row, 2], col2; tellwidth=false, fontsize=11, halign=:left, color=:gray25)
    end
    resize_to_layout!(fig)
    save(path, fig)
    return path
end
