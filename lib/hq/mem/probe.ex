defmodule Hq.Mem.Probe do
  @moduledoc """
  Reads the facts `Hq.Mem` needs from the system: memory pressure, swap,
  each process's memory, parent and folder, and each running container.

  The probes run when the Mac is at its slowest (an `hq mem` during heavy
  swapping), so they run in parallel and each one has a time limit. A probe
  that fails or runs out of time leaves its part empty and adds a note; the
  rest of the table still comes back.

  macOS only for now. The parsers are public so that tests can feed them
  captured command output.
  """

  @timeout_ms 25_000
  @rate_interval_ms 1_000

  @type t :: %{
          system: map(),
          processes: [map()],
          cwds: %{integer() => String.t()},
          containers: [map()],
          notes: [String.t()]
        }

  @doc """
  Runs the probes and returns what they found. `probes` replaces the
  default set (a keyword list of name => function), for tests.
  """
  @spec collect(keyword() | nil) :: {:ok, t()} | {:error, map()}
  def collect(probes \\ nil) do
    case :os.type() do
      {:unix, :darwin} ->
        {:ok, collect_darwin(probes || default_probes())}

      _ ->
        {:error, %{"code" => "unsupported", "message" => "hq mem works only on macOS for now"}}
    end
  end

  defp default_probes do
    for key <- [:pressure, :swap_used, :swap_rate, :footprints, :tree, :args, :cwds, :containers],
        do: {key, probe_fun(key)}
  end

  defp probe_fun(:pressure), do: &pressure/0
  defp probe_fun(:swap_used), do: &swap_used/0
  defp probe_fun(:swap_rate), do: &swap_rate/0
  defp probe_fun(:footprints), do: &footprints/0
  defp probe_fun(:tree), do: &process_tree/0
  defp probe_fun(:args), do: &process_args/0
  defp probe_fun(:cwds), do: &cwds/0
  defp probe_fun(:containers), do: &containers/0
  defp probe_fun(:docker_ps), do: &docker_ps/0
  defp probe_fun(:tcp), do: &tcp/0

  @doc """
  Runs the named probes in parallel, each with the time limit, and returns
  key => `{:ok, value}`, `{:note, text}` or `:timeout`. `hq cleanup` uses
  it: a probe that did not answer must keep things, so it needs to know
  which one.
  """
  @spec run_probes([atom()]) :: %{atom() => {:ok, term()} | {:note, String.t()} | :timeout}
  def run_probes(keys), do: run_all(Enum.map(keys, &{&1, probe_fun(&1)}), timeout_ms())

  defp collect_darwin(probes) do
    results = run_all(probes, timeout_ms())

    notes =
      Enum.flat_map(probes, fn {key, _} ->
        case results[key] do
          {:ok, _} -> []
          {:note, note} -> [note]
          :timeout -> ["not measured: #{label(key)} (no answer in #{duration(timeout_ms())})"]
        end
      end)

    value = fn key, default ->
      case results[key] do
        {:ok, v} -> v
        _ -> default
      end
    end

    footprints = value.(:footprints, %{})
    args = value.(:args, %{})

    processes =
      for {pid, ppid, comm} <- value.(:tree, []) do
        %{
          pid: pid,
          ppid: ppid,
          comm: comm,
          args: Map.get(args, pid, comm),
          mem: Map.get(footprints, pid, 0)
        }
      end

    %{
      system: %{
        pressure: value.(:pressure, nil),
        swap_used: value.(:swap_used, nil),
        swap_rate: value.(:swap_rate, nil)
      },
      processes: processes,
      cwds: value.(:cwds, %{}),
      containers: value.(:containers, []),
      notes: notes
    }
  end

  defp label(:footprints), do: "process memory"
  defp label(:tree), do: "processes"
  defp label(:args), do: "process names"
  defp label(:cwds), do: "process folders"
  defp label(:containers), do: "containers"
  defp label(:swap_rate), do: "swap rate"
  defp label(:swap_used), do: "swap"
  defp label(:pressure), do: "memory pressure"
  defp label(:docker_ps), do: "containers"
  defp label(:tcp), do: "connections"

  defp duration(ms) when ms < 1000, do: "#{ms} ms"
  defp duration(ms), do: "#{div(ms, 1000)} s"

  defp timeout_ms, do: Application.get_env(:hq, :mem_probe_timeout_ms, @timeout_ms)

  # Each probe runs in its own task. A probe that is still running at the
  # time limit is killed; its command may finish on its own a little later.
  defp run_all(probes, timeout) do
    tasks = for {key, fun} <- probes, do: {key, Task.async(fn -> guarded(key, fun) end)}

    results = Task.yield_many(Enum.map(tasks, &elem(&1, 1)), timeout)

    Enum.zip_with(tasks, results, fn {key, _}, {task, res} ->
      case res do
        {:ok, value} ->
          {key, value}

        nil ->
          Task.shutdown(task, :brutal_kill)
          {key, :timeout}

        {:exit, reason} ->
          {key, {:note, "not measured: #{label(key)} (#{inspect(reason)})"}}
      end
    end)
    |> Map.new()
  end

  # Task.async links the task to the caller, so a probe that raises would
  # take the whole request down; it becomes a note instead.
  defp guarded(key, fun) do
    fun.()
  rescue
    e -> {:note, "not measured: #{label(key)} (#{Exception.message(e)})"}
  end

  # -- probes ------------------------------------------------------------------

  defp pressure do
    with {:ok, out} <- cmd("sysctl", ["-n", "kern.memorystatus_vm_pressure_level"]),
         level when level != nil <- parse_pressure(out) do
      {:ok, level}
    else
      _ -> {:note, "not measured: memory pressure"}
    end
  end

  defp swap_used do
    with {:ok, out} <- cmd("sysctl", ["-n", "vm.swapusage"]),
         used when used != nil <- parse_swapusage(out) do
      {:ok, used}
    else
      _ -> {:note, "not measured: swap"}
    end
  end

  # Bytes moved between memory and disk per second, over a short interval.
  defp swap_rate do
    with {:ok, a} <- cmd("vm_stat", []),
         :ok <- Process.sleep(@rate_interval_ms),
         {:ok, b} <- cmd("vm_stat", []),
         %{} = first <- parse_vm_stat(a),
         %{} = second <- parse_vm_stat(b) do
      pages = second.swapins + second.swapouts - first.swapins - first.swapouts
      {:ok, round(max(pages, 0) * second.page_size * 1000 / @rate_interval_ms)}
    else
      _ -> {:note, "not measured: swap rate"}
    end
  end

  defp footprints do
    case cmd("top", ["-l", "1", "-stats", "pid,mem"]) do
      {:ok, out} -> {:ok, parse_top(out)}
      _ -> {:note, "not measured: process memory"}
    end
  end

  defp process_tree do
    case cmd("ps", ["-axww", "-o", "pid=,ppid=,comm="]) do
      {:ok, out} -> {:ok, parse_ps_tree(out)}
      _ -> {:note, "not measured: processes"}
    end
  end

  defp process_args do
    case cmd("ps", ["-axww", "-o", "pid=,args="]) do
      {:ok, out} -> {:ok, parse_ps_args(out)}
      _ -> {:note, "not measured: process names"}
    end
  end

  # lsof exits 1 and prints warnings when it cannot read some processes;
  # what it printed is still good, and the parser skips the warnings.
  defp cwds do
    if path = System.find_executable("lsof") do
      {out, _status} = System.cmd(path, ["-d", "cwd", "-Fpn"], stderr_to_stdout: true)
      {:ok, parse_lsof(out)}
    else
      {:note, "not measured: process folders"}
    end
  end

  @doc """
  The files each of `pids` has open: pid => [path]. Used only for the few
  large build processes that no other rule placed, so it stays quick.
  """
  @spec open_files([integer()]) :: %{integer() => [String.t()]}
  def open_files([]), do: %{}

  def open_files(pids) do
    with path when is_binary(path) <- System.find_executable("lsof"),
         task =
           Task.async(fn ->
             System.cmd(path, ["-p", Enum.join(pids, ","), "-Fpn"], stderr_to_stdout: true)
           end),
         {:ok, {out, _}} <- Task.yield(task, timeout_ms()) || Task.shutdown(task, :brutal_kill) do
      parse_lsof_files(out)
    else
      _ -> %{}
    end
  end

  @sample_timeout_ms 5_000

  @doc """
  The quick reads the memory watcher takes every few seconds: two commands,
  each with a time limit of 5 s. A value that is not read is nil.

  - `pressure`: "normal", "warn" or "critical";
  - `free_pct`: the share of memory that macOS counts as free;
  - `swap_used`: bytes of swap in use;
  - `vm`: the page size and the swap-in and swap-out counters, for a rate.
  """
  @spec sample() :: map()
  def sample do
    names = ["kern.memorystatus_vm_pressure_level", "kern.memorystatus_level", "vm.swapusage"]

    # sysctl exits non-zero when one name is unknown, but still prints the
    # others, so its output is read either way.
    sys =
      case timed_cmd("sysctl", names) do
        {_, out} when is_binary(out) -> parse_sysctl(out)
        _ -> %{}
      end

    vm =
      case timed_cmd("vm_stat", []) do
        {:ok, out} -> parse_vm_stat(out)
        _ -> nil
      end

    %{
      pressure: sys[:pressure],
      free_pct: sys[:free_pct],
      swap_used: sys[:swap_used],
      vm: vm
    }
  end

  defp timed_cmd(bin, args) do
    task =
      Task.async(fn ->
        try do
          cmd(bin, args)
        catch
          kind, reason -> {:error, Exception.format_banner(kind, reason)}
        end
      end)

    case Task.yield(task, @sample_timeout_ms) || Task.shutdown(task, :brutal_kill) do
      {:ok, result} -> result
      _ -> {:error, :timeout}
    end
  end

  @doc "`sysctl` (without -n) for the names `sample/0` reads: one `name: value` per line."
  @spec parse_sysctl(String.t()) :: map()
  def parse_sysctl(out) do
    for line <- String.split(out, "\n", trim: true),
        [name, value] <- [String.split(line, ": ", parts: 2)],
        reduce: %{} do
      acc ->
        case name do
          "kern.memorystatus_vm_pressure_level" -> Map.put(acc, :pressure, parse_pressure(value))
          "kern.memorystatus_level" -> Map.put(acc, :free_pct, int_or_nil(value))
          "vm.swapusage" -> Map.put(acc, :swap_used, parse_swapusage(value))
          _ -> acc
        end
    end
  end

  defp int_or_nil(text) do
    case Integer.parse(String.trim(text)) do
      {n, ""} -> n
      _ -> nil
    end
  end

  # No docker on PATH means no containers to count, not a missing measure.
  defp containers do
    with {:ok, list} <- docker_ps(),
         {:ok, stats} <- docker_stats(list) do
      mem = parse_docker_stats(stats)
      {:ok, for(c <- list, Map.has_key?(mem, c.id), do: Map.put(c, :mem, mem[c.id]))}
    end
  end

  defp docker_stats([]), do: {:ok, ""}

  defp docker_stats(_list) do
    case cmd("docker", ["stats", "--no-stream", "--format", "{{.ID}}\t{{.MemUsage}}"]) do
      {:ok, out} -> {:ok, out}
      {:error, out} -> {:note, "not measured: containers (#{first_line(out)})"}
    end
  end

  @ps_format "{{.ID}}\t{{.Names}}\t{{.Label \"com.docker.compose.project\"}}\t" <>
               "{{.Label \"com.docker.compose.service\"}}\t" <>
               "{{.Label \"com.docker.compose.project.working_dir\"}}\t{{.Ports}}"

  # Every running container, also one `docker stats` would not report.
  defp docker_ps do
    if System.find_executable("docker") do
      case cmd("docker", ["ps", "--format", @ps_format]) do
        {:ok, out} -> {:ok, parse_docker_ps(out)}
        {:error, out} -> {:note, "not measured: containers (#{first_line(out)})"}
      end
    else
      {:ok, []}
    end
  end

  # Every TCP socket: who listens on which port, and who is connected where.
  # lsof exits 1 when it cannot read some processes; its output is still good.
  defp tcp do
    if path = System.find_executable("lsof") do
      {out, _status} = System.cmd(path, ["-nP", "-iTCP", "-FpnT"], stderr_to_stdout: true)
      {:ok, parse_lsof_tcp(out)}
    else
      {:note, "not measured: connections (no lsof)"}
    end
  end

  defp cmd(bin, args) do
    case System.find_executable(bin) do
      nil ->
        {:error, "#{bin} not found"}

      path ->
        case System.cmd(path, args, stderr_to_stdout: true) do
          {out, 0} -> {:ok, out}
          {out, _} -> {:error, out}
        end
    end
  end

  defp first_line(out) do
    out |> String.split("\n", trim: true) |> List.first("failed") |> String.slice(0, 80)
  end

  # -- parsers -----------------------------------------------------------------

  @doc "`sysctl -n kern.memorystatus_vm_pressure_level`: 1, 2 or 4."
  @spec parse_pressure(String.t()) :: String.t() | nil
  def parse_pressure(out) do
    case Integer.parse(String.trim(out)) do
      {1, _} -> "normal"
      {2, _} -> "warn"
      {4, _} -> "critical"
      {_, _} -> "unknown"
      :error -> nil
    end
  end

  @doc "`sysctl -n vm.swapusage`: the `used` part, in bytes."
  @spec parse_swapusage(String.t()) :: non_neg_integer() | nil
  def parse_swapusage(out) do
    case Regex.run(~r/used = ([\d.]+)([KMGT]?)/, out) do
      [_, n, unit] -> round(String.to_float(float_text(n)) * unit_bytes(unit))
      _ -> nil
    end
  end

  @doc "`vm_stat`: the page size and the swap-in and swap-out counters."
  @spec parse_vm_stat(String.t()) :: map() | nil
  def parse_vm_stat(out) do
    with [_, size] <- Regex.run(~r/page size of (\d+) bytes/, out),
         [_, ins] <- Regex.run(~r/Swapins:\s+(\d+)/, out),
         [_, outs] <- Regex.run(~r/Swapouts:\s+(\d+)/, out) do
      %{
        page_size: String.to_integer(size),
        swapins: String.to_integer(ins),
        swapouts: String.to_integer(outs)
      }
    else
      _ -> nil
    end
  end

  @doc """
  `top -l 1 -stats pid,mem`: pid => bytes. MEM is the number Activity
  Monitor shows; it counts compressed memory, which `ps`'s RSS does not.
  """
  @spec parse_top(String.t()) :: %{integer() => non_neg_integer()}
  def parse_top(out) do
    out
    |> String.split("\n")
    |> Enum.drop_while(&(not String.starts_with?(&1, "PID")))
    |> Enum.drop(1)
    |> Enum.flat_map(fn line ->
      with [pid, mem | _] <- String.split(line),
           {pid, ""} <- Integer.parse(pid),
           bytes when bytes != nil <- parse_size(mem) do
        [{pid, bytes}]
      else
        _ -> []
      end
    end)
    |> Map.new()
  end

  @doc "`ps -axww -o pid=,ppid=,comm=`: `{pid, ppid, executable}`."
  @spec parse_ps_tree(String.t()) :: [{integer(), integer(), String.t()}]
  def parse_ps_tree(out) do
    for line <- String.split(out, "\n"),
        [_, pid, ppid, comm] <- [Regex.run(~r/^\s*(\d+)\s+(\d+)\s+(.+)$/, line)] do
      {String.to_integer(pid), String.to_integer(ppid), String.trim_trailing(comm)}
    end
  end

  @doc "`ps -axww -o pid=,args=`: pid => command line."
  @spec parse_ps_args(String.t()) :: %{integer() => String.t()}
  def parse_ps_args(out) do
    for line <- String.split(out, "\n"),
        [_, pid, args] <- [Regex.run(~r/^\s*(\d+)\s+(.+)$/, line)],
        into: %{} do
      {String.to_integer(pid), String.trim_trailing(args)}
    end
  end

  @doc "`lsof -d cwd -Fpn`: pid => working folder."
  @spec parse_lsof(String.t()) :: %{integer() => String.t()}
  def parse_lsof(out) do
    out
    |> String.split("\n")
    |> Enum.reduce({nil, %{}}, fn
      "p" <> pid, {_, acc} ->
        case Integer.parse(pid) do
          {pid, ""} -> {pid, acc}
          _ -> {nil, acc}
        end

      "n" <> path, {pid, acc} when is_integer(pid) ->
        {pid, Map.put(acc, pid, path)}

      _, state ->
        state
    end)
    |> elem(1)
  end

  @doc "`lsof -p <pids> -Fpn`: pid => every path it has open."
  @spec parse_lsof_files(String.t()) :: %{integer() => [String.t()]}
  def parse_lsof_files(out) do
    out
    |> String.split("\n")
    |> Enum.reduce({nil, %{}}, fn
      "p" <> pid, {_, acc} ->
        case Integer.parse(pid) do
          {pid, ""} -> {pid, acc}
          _ -> {nil, acc}
        end

      "n/" <> _ = "n" <> path, {pid, acc} when is_integer(pid) ->
        {pid, Map.update(acc, pid, [path], &[path | &1])}

      _, state ->
        state
    end)
    |> elem(1)
  end

  @doc "`docker ps` with the tab format in `containers/0`."
  @spec parse_docker_ps(String.t()) :: [map()]
  def parse_docker_ps(out) do
    for line <- String.split(out, "\n", trim: true),
        [id, name, project, service, dir, ports] <- [pad(String.split(line, "\t"), 6)] do
      %{
        id: id,
        name: name,
        project: blank(project),
        service: blank(service),
        working_dir: blank(dir),
        ports: parse_ports(ports)
      }
    end
  end

  @doc """
  The host ports of `docker ps`'s Ports column: "0.0.0.0:5432->5432/tcp,
  [::]:5432->5432/tcp" gives [5432]. A port that is only exposed, not
  published, has no host port. A part that cannot be read gives `:unknown`.
  """
  @spec parse_ports(String.t()) :: [non_neg_integer()] | :unknown
  def parse_ports(text) do
    parts = for p <- String.split(text, ",", trim: true), String.contains?(p, "->"), do: p

    Enum.reduce_while(parts, [], fn part, acc ->
      [host | _] = String.split(String.trim(part), "->")

      case Regex.run(~r/:(\d+)(?:-(\d+))?$/, host) do
        [_, a] -> {:cont, [String.to_integer(a) | acc]}
        [_, a, b] -> {:cont, Enum.to_list(String.to_integer(a)..String.to_integer(b)) ++ acc}
        _ -> {:halt, :unknown}
      end
    end)
    |> case do
      :unknown -> :unknown
      ports -> ports |> Enum.uniq() |> Enum.sort()
    end
  end

  @doc """
  `lsof -nP -iTCP -FpnT`: `%{listen: %{pid => [port]}, conns: [conn]}`,
  where a conn is `%{pid, local_port, remote_host, remote_port}` of one
  established socket.
  """
  @spec parse_lsof_tcp(String.t()) :: %{listen: map(), conns: [map()]}
  def parse_lsof_tcp(out) do
    {_, _, listen, conns} =
      out
      |> String.split("\n", trim: true)
      |> Enum.reduce({nil, nil, %{}, []}, fn line, {pid, name, listen, conns} ->
        case line do
          "p" <> rest ->
            {int_or_nil(rest), nil, listen, conns}

          "n" <> rest ->
            {pid, rest, listen, conns}

          "TST=LISTEN" ->
            case split_address(name || "") do
              {_, port} when is_integer(pid) ->
                {pid, name, Map.update(listen, pid, [port], &Enum.uniq([port | &1])), conns}

              _ ->
                {pid, name, listen, conns}
            end

          "TST=ESTABLISHED" ->
            with [local, remote] <- String.split(name || "", "->"),
                 {_, lport} <- split_address(local),
                 {rhost, rport} <- split_address(remote),
                 true <- is_integer(pid) do
              conn = %{pid: pid, local_port: lport, remote_host: rhost, remote_port: rport}
              {pid, name, listen, [conn | conns]}
            else
              _ -> {pid, name, listen, conns}
            end

          _ ->
            {pid, name, listen, conns}
        end
      end)

    %{listen: listen, conns: Enum.reverse(conns)}
  end

  # "127.0.0.1:8080", "*:8080", "[::1]:8080" -> {host, port}
  defp split_address(text) do
    case Regex.run(~r/^\[?(.*?)\]?:(\d+)$/, text) do
      [_, host, port] -> {host, String.to_integer(port)}
      _ -> nil
    end
  end

  @doc "`docker stats --no-stream` with `{{.ID}}\\t{{.MemUsage}}`: id => bytes."
  @spec parse_docker_stats(String.t()) :: %{String.t() => non_neg_integer()}
  def parse_docker_stats(out) do
    for line <- String.split(out, "\n", trim: true),
        [id, usage] <- [String.split(line, "\t", parts: 2)],
        [_, n, unit] <- [Regex.run(~r/^\s*([\d.]+)\s*([A-Za-z]*)/, usage)],
        into: %{} do
      {id, round(String.to_float(float_text(n)) * unit_bytes(unit))}
    end
  end

  # "4432K", "102M", "12G", "851M+", "1094M-", "0B"
  defp parse_size(text) do
    case Regex.run(~r/^([\d.]+)([BKMGT])[+-]?$/, text) do
      [_, n, unit] -> round(String.to_float(float_text(n)) * unit_bytes(unit))
      _ -> nil
    end
  end

  defp float_text(n), do: if(String.contains?(n, "."), do: n, else: n <> ".0")

  defp unit_bytes(unit) do
    case String.upcase(unit) do
      "" -> 1
      "B" -> 1
      u when u in ["K", "KB", "KIB"] -> 1024
      u when u in ["M", "MB", "MIB"] -> 1024 ** 2
      u when u in ["G", "GB", "GIB"] -> 1024 ** 3
      u when u in ["T", "TB", "TIB"] -> 1024 ** 4
      _ -> 1
    end
  end

  defp pad(list, n), do: list ++ List.duplicate("", max(n - length(list), 0))
  defp blank(""), do: nil
  defp blank(s), do: s
end
