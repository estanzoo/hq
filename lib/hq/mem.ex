defmodule Hq.Mem do
  @moduledoc """
  `hq mem`: which worker holds how much memory, and for what kind of work.

  Memory is the number Activity Monitor shows for each process (it counts
  compressed memory; `ps`'s RSS does not). Each process and each running
  container gets one owner, decided in this order:

  1. **tree** -- the process runs under an agent's pane: its shell, the
     Claude process and everything they start.
  2. **folder** -- the process's working folder is inside a linked worktree
     (the nearest folder above it holds a `.git` *file*), or a container's
     Compose project folder is inside any checkout. The checkout belongs to:
     - the one live agent that works in it; more than one makes it *shared*;
     - else the worker that `hq spawn --worktree` recorded for it, or the
       live agent with the checkout's folder name;
     - else, for a linked worktree, nobody: the line says *no agent*.
       A main checkout with no agent in it gives no owner.
     A folder that no longer exists, below a checkout, gives a
     *folder gone* line named after the missing folder.
     A process in a main checkout does not count by folder: editors,
     terminals and other tools of the person often start there.
  3. **files** -- a build or test process that still has no owner goes to
     the linked worktree where it has the most files open. An idle build
     daemon moves back to its own folder, but keeps files open in the
     worktree it last built.
  4. **parent** -- the process has no owner of its own, so it takes the
     owner of the nearest process above it (a Kotlin daemon that a worker's
     Gradle daemon started, for example).

  Everything else is "not workers", grouped by app. Container memory is
  inside Docker's virtual machine, so it is taken off that process's number
  to count it once.

  Each item keeps its evidence (`tree`, `folder`, `files` or `parent`), and
  a `files` item lists every worktree it has files in: a build daemon can
  serve several workers, and its folder can be that of the last build it
  ran, not of the worker that started it.
  """

  @spec snapshot(keyword()) :: {:ok, map()} | {:error, map()}
  def snapshot(opts \\ []) do
    probe = Keyword.get(opts, :probe, Application.get_env(:hq, :mem_probe, Hq.Mem.Probe))

    with {:ok, facts} <- probe.collect() do
      agents = Keyword.get_lazy(opts, :agents, &live_agents/0)
      runs = Keyword.get_lazy(opts, :runs, &Hq.Runs.all/0)
      {:ok, build(facts, agents, runs, open_files: &probe.open_files/1)}
    end
  end

  @agent_bins ~w(claude agy gemini)

  @doc """
  The live agents, with the shell and agent process of each one's pane and
  the folder the agent runs in. The session record has no folder for an agent
  that was registered rather than spawned, so the folder comes from Herdr.
  """
  @spec live_agents() :: [map()]
  def live_agents do
    for s <- Hq.SessionSup.list(), is_binary(s["name"]) do
      info = pane_info(s["pane_id"])
      fg = info["foreground_processes"] || []
      agent = Enum.find(fg, &(&1["argv0"] in @agent_bins)) || List.first(fg) || %{}

      %{
        name: s["name"],
        status: s["status"] || "unknown",
        shell_pid: info["shell_pid"],
        agent_pid: agent["pid"],
        cwd: agent["cwd"] || s["cwd"]
      }
    end
  end

  defp pane_info(pane) when is_binary(pane) do
    case Hq.Herdr.call("pane.process_info", %{"pane_id" => pane}, timeout: 5_000) do
      {:ok, %{"process_info" => info}} when is_map(info) -> info
      _ -> %{}
    end
  end

  defp pane_info(_), do: %{}

  # -- ownership -----------------------------------------------------------------

  @doc """
  Builds the result from the probe's facts, the live agents and the spawn
  record. Options, for tests:
  - `:locate` maps a folder to its checkout (default `locate/1`);
  - `:open_files` maps a list of pids to `%{pid => [path]}` (default: none).
  """
  @spec build(map(), [map()], [map()], keyword()) :: map()
  def build(facts, agents, runs, opts \\ []) do
    locate = Keyword.get(opts, :locate, &locate/1)
    open_files = Keyword.get(opts, :open_files, fn _ -> %{} end)
    procs = facts.processes
    by_pid = Map.new(procs, &{&1.pid, &1})
    children = Enum.group_by(procs, & &1.ppid, & &1.pid)
    agent_pids = for a <- agents, is_integer(a.agent_pid), into: MapSet.new(), do: a.agent_pid

    paths =
      (Map.values(facts.cwds) ++
         Enum.map(facts.containers, & &1.working_dir) ++ Enum.map(agents, & &1.cwd))
      |> Enum.reject(&is_nil/1)
      |> Enum.uniq()

    located = Map.new(paths, &{&1, locate.(&1)})
    owner_of_path = owner_of_path_fun(located, agents, runs, locate)

    tree =
      for a <- agents,
          root <- [a.shell_pid || a.agent_pid],
          is_integer(root),
          pid <- descendants(root, children),
          into: %{} do
        {pid, {{:agent, a.name}, "tree"}}
      end

    by_folder =
      Enum.reduce(procs, tree, fn p, acc ->
        cond do
          Map.has_key?(acc, p.pid) ->
            acc

          owner = owner_of_path.(facts.cwds[p.pid], :process) ->
            Map.put(acc, p.pid, {owner, "folder"})

          true ->
            acc
        end
      end)

    {direct, files_in} =
      by_open_files(procs, by_folder, agent_pids, open_files, locate, owner_of_path)

    owned =
      Enum.reduce(procs, direct, fn p, acc ->
        if Map.has_key?(acc, p.pid) do
          acc
        else
          case inherited(p.ppid, direct, by_pid, 0) do
            nil -> acc
            owner -> Map.put(acc, p.pid, {owner, "parent"})
          end
        end
      end)

    container_total = facts.containers |> Enum.map(& &1.mem) |> Enum.sum()

    proc_items =
      procs
      |> count_vm_once(container_total)
      |> Enum.filter(&(&1.mem > 0))
      |> Enum.map(fn p ->
        {owner, evidence} = Map.get(owned, p.pid, {nil, nil})

        {owner,
         %{
           "type" => "process",
           "pid" => p.pid,
           "name" => display_name(p.comm),
           "kind" => kind(p, agent_pids),
           "bytes" => p.mem,
           "evidence" => evidence
         }
         |> put_files_in(files_in[p.pid])}
      end)

    container_items =
      for c <- facts.containers do
        owner = owner_of_path.(c.working_dir, :container)

        {owner,
         %{
           "type" => "container",
           "name" => c.name,
           "service" => c.service || c.name,
           "kind" => "container",
           "bytes" => c.mem,
           "evidence" => if(owner, do: "folder")
         }}
      end

    items = proc_items ++ container_items
    {mine, theirs} = Enum.split_with(items, fn {owner, _} -> owner != nil end)
    grouped = Enum.group_by(mine, &elem(&1, 0), &elem(&1, 1))

    # Every live agent gets a line, even one whose processes this probe
    # could not measure.
    keys = Enum.uniq(Enum.map(agents, &{:agent, &1.name}) ++ Map.keys(grouped))
    status = Map.new(agents, &{&1.name, &1.status})

    owners =
      keys
      |> Enum.map(fn key ->
        its = grouped |> Map.get(key, []) |> Enum.sort_by(& &1["bytes"], :desc)

        %{
          "name" => owner_name(key),
          "state" => owner_state(key, status),
          "total" => its |> Enum.map(& &1["bytes"]) |> Enum.sum(),
          "work" => work(its),
          "items" => its
        }
      end)
      |> Enum.sort_by(&{-&1["total"], &1["name"]})

    others =
      theirs
      |> Enum.map(&elem(&1, 1))
      |> Enum.group_by(&other_label/1, & &1["bytes"])
      |> Enum.map(fn {label, sizes} -> %{"label" => label, "bytes" => Enum.sum(sizes)} end)
      |> Enum.sort_by(&{-&1["bytes"], &1["label"]})

    %{
      "system" => %{
        "pressure" => facts.system[:pressure],
        "swap_used" => facts.system[:swap_used],
        "swap_rate" => facts.system[:swap_rate]
      },
      "owners" => owners,
      "others" => others,
      "notes" => facts.notes
    }
  end

  defp owner_of_path_fun(located, agents, runs, locate) do
    agent_root =
      for a <- agents, a.cwd, {:root, root, _} <- [located[a.cwd]] do
        {root, a.name}
      end

    at_root = Enum.group_by(agent_root, &elem(&1, 0), &elem(&1, 1))
    live = MapSet.new(agents, & &1.name)

    recorded =
      for r <- runs, is_binary(r["worktree"]), is_binary(r["name"]), into: %{} do
        {Path.expand(r["worktree"]), r["name"]}
      end

    for_root = fn root, type ->
      case Map.get(at_root, root, []) do
        [name] ->
          {:agent, name}

        [_, _ | _] ->
          {:shared, Path.basename(root)}

        [] ->
          base = Path.basename(root)

          cond do
            name = recorded[root] ->
              if MapSet.member?(live, name), do: {:agent, name}, else: {:no_agent, name}

            MapSet.member?(live, base) ->
              {:agent, base}

            type == :linked ->
              {:no_agent, base}

            true ->
              nil
          end
      end
    end

    fn
      nil, _scope ->
        nil

      path, scope ->
        case Map.get_lazy(located, path, fn -> locate.(path) end) do
          {:root, _root, :main} when scope == :process -> nil
          {:root, root, type} -> for_root.(root, type)
          {:gone, name} -> {:gone, name}
          _ -> nil
        end
    end
  end

  # Build and test processes that neither tree nor folder placed: count
  # their open files in each linked worktree, and give each one to the
  # worktree it has the most files in. Only processes of 50 MB or more are
  # looked at, so that the extra lsof stays short.
  @files_min_bytes 50 * 1024 * 1024

  defp by_open_files(procs, owned, agent_pids, open_files, locate, owner_of_path) do
    candidates =
      for p <- procs,
          not Map.has_key?(owned, p.pid),
          p.mem >= @files_min_bytes,
          kind(p, agent_pids) in ["build", "tests"],
          do: p.pid

    files = if candidates == [], do: %{}, else: open_files.(candidates)
    dir_root = memo_roots(files, locate)

    Enum.reduce(files, {owned, %{}}, fn {pid, paths}, {acc, files_in} ->
      counts =
        paths
        |> Enum.flat_map(fn path ->
          case dir_root[Path.dirname(path)] do
            {:root, root, :linked} -> [root]
            _ -> []
          end
        end)
        |> Enum.frequencies()

      case Enum.max_by(counts, &elem(&1, 1), &>=/2, fn -> nil end) do
        nil ->
          {acc, files_in}

        {root, _} ->
          case owner_of_path.(root, :process) do
            nil ->
              {acc, files_in}

            owner ->
              names =
                counts
                |> Enum.sort_by(&elem(&1, 1), :desc)
                |> Enum.map(&Path.basename(elem(&1, 0)))

              {Map.put(acc, pid, {owner, "files"}), Map.put(files_in, pid, names)}
          end
      end
    end)
  end

  defp memo_roots(files, locate) do
    files
    |> Map.values()
    |> List.flatten()
    |> Enum.map(&Path.dirname/1)
    |> Enum.uniq()
    |> Map.new(&{&1, locate.(&1)})
  end

  defp put_files_in(item, nil), do: item
  defp put_files_in(item, names), do: Map.put(item, "files_in", names)

  defp descendants(root, children) do
    Stream.unfold([root], fn
      [] -> nil
      [pid | rest] -> {pid, Map.get(children, pid, []) ++ rest}
    end)
    |> Enum.take(100_000)
  end

  defp inherited(pid, _direct, _by_pid, depth) when pid <= 1 or depth > 64, do: nil

  defp inherited(pid, direct, by_pid, depth) do
    case direct[pid] do
      {owner, _} ->
        owner

      nil ->
        case by_pid[pid] do
          %{ppid: ppid} -> inherited(ppid, direct, by_pid, depth + 1)
          nil -> nil
        end
    end
  end

  defp count_vm_once(procs, 0), do: procs

  defp count_vm_once(procs, container_total) do
    vm =
      procs
      |> Enum.filter(&(display_name(&1.comm) == "virtual machine"))
      |> Enum.max_by(& &1.mem, &>=/2, fn -> nil end)

    case vm do
      nil ->
        procs

      vm ->
        Enum.map(
          procs,
          &if(&1.pid == vm.pid, do: %{&1 | mem: max(&1.mem - container_total, 0)}, else: &1)
        )
    end
  end

  defp owner_name({_, name}), do: name

  defp owner_state({:agent, name}, status), do: Map.get(status, name, "unknown")
  defp owner_state({:no_agent, _}, _), do: "no agent"
  defp owner_state({:gone, _}, _), do: "folder gone"
  defp owner_state({:shared, _}, _), do: "shared"

  # One entry per kind of work, largest first. Containers make one entry
  # named after their Compose services.
  defp work(items) do
    {containers, procs} = Enum.split_with(items, &(&1["type"] == "container"))

    proc_groups =
      procs
      |> Enum.group_by(&(&1["kind"] || &1["name"]), & &1["bytes"])
      |> Enum.map(fn {label, sizes} -> %{"label" => label, "bytes" => Enum.sum(sizes)} end)

    container_group =
      case containers do
        [] ->
          []

        cs ->
          services =
            cs
            |> Enum.sort_by(& &1["bytes"], :desc)
            |> Enum.map(& &1["service"])
            |> Enum.uniq()

          [
            %{
              "label" => "containers: " <> Enum.join(services, ", "),
              "bytes" => cs |> Enum.map(& &1["bytes"]) |> Enum.sum()
            }
          ]
      end

    Enum.sort_by(proc_groups ++ container_group, &{-&1["bytes"], &1["label"]})
  end

  defp other_label(%{"type" => "container"}), do: "other containers"
  defp other_label(%{"kind" => "agent"}), do: "agents (not in hq)"
  defp other_label(%{"kind" => kind}) when is_binary(kind), do: kind
  defp other_label(%{"name" => name}), do: name

  # -- folders -------------------------------------------------------------------

  @doc """
  The checkout a folder is in: `{:root, path, :main | :linked}` for the
  nearest folder above it that holds a `.git` folder (a main checkout) or a
  `.git` file (a linked worktree). A folder that no longer exists gives
  `{:gone, name}`, named after the first missing folder, when the folders
  that remain are in a main checkout; a removed folder inside a worktree
  that still exists counts as that worktree. Anything else is `:none`.
  """
  @spec locate(String.t() | nil) ::
          {:root, String.t(), :main | :linked} | {:gone, String.t()} | :none
  def locate(nil), do: :none

  def locate(path) do
    path = Path.expand(path)
    if File.dir?(path), do: find_root(path), else: gone(path)
  end

  defp find_root(dir) do
    git = Path.join(dir, ".git")

    cond do
      File.dir?(git) -> {:root, dir, :main}
      File.regular?(git) -> {:root, dir, :linked}
      Path.dirname(dir) == dir -> :none
      true -> find_root(Path.dirname(dir))
    end
  end

  defp gone(path) do
    {existing, missing} = split_existing(path, [])

    case find_root(existing) do
      {:root, _, :linked} = root -> root
      {:root, _, :main} -> {:gone, hd(missing)}
      :none -> :none
    end
  end

  defp split_existing(path, missing) do
    if File.dir?(path) or Path.dirname(path) == path do
      {path, missing}
    else
      split_existing(Path.dirname(path), [Path.basename(path) | missing])
    end
  end

  # -- kinds and names -----------------------------------------------------------

  @build_markers ~w(GradleDaemon GradleWrapperMain org.gradle. KotlinCompileDaemon
                    org.jetbrains.kotlin.daemon plexus-classworlds)
  @build_bins ~w(gradle gradlew mvn cargo rustc bazel buck2 tsc webpack esbuild xcodebuild
                 swift-frontend kotlinc javac make ninja)
  @test_bins ~w(jest vitest pytest mocha rspec xctest)

  @doc """
  The kind of work a process does: agent, tests, build or simulator; nil
  when it is none of these. A list of well-known tools, not of any one
  project's.
  """
  @spec kind(map(), MapSet.t()) :: String.t() | nil
  def kind(p, agent_pids \\ MapSet.new()) do
    args = p[:args] || p.comm
    bins = args |> String.split(" ", trim: true) |> Enum.take(3) |> Enum.map(&Path.basename/1)
    argv0 = List.first(bins, "")

    cond do
      MapSet.member?(agent_pids, p.pid) or agent_process?(p, argv0, bins, args) ->
        "agent"

      String.contains?(args, "Gradle Test Executor") or Enum.any?(bins, &(&1 in @test_bins)) ->
        "tests"

      Enum.any?(@build_markers, &String.contains?(args, &1)) or
          Enum.any?(bins, &(&1 in @build_bins)) ->
        "build"

      String.contains?(p.comm, "CoreSimulator") or String.contains?(p.comm, "Simulator.app") or
        String.starts_with?(argv0, "qemu-system") or argv0 == "emulator" ->
        "simulator"

      true ->
        nil
    end
  end

  defp agent_process?(p, argv0, bins, args) do
    argv0 in @agent_bins or
      Path.basename(p.comm) in @agent_bins or
      String.contains?(p.comm, "/claude/versions/") or
      (argv0 in ["node", "bun"] and Enum.at(bins, 1) in ["gemini", "gemini.js"]) or
      String.contains?(args, "@google/gemini-cli/")
  end

  @aliases %{
    "com.apple.WebKit.WebContent" => "web pages (WebKit)",
    "com.apple.Virtualization.VirtualMachine" => "virtual machine"
  }

  @doc "A short name for an executable: its outermost app, else its file name."
  @spec display_name(String.t()) :: String.t()
  def display_name(comm) do
    name =
      case Regex.run(~r{/([^/]+)\.app/}, comm) do
        [_, app] -> app
        nil -> Path.basename(comm)
      end

    Map.get(@aliases, name, name)
  end

  # -- render --------------------------------------------------------------------

  @others_shown 6
  @work_min 20 * 1024 * 1024
  @small_leftover 50 * 1024 * 1024
  # Shared lines always show: stopping one affects every agent that uses it.
  @leftover_states ["no agent", "folder gone"]

  @spec render(map()) :: String.t()
  def render(%{"system" => sys, "owners" => owners, "others" => others} = result) do
    header =
      "Memory: pressure #{sys["pressure"] || "?"} · swap #{bytes(sys["swap_used"])} used · " <>
        "swapping #{rate(sys["swap_rate"])}"

    {small, shown} =
      Enum.split_with(
        owners,
        &(&1["state"] in @leftover_states and &1["total"] < @small_leftover)
      )

    rows = [["WORKER", "STATE", "MEMORY", "WORK"]] ++ Enum.map(shown, &row/1)

    [w1, w2, w3] =
      for i <- 0..2, do: rows |> Enum.map(&String.length(Enum.at(&1, i))) |> Enum.max()

    table =
      Enum.map(rows, fn [name, state, mem, work] ->
        String.pad_trailing(name, w1) <>
          "  " <>
          String.pad_trailing(state, w2) <>
          "  " <>
          String.pad_leading(mem, w3) <> "   " <> work
      end)

    other_total = others |> Enum.map(& &1["bytes"]) |> Enum.sum()

    other_line =
      "Not workers: #{bytes(other_total)}   " <>
        (others
         |> Enum.take(@others_shown)
         |> Enum.map_join(" · ", &"#{&1["label"]} #{bytes(&1["bytes"])}"))

    notes = Enum.map(result["notes"] || [], &sentence/1)

    small_line =
      case small do
        [] ->
          []

        _ ->
          ["+ #{length(small)} leftovers under #{bytes(@small_leftover)}: " <> name_list(small)]
      end

    Enum.join([header, ""] ++ table ++ small_line ++ ["", other_line] ++ notes, "\n")
    |> String.trim_trailing()
  end

  defp sentence(""), do: ""
  defp sentence(text), do: String.upcase(String.first(text)) <> String.slice(text, 1..-1//1)

  defp row(o), do: [o["name"], o["state"], bytes(o["total"]), work_text(o["work"])]

  # The 3 largest kinds of work of 20 MB or more; the rest as "other".
  defp work_text([]), do: ""

  defp work_text([first | _] = groups) do
    {big, rest} = Enum.split_with(groups, &(&1["bytes"] >= @work_min))
    other = (Enum.drop(big, 3) ++ rest) |> Enum.map(& &1["bytes"]) |> Enum.sum()

    parts =
      case Enum.take(big, 3) do
        [] -> [first]
        shown -> shown
      end
      |> Enum.map(&"#{&1["label"]} #{bytes(&1["bytes"])}")

    parts =
      if big != [] and other >= @work_min, do: parts ++ ["other #{bytes(other)}"], else: parts

    Enum.join(parts, " · ")
  end

  @names_shown 8

  defp name_list(owners) do
    names = owners |> Enum.map(& &1["name"]) |> Enum.sort()
    more = length(names) - @names_shown

    Enum.join(Enum.take(names, @names_shown), ", ") <>
      if(more > 0, do: ", and #{more} more", else: "")
  end

  @mib 1024 ** 2
  @gib 1024 ** 3

  @doc "\"8.7 GB\", \"450 MB\", \"<1 MB\"; \"?\" when not measured."
  @spec bytes(integer() | nil) :: String.t()
  def bytes(nil), do: "?"
  def bytes(b) when b < @mib, do: "<1 MB"
  def bytes(b) when b < @gib, do: "#{div(b, @mib)} MB"
  def bytes(b), do: :erlang.float_to_binary(b / @gib, decimals: 1) <> " GB"

  defp rate(nil), do: "?"
  defp rate(r), do: "#{div(r, @mib)} MB/s"
end
