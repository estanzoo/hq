defmodule Hq.Order do
  @moduledoc """
  Keeps the orchestrators' workspaces at the top of Herdr's left column, in
  the order the orchestrators first registered.

  An orchestrator is a live session that `hq register` named (its
  `spawned_by` is nil) and that `Hq.Runs` does not list as a worker: a worker
  that registers again after a resume stays a worker. Its rank is its place
  in `orchestrators.json`. A name gets its place at its first register, and
  the place never changes, so an orchestrator resumed later under the same
  name goes back to its first place. A live orchestrator with no place yet
  (one that registered before this file existed) gets one in the current
  order of its workspace.

  `refresh/0` asks the one `Hq.Order` process to reorder. A register, the
  daemon's start and the end of an orchestrator's session ask for it. A
  workspace the user drags stays there until the next of these. Requests that come
  close together run once, and one process does every move, so two
  registers cannot race. Only the orchestrators' workspaces move: each goes
  up to its index with `workspace.move`, so the other workspaces keep their
  order below them. A workspace that is already in place does not move, and
  a reorder that finds the order correct makes no move.

  The order is for display only. A failure is logged. It never fails the
  register or the reap that asked for it.
  """
  use GenServer
  require Logger

  @settle_ms 300
  @lock {__MODULE__, :write}

  def start_link(_ \\ :ok), do: GenServer.start_link(__MODULE__, :ok, name: __MODULE__)

  @doc """
  Asks for a reorder. Returns at once, and does nothing when the `Hq.Order`
  process does not run (the CLI, and the tests that do not start it).
  """
  @spec refresh() :: :ok
  def refresh do
    case Process.whereis(__MODULE__) do
      nil -> :ok
      pid -> send(pid, :refresh)
    end

    :ok
  end

  @doc """
  Gives `name` its place, after every name that has one, unless it has one
  already. Then asks for a reorder. Never raises.
  """
  @spec registered(String.t()) :: :ok
  def registered(name) when is_binary(name) do
    try do
      locked(fn ->
        places = places()

        unless Enum.any?(places, &(&1["name"] == name)) do
          write(places ++ [place(name)])
        end
      end)
    rescue
      e -> Logger.warning("hq: could not record #{name}'s place: #{Exception.message(e)}")
    end

    refresh()
  end

  @doc "The names with a place, first registered first."
  @spec names() :: [String.t()]
  def names, do: Enum.map(places(), & &1["name"])

  @doc """
  Moves the live orchestrators' workspaces to the top, in rank order. Returns
  the workspace ids it put at the top, or why it could not.
  """
  @spec apply_order() :: {:ok, [String.t()]} | {:error, term()}
  def apply_order do
    with {:ok, agents} <- list("agent.list", "agents"),
         {:ok, workspaces} <- list("workspace.list", "workspaces") do
      current = Enum.map(workspaces, & &1["workspace_id"])
      home = workspace_of(live_orchestrators(), agents)
      ranks = ranks(home, current)

      top =
        home
        |> Map.keys()
        |> Enum.sort_by(&Map.fetch!(ranks, &1))
        |> Enum.map(&Map.fetch!(home, &1))
        |> Enum.uniq()

      with {:ok, final} <- move_all(top, current) do
        if Enum.take(final, length(top)) != top do
          Logger.warning(
            "hq: the orchestrators' workspaces are not at the top after the moves: " <>
              "wanted #{inspect(top)}, Herdr shows #{inspect(Enum.take(final, length(top)))}"
          )
        end

        {:ok, top}
      end
    end
  end

  @spec path() :: String.t()
  def path, do: Path.join(Hq.Mailbox.root(), "orchestrators.json")

  # -- Server ---------------------------------------------------------------

  @impl true
  def init(:ok) do
    # The daemon's start. The Roster adopts the remembered sessions in its
    # own continue and asks again when it is done.
    send(self(), :refresh)
    {:ok, %{timer: nil}}
  end

  @impl true
  def handle_info(:refresh, %{timer: nil} = state) do
    {:noreply, %{state | timer: Process.send_after(self(), :apply, settle_ms())}}
  end

  def handle_info(:refresh, state), do: {:noreply, state}

  def handle_info(:apply, state) do
    try do
      case apply_order() do
        {:ok, _} -> :ok
        {:error, why} -> Logger.warning("hq: could not reorder the workspaces: #{inspect(why)}")
      end
    rescue
      e -> Logger.warning("hq: could not reorder the workspaces: #{Exception.message(e)}")
    end

    {:noreply, %{state | timer: nil}}
  end

  def handle_info(_other, state), do: {:noreply, state}

  # -- Internals ------------------------------------------------------------

  defp live_orchestrators do
    workers = MapSet.new(Hq.Runs.all(), & &1["name"])

    for %{"name" => name} = entry <- Hq.Roster.remembered(),
        entry["spawned_by"] == nil,
        not MapSet.member?(workers, name),
        do: name
  end

  # name => workspace id, for the orchestrators Herdr lists as live. A
  # remembered name that Herdr does not list is a ghost the Roster reaps.
  defp workspace_of(names, agents) do
    wanted = MapSet.new(names)

    for %{"name" => name, "workspace_id" => ws} <- agents,
        MapSet.member?(wanted, name),
        is_binary(ws),
        into: %{},
        do: {name, ws}
  end

  # name => rank for every name in `home`. Names with no place get one now,
  # in the current order of their workspaces.
  defp ranks(home, current) do
    index = current |> Enum.with_index() |> Map.new()

    names =
      locked(fn ->
        places = places()
        known = MapSet.new(places, & &1["name"])

        new =
          home
          |> Map.keys()
          |> Enum.reject(&MapSet.member?(known, &1))
          |> Enum.sort_by(&{Map.get(index, home[&1], length(current)), &1})

        if new != [], do: write(places ++ Enum.map(new, &place/1))
        Enum.map(places, & &1["name"]) ++ new
      end)

    names |> Enum.with_index() |> Map.new()
  end

  # Moves each id of `top` up to its index. Returns the order Herdr reports
  # after the last move.
  defp move_all(top, current) do
    top
    |> Enum.with_index()
    |> Enum.reduce_while({:ok, current}, fn {ws, i}, {:ok, order} ->
      if Enum.at(order, i) == ws do
        {:cont, {:ok, order}}
      else
        case Hq.Herdr.call("workspace.move", %{"workspace_id" => ws, "insert_index" => i}) do
          {:ok, %{"workspaces" => list}} when is_list(list) ->
            {:cont, {:ok, Enum.map(list, & &1["workspace_id"])}}

          {:ok, _} ->
            {:cont, {:ok, List.insert_at(List.delete(order, ws), i, ws)}}

          {:error, why} ->
            {:halt, {:error, {:move, ws, why}}}
        end
      end
    end)
  end

  defp list(method, key) do
    case Hq.Herdr.call(method, %{}) do
      {:ok, %{^key => items}} when is_list(items) -> {:ok, items}
      {:ok, other} -> {:error, {method, {:unexpected_response, other}}}
      {:error, why} -> {:error, {method, why}}
    end
  end

  defp places do
    case File.read(path()) do
      {:ok, body} ->
        case JSON.decode(body) do
          {:ok, entries} when is_list(entries) ->
            Enum.filter(entries, &(is_map(&1) and is_binary(&1["name"])))

          _ ->
            []
        end

      {:error, _} ->
        []
    end
  end

  defp place(name),
    do: %{"name" => name, "first_registered" => DateTime.utc_now() |> DateTime.to_iso8601()}

  defp locked(fun), do: :global.trans({@lock, self()}, fun)

  # Write-temp-then-rename, as `Hq.Runs` does.
  defp write(entries) do
    path = path()
    File.mkdir_p!(Path.dirname(path))
    tmp = path <> ".tmp"
    File.write!(tmp, JSON.encode!(entries))
    File.rename!(tmp, path)
  end

  defp settle_ms, do: Application.get_env(:hq, :order_settle_ms, @settle_ms)
end
