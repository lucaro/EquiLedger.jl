# Unified CLI dispatcher invoked by `./equiledger`.
# Supports subcommands:
#   full     RAW_DIR OUT_DIR [options]
#   prepare  RAW_DIR STAGED_DIR [options]
#   assign   STAGED_DIR OUT_DIR [options]
#   ablation STAGED_DIR OUT_DIR [options]
#   resume   NEW_DIR PREV_OUT_DIR OUT_DIR [options]
#   check    DATA_DIR [OUT_DIR] [options]
#   test

include(joinpath(@__DIR__, "..", "src", "EquiLedger.jl"))
using .EquiLedger, TOML, Printf, Dates
const EL = EquiLedger

const USAGE = """
Usage:
  ./equiledger <subcommand> [arguments] [options]

Subcommands:
  full     RAW_DIR OUT_DIR              Stage raw data, run assignment + repair + polish, and write all reports
  ac       DATA_DIR OUT_DIR             Assign Area Chairs (balanced loads, single-track purity, track similarity)
  prepare  RAW_DIR STAGED_DIR           Validate raw export, patch candidate-capped authors, and compute minimal global_cap
  assign   STAGED_DIR OUT_DIR           Run fast initialization/migration + coverage repair + 2-swap polisher + QP credit smoothing
  ablation STAGED_DIR OUT_DIR           Run the 12-variant cumulative ablation study and export CSV/Markdown/TOML tables
  resume   NEW_DIR PREV_OUT_DIR OUT_DIR Incrementally repair assignments from a previous round's output directory
  check    DATA_DIR [OUT_DIR]           Run preflight necessary-condition battery (and optional circulation flow check)
  test                                  Run the regression and methodology test suite

Options:
  --hint PATH              Warm-start hint CSV path, or "none" for cold-start (default: "none")
  --pinned PATH            Hard-pinned AC assignment CSV path, "auto" (use DATA_DIR/pinned_assignments.csv if present), or "none" (default: "auto")
  --repair-seconds SEC     Time budget in seconds for coverage repair (default: 180.0)
  --polish-seconds SEC     Time budget in seconds for 2-swap polishing (default: 30.0)
  --n INT                  Required reviews/ACs per paper (default: 4 for reviewers, 1 for `ac`)
  --delta FLOAT            Load band half-width around target load (default: 1.0)
  --rho FLOAT              Paper credit overpayment guard fraction (default: 0.5)
  --quality-loss FLOAT     Relative affinity-loss budget in [0, 1] (default: 0.02)
  --global-cap INT         Override strict global_cap (default: auto-computed in prepare/full, or from config.toml)
  --volunteer-target INT   Maximum combined reviews per volunteer (default: 4)
  --author-upper-margin N  Extra reviews allowed above ceil(debt) per author (default: 0)
  --config PATH            Explicit config.toml path
  --verify-flow            Also run circulation-flow solver during `check` (default: false)
  --no-progress            Disable interactive progress visualization (also via EQUILEDGER_NO_PROGRESS=1)
  -h, --help               Show this help message

Examples:
  # End-to-end from raw OpenReview export to finished deliverables:
  ./equiledger full /path/to/raw_export /path/to/output

  # End-to-end warm-started from an earlier checkpoint:
  ./equiledger full /path/to/raw_export /path/to/output --hint /path/to/old_warm_start.csv

  # Step-by-step staging, assignment, and ablation:
  ./equiledger prepare  /path/to/raw_export /path/to/staged
  ./equiledger assign   /path/to/staged     /path/to/output
  ./equiledger ablation /path/to/staged     /path/to/ablation_out
"""

