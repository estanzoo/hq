defmodule Hq.Mem.WatchTest do
  # The decision is a pure function and is tested tick by tick. The process
  # tests use fakes for the sample, the alert and the token clearing, and a
  # temporary folder for the log: nothing here shows a notification, touches
  # a Herdr pane or writes to ~/.hq.
  use ExUnit.Case, async: true

  import ExUnit.CaptureLog

  alias Hq.Mem.Watch

  @mib 1024 * 1024
  @page 16384

  defp cfg(over \\ []) do
    Watch.config(Keyword.merge([repeat_ms: 600_000, quiet_ticks: 3, swap_for_ms: 30_000], over))
  end

  # A sample whose swap counters have moved `in_mb` and `out_mb` since `base`.
  defp sample(pressure, {ins, outs} \\ {0, 0}) do
    %{
      pressure: pressure,
      free_pct: 30,
      swap_used: 10 * @mib,
      vm: %{page_size: @page, swapins: ins, swapouts: outs}
    }
  end

  defp pages(mb), do: div(mb * @mib, @page)

  # Runs samples through step/4, 10 s apart, and returns each tick's action
  # and facts.
  defp run(samples, cfg) do
    {_, out} =
      Enum.reduce(Enum.with_index(samples), {Watch.initial(), []}, fn {s, i}, {rule, acc} ->
        {rule, action, facts} = Watch.step(rule, s, i * 10_000, cfg)
        {rule, acc ++ [{action, facts}]}
      end)

    out
  end

  describe "step/4" do
    test "critical alerts at once, then again only after the repeat time" do
      actions =
        ["warn", "critical", "critical", "critical"]
        |> Enum.map(&sample/1)
        |> run(cfg(repeat_ms: 20_000))
        |> Enum.map(&elem(&1, 0))

      assert actions == [nil, :alert, nil, :alert]
    end

    test "an episode ends after the quiet ticks below critical, not before" do
      actions =
        ["critical", "warn", "warn", "warn", "warn"]
        |> Enum.map(&sample/1)
        |> run(cfg())
        |> Enum.map(&elem(&1, 0))

      assert actions == [:alert, nil, nil, :end, nil]
    end

    test "warn and critical in turns stay one episode with one alert" do
      actions =
        ["critical", "warn", "critical", "warn", "critical"]
        |> Enum.map(&sample/1)
        |> run(cfg())
        |> Enum.map(&elem(&1, 0))

      assert actions == [:alert, nil, nil, nil, nil]
    end

    test "swap rates come from the counters of the tick before, in bytes per second" do
      [{_, first}, {_, second}] =
        run([sample("warn", {0, 0}), sample("warn", {pages(50), pages(150)})], cfg())

      assert first.swapin == nil
      assert_in_delta second.swapin, 5 * @mib, 1
      assert_in_delta second.swapout, 15 * @mib, 1
    end

    test "no rate without counters, or when the counters go back" do
      no_vm = %{sample("warn") | vm: nil}
      [_, {_, facts}] = run([sample("warn", {10, 10}), no_vm], cfg())
      assert facts.swapin == nil

      [_, {_, facts}] = run([sample("warn", {10, 10}), sample("warn", {5, 10})], cfg())
      assert facts.swapin == nil
    end

    test "the swap rule says would_alert after the limit holds long enough, and resets" do
      # 120 MB per 10 s tick = 12 MB/s; the limit here is 10 MB/s for 30 s.
      counters = fn n -> {pages(60 * n), pages(60 * n)} end

      facts =
        [
          sample("warn", counters.(0)),
          sample("warn", counters.(1)),
          sample("warn", counters.(2)),
          sample("warn", counters.(3)),
          sample("normal", counters.(4)),
          sample("warn", counters.(5))
        ]
        |> run(cfg(swap_limit: 10 * @mib))
        |> Enum.map(&elem(&1, 1).would_alert)

      assert facts == [false, false, false, true, false, false]
    end

    test "normal pressure does nothing" do
      assert [{nil, %{would_alert: false}}] = run([sample("normal")], cfg())
    end
  end

  # -- the process -----------------------------------------------------------------

  setup do
    dir = Path.join(System.tmp_dir!(), "hq-watch-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)

    {:ok, samples} = Agent.start_link(fn -> [] end)
    me = self()

    opts = [
      name: nil,
      # Ticks come only from the test.
      interval_ms: 3_600_000,
      quiet_ticks: 2,
      log: Path.join(dir, "mem.log"),
      tokens_file: Path.join(dir, "mem-tokens.json"),
      sample: fn ->
        Agent.get_and_update(samples, fn
          [s] -> {s, [s]}
          [s | rest] -> {s, rest}
          [] -> {sample("normal"), []}
        end)
      end,
      clear: fn panes -> send(me, {:cleared, panes}) end,
      alert: fn reason ->
        send(me, {:alert, reason})
        %{"title" => "t", "body" => "b", "panes" => ["w1:p1", "w2:p1"]}
      end
    ]

    %{dir: dir, opts: opts, samples: samples}
  end

  defp start(opts) do
    {:ok, pid} = GenServer.start_link(Watch, opts)
    on_exit(fn -> if Process.alive?(pid), do: GenServer.stop(pid) end)
    pid
  end

  defp feed(samples, list), do: Agent.update(samples, fn _ -> list end)

  defp tick(pid) do
    send(pid, :tick)
    :sys.get_state(pid)
  end

  defp idle(pid) do
    Enum.find_value(1..100, fn _ ->
      state = :sys.get_state(pid)
      if state.running == nil, do: state, else: Process.sleep(10) && nil
    end)
  end

  defp log_lines(dir) do
    dir
    |> Path.join("mem.log")
    |> File.read!()
    |> String.split("\n", trim: true)
    |> Enum.map(&JSON.decode!/1)
  end

  test "each tick logs one line, and warn alone sends nothing", ctx do
    feed(ctx.samples, [sample("warn", {0, 0}), sample("warn", {pages(10), 0})])
    pid = start(ctx.opts)
    tick(pid)
    tick(pid)

    [first, second] = log_lines(ctx.dir)
    assert first["pressure"] == "warn"
    assert first["free_pct"] == 30
    assert first["swap_used_mb"] == 10.0
    assert is_integer(first["sample_ms"])
    refute Map.has_key?(first, "swapin_mb_s")
    assert second["swapin_mb_s"] > 0
    assert second["would_alert"] == false
    refute_received {:alert, _}
  end

  test "critical alerts once, keeps the tokens, and clears them when the episode ends", ctx do
    feed(ctx.samples, [sample("critical"), sample("critical"), sample("warn")])
    pid = start(ctx.opts)

    tick(pid)
    assert_receive {:alert, :critical}
    assert idle(pid).panes == ["w1:p1", "w2:p1"]
    assert File.read!(ctx.opts[:tokens_file]) |> JSON.decode!() == ["w1:p1", "w2:p1"]

    tick(pid)
    refute_received {:alert, _}

    tick(pid)
    refute_received {:cleared, _}
    tick(pid)
    assert_receive {:cleared, ["w1:p1", "w2:p1"]}
    refute File.exists?(ctx.opts[:tokens_file])

    events = ctx.dir |> log_lines() |> Enum.map(& &1["event"]) |> Enum.reject(&is_nil/1)
    assert events == ["critical", "alert_sent", "episode_end"]
  end

  test "a sample that raises is logged and the watcher keeps going", ctx do
    pid = start(Keyword.put(ctx.opts, :sample, fn -> raise "sysctl broke" end))

    log = capture_log(fn -> tick(pid) end)
    assert log =~ "memory watcher: sysctl broke"
    assert Process.alive?(pid)
  end

  test "an alert that crashes leaves the watcher running, and a test alert says so", ctx do
    pid = start(Keyword.put(ctx.opts, :alert, fn _ -> raise "osascript broke" end))

    capture_log(fn ->
      assert {:error, %{"message" => "the alert failed"}} = Watch.test_alert(pid)
    end)

    assert Process.alive?(pid)
    assert idle(pid).running == nil
  end

  test "an alert that hangs is stopped, so later alerts can run", ctx do
    hang = fn _ -> Process.sleep(:infinity) end
    pid = start(ctx.opts |> Keyword.put(:alert, hang) |> Keyword.put(:alert_timeout_ms, 50))

    capture_log(fn ->
      assert {:error, %{"message" => "the alert did not finish in 0 s"}} = Watch.test_alert(pid)
    end)

    assert idle(pid).running == nil
    assert Process.alive?(pid)
  end

  test "an alert that finishes after its episode ended leaves no token behind", ctx do
    me = self()

    slow = fn reason ->
      send(me, {:alert, reason, self()})
      receive do: (:go -> :ok)
      %{"title" => "t", "body" => "b", "panes" => ["w1:p1"]}
    end

    feed(ctx.samples, [sample("critical"), sample("warn")])
    pid = start(Keyword.put(ctx.opts, :alert, slow))

    tick(pid)
    assert_receive {:alert, :critical, alert_pid}
    # quiet_ticks is 2: two ticks below critical end the episode.
    tick(pid)
    tick(pid)
    assert :sys.get_state(pid).rule.episode == nil

    send(alert_pid, :go)
    assert_receive {:cleared, ["w1:p1"]}
    assert idle(pid).panes == []
    refute File.exists?(ctx.opts[:tokens_file])
  end

  test "tokens left by an earlier daemon are cleared at start", ctx do
    File.write!(ctx.opts[:tokens_file], JSON.encode!(["w9:p1"]))
    pid = start(ctx.opts)
    :sys.get_state(pid)

    assert_receive {:cleared, ["w9:p1"]}
    refute File.exists?(ctx.opts[:tokens_file])
  end

  test "a test alert's tokens go after a while when no episode runs", ctx do
    pid = start(Keyword.put(ctx.opts, :test_tokens_ms, 50))

    assert {:ok, %{"panes" => ["w1:p1", "w2:p1"]}} = Watch.test_alert(pid)
    assert_receive {:alert, :test}
    assert_receive {:cleared, ["w1:p1", "w2:p1"]}, 1_000
    assert idle(pid).panes == []
  end

  test "the log keeps one older file when it reaches its cap", ctx do
    pid = start(Keyword.put(ctx.opts, :log_cap, 100))
    for _ <- 1..3, do: tick(pid)

    assert File.exists?(Path.join(ctx.dir, "mem.log.1"))
    assert length(log_lines(ctx.dir)) < 3
  end
end
