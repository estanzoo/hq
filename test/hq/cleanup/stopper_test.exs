defmodule Hq.Cleanup.StopperTest do
  # The real signal path, against child processes this test starts itself:
  # the test config pins the stopper's defaults to stand-ins, so every real
  # call here is passed in on purpose.
  use ExUnit.Case, async: true

  alias Hq.Cleanup.Stopper

  @real [
    identity: &Stopper.identities/1,
    signal: &Stopper.signal/2,
    term_wait_ms: 2_000,
    kill_wait_ms: 2_000,
    poll_ms: 20
  ]

  # A `sleep` child; with `ignore_term`, TERM is ignored (an ignored signal
  # stays ignored across exec).
  defp child!(ignore_term \\ false) do
    trap = if ignore_term, do: "trap '' TERM; ", else: ""

    port =
      Port.open({:spawn_executable, "/bin/sh"}, [
        :binary,
        :exit_status,
        args: ["-c", trap <> "exec /bin/sleep 30"]
      ])

    {:os_pid, pid} = Port.info(port, :os_pid)

    on_exit(fn ->
      System.cmd("/bin/kill", ["-KILL", Integer.to_string(pid)], stderr_to_stdout: true)
    end)

    # Wait until the shell has become `sleep`.
    assert Enum.any?(1..100, fn _ ->
             match?(%{^pid => %{comm: "/bin/sleep"}}, Stopper.identities([pid])) or
               (Process.sleep(10) && false)
           end)

    pid
  end

  defp alive?(pid), do: Map.has_key?(Stopper.identities([pid]), pid)

  test "a process that obeys TERM is stopped by it" do
    pid = child!()

    assert Stopper.stop_processes([%{pid: pid, comm: "/bin/sleep"}], @real) == %{
             pid => {:stopped, :term}
           }

    refute alive?(pid)
  end

  test "a process that ignores TERM is stopped by KILL after the wait" do
    pid = child!(true)
    opts = Keyword.put(@real, :term_wait_ms, 300)

    assert Stopper.stop_processes([%{pid: pid, comm: "/bin/sleep"}], opts) == %{
             pid => {:stopped, :kill}
           }

    refute alive?(pid)
  end

  test "a pid that runs another program than the plan saw is not signalled" do
    pid = child!()

    assert %{^pid => {:skipped, "pid " <> _}} =
             Stopper.stop_processes([%{pid: pid, comm: "/usr/bin/node"}], @real)

    assert alive?(pid)
  end

  test "a pid that is gone has ended; pid 1 and below are refused" do
    pid = child!()
    System.cmd("/bin/kill", ["-KILL", Integer.to_string(pid)])
    assert Stopper.wait_for_exit([pid], 2_000, @real) == []

    calls = :ets.new(:calls, [:public, :bag])
    signal = fn p, s -> :ets.insert(calls, {p, s}) && :ok end

    result =
      Stopper.stop_processes(
        [%{pid: pid, comm: "/bin/sleep"}, %{pid: 1, comm: "/sbin/launchd"}],
        Keyword.put(@real, :signal, signal)
      )

    assert result[pid] == :ended
    assert {:skipped, "not a process id hq signals"} = result[1]
    assert :ets.tab2list(calls) == []
  end

  test "a failing process check stops nothing" do
    calls = :ets.new(:calls, [:public, :bag])

    result =
      Stopper.stop_processes([%{pid: 4242, comm: "/bin/sleep"}],
        identity: fn _ -> raise "ps broke" end,
        signal: fn p, s -> :ets.insert(calls, {p, s}) && :ok end
      )

    assert result == %{4242 => {:skipped, "the process check failed: ps broke"}}
    assert :ets.tab2list(calls) == []
  end

  # Stand-ins: `alive` is the set of pids that run; `signal` decides per
  # call and may end the process.
  defp fake(alive, signal) do
    {:ok, state} = Agent.start_link(fn -> MapSet.new(alive) end)

    identity = fn pids ->
      Agent.get(state, fn set ->
        for pid <- pids,
            MapSet.member?(set, pid),
            into: %{},
            do: {pid, %{start: "t0", comm: "/bin/sleep"}}
      end)
    end

    end_it = fn pid -> Agent.update(state, &MapSet.delete(&1, pid)) end

    [
      identity: identity,
      signal: fn pid, sig -> signal.(pid, sig, end_it) end,
      term_wait_ms: 20,
      kill_wait_ms: 20,
      poll_ms: 5
    ]
  end

  test "a signal that fails is judged by a fresh look: ended, or failed" do
    item = [%{pid: 4242, comm: "/bin/sleep"}]

    # TERM fails because the process has just ended.
    gone = fake([4242], fn pid, "TERM", end_it -> end_it.(pid) && {:error, "No such process"} end)
    assert Stopper.stop_processes(item, gone) == %{4242 => :ended}

    # TERM fails and it still runs.
    stuck = fake([4242], fn _, "TERM", _ -> {:error, "Operation not permitted"} end)

    assert Stopper.stop_processes(item, stuck) == %{
             4242 => {:failed, "TERM failed: Operation not permitted"}
           }

    # TERM is ignored, then KILL fails and it still runs.
    no_kill =
      fake([4242], fn
        _, "TERM", _ -> :ok
        _, "KILL", _ -> {:error, "Operation not permitted"}
      end)

    assert Stopper.stop_processes(item, no_kill) == %{
             4242 => {:failed, "KILL failed: Operation not permitted"}
           }

    # A signal call that raises counts as a failed signal.
    raises = fake([4242], fn _, _, _ -> raise "kill is missing" end)

    assert Stopper.stop_processes(item, raises) == %{
             4242 => {:failed, "TERM failed: kill is missing"}
           }
  end

  test "ps output: a zombie counts as ended, and a path with spaces is kept whole" do
    out = """
      101 S    Wed Dec  2 09:15:44 2026     /Applications/Visual Studio Code.app/Contents/MacOS/Electron
      102 Z    Wed Dec  2 09:15:45 2026     (sleep)
    """

    assert Stopper.parse_identities(out) == %{
             101 => %{
               start: "Wed Dec  2 09:15:44 2026",
               comm: "/Applications/Visual Studio Code.app/Contents/MacOS/Electron"
             }
           }
  end

  test "compose down: each project once, and a failure or a crash is reported" do
    down = fn
      "ok-1" -> :ok
      "bad-1" -> {:error, "exited 1: no such project"}
      "boom-1" -> raise "docker broke"
    end

    assert Stopper.compose_down_all(["ok-1", "bad-1", "boom-1"], compose_down: down) == %{
             "ok-1" => :ok,
             "bad-1" => {:error, "exited 1: no such project"},
             "boom-1" => {:error, "docker broke"}
           }
  end
end
