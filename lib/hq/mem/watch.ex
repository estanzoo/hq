defmodule Hq.Mem.Watch do
  @moduledoc """
  Watches the Mac's memory from inside the hq daemon, and alerts the person
  when processes are at risk of getting stuck. High use alone is not a
  reason: macOS fills memory on purpose.

  Every 10 s it takes the quick sample of `Hq.Mem.Probe.sample/0` and adds
  one JSON line to `~/.hq/mem.log`: pressure, free share, swap in use,
  swap-in and swap-out rates, and how long the sample took (a slow sample is
  itself a sign of a stalling Mac). The log keeps one older file and is
  capped in size.

  **Alert.** Memory pressure "critical" starts an episode and fires
  `Hq.Mem.Alert` at once; it fires again every 10 minutes while the episode
  lasts. One minute below critical ends the episode and clears the sidebar
  tokens. There is no "all clear" notification. Only the person gets the
  alert: no mail goes to orchestrators.

  **Logged only, for now.** Pressure "warn" with more than 100 MB/s of swap
  for 2 minutes is the second alert rule of the design. Its limit is not
  tested yet, so each log line says `would_alert` instead; the limit gets
  set from a few days of log.

  The watcher must never take the daemon down: `init/1` does nothing that
  can fail, the first tick comes one interval after start, every tick
  catches its own errors, and the alert runs in an unlinked process, one at
  a time, and is stopped after 90 s.
  """
  use GenServer
  require Logger

  @interval_ms 10_000
  @repeat_ms 10 * 60_000
  @quiet_ticks 6
  @swap_limit 100 * 1024 * 1024
  @swap_for_ms 120_000
  @test_tokens_ms 60_000
  @alert_timeout_ms 90_000
  @log_cap 10 * 1024 * 1024
  @mib 1024 * 1024

  # -- API ----------------------------------------------------------------------

  @doc """
  Options, all for tests: `:name`, `:interval_ms`, `:sample` (fun),
  `:alert` (fun of the reason, returns `Hq.Mem.Alert.fire/2`'s map),
  `:clear` (fun of a pane list), `:log` (path), `:log_cap` (bytes),
  `:tokens_file` (path),
  `:test_tokens_ms`, `:alert_timeout_ms`, and the rule settings `:repeat_ms`, `:quiet_ticks`,
  `:swap_limit`, `:swap_for_ms`.
  """
  def start_link(opts \\ []) do
    GenServer.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc """
  Fires the alert now, as a test, and waits for it. The tokens it sets are
  cleared after a minute, unless a real episode has started by then.
  """
  @spec test_alert(GenServer.server()) :: {:ok, map()} | {:error, map()}
  def test_alert(server \\ __MODULE__) do
    case GenServer.whereis(server) do
      nil ->
        {:error, %{"code" => "not_running", "message" => "the memory watcher is not running"}}

      pid ->
        GenServer.call(pid, :test_alert, 120_000)
    end
  end

  # -- the decision, pure -----------------------------------------------------------

  @doc false
  def config(opts) do
    %{
      repeat_ms: Keyword.get(opts, :repeat_ms, @repeat_ms),
      quiet_ticks: Keyword.get(opts, :quiet_ticks, @quiet_ticks),
      swap_limit: Keyword.get(opts, :swap_limit, @swap_limit),
      swap_for_ms: Keyword.get(opts, :swap_for_ms, @swap_for_ms)
    }
  end

  @doc false
  def initial, do: %{prev: nil, streak_ms: 0, episode: nil}

  @doc """
  One tick's decision. `rule` is the state between ticks, `sample` the
  quick sample and `now` a monotonic time in ms. Returns the new state, the
  action (`:alert`, `:end` or nil) and the facts for the log line.
  """
  @spec step(map(), map(), integer(), map()) :: {map(), :alert | :end | nil, map()}
  def step(rule, sample, now, cfg) do
    elapsed = if rule.prev, do: now - rule.prev.at, else: 0
    {swapin, swapout} = rates(rule.prev, sample[:vm], elapsed)

    high_swap =
      sample[:pressure] in ["warn", "critical"] and is_number(swapin) and
        swapin + swapout > cfg.swap_limit

    streak = if high_swap, do: rule.streak_ms + elapsed, else: 0
    critical = sample[:pressure] == "critical"
    ep = rule.episode

    {episode, action} =
      cond do
        critical and (ep == nil or now - ep.last_alert >= cfg.repeat_ms) ->
          {%{last_alert: now, quiet: 0}, :alert}

        critical ->
          {%{ep | quiet: 0}, nil}

        ep != nil and ep.quiet + 1 >= cfg.quiet_ticks ->
          {nil, :end}

        ep != nil ->
          {%{ep | quiet: ep.quiet + 1}, nil}

        true ->
          {nil, nil}
      end

    prev = if sample[:vm], do: Map.put(sample[:vm], :at, now), else: nil

    facts = %{
      swapin: swapin,
      swapout: swapout,
      would_alert: streak >= cfg.swap_for_ms
    }

    {%{rule | prev: prev, streak_ms: streak, episode: episode}, action, facts}
  end

  # Bytes per second between two vm_stat readings.
  defp rates(%{at: _} = a, %{} = b, elapsed) when elapsed > 0 do
    ins = b.swapins - a.swapins
    outs = b.swapouts - a.swapouts

    if ins >= 0 and outs >= 0 do
      {ins * b.page_size * 1000 / elapsed, outs * b.page_size * 1000 / elapsed}
    else
      {nil, nil}
    end
  end

  defp rates(_, _, _), do: {nil, nil}

  # -- GenServer ------------------------------------------------------------------

  @impl true
  def init(opts) do
    root = Application.get_env(:hq, :root, Path.expand("~/.hq"))

    state = %{
      rule: initial(),
      cfg: config(opts),
      interval: Keyword.get(opts, :interval_ms, @interval_ms),
      sample: Keyword.get(opts, :sample, &Hq.Mem.Probe.sample/0),
      alert: Keyword.get(opts, :alert, &Hq.Mem.Alert.fire/1),
      clear: Keyword.get(opts, :clear, &Hq.Mem.Alert.clear/1),
      log: Keyword.get(opts, :log, Path.join(root, "mem.log")),
      log_cap: Keyword.get(opts, :log_cap, @log_cap),
      tokens_file: Keyword.get(opts, :tokens_file, Path.join(root, "mem-tokens.json")),
      test_tokens_ms: Keyword.get(opts, :test_tokens_ms, @test_tokens_ms),
      alert_timeout_ms: Keyword.get(opts, :alert_timeout_ms, @alert_timeout_ms),
      # The running alert: %{ref, mon, pid, reason, from, timed_out}.
      running: nil,
      panes: []
    }

    # A crash on every tick then restarts the watcher at most once per
    # interval, well under the supervisor's limit of 3 in 5 s.
    Process.send_after(self(), :tick, state.interval)
    {:ok, state, {:continue, :clear_stale}}
  end

  # Tokens set before a restart of the daemon would stay in the sidebar.
  @impl true
  def handle_continue(:clear_stale, state) do
    guard(state, fn s ->
      panes = read_panes(s.tokens_file)
      if panes != [], do: spawn(fn -> s.clear.(panes) end)
      File.rm(s.tokens_file)
      s
    end)
    |> noreply()
  end

  @impl true
  def handle_info(:tick, state) do
    Process.send_after(self(), :tick, state.interval)
    guard(state, &tick/1) |> noreply()
  end

  def handle_info({:alert_result, ref, result}, %{running: %{ref: ref} = run} = state) do
    Process.demonitor(run.mon, [:flush])
    if run.from, do: GenServer.reply(run.from, {:ok, result})

    guard(%{state | running: nil}, fn s ->
      write_log(s, %{"event" => "alert_sent"} |> Map.merge(Map.drop(result, ["title"])))
      new = result["panes"] || []

      panes =
        cond do
          # A test only adds to what is there.
          run.reason == :test ->
            Enum.uniq(s.panes ++ new)

          # The episode ended while this alert ran: nothing should show.
          s.rule.episode == nil ->
            all = Enum.uniq(s.panes ++ new)
            if all != [], do: spawn(fn -> s.clear.(all) end)
            []

          # A real alert's list replaces the last one: a worker that
          # dropped below 1 GB loses its token.
          true ->
            stale = s.panes -- new
            if stale != [], do: spawn(fn -> s.clear.(stale) end)
            new
        end

      write_panes(s.tokens_file, panes)

      if run.reason == :test and new != [] do
        Process.send_after(self(), :clear_test_tokens, s.test_tokens_ms)
      end

      %{s | panes: panes}
    end)
    |> noreply()
  end

  def handle_info({:DOWN, mon, :process, _, why}, %{running: %{mon: mon} = run} = state) do
    message =
      if run.timed_out,
        do: "the alert did not finish in #{div(state.alert_timeout_ms, 1000)} s",
        else: "the alert failed"

    Logger.warning("hq: memory alert: #{message}: #{inspect(why)}")
    if run.from, do: GenServer.reply(run.from, {:error, %{"message" => message}})
    noreply(%{state | running: nil})
  end

  # An alert that hangs would block every later one, so it is stopped.
  def handle_info({:alert_timeout, ref}, %{running: %{ref: ref} = run} = state) do
    Process.exit(run.pid, :kill)
    noreply(%{state | running: %{run | timed_out: true}})
  end

  # A real episode owns the tokens; a test's go after a minute otherwise.
  def handle_info(:clear_test_tokens, state) do
    guard(state, fn s ->
      if s.rule.episode == nil and s.running == nil and s.panes != [] do
        panes = s.panes
        spawn(fn -> s.clear.(panes) end)
        write_panes(s.tokens_file, [])
        %{s | panes: []}
      else
        s
      end
    end)
    |> noreply()
  end

  def handle_info(_msg, state), do: noreply(state)

  @impl true
  def handle_call(:test_alert, _from, %{running: %{}} = state) do
    {:reply, {:error, %{"code" => "busy", "message" => "an alert is already running"}}, state}
  end

  def handle_call(:test_alert, from, state) do
    {:noreply, start_alert(state, :test, from)}
  end

  # -- tick ------------------------------------------------------------------------

  defp tick(state) do
    t0 = System.monotonic_time(:millisecond)
    sample = state.sample.()
    now = System.monotonic_time(:millisecond)
    {rule, action, facts} = step(state.rule, sample, now, state.cfg)

    write_log(state, %{
      "pressure" => sample[:pressure],
      "free_pct" => sample[:free_pct],
      "swap_used_mb" => mb(sample[:swap_used]),
      "swapin_mb_s" => mb(facts.swapin),
      "swapout_mb_s" => mb(facts.swapout),
      "sample_ms" => now - t0,
      "would_alert" => facts.would_alert,
      "event" => event(action)
    })

    state = %{state | rule: rule}

    case action do
      :alert ->
        if state.running, do: state, else: start_alert(state, :critical, nil)

      :end ->
        panes = state.panes
        if panes != [], do: spawn(fn -> state.clear.(panes) end)
        write_panes(state.tokens_file, [])
        %{state | panes: []}

      nil ->
        state
    end
  end

  defp event(:alert), do: "critical"
  defp event(:end), do: "episode_end"
  defp event(nil), do: nil

  defp start_alert(state, reason, from) do
    parent = self()
    ref = make_ref()
    alert = state.alert
    {pid, mon} = spawn_monitor(fn -> send(parent, {:alert_result, ref, alert.(reason)}) end)
    Process.send_after(self(), {:alert_timeout, ref}, state.alert_timeout_ms)

    %{
      state
      | running: %{ref: ref, mon: mon, pid: pid, reason: reason, from: from, timed_out: false}
    }
  end

  defp guard(state, fun) do
    fun.(state)
  rescue
    e ->
      Logger.warning("hq: memory watcher: #{Exception.message(e)}")
      state
  catch
    kind, reason ->
      Logger.warning("hq: memory watcher: #{Exception.format_banner(kind, reason)}")
      state
  end

  defp noreply(state), do: {:noreply, state}

  # -- files -------------------------------------------------------------------------

  defp write_log(%{log: path, log_cap: cap}, fields) do
    line =
      %{"t" => DateTime.utc_now() |> DateTime.truncate(:second) |> DateTime.to_iso8601()}
      |> Map.merge(fields)
      |> Map.reject(fn {_, v} -> is_nil(v) end)
      |> JSON.encode!()

    File.mkdir_p(Path.dirname(path))

    case File.stat(path) do
      {:ok, %{size: size}} when size >= cap -> File.rename(path, path <> ".1")
      _ -> :ok
    end

    File.write(path, [line, ?\n], [:append])
  end

  defp read_panes(path) do
    with {:ok, text} <- File.read(path),
         {:ok, panes} when is_list(panes) <- JSON.decode(text) do
      Enum.filter(panes, &is_binary/1)
    else
      _ -> []
    end
  end

  defp write_panes(path, []), do: File.rm(path)
  defp write_panes(path, panes), do: File.write(path, JSON.encode!(panes))

  defp mb(nil), do: nil
  defp mb(bytes), do: Float.round(bytes / @mib, 1)
end
