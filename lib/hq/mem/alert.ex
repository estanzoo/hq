defmodule Hq.Mem.Alert do
  @moduledoc """
  What the memory watcher does when memory runs out (see `Hq.Mem.Watch`):

  - a macOS notification that names the workers with the most memory, and
    the total of everything that is not a worker;
  - a 🧠 token with the worker's memory in the Herdr sidebar, on each worker
    with 1 GB or more.

  The worker list comes from `Hq.Mem.snapshot/1`. When memory runs out, the
  snapshot's probes are the part most likely to stall, so it has a time
  limit; without it the notification still goes, with a line that says so.

  Every outside effect (the snapshot, the notification, the token, the
  session list) is an option, so tests never show a real notification or
  touch a real pane.
  """

  @snapshot_timeout_ms 30_000
  @cmd_timeout_ms 5_000
  @token_min 1024 ** 3
  @shown 3
  @source "hq-mem"

  @type reason :: :critical | :test

  @doc """
  Sends the alert. Returns what it sent and the panes that now show the
  token, so the watcher can clear them later.

  Options: `:snapshot` (fun returning `{:ok, map} | {:error, map}`),
  `:notify` (fun of title and body), `:token` (fun of pane id and the text,
  or nil to clear), `:sessions` (fun returning `Hq.SessionSup.list/0`'s
  maps), `:snapshot_timeout_ms`.
  """
  @spec fire(reason(), keyword()) :: map()
  def fire(reason, opts \\ []) do
    started = System.monotonic_time(:millisecond)
    snapshot = Keyword.get(opts, :snapshot, &Hq.Mem.snapshot/0)
    notify = Keyword.get(opts, :notify, &notify/2)
    token = Keyword.get(opts, :token, &token/2)
    sessions = Keyword.get(opts, :sessions, &Hq.SessionSup.list/0)
    limit = Keyword.get(opts, :snapshot_timeout_ms, @snapshot_timeout_ms)

    result = run_limited(snapshot, limit)
    {title, body} = message(reason, result, limit)
    notified = notify.(title, body)

    owners =
      case result do
        {:ok, %{"owners" => owners}} -> owners
        _ -> []
      end

    panes =
      case run_limited(sessions, @cmd_timeout_ms) do
        list when is_list(list) -> Map.new(list, &{&1["name"], &1["pane_id"]})
        _ -> %{}
      end

    # A pane counts only when Herdr took the token.
    calls =
      for o <- owners,
          o["total"] >= @token_min,
          pane <- [panes[o["name"]]],
          is_binary(pane) do
        {pane, token.(pane, "🧠 " <> Hq.Mem.bytes(o["total"]))}
      end

    %{
      "reason" => Atom.to_string(reason),
      "title" => title,
      "body" => body,
      "notify_error" => error_text(notified),
      "panes" => for({pane, r} <- calls, error_text(r) == nil, do: pane),
      "token_errors" => for({_, r} <- calls, e <- [error_text(r)], e != nil, do: e),
      "workers" => for(o <- Enum.take(owners, @shown), do: [o["name"], o["total"]]),
      "took_ms" => System.monotonic_time(:millisecond) - started
    }
  end

  defp error_text({:error, text}), do: text
  defp error_text(_), do: nil

  @doc "Clears the token on each pane. A pane that is gone is skipped."
  @spec clear([String.t()], keyword()) :: :ok
  def clear(panes, opts \\ []) do
    token = Keyword.get(opts, :token, &token/2)
    Enum.each(panes, &token.(&1, nil))
  end

  @doc """
  The notification's title and body. A banner shows only its first lines,
  so names and sizes come first.
  """
  @spec message(reason(), {:ok, map()} | {:error, term()}, non_neg_integer()) ::
          {String.t(), String.t()}
  def message(reason, result, limit_ms \\ @snapshot_timeout_ms) do
    title =
      case reason do
        :critical -> "Memory critical: the Mac may stall"
        :test -> "Memory alert (test)"
      end

    body =
      case result do
        {:ok, %{"owners" => owners, "others" => others}} ->
          top =
            case Enum.take(owners, @shown) do
              [] -> "No worker holds memory."
              shown -> Enum.map_join(shown, " · ", &owner_text/1)
            end

          other = others |> Enum.map(& &1["bytes"]) |> Enum.sum()
          top <> "\nNot workers " <> Hq.Mem.bytes(other) <> ". Details: hq mem"

        {:error, :timeout} ->
          "The worker list did not come in #{div(limit_ms, 1000)} s. Run hq mem."

        {:error, %{"message" => m}} ->
          "No worker list: #{m}"

        {:error, other} ->
          "No worker list: #{inspect(other)}"
      end

    {title, body}
  end

  # A worker line says its state only when that is what makes it stand out.
  defp owner_text(%{"name" => name, "total" => total, "state" => state})
       when state in ["no agent", "folder gone", "shared"],
       do: "#{name} #{Hq.Mem.bytes(total)} (#{state})"

  defp owner_text(o), do: "#{o["name"]} #{Hq.Mem.bytes(o["total"])}"

  defp run_limited(fun, limit) do
    task =
      Task.async(fn ->
        try do
          fun.()
        catch
          kind, reason -> {:error, %{"message" => Exception.format_banner(kind, reason)}}
        end
      end)

    case Task.yield(task, limit) || Task.shutdown(task, :brutal_kill) do
      {:ok, result} -> result
      _ -> {:error, :timeout}
    end
  end

  # -- outside effects ------------------------------------------------------------

  @doc """
  A macOS notification through `/usr/bin/osascript`. Title and body go in
  as arguments, not into the script text, so no text can change the script.
  It shows as Script Editor in Notification Center.
  """
  @spec notify(String.t(), String.t()) :: :ok | {:error, String.t()}
  def notify(title, body) do
    script = [
      "-e",
      "on run argv",
      "-e",
      "display notification (item 2 of argv) with title (item 1 of argv)",
      "-e",
      "end run"
    ]

    run("/usr/bin/osascript", script ++ [title, body])
  end

  @doc "Sets (text) or clears (nil) the `mem` token on a Herdr pane."
  @spec token(String.t(), String.t() | nil) :: :ok | {:error, String.t()}
  def token(pane, nil),
    do: herdr(["pane", "report-metadata", pane, "--source", @source, "--clear-token", "mem"])

  def token(pane, text),
    do: herdr(["pane", "report-metadata", pane, "--source", @source, "--token", "mem=" <> text])

  defp herdr(args) do
    case System.find_executable("herdr") do
      nil -> {:error, "herdr: not found on PATH"}
      path -> run(path, args)
    end
  end

  # The try is inside the task: a linked task that crashes would stop the
  # caller, and a catch around Task.async cannot stop that.
  defp run(path, args) do
    name = Path.basename(path)

    task =
      Task.async(fn ->
        try do
          System.cmd(path, args, stderr_to_stdout: true)
        catch
          kind, reason -> {Exception.format_banner(kind, reason), :error}
        end
      end)

    case Task.yield(task, @cmd_timeout_ms) || Task.shutdown(task, :brutal_kill) do
      {:ok, {_, 0}} -> :ok
      {:ok, {out, _}} -> {:error, "#{name}: #{first_line(out)}"}
      _ -> {:error, "#{name}: no answer in #{div(@cmd_timeout_ms, 1000)} s"}
    end
  end

  defp first_line(out) do
    out |> String.split("\n", trim: true) |> List.first("failed") |> String.slice(0, 120)
  end
end