function parse_cli_args(args::Vector{String})
    positional = String[]
    opts = Dict{String,Any}(
        "hint" => "none",
        "pinned" => "auto",
        "repair_seconds" => 180.0,
        "polish_seconds" => 30.0,
        "n" => 4,
        "n_explicit" => false,
        "delta" => 1.0,
        "rho" => 0.5,
        "quality_loss" => 0.02,
        "global_cap" => nothing,
        "volunteer_target" => nothing,
        "author_upper_margin" => nothing,
        "config" => "",
        "verify_flow" => false,
        "no_progress" => false,
        "help" => false,
    )
    i = 1
    while i <= length(args)
        a = args[i]
        if a in ("-h", "--help", "help")
            opts["help"] = true
            i += 1
        elseif a == "--verify-flow"
            opts["verify_flow"] = true
            i += 1
        elseif a in ("--no-progress", "--headless")
            opts["no_progress"] = true
            i += 1
        elseif a == "--progress"
            opts["no_progress"] = false
            i += 1
        elseif startswith(a, "--")
            key, val = if occursin("=", a)
                parts = split(a[3:end], "="; limit=2)
                String(parts[1]), String(parts[2])
            else
                i < length(args) || error("Option $a requires a value")
                i += 1
                a[3:end], args[i]
            end
            norm_key = replace(key, "-" => "_")
            if norm_key == "hint"
                opts["hint"] = val
            elseif norm_key == "pinned"
                opts["pinned"] = val
            elseif norm_key == "repair_seconds"
                opts["repair_seconds"] = parse(Float64, val)
            elseif norm_key == "polish_seconds"
                opts["polish_seconds"] = parse(Float64, val)
            elseif norm_key == "n"
                opts["n"] = parse(Int, val)
                opts["n_explicit"] = true
            elseif norm_key == "delta"
                opts["delta"] = parse(Float64, val)
            elseif norm_key == "rho"
                opts["rho"] = parse(Float64, val)
            elseif norm_key == "quality_loss"
                opts["quality_loss"] = parse(Float64, val)
            elseif norm_key == "global_cap"
                opts["global_cap"] = parse(Int, val)
            elseif norm_key in ("volunteer_target", "volunteer_cap")
                opts["volunteer_target"] = parse(Int, val)
            elseif norm_key in ("author_upper_margin", "author_margin")
                opts["author_upper_margin"] = parse(Int, val)
            elseif norm_key == "config"
                opts["config"] = val
            else
                error("Unknown option: --$key\n\n$USAGE")
            end
            i += 1
        else
            push!(positional, a)
            i += 1
        end
    end
    return positional, opts
end

function cmd_prepare(raw_dir::String, staged_dir::String, opts::Dict{String,Any})
    prep_script = joinpath(@__DIR__, "prepare_final_data.jl")
    n_str = string(opts["n"])
    rho_str = string(opts["rho"])
    qloss_str = string(opts["quality_loss"])
    min_cap_str = opts["global_cap"] === nothing ? "6" : string(Int(opts["global_cap"]))
    cmd = `$(Base.julia_cmd()) --project=$(joinpath(@__DIR__, "..")) --startup-file=no $prep_script $raw_dir $staged_dir $n_str $rho_str $qloss_str $min_cap_str`
    run(cmd)
    if opts["global_cap"] !== nothing
        cfg_file = joinpath(staged_dir, "config.toml")
        d = TOML.parsefile(cfg_file)
        d["global_cap"] = Int(opts["global_cap"])
        open(cfg_file, "w") do io
            TOML.print(io, d)
        end
    end
    return staged_dir
end

function cmd_assign(staged_dir::String, out_dir::String, opts::Dict{String,Any})
    mkpath(out_dir)
    cfg_path = !isempty(opts["config"]) ? String(opts["config"]) :
               isfile(joinpath(out_dir, "config.toml")) ? joinpath(out_dir, "config.toml") :
               isfile(joinpath(staged_dir, "config.toml")) ? joinpath(staged_dir, "config.toml") : ""
    base_d = (!isempty(cfg_path) && isfile(cfg_path)) ? TOML.parsefile(cfg_path) : Dict{String,Any}()
    base_d["n"] = get(base_d, "n", Int(opts["n"]))
    if opts["n"] != 4 || !haskey(base_d, "n")
        base_d["n"] = Int(opts["n"])
    end
    base_d["rho"] = Float64(opts["rho"])
    base_d["quality_loss"] = Float64(opts["quality_loss"])
    if opts["global_cap"] !== nothing
        base_d["global_cap"] = Int(opts["global_cap"])
        base_d["respect_cap_over_minimum"] = true
    elseif !haskey(base_d, "global_cap")
        base_d["global_cap"] = 6
        base_d["respect_cap_over_minimum"] = true
    end
    if opts["volunteer_target"] !== nothing
        base_d["volunteer_target"] = Int(opts["volunteer_target"])
    end
    if opts["author_upper_margin"] !== nothing
        base_d["author_upper_margin"] = Int(opts["author_upper_margin"])
    end
    cfg_path = joinpath(out_dir, "config.toml")
    open(cfg_path, "w") do io
        TOML.print(io, base_d)
    end
    repair_script = joinpath(@__DIR__, "run_repair.jl")
    hint_str = String(opts["hint"])
    rep_str = string(opts["repair_seconds"])
    pol_str = string(opts["polish_seconds"])
    cmd = `$(Base.julia_cmd()) --project=$(joinpath(@__DIR__, "..")) --startup-file=no $repair_script $staged_dir $hint_str $out_dir $rep_str true $pol_str $cfg_path`
    run(cmd)
    return out_dir
