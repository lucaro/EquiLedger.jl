#!/usr/bin/env julia
"""External Linux process monitoring using only Julia standard libraries."""
module RunMonitor
using Dates

function json_string(s::AbstractString)
    io = IOBuffer()
    write(io, '"')
    for c in s
        if c == '"' || c == '\\'
            write(io, '\\', c)
        elseif c == '\n'
            print(io, "\\n")
        elseif c == '\t'
            print(io, "\\t")
        elseif c == '\r'
            print(io, "\\r")
        elseif Int(c) < 0x20
            print(io, "\\u", string(Int(c); base=16, pad=4))
        else
            write(io, c)
        end
    end
    write(io, '"')
    return String(take!(io))
end
json(x::AbstractString) = json_string(x)
json(::Nothing) = "null"
json(x::Bool) = x ? "true" : "false"
json(x::Real) = isfinite(x) ? string(x) : error("nonfinite telemetry value")
json(x::AbstractDict) = "{" * join((json_string(string(k))*":"*json(v) for (k,v) in sort!(collect(x); by=p->string(first(p)))), ",") * "}"

mutable struct LogCursor
    path::String
    offset::Int64
    pending::Vector{UInt8}
    stage::Union{Nothing,String}
end
LogCursor(path) = LogCursor(path,0,UInt8[],nothing)
function sample_log!(cursor::LogCursor)
    if !isfile(cursor.path)
        return Dict("bytes"=>0, "age_seconds"=>nothing, "stage"=>cursor.stage)
    end
    info = stat(cursor.path)
    if info.size < cursor.offset
        cursor.offset = 0
        empty!(cursor.pending)
        cursor.stage = nothing
    end
    open(cursor.path,"r") do io
        seek(io,cursor.offset)
        while !eof(io)
            for byte in read(io,65536)
                if byte == 0x0a
                    line = String(copy(cursor.pending))
                    occursin("[STAGE]",line) && (cursor.stage = last(line,2048))
                    empty!(cursor.pending)
                else
                    push!(cursor.pending,byte)
                    length(cursor.pending) > 8192 && deleteat!(cursor.pending,1:4096)
                end
            end
        end
        cursor.offset = position(io)
    end
    return Dict("bytes"=>info.size, "age_seconds"=>max(0,time()-info.mtime), "stage"=>cursor.stage)
end

function process_sample(pid, ticks, pagesize)
    root = "/proc/$pid"
    fields = split(last(rsplit(read(joinpath(root,"stat"),String),')';limit=2)))
    states = Dict{String,Int}()
    for task in readdir(joinpath(root,"task"))
        try
            state = first(split(last(rsplit(read(joinpath(root,"task",task,"stat"),String),')';limit=2))))
            states[state] = get(states,state,0)+1
        catch e
            e isa IOError || e isa SystemError || rethrow()
        end
    end
    return Dict{String,Any}("cpu_seconds"=>(parse(Int,fields[12])+parse(Int,fields[13]))/ticks,
        "rss_bytes"=>parse(Int,fields[22])*pagesize,
        "threads"=>sum(values(states)), "thread_states"=>states)
end

# Atomic exclusive creation: existing files (including symlinks) are never opened
# for writing. IOStream owns a duplicate descriptor for subprocess redirection.
function exclusive_open(path)
    file = Base.Filesystem.open(path,Base.JL_O_WRONLY | Base.JL_O_CREAT | Base.JL_O_EXCL,0o600)
    try
        descriptor = ccall(:dup,Cint,(Cint,),Base.fd(file))
        descriptor >= 0 || error("cannot duplicate log descriptor")
        return Base.fdio(descriptor,true)
    finally
        close(file)
    end
end

function monitor(command::Cmd, out::AbstractString; interval=15.0, console=stdout)
    isfinite(interval) && interval > 0 || throw(ArgumentError("interval must be finite and positive"))
    mkpath(out)
    # Refuse either pre-existing artifact before creating the other.
    for name in ("run.log","telemetry.jsonl")
        path=joinpath(out,name)
        (ispath(path) || islink(path)) && error("refusing to overwrite $path")
    end
    events = exclusive_open(joinpath(out,"telemetry.jsonl"))
    log = try
        exclusive_open(joinpath(out,"run.log"))
    catch
        close(events)
        rethrow()
    end
    started = time_ns()
    elapsed() = (time_ns()-started)/1e9
    function emit(message; kwargs...)
        record = Dict{String,Any}("timestamp"=>string(now(UTC))*"Z", "level"=>"info",
            "message"=>message,"elapsed_seconds"=>elapsed())
        for (k,v) in kwargs; record[string(k)] = v; end
        line = json(record)
        println(events,line); flush(events)
        println(console,line); flush(console)
    end
    try
        child = try
            run(pipeline(command; stdout=log,stderr=log);wait=false)
        catch e
            emit("launch_failed";level_detail=string(typeof(e)))
            return 127
        end
        pid = getpid(child)
        emit("started";pid,cpu_count=Sys.CPU_THREADS,interval_seconds=interval)
        cursor = LogCursor(joinpath(out,"run.log"))
        previous = nothing
        # POSIX sysconf names are platform-specific; Linux constants below.
        ticks = Sys.islinux() ? ccall(:sysconf,Clong,(Cint,),2) : -1
        pagesize = Sys.islinux() ? ccall(:getpagesize,Cint,()) : -1
        while true
            current = elapsed()
            sample = Dict{String,Any}()
            try
                ticks > 0 && pagesize > 0 || error("Linux /proc metrics unavailable")
                sample = process_sample(pid,ticks,pagesize)
                if previous !== nothing
                    dt = current-previous[1]
                    dt > 0 && (sample["cpu_cores_interval"] = max(0,(sample["cpu_seconds"]-previous[2])/dt))
                end
                previous = (current,sample["cpu_seconds"])
            catch e
                sample["sampling_error"] = string(typeof(e))
            end
            solver_path = joinpath(out,"highs.log")
            solver = isfile(solver_path) ? Dict("bytes"=>filesize(solver_path),"age_seconds"=>max(0,time()-mtime(solver_path))) : Dict("bytes"=>0,"age_seconds"=>nothing)
            emit("heartbeat";pid,process=sample,runner=sample_log!(cursor),solver_log=solver)
            if process_exited(child)
                wait(child)
                code = child.termsignal == 0 ? Int(child.exitcode) : 128+Int(child.termsignal)
                emit("finished";exit_code=code,runner=sample_log!(cursor))
                return code
            end
            # The child runs in another process, so native solver calls cannot
            # starve this wait. Wake early on exit, otherwise emit next heartbeat.
            timedwait(() -> process_exited(child),interval;pollint=min(0.05,interval))
        end
    finally
        close(log); close(events)
    end
end

function main(args=ARGS)
    out = nothing
    interval = 15.0
    i = 1
    while i <= length(args) && args[i] != "--"
        option = args[i]
        i += 1
        i <= length(args) || throw(ArgumentError("missing value for $option"))
        if option == "--out"
            out = args[i]
        elseif option == "--interval"
            interval = parse(Float64,args[i])
        else
            throw(ArgumentError("unknown option $option"))
        end
        i += 1
    end
    out !== nothing && i < length(args) || throw(ArgumentError("usage: --out DIR [--interval SECONDS] -- COMMAND [ARGS...]"))
    return monitor(Cmd(args[i+1:end]),out;interval)
end
end

if abspath(PROGRAM_FILE) == @__FILE__
    exit(RunMonitor.main())
end
