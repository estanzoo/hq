defmodule Hq.Mem.ProbeTest do
  # The parsers get command output captured on a Mac at memory pressure
  # "warn", so the odd cases (compressed sizes, names with spaces, lsof
  # warnings) are real ones.
  use ExUnit.Case, async: true

  alias Hq.Mem.Probe

  @mib 1024 * 1024
  @gib 1024 * 1024 * 1024

  test "pressure levels" do
    assert Probe.parse_pressure("1\n") == "normal"
    assert Probe.parse_pressure("2\n") == "warn"
    assert Probe.parse_pressure("4\n") == "critical"
    assert Probe.parse_pressure("7\n") == "unknown"
    assert Probe.parse_pressure("") == nil
  end

  test "swap in use" do
    out = "total = 16384.00M  used = 14861.31M  free = 1522.69M  (encrypted)\n"
    assert Probe.parse_swapusage(out) == round(14861.31 * @mib)
    assert Probe.parse_swapusage("nothing here") == nil
  end

  test "sysctl: the watcher's quick sample, also when one name is unknown" do
    out = """
    kern.memorystatus_vm_pressure_level: 2
    kern.memorystatus_level: 34
    vm.swapusage: total = 15360.00M  used = 14159.56M  free = 1200.44M  (encrypted)
    """

    assert Probe.parse_sysctl(out) == %{
             pressure: "warn",
             free_pct: 34,
             swap_used: round(14159.56 * @mib)
           }

    out = """
    kern.memorystatus_vm_pressure_level: 4
    sysctl: unknown oid 'kern.memorystatus_level'
    vm.swapusage: total = 0.00M  used = 0.00M  free = 0.00M
    """

    assert Probe.parse_sysctl(out) == %{pressure: "critical", swap_used: 0}
  end

  test "vm_stat page size and swap counters" do
    out = """
    Mach Virtual Memory Statistics: (page size of 16384 bytes)
    Pages free:                                     1363.
    Swapins:                                   131513114.
    Swapouts:                                  137004673.
    """

    assert Probe.parse_vm_stat(out) == %{
             page_size: 16384,
             swapins: 131_513_114,
             swapouts: 137_004_673
           }

    assert Probe.parse_vm_stat("no counters") == nil
  end

  test "top: the memory column, with its units and trend marks" do
    out = """
    Processes: 892 total, 3 running, 1 stuck, 888 sleeping, 5238 threads
    PhysMem: 15G used (2844M wired, 6994M compressor), 113M unused.

    PID    MEM
    99811  4432K
    99670  102M
    28758  12G
    432    851M+
    57625  1094M-
    1      0B
    junk line
    """

    assert Probe.parse_top(out) == %{
             99811 => 4432 * 1024,
             99670 => 102 * @mib,
             28758 => 12 * @gib,
             432 => 851 * @mib,
             57625 => 1094 * @mib,
             1 => 0
           }
  end

  test "ps: pid, parent and an executable path with spaces" do
    out = """
        1     0 /sbin/launchd
     1076  1065 /Applications/Visual Studio Code.app/Contents/Frameworks/Code Helper (Renderer).app/Contents/MacOS/Code Helper (Renderer)
    """

    assert Probe.parse_ps_tree(out) == [
             {1, 0, "/sbin/launchd"},
             {1076, 1065,
              "/Applications/Visual Studio Code.app/Contents/Frameworks/Code Helper (Renderer).app/Contents/MacOS/Code Helper (Renderer)"}
           ]

    assert Probe.parse_ps_args("  44642 /usr/bin/java -cp a.jar GradleDaemon 8.14\n") ==
             %{44642 => "/usr/bin/java -cp a.jar GradleDaemon 8.14"}
  end

  test "lsof: each process's working folder, past its warnings" do
    out = """
    lsof: WARNING: can't stat() nfs file system /Volumes/x
    p176
    fcwd
    n/Users/me/repo/.worktree/a/ai/platform
    p436
    fcwd
    n/
    """

    assert Probe.parse_lsof(out) == %{176 => "/Users/me/repo/.worktree/a/ai/platform", 436 => "/"}
  end

  test "lsof: every open path of each process" do
    out = """
    p98683
    fcwd
    n/Users/me/repo/.worktree/a/ai/platform
    ftxt
    n/Library/Java/bin/java
    f12
    nlocalhost:51234->localhost:5432
    p99453
    fcwd
    n/Users/me/Library/kotlin/daemon
    """

    files = Probe.parse_lsof_files(out)

    assert Enum.sort(files[98683]) == [
             "/Library/Java/bin/java",
             "/Users/me/repo/.worktree/a/ai/platform"
           ]

    assert files[99453] == ["/Users/me/Library/kotlin/daemon"]
  end

  test "docker ps: Compose labels, and containers without them" do
    out =
      "20db434af14d\tapp-web-ca-dev-1\tapp-web-ca\tdev\t/Users/me/repo/.worktree/ca/app-web\t" <>
        "0.0.0.0:5576->5576/tcp, [::]:5576->5576/tcp\n" <>
        "e1da4f1714e2\tapp-agent-39bade74\t\t\t\t\n"

    assert Probe.parse_docker_ps(out) == [
             %{
               id: "20db434af14d",
               name: "app-web-ca-dev-1",
               project: "app-web-ca",
               service: "dev",
               working_dir: "/Users/me/repo/.worktree/ca/app-web",
               ports: [5576]
             },
             %{
               id: "e1da4f1714e2",
               name: "app-agent-39bade74",
               project: nil,
               service: nil,
               working_dir: nil,
               ports: []
             }
           ]
  end

  test "docker ps ports: published host ports, ranges, and a part it cannot read" do
    assert Probe.parse_ports("0.0.0.0:54892->5432/tcp, [::]:54892->5432/tcp") == [54892]
    assert Probe.parse_ports("0.0.0.0:8000-8002->8000-8002/tcp") == [8000, 8001, 8002]
    # Exposed only: no host port.
    assert Probe.parse_ports("5432/tcp") == []
    assert Probe.parse_ports("") == []
    assert Probe.parse_ports("odd->5432/tcp") == :unknown
  end

  test "lsof TCP: listening ports and established connections, with their direction" do
    out = """
    p28698
    f20
    n127.0.0.1:64909->127.0.0.1:54321
    TST=ESTABLISHED
    TQR=0
    f130
    n127.0.0.1:54321->127.0.0.1:64909
    TST=ESTABLISHED
    f131
    n*:11434
    TST=LISTEN
    p640
    f10
    n[::1]:7000
    TST=LISTEN
    f11
    n*:7000
    TST=LISTEN
    """

    assert Probe.parse_lsof_tcp(out) == %{
             listen: %{28698 => [11434], 640 => [7000]},
             conns: [
               %{pid: 28698, local_port: 64909, remote_host: "127.0.0.1", remote_port: 54321},
               %{pid: 28698, local_port: 54321, remote_host: "127.0.0.1", remote_port: 64909}
             ]
           }
  end

  test "docker stats: memory in use, in its own units" do
    out = "e1da4f1714e2\t28.46MiB / 2GiB\n20db434af14d\t1.289GiB / 5.784GiB\nabc\t512kB / 1GiB\n"

    assert Probe.parse_docker_stats(out) == %{
             "e1da4f1714e2" => round(28.46 * @mib),
             "20db434af14d" => round(1.289 * @gib),
             "abc" => 512 * 1024
           }
  end

  describe "collect/1" do
    setup do
      # Long enough that the quick probes answer on a loaded Mac.
      Application.put_env(:hq, :mem_probe_timeout_ms, 2_000)
      on_exit(fn -> Application.delete_env(:hq, :mem_probe_timeout_ms) end)
    end

    test "a probe that does not answer leaves a note, and the rest still comes back" do
      assert {:ok, facts} =
               Probe.collect(
                 pressure: fn -> {:ok, "warn"} end,
                 tree: fn -> {:ok, [{50, 1, "/usr/bin/top"}]} end,
                 footprints: fn -> {:ok, %{50 => 1024}} end,
                 containers: fn -> Process.sleep(:infinity) end,
                 swap_rate: fn -> raise "vm_stat broke" end
               )

      assert facts.system.pressure == "warn"
      assert [%{pid: 50, mem: 1024, comm: "/usr/bin/top"}] = facts.processes
      assert facts.containers == []
      assert "not measured: containers (no answer in 2 s)" in facts.notes
      assert "not measured: swap rate (vm_stat broke)" in facts.notes
    end
  end
end