end

function cmd_ablation(staged_dir::String, out_dir::String, opts::Dict{String,Any})
    mkpath(out_dir)
    cfg_path = !isempty(opts["config"]) ? String(opts["config"]) :
               isfile(joinpath(out_dir, "config.toml")) ? joinpath(out_dir, "config.toml") :
               isfile(joinpath(staged_dir, "config.toml")) ? joinpath(staged_dir, "config.toml") : ""
    ablation_script = joinpath(@__DIR__, "run_ablation.jl")
    hint_str = String(opts["hint"])
    rep_str = string(opts["repair_seconds"])
    pol_str = string(opts["polish_seconds"])
    cmd = isempty(cfg_path) ?
        `$(Base.julia_cmd()) --project=$(joinpath(@__DIR__, "..")) --startup-file=no $ablation_script $staged_dir $hint_str $out_dir $rep_str $pol_str` :
        `$(Base.julia_cmd()) --project=$(joinpath(@__DIR__, "..")) --startup-file=no $ablation_script $staged_dir $hint_str $out_dir $rep_str $pol_str $cfg_path`
    run(cmd)
    return out_dir
end

function cmd_check(data_dir::String, out_dir::String, opts::Dict{String,Any})
    cfg_path = !isempty(opts["config"]) ? String(opts["config"]) :
               isfile(joinpath(data_dir, "config.toml")) ? joinpath(data_dir, "config.toml") : ""
    cfg = isempty(cfg_path) ? Config(
        n=Int(opts["n"]),
        rho=Float64(opts["rho"]),
        quality_loss=Float64(opts["quality_loss"]),
        global_cap=opts["global_cap"] === nothing ? 11 : Int(opts["global_cap"]),
        respect_cap_over_minimum=true,
    ) : Config(cfg_path)
    rep = run_feasibility_check(data_dir, out_dir; cfg=cfg, verify=Bool(opts["verify_flow"]))
    println("CHECK COMPLETE verdict=$(rep["verdict"]) papers=$(rep["papers"]) reviewers=$(rep["reviewers"]) " *
            "sum_lower=$(rep["sum_lower"]) sum_upper=$(rep["sum_upper"])/$(rep["required_coverage"]) " *
            "problems=$(length(rep["problems"]))")
    for p in rep["problems"]
        println("  - $p")
    end
    return rep
end

function cmd_ac(data_dir::String, out_dir::String, opts::Dict{String,Any})
    mkpath(out_dir)
    cfg_path = !isempty(opts["config"]) ? String(opts["config"]) :
               isfile(joinpath(out_dir, "config.toml")) ? joinpath(out_dir, "config.toml") :
               isfile(joinpath(data_dir, "config.toml")) ? joinpath(data_dir, "config.toml") : ""
    cfg = isempty(cfg_path) ? Config() : Config(cfg_path)
    cfg.n = opts["n_explicit"] ? Int(opts["n"]) : (isempty(cfg_path) ? 1 : cfg.n)
    cfg.delta = Float64(opts["delta"])
    cfg.quality_loss = Float64(opts["quality_loss"])
    cfg.respect_cap_over_minimum = true
    if opts["global_cap"] !== nothing
        cfg.global_cap = Int(opts["global_cap"])
    elseif isempty(cfg_path)
        cfg.global_cap = 30
    end
    run_ac_pipeline(
        data_dir, out_dir;
        cfg=cfg,
        repair_seconds=Float64(opts["repair_seconds"]),
        polish_seconds=Float64(opts["polish_seconds"]),
        hint_path=String(opts["hint"]),
        pinned_path=String(opts["pinned"]),
    )
    return out_dir
