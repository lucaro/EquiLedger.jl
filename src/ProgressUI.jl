# Pkg-style multi-stage terminal progress renderer with automatic TTY detection
# and headless fallback (`--no-progress` or `EQUILEDGER_NO_PROGRESS=1`).

const _UI_SPINNERS = ("⠋", "⠙", "⠹", "⠸", "⠼", "⠴", "⠦", "⠧", "⠇", "⠏")

const _UI_ENABLED = Ref{Bool}(true)
const _UI_FORCE_TTY = Ref{Union{Nothing,Bool}}(nothing)

"""Enable or disable interactive progress rendering globally."""
function set_progress_ui!(enabled::Bool; force_tty::Union{Nothing,Bool}=nothing)
    _UI_ENABLED[] = enabled
    _UI_FORCE_TTY[] = force_tty
    return enabled
end

function _ui_enabled()::Bool
    !_UI_ENABLED[] && return false
    env = lowercase(strip(get(ENV, "EQUILEDGER_NO_PROGRESS", "")))
    env in ("1", "true", "yes", "on") && return false
    return true
end

function _ui_is_tty(io::IO=stderr)::Bool
    _UI_FORCE_TTY[] !== nothing && return _UI_FORCE_TTY[]::Bool
    get(ENV, "TERM", "") == "dumb" && return false
    return io isa Base.TTY
end

mutable struct StageProgress
    title::String
    stages::Vector{String}
    statuses::Vector{Symbol}      # :pending, :running, :done, :skipped, :failed
    details::Vector{String}
    fracs::Vector{Float64}        # NaN = indeterminate spinner; [0,1] = Pkg bar
    elapsed::Vector{Float64}
    stage_t0::Vector{Float64}
    io::IO
    interactive::Bool
    enabled::Bool
    t0::Float64
    last_draw::Float64
    spin_idx::Int
    rendered_lines::Int
end

function StageProgress(
    title::AbstractString,
    stages::AbstractVector{<:AbstractString};
    io::IO=stderr,
    enabled::Bool=_ui_enabled(),
)
    n = length(stages)
    now = time()
    sp = StageProgress(
        String(title),
        String.(stages),
        fill(:pending, n),
        fill("", n),
        fill(NaN, n),
        zeros(Float64, n),
        zeros(Float64, n),
        io,
        enabled && _ui_is_tty(io),
        enabled,
        now,
        0.0,
        1,
        0,
    )
    if sp.interactive
        _render!(sp; force=true)
    elseif sp.enabled
        println(io, "=== ", sp.title, " ===")
        flush(io)
    end
    return sp
end

const _ACTIVE_PROGRESS = Ref{Union{Nothing,StageProgress}}(nothing)
const _ACTIVE_STAGE_IDX = Ref{Int}(0)

function _fmt_time(sec::Float64)::String
    sec < 60.0 && return @sprintf("%5.1fs", sec)
    m = floor(Int, sec / 60.0)
    s = sec - 60.0 * m
    return @sprintf("%dm%04.1fs", m, s)
end

function _pkg_bar(frac::Float64; width::Int=24)::String
    f = clamp(frac, 0.0, 1.0)
    filled = round(Int, f * width)
    if filled >= width
        return "[" * repeat("=", width) * "]"
    elseif filled == 0
        return "[" * ">" * repeat(" ", max(0, width - 1)) * "]"
    else
        return "[" * repeat("=", filled - 1) * ">" * repeat(" ", width - filled) * "]"
    end
end

function _render!(sp::StageProgress; force::Bool=false)
    sp.interactive || return
    now = time()
    if !force && (now - sp.last_draw) < 0.08
        return
    end
    sp.last_draw = now
    sp.spin_idx = mod1(sp.spin_idx + 1, length(_UI_SPINNERS))

    buf = IOBuffer()
    if sp.rendered_lines > 0
        print(buf, "\e[", sp.rendered_lines, "A\e[J")
    end

    n_done = count(s -> s == :done || s == :skipped, sp.statuses)
    n_tot = length(sp.stages)
    total_el = _fmt_time(now - sp.t0)
    print(buf, "\e[1;36m", sp.title, "\e[0m  ",
          "\e[90m(", n_done, "/", n_tot, " stages, ", strip(total_el), ")\e[0m\n")

    lines = 1
    for i in 1:n_tot
        st = sp.statuses[i]
        name = rpad(sp.stages[i], 22)
        det = sp.details[i]
        if st == :done
            el = _fmt_time(sp.elapsed[i])
            print(buf, "  \e[32m✓\e[0m \e[1m", name, "\e[0m ",
                  "\e[32m", _pkg_bar(1.0), "\e[0m ",
                  "\e[90m", el, "\e[0m")
            isempty(det) || print(buf, "  ", det)
            print(buf, "\n")
        elseif st == :skipped
            print(buf, "  \e[90m– ", name, " skipped",
                  isempty(det) ? "" : "  (" * det * ")", "\e[0m\n")
        elseif st == :failed
            el = _fmt_time(sp.elapsed[i])
            print(buf, "  \e[31m✗\e[0m \e[1;31m", name, "\e[0m ",
                  "\e[90m", el, "\e[0m  \e[31m", det, "\e[0m\n")
        elseif st == :running
            el = _fmt_time(now - sp.stage_t0[i])
            spin = _UI_SPINNERS[sp.spin_idx]
            if isfinite(sp.fracs[i])
                pct = @sprintf("%5.1f%%", 100.0 * clamp(sp.fracs[i], 0.0, 1.0))
                print(buf, "  \e[33m", spin, "\e[0m \e[1;33m", name, "\e[0m ",
                      "\e[36m", _pkg_bar(sp.fracs[i]), "\e[0m ",
                      pct, " \e[90m", el, "\e[0m")
            else
                print(buf, "  \e[33m", spin, "\e[0m \e[1;33m", name, "\e[0m ",
                      "\e[90m", el, "\e[0m")
            end
            isempty(det) || print(buf, "  ", det)
            print(buf, "\n")
        else
            print(buf, "  \e[90m· ", name, "\e[0m\n")
        end
        lines += 1
    end

    write(sp.io, take!(buf))
    flush(sp.io)
    sp.rendered_lines = lines
