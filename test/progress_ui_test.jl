using Test
include(joinpath(@__DIR__, "..", "src", "EquiLedger.jl"))
using .EquiLedger

@testset "ProgressUI" begin
    buf = IOBuffer()
    set_progress_ui!(true; force_tty=true)
    sp = StageProgress("Test Pipeline", ["Load", "Repair", "Polish"]; io=buf)
    stage_start!(sp, 1, "80 papers")
    stage_done!(sp, 1, "ok")
    stage_start!(sp, 2, "shortfall=10"; frac=0.0)
    stage_update!(sp, 2; frac=0.5, detail="paths=5")
    stage_done!(sp, 2, "100%")
    stage_skip!(sp, 3, "budget=0")
    stage_finish!(sp)
    out = String(take!(buf))
    @test occursin("Test Pipeline", out)
    @test occursin("✓", out)
    @test occursin("[========================]", out)
    @test occursin("skipped", out)

    # Non-TTY plain line mode
    buf_plain = IOBuffer()
    set_progress_ui!(true; force_tty=false)
    sp_plain = StageProgress("Plain Pipeline", ["Step A", "Step B"]; io=buf_plain)
    stage_start!(sp_plain, 1, "loading")
    stage_done!(sp_plain, 1, "done")
    stage_fail!(sp_plain, 2, "boom")
    stage_finish!(sp_plain)
    plain = String(take!(buf_plain))
    @test occursin("=== Plain Pipeline ===", plain)
    @test occursin("✓ Step A", plain)
    @test occursin("✗ Step B FAILED: boom", plain)

    # Headless / disabled mode emits nothing
    buf_off = IOBuffer()
    set_progress_ui!(false)
    sp_off = StageProgress("Quiet", ["A"]; io=buf_off)
    stage_start!(sp_off, 1)
    stage_done!(sp_off, 1)
    stage_finish!(sp_off)
    @test isempty(String(take!(buf_off)))

    set_progress_ui!(true)
end
