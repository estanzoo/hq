defmodule Hq.Cleanup.Stopper do
  @moduledoc """
  Carries out the stop part of `hq cleanup --yes`. `Hq.Cleanup` decides what
  to stop; this module only does it, with these checks:

  - A process is signalled only while it is the process the plan saw: its
    executable is the one in the plan, and its start time stays the one
    read just before the first signal. A pid that is gone (or a zombie) has
    ended. Only pids above 1 are ever signalled.
  - TERM goes to every process at once. After one shared wait (10 s), KILL
    goes to each one that still runs.
  - `docker compose -p <name> down` runs from `/`, without the caller's
    COMPOSE_* variables, so no compose file or setting changes what it
    stops. It never gets `-v`: the volumes, and the data in them, stay.

  Each system call can be replaced through the options or the application
  env. The test config pins them to harmless stand-ins, so a test reaches a
  real process only when it passes the real functions itself.
  """

  @term_wait_ms 10_000
  @kill_wait_ms 3_000
  @poll_ms 200
  @compose_timeout_ms 180_000

  @type identity :: %{start: String.t(), comm: String.t()}
  @type outcome ::
          {:stopped, :term | :kill}
          | :ended
          | {:skipped, String.t()}
          | {:failed, String.t()}

  # -- processes ------------------------------------------------------------------

  @doc """
  Stops each `%{pid: pid, comm: executable}` and returns `pid => outcome`.
  Options: `:identity`, `:signal`, `:term_wait_ms`, `:kill_wait_ms`,
  `:poll_ms`.
  """
  @spec stop_processes([%{pid: integer(), comm: String.t()}], keyword()) :: %{
          integer() => outcome()
        }
  def stop_processes(items, opts \\ [])
  def stop_processes([], _opts), do: %{}

  def stop_processes(items, opts) do
    identity = opt(opts, :identity, :cleanup_identity, &identities/1)
    signal = opt(opts, :signal, :cleanup_signal, &signal/2)
    poll = opt(opts, :poll_ms, :cleanup_poll_ms, @poll_ms)

    pids = Enum.map(items, & &1.pid)

    case read(identity, pids) do
      {:ok, now} ->
        stop_read(items, now, identity, signal, poll, opts)

      {:error, why} ->
        Map.new(items, &{&1.pid, {:skipped, "the process check failed: #{why}"}})
    end
  end

  defp stop_read(items, now, identity, signal, poll, opts) do
    {live, early} =
      Enum.reduce(items, {%{}, %{}}, fn %{pid: pid, comm: comm}, {live, early} ->
        cond do
          not (is_integer(pid) and pid > 1) ->
            {live, Map.put(early, pid, {:skipped, "not a process id hq signals"})}

          now[pid] == nil ->
            {live, Map.put(early, pid, :ended)}

          now[pid].comm != comm ->
            why = "pid #{pid} now runs #{Hq.Mem.display_name(now[pid].comm)}"
            {live, Map.put(early, pid, {:skipped, why})}

          true ->
            {Map.put(live, pid, now[pid].start), early}
        end
      end)

    {term_sent, term_err} = send_all(live, "TERM", signal)
    term_wait = opt(opts, :term_wait_ms, :cleanup_term_wait_ms, @term_wait_ms)
    after_term = wait_gone(term_sent, identity, term_wait, poll)

    {kill_sent, kill_err} = send_all(after_term, "KILL", signal)
    kill_wait = opt(opts, :kill_wait_ms, :cleanup_kill_wait_ms, @kill_wait_ms)
    after_kill = wait_gone(kill_sent, identity, kill_wait, poll)

    # A signal that could not be sent says nothing by itself: the process
    # may have just ended. A fresh look decides.
    running = still_running(Map.take(live, Map.keys(term_err) ++ Map.keys(kill_err)), identity)

    outcomes =
      for {pid, _start} <- live, into: %{} do
        outcome =
          cond do
            Map.has_key?(term_err, pid) and MapSet.member?(running, pid) ->
              {:failed, "TERM failed: #{term_err[pid]}"}

            Map.has_key?(term_err, pid) ->
              :ended

            Map.has_key?(kill_err, pid) and MapSet.member?(running, pid) ->
              {:failed, "KILL failed: #{kill_err[pid]}"}

            Map.has_key?(kill_err, pid) ->
              {:stopped, :term}

            Map.has_key?(after_kill, pid) ->
              {:failed, "still runs after a forced stop (KILL)"}

            Map.has_key?(after_term, pid) ->
              {:stopped, :kill}

            true ->
              {:stopped, :term}
          end

        {pid, outcome}
      end

    Map.merge(early, outcomes)
  end

  # The pids of `live` (pid => start) that still run with the same start
  # time. When the check fails, all of them count as running.
  defp still_running(live, _identity) when map_size(live) == 0, do: MapSet.new()

  defp still_running(live, identity) do
    case read(identity, Map.keys(live)) do
      {:ok, now} ->
        for {pid, start} <- live, match?(%{start: ^start}, now[pid]), into: MapSet.new(), do: pid

      {:error, _} ->
        MapSet.new(Map.keys(live))
    end
  end

  @doc """
  Waits up to `timeout_ms` for `pids` to end. Returns the pids that still
  run.
  """
  @spec wait_for_exit([integer()], non_neg_integer(), keyword()) :: [integer()]
  def wait_for_exit(pids, timeout_ms, opts \\ [])
  def wait_for_exit([], _timeout_ms, _opts), do: []

  def wait_for_exit(pids, timeout_ms, opts) do
    identity = opt(opts, :identity, :cleanup_identity, &identities/1)
    poll = opt(opts, :poll_ms, :cleanup_poll_ms, @poll_ms)

    case read(identity, pids) do
      {:ok, now} when map_size(now) == 0 ->
        []

      {:ok, now} ->
        live = Map.new(now, fn {pid, id} -> {pid, id.start} end)
        live |> wait_gone(identity, timeout_ms, poll) |> Map.keys() |> Enum.sort()

      {:error, _} ->
        Enum.sort(pids)
    end
  end

  # Sends `sig` to each pid. Returns the pids it reached (pid => start) and,
  # for the others, why not.
  defp send_all(live, sig, signal) do
    Enum.reduce(live, {%{}, %{}}, fn {pid, start}, {sent, failed} ->
      case send_one(signal, pid, sig) do
        :ok -> {Map.put(sent, pid, start), failed}
        {:error, why} -> {sent, Map.put(failed, pid, why)}
      end
    end)
  end

  defp send_one(signal, pid, sig) do
    case signal.(pid, sig) do
      :ok -> :ok
      {:error, why} -> {:error, why}
      other -> {:error, "unexpected answer #{inspect(other)}"}
    end
  rescue
    e -> {:error, Exception.message(e)}
  end

  # Polls until every pid has ended (gone, a zombie, or a new process with
  # another start time) or the time is up. Returns those that still run.
  defp wait_gone(live, _identity, _timeout, _poll) when map_size(live) == 0, do: %{}

  defp wait_gone(live, identity, timeout, poll) do
    deadline = System.monotonic_time(:millisecond) + timeout
    wait_loop(live, identity, deadline, poll)
  end

  defp wait_loop(live, identity, deadline, poll) do
    still =
      case read(identity, Map.keys(live)) do
        {:ok, now} -> Map.filter(live, fn {pid, start} -> match?(%{start: ^start}, now[pid]) end)
        {:error, _} -> live
      end

    cond do
      still == %{} ->
        %{}

      System.monotonic_time(:millisecond) >= deadline ->
        still

      true ->
        Process.sleep(poll)
        wait_loop(still, identity, deadline, poll)
    end
  end

  # A reader that fails gives an error, never an empty map: the callers then
  # count every pid as still running, so a failure never looks like a
  # stopped process.
  defp read(identity, pids) do
    case identity.(pids) do
      %{} = map -> {:ok, map}
      other -> {:error, "unexpected answer #{inspect(other)}"}
    end
  rescue
    e -> {:error, Exception.message(e)}
  end

  @doc """
  `ps` for `pids`: `pid => %{start, comm}`. A pid that is gone, or a zombie,
  is not in the map.
  """
  @spec identities([integer()]) :: %{integer() => identity()}
  def identities([]), do: %{}

  def identities(pids) do
    list = pids |> Enum.filter(&(is_integer(&1) and &1 > 0)) |> Enum.join(",")

    case System.find_executable("ps") do
      nil ->
        raise "ps is not on the daemon's PATH"

      ps ->
        # ps exits 1 when some pid is gone; what it printed is still good.
        {out, _} = System.cmd(ps, ["-ww", "-o", "pid=,stat=,lstart=,comm=", "-p", list])
        parse_identities(out)
    end
  end

  @doc "`ps -o pid=,stat=,lstart=,comm=` output: pid => %{start, comm}."
  @spec parse_identities(String.t()) :: %{integer() => identity()}
  def parse_identities(out) do
    for line <- String.split(out, "\n"),
        [_, pid, stat, start, comm] <-
          [Regex.run(~r/^\s*(\d+)\s+(\S+)\s+(\S+\s+\S+\s+\d+\s+\S+\s+\d+)\s+(.+)$/, line)],
        not String.starts_with?(stat, "Z"),
        into: %{} do
      {String.to_integer(pid), %{start: start, comm: String.trim_trailing(comm)}}
    end
  end

  @doc "Sends `sig` (\"TERM\" or \"KILL\") to one pid above 1."
  @spec signal(integer(), String.t()) :: :ok | {:error, String.t()}
  def signal(pid, sig) when is_integer(pid) and pid > 1 and sig in ["TERM", "KILL"] do
    case System.cmd("/bin/kill", ["-" <> sig, Integer.to_string(pid)], stderr_to_stdout: true) do
      {_, 0} -> :ok
      {out, _} -> {:error, first_line(out)}
    end
  end

  def signal(pid, sig), do: {:error, "refused: #{sig} to #{inspect(pid)}"}

  # -- Compose projects -------------------------------------------------------------

  @doc """
  Runs `docker compose -p <name> down` for each name, at most 4 at a time.
  Returns `name => :ok | {:error, why}`. Options: `:compose_down`.
  """
  @spec compose_down_all([String.t()], keyword()) :: %{String.t() => :ok | {:error, String.t()}}
  def compose_down_all(names, opts \\ [])
  def compose_down_all([], _opts), do: %{}

  def compose_down_all(names, opts) do
    down = opt(opts, :compose_down, :cleanup_compose_down, &compose_down/1)

    names
    |> Task.async_stream(fn name -> {name, run_down(down, name)} end,
      max_concurrency: 4,
      timeout: :infinity,
      ordered: true
    )
    |> Map.new(fn {:ok, pair} -> pair end)
  end

  defp run_down(down, name) do
    case down.(name) do
      :ok -> :ok
      {:error, why} -> {:error, why}
      other -> {:error, "unexpected answer #{inspect(other)}"}
    end
  rescue
    e -> {:error, Exception.message(e)}
  end

  @doc "`docker compose -p <name> down`, from `/`, without COMPOSE_* variables."
  @spec compose_down(String.t()) :: :ok | {:error, String.t()}
  def compose_down(name) do
    case System.find_executable("docker") do
      nil ->
        {:error, "docker is not on the daemon's PATH"}

      docker ->
        unset = for {k, _} <- System.get_env(), String.starts_with?(k, "COMPOSE_"), do: {k, nil}

        task =
          Task.async(fn ->
            System.cmd(docker, ["compose", "-p", name, "down"],
              cd: "/",
              env: unset,
              stderr_to_stdout: true
            )
          end)

        timeout = Application.get_env(:hq, :cleanup_compose_timeout_ms, @compose_timeout_ms)

        case Task.yield(task, timeout) || Task.shutdown(task, :brutal_kill) do
          {:ok, {_, 0}} -> :ok
          {:ok, {out, code}} -> {:error, "exited #{code}: #{first_line(out)}"}
          nil -> {:error, "did not finish in #{div(timeout, 1000)} s"}
        end
    end
  end

  # -- helpers ------------------------------------------------------------------------

  defp opt(opts, key, env_key, default),
    do: Keyword.get_lazy(opts, key, fn -> Application.get_env(:hq, env_key, default) end)

  defp first_line(out) do
    out |> String.split("\n", trim: true) |> List.first("no output") |> String.slice(0, 120)
  end
end
