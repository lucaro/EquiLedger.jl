using Test
include(joinpath(@__DIR__, "..", "scripts", "monitor_run.jl"))
using .RunMonitor

@testset "Incremental stage log" begin
    mktempdir() do dir
        path = joinpath(dir, "run.log")
        cursor = RunMonitor.LogCursor(path)
        @test RunMonitor.sample_log!(cursor)["stage"] === nothing
        write(path, "[STA")
        @test RunMonitor.sample_log!(cursor)["stage"] === nothing
        open(path, "a") do io
            write(io, "GE] coverage | start\n")
        end
        @test RunMonitor.sample_log!(cursor)["stage"] == "[STAGE] coverage | start"
        @test RunMonitor.sample_log!(cursor)["stage"] == "[STAGE] coverage | start"
        write(path, "[STAGE] new\n")
        @test RunMonitor.sample_log!(cursor)["stage"] == "[STAGE] new"
    end
end

@testset "Monitor measures a busy child" begin
    mktempdir() do dir
        script = "t=time(); while time()-t<1.5 end; exit(0)"
        cmd = `$(Base.julia_cmd()) --startup-file=no -t 1 -e $script`
        @test RunMonitor.monitor(cmd,dir;interval=0.04,console=devnull) == 0
        rows = readlines(joinpath(dir,"telemetry.jsonl"))
        @test any(l -> (m=match(r"\"cpu_cores_interval\":([0-9.]+)",l); m!==nothing && parse(Float64,m[1])>0),rows)
        @test any(l -> occursin("\"cpu_seconds\":",l),rows)
    end
end

@testset "External Julia monitor" begin
    for code in (0,7)
        mktempdir() do dir
            script = "println(\"[STAGE] test | start\"); flush(stdout); sleep(0.3); exit($code)"
            cmd = `$(Base.julia_cmd()) --startup-file=no -t 2 -e $script`
            @test RunMonitor.monitor(cmd,dir; interval=0.04, console=devnull) == code
            rows = readlines(joinpath(dir,"telemetry.jsonl"))
            @test occursin("\"message\":\"started\"",first(rows))
            @test occursin("\"exit_code\":$code",last(rows))
            @test count(l -> occursin("\"message\":\"heartbeat\"",l),rows) >= 2
            @test any(l -> occursin("[STAGE] test | start",l),rows)
            @test any(l -> occursin("\"rss_bytes\":",l),rows)
            # A short-lived child may race the second /proc sample; actual CPU
            # measurement is separately required from a busy child below.
            before = read(joinpath(dir,"run.log"),String)
            @test_throws Exception RunMonitor.monitor(cmd,dir;console=devnull)
            @test read(joinpath(dir,"run.log"),String) == before
        end
    end
    mktempdir() do dir
        @test RunMonitor.monitor(`/nonexistent/assignment-command`,dir;console=devnull) == 127
        @test occursin("launch_failed",read(joinpath(dir,"telemetry.jsonl"),String))
    end
    mktempdir() do dir
        write(joinpath(dir,"run.log"),"keep me")
        @test_throws Exception RunMonitor.monitor(`echo no`,dir;console=devnull)
        @test read(joinpath(dir,"run.log"),String) == "keep me"
    end
    for interval in (-1,0,Inf,NaN)
        @test_throws ArgumentError RunMonitor.monitor(`echo no`,"unused";interval)
    end
    @test RunMonitor.json_string("a\n\"\\\t") == "\"a\\n\\\"\\\\\\t\""
end