end

function cmd_resume(new_dir::String, prev_out_dir::String, out_dir::String, opts::Dict{String,Any})
    cfg_path = !isempty(opts["config"]) ? String(opts["config"]) :
               isfile(joinpath(prev_out_dir, "config.toml")) ? joinpath(prev_out_dir, "config.toml") :
               isfile(joinpath(new_dir, "config.toml")) ? joinpath(new_dir, "config.toml") : ""
    prev_assign = joinpath(prev_out_dir, "assignments.csv")
    ledger_path = joinpath(prev_out_dir, "ledger.csv")
    isfile(prev_assign) || error("Missing $prev_assign in PREV_OUT_DIR")
    isfile(ledger_path) || error("Missing $ledger_path in PREV_OUT_DIR")
    I, cfg, sol, errs, audit = resume_pipeline(
        new_dir, out_dir;
        prev_dir=prev_out_dir,
        prev_assignments=prev_assign,
        ledger=ledger_path,
        config_path=cfg_path,
    )
    println("RESUME COMPLETE status=$(sol.status) assignments=$(length(sol.x)) shortfall=$(sum(sol.s)) errors=$(length(errs))")
    return out_dir
end

function main(raw_args::Vector{String}=ARGS)
    positional, opts = parse_cli_args(raw_args)
    if opts["help"] || isempty(positional)
        print(USAGE)
        return 0
    end
    if opts["no_progress"]
        ENV["EQUILEDGER_NO_PROGRESS"] = "1"
        set_progress_ui!(false)
    end
    sub = lowercase(positional[1])
    if sub == "prepare"
        length(positional) == 3 || error("`prepare` expects RAW_DIR STAGED_DIR\n\n$USAGE")
        cmd_prepare(positional[2], positional[3], opts)
    elseif sub == "ac"
        length(positional) == 3 || error("`ac` expects DATA_DIR OUT_DIR\n\n$USAGE")
        cmd_ac(positional[2], positional[3], opts)
    elseif sub == "assign"
        length(positional) == 3 || error("`assign` expects STAGED_DIR OUT_DIR\n\n$USAGE")
        cmd_assign(positional[2], positional[3], opts)
    elseif sub == "full"
        length(positional) == 3 || error("`full` expects RAW_DIR OUT_DIR\n\n$USAGE")
        raw_dir, out_dir = positional[2], positional[3]
        staged_dir = joinpath(out_dir, "staged_input")
        cmd_prepare(raw_dir, staged_dir, opts)
        cmd_assign(staged_dir, out_dir, opts)
    elseif sub == "ablation"
        length(positional) == 3 || error("`ablation` expects STAGED_DIR OUT_DIR\n\n$USAGE")
        cmd_ablation(positional[2], positional[3], opts)
    elseif sub == "check"
        (2 <= length(positional) <= 3) || error("`check` expects DATA_DIR [OUT_DIR]\n\n$USAGE")
        data_dir = positional[2]
        out_dir = length(positional) == 3 ? positional[3] : joinpath(data_dir, "feasibility_check")
        cmd_check(data_dir, out_dir, opts)
    elseif sub == "resume"
        length(positional) == 4 || error("`resume` expects NEW_DIR PREV_OUT_DIR OUT_DIR\n\n$USAGE")
        cmd_resume(positional[2], positional[3], positional[4], opts)
    elseif sub == "test"
        root = joinpath(@__DIR__, "..")
        run(`$(Base.julia_cmd()) --project=$root --startup-file=no $(joinpath(root, "test", "methodology_test.jl"))`)
    else
        error("Unknown subcommand: $sub\n\n$USAGE")
    end
    return 0
end

if abspath(PROGRAM_FILE) == @__FILE__
    main(ARGS)
end