end

function stage_start!(sp::StageProgress, idx::Int, detail::AbstractString=""; frac::Float64=NaN)
    1 <= idx <= length(sp.stages) || return
    sp.statuses[idx] = :running
    sp.details[idx] = String(detail)
    sp.fracs[idx] = frac
    sp.stage_t0[idx] = time()
    _ACTIVE_PROGRESS[] = sp
    _ACTIVE_STAGE_IDX[] = idx
    if sp.interactive
        _render!(sp; force=true)
    elseif sp.enabled
        println(sp.io, "[", idx, "/", length(sp.stages), "] ", sp.stages[idx],
                isempty(detail) ? "" : " — " * detail)
        flush(sp.io)
    end
end

function stage_update!(sp::StageProgress, idx::Int; detail::Union{Nothing,AbstractString}=nothing, frac::Union{Nothing,Float64}=nothing)
    1 <= idx <= length(sp.stages) || return
    detail !== nothing && (sp.details[idx] = String(detail))
    frac !== nothing && (sp.fracs[idx] = frac)
    sp.interactive && _render!(sp; force=false)
end

function stage_done!(sp::StageProgress, idx::Int, detail::AbstractString="")
    1 <= idx <= length(sp.stages) || return
    sp.elapsed[idx] = sp.stage_t0[idx] > 0 ? (time() - sp.stage_t0[idx]) : 0.0
    sp.statuses[idx] = :done
    sp.fracs[idx] = 1.0
    isempty(detail) || (sp.details[idx] = String(detail))
    if _ACTIVE_PROGRESS[] === sp && _ACTIVE_STAGE_IDX[] == idx
        _ACTIVE_STAGE_IDX[] = 0
    end
    if sp.interactive
        _render!(sp; force=true)
    elseif sp.enabled
        println(sp.io, "  ✓ ", sp.stages[idx], " (", strip(_fmt_time(sp.elapsed[idx])), ")",
                isempty(sp.details[idx]) ? "" : " — " * sp.details[idx])
        flush(sp.io)
    end
end

function stage_skip!(sp::StageProgress, idx::Int, detail::AbstractString="")
    1 <= idx <= length(sp.stages) || return
    sp.statuses[idx] = :skipped
    sp.details[idx] = String(detail)
    if sp.interactive
        _render!(sp; force=true)
    elseif sp.enabled
        println(sp.io, "  – ", sp.stages[idx], " skipped",
                isempty(detail) ? "" : " (" * detail * ")")
        flush(sp.io)
    end
end

function stage_fail!(sp::StageProgress, idx::Int, detail::AbstractString="")
    1 <= idx <= length(sp.stages) || return
    sp.elapsed[idx] = sp.stage_t0[idx] > 0 ? (time() - sp.stage_t0[idx]) : 0.0
    sp.statuses[idx] = :failed
    sp.details[idx] = String(detail)
    if sp.interactive
        _render!(sp; force=true)
    elseif sp.enabled
        println(sp.io, "  ✗ ", sp.stages[idx], " FAILED: ", detail)
        flush(sp.io)
    end
end

function stage_finish!(sp::StageProgress)
    if _ACTIVE_PROGRESS[] === sp
        _ACTIVE_PROGRESS[] = nothing
        _ACTIVE_STAGE_IDX[] = 0
    end
    sp.interactive && _render!(sp; force=true)
end

"""Update the currently active stage bar (if any) from inner solver loops."""
function _progress_tick!(; frac::Union{Nothing,Float64}=nothing, detail::Union{Nothing,AbstractString}=nothing)
    sp = _ACTIVE_PROGRESS[]
    idx = _ACTIVE_STAGE_IDX[]
    (sp === nothing || idx <= 0) && return
    stage_update!(sp, idx; detail=detail, frac=frac)
end
