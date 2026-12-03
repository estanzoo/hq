defmodule Hq.Cleanup.Stop do
  @moduledoc """
  The processes and Compose projects that `hq cleanup` would stop for each
  retired worker: what keeps running after its pane closes (a build daemon,
  a dev server, the worker's containers).

  `plan/3` is a pure function of the facts `gather/0` reads, so tests and a
  read-only check can run it. `hq cleanup --yes` plans a second time after
  the panes close and stops only what both plans list (see `Hq.Cleanup`);
  `Hq.Cleanup.Stopper` does the stopping. Every rule is general: no rule
  names a service, a tool or a repository.

  A **process** belongs to a target (a retired worker, or a leftover worktree
  with `--strays`) when:

  - **tree**: it runs under the target's pane. Closing the pane ends it, so
    it is only counted, not listed;
  - **folder**: its working folder is inside the target's worktree;
  - **files**: it is a build or test process, and the target's worktree is
    where it has the most files open (the rule of `hq mem`). The other
    checkouts where it has files open are shown with it.

  It is **kept** (listed with the reason) when:

  - it is the hq daemon, or a parent process of the daemon or of a Claude
    session (Herdr, a terminal app);
  - it is a Claude session: closing its pane ends it, and one that is not
    under the worker's pane is someone else's;
  - it was started by a process that keeps running (an editor, a terminal,
    a language server's host);
  - a process that keeps running has a connection to one of its ports. So
    a build daemon that serves another worktree too is kept while a build
    is connected to it; an idle one stops, and the next build starts one.

  A **Compose project** belongs to a target when its containers started in
  the worktree. It is kept when:

  - some of its containers started somewhere else;
  - its name is the default name for its folder. That name is the same in
    every checkout, so the project can run only once on the machine, and
    others may share it;
  - its name does not contain the worktree's folder name;
  - a process that keeps running has a connection to one of its ports. A
    connection that comes through Docker counts: it can be another
    container. The plan then shows the command to stop it by hand.

  **Every missing fact keeps.** A probe that did not answer keeps every item
  that needed it, with that reason.
  """

  @files_min_bytes 50 * 1024 * 1024
  @loopback ["127.0.0.1", "::1", "localhost", "0.0.0.0", "::", "*"]

  # On a Mac every connection from a container comes from Docker's own
  # process, so hq cannot tell which container uses a port.
  @through_docker "a container (through Docker)"

  @type target :: %{
          name: String.t(),
          root: String.t() | nil,
          shell_pids: [integer()],
          stray: boolean()
        }

  # -- facts ------------------------------------------------------------------------

  @doc """
  Reads the facts: processes, their folders and memory, running containers
  with their ports, and every TCP connection. A part that did not answer is
  nil, and a note says which.
  """
  @spec gather() :: map()
  def gather do
    keys = [:tree, :args, :cwds, :footprints, :docker_ps, :containers, :tcp]
    r = Hq.Mem.Probe.run_probes(keys)

    value = fn key ->
      case r[key] do
        {:ok, v} -> v
        _ -> nil
      end
    end

    note = fn key ->
      case r[key] do
        {:ok, _} -> []
        {:note, text} -> [text]
        :timeout -> ["not measured: #{key} (no answer in time)"]
      end
    end

    args = value.(:args)
    mem = value.(:footprints) || %{}

    # Without the command lines, a Claude session or a build process has no
    # kind, so the Claude rules would miss it: the names are as required as
    # the list.
    processes =
      case {value.(:tree), args} do
        {nil, _} ->
          nil

        {_, nil} ->
          nil

        {tree, args} ->
          for {pid, ppid, comm} <- tree,
              do: %{
                pid: pid,
                ppid: ppid,
                comm: comm,
                args: Map.get(args, pid, comm),
                mem: Map.get(mem, pid, 0)
              }
      end

    %{
      processes: processes,
      cwds: value.(:cwds),
      containers: value.(:docker_ps),
      container_mem: Map.new(value.(:containers) || [], &{&1.id, &1.mem}),
      tcp: value.(:tcp),
      daemon_pid: String.to_integer(System.pid()),
      notes: Enum.flat_map([:tree, :args, :cwds, :docker_ps, :tcp], note)
    }
  end

  # -- plan ---------------------------------------------------------------------------

  @doc """
  The plan for `targets` from `facts` (see `gather/0`). Options:

  - `:open_files` -- fun of a pid list to `%{pid => [path]}`; a pid it does
    not return counts as not read;
  - `:locate` -- maps a folder to its checkout (`Hq.Mem.locate/1`);
  - `:canonical` -- resolves symlinks in a path (`Hq.Cleanup.canonical/1`);
  - `:unsure` -- `[{root, reason}]`: leftover folders that are shown but
    never stopped;
  - `:gone_scope` -- folders under which a process whose folder is gone is
    shown as not sure;
  - `:exists?` -- whether a folder exists (`File.dir?/1`).
  """
  @spec plan([target()], map(), keyword()) :: map()
  def plan(targets, facts, opts \\ []) do
    canonical = Keyword.get(opts, :canonical, &Hq.Cleanup.canonical/1)
    targets = Enum.map(targets, &%{&1 | root: &1.root && canonical.(&1.root)})

    targets = mark_occupied(targets, facts, canonical)

    {procs_out, stop_pids, gone_pids} =
      case {facts.processes, facts.cwds} do
        {nil, _} -> {empty_procs(), MapSet.new(), MapSet.new()}
        {_, nil} -> {empty_procs(), MapSet.new(), MapSet.new()}
        {procs, cwds} -> plan_processes(targets, procs, cwds, facts, canonical, opts)
      end

    compose_out =
      case facts.containers do
        nil -> %{stop: [], kept: [], unsure: []}
        cs -> plan_compose(targets, cs, facts, stop_pids, gone_pids, canonical, opts)
      end

    notes =
      facts.notes ++
        if(facts.processes == nil or facts.cwds == nil,
          do: ["No process is stopped: the processes or their folders could not be read."],
          else: []
        ) ++
        if facts.containers == nil,
          do: ["No container is stopped: the containers could not be read."],
          else: []

    %{
      "stop" => sort(procs_out.stop ++ compose_out.stop),
      "kept" => sort(procs_out.kept ++ compose_out.kept),
      "unsure" => sort(procs_out.unsure ++ compose_out.unsure),
      "pane" => procs_out.pane,
      "shells" => procs_out.shells,
      "notes" => notes
    }
  end

  defp empty_procs, do: %{stop: [], kept: [], unsure: [], pane: [], shells: []}

  # A Claude session whose folder is in the target's worktree, and that does
  # not run under the target's own pane, means someone works there: nothing
  # of that worktree is stopped. Unknown processes or folders count as
  # someone being there.
  defp mark_occupied(targets, facts, canonical) do
    Enum.map(targets, fn t ->
      Map.put(t, :occupied, occupied(t, facts, canonical))
    end)
  end

  defp occupied(%{root: nil}, _facts, _canonical), do: nil

  defp occupied(t, %{processes: procs, cwds: cwds}, canonical)
       when is_list(procs) and is_map(cwds) do
    children = Enum.group_by(procs, & &1.ppid, & &1.pid)
    own = tree_pids(t.shell_pids, children)

    in_root? = fn pid -> is_binary(cwds[pid]) and within?(canonical.(cwds[pid]), t.root) end

    Enum.find_value(procs, fn p ->
      if Hq.Mem.kind(p) == "agent" and not MapSet.member?(own, p.pid) and in_root?.(p.pid),
        do: "a Claude session works there (pid #{p.pid})"
    end)
  end

  defp occupied(_t, _facts, _canonical), do: "the processes could not be read"

  defp sort(items),
    do: Enum.sort_by(items, &{not (&1["stray"] == true), &1["target"], -(&1["bytes"] || 0)})

  # -- processes ------------------------------------------------------------------------

  defp plan_processes(targets, procs, cwds, facts, canonical, opts) do
    open_files = Keyword.get(opts, :open_files, fn _ -> %{} end)
    locate = Keyword.get(opts, :locate, &Hq.Mem.locate/1)
    by_pid = Map.new(procs, &{&1.pid, &1})
    children = Enum.group_by(procs, & &1.ppid, & &1.pid)
    kind = Map.new(procs, &{&1.pid, Hq.Mem.kind(&1)})
    agents = for p <- procs, kind[p.pid] == "agent", do: p.pid

    protected =
      [facts.daemon_pid | agents]
      |> Enum.flat_map(&ancestors(&1, by_pid))
      |> MapSet.new()
      |> MapSet.put(facts.daemon_pid)

    tree = Map.new(targets, &{&1.name, tree_pids(&1.shell_pids, children)})
    gone_pids = tree |> Map.values() |> Enum.reduce(MapSet.new(), &MapSet.union/2)
    cwd = memo_canonical(cwds, canonical)
    rooted = Enum.filter(targets, & &1.root)

    # folder: the deepest target root that holds the process's folder.
    folder =
      for p <- procs,
          not MapSet.member?(gone_pids, p.pid),
          c = cwd[p.pid],
          hits = Enum.filter(rooted, &within?(c, &1.root)),
          hits != [],
          into: %{} do
        {p.pid, Enum.max_by(hits, &String.length(&1.root))}
      end

    files_candidates =
      for p <- procs,
          not MapSet.member?(gone_pids, p.pid),
          not Map.has_key?(folder, p.pid),
          kind[p.pid] in ["build", "tests"],
          p.mem >= @files_min_bytes,
          do: p.pid

    files = if files_candidates == [], do: %{}, else: safe_files(open_files, files_candidates)
    dir_root = memo_dir_roots(files, rooted, locate, canonical)

    # files: the worktree where it has the most files open, as `hq mem`
    # decides. Files in other checkouts are shown, not a reason to keep: a
    # build daemon that serves another worktree is kept only while a build
    # is connected to it (the "in use" rule), and the next build starts one.
    by_files =
      for pid <- files_candidates,
          paths = files[pid],
          is_list(paths),
          t = most_files(paths, dir_root, rooted),
          into: %{},
          do: {pid, t}

    also =
      Map.new(by_files, fn {pid, t} ->
        {pid, other_checkouts(files[pid], t.root, locate, canonical)}
      end)

    # {pid, target, evidence}
    matched =
      Enum.map(folder, fn {pid, t} -> {pid, t, "folder"} end) ++
        Enum.map(by_files, fn {pid, t} -> {pid, t, "files"} end)

    fenced =
      Enum.map(matched, fn {pid, t, ev} ->
        reason =
          cond do
            t.occupied && t.stray -> {:unsure, t.occupied}
            t.occupied -> t.occupied
            true -> nil
          end

        reason =
          reason ||
            cond do
              pid <= 1 or MapSet.member?(protected, pid) ->
                if pid == facts.daemon_pid,
                  do: "the hq daemon itself",
                  else: "a parent process of the hq daemon or of a Claude session"

              kind[pid] == "agent" ->
                "a Claude session; closing its pane ends it"

              true ->
                nil
            end

        {pid, t, ev, reason}
      end)

    {stop, kept} = settle(fenced, by_pid, gone_pids, facts.tcp)

    item = fn pid, t, ev ->
      p = by_pid[pid]

      %{
        "target" => t.name,
        "stray" => t.stray,
        "type" => "process",
        "pid" => pid,
        "name" => Hq.Mem.display_name(p.comm),
        "kind" => kind[pid],
        "bytes" => p.mem,
        "evidence" => ev
      }
      |> then(fn i -> if also[pid] in [nil, []], do: i, else: Map.put(i, "also", also[pid]) end)
    end

    {unsure_kept, kept} = Enum.split_with(kept, &match?({_, _, _, {:unsure, _}}, &1))

    stop_items = for {pid, t, ev, _} <- stop, do: item.(pid, t, ev)
    kept_items = for {pid, t, ev, r} <- kept, do: Map.put(item.(pid, t, ev), "reason", r)

    unsure_items =
      for({pid, t, ev, {:unsure, r}} <- unsure_kept, do: Map.put(item.(pid, t, ev), "reason", r)) ++
        unsure_processes(procs, cwd, kind, protected, gone_pids, matched, opts, item)

    # The shell of an open terminal pane (a shell that Herdr or a terminal
    # app started) is never stopped, and one line lists them all.
    shell? = fn i -> terminal_shell?(by_pid[i["pid"]], protected) end
    {shells_kept, kept_items} = Enum.split_with(kept_items, shell?)
    {shells_unsure, unsure_items} = Enum.split_with(unsure_items, shell?)

    shells =
      for i <- shells_kept ++ shells_unsure,
          do: %{"target" => i["target"], "stray" => i["stray"], "pid" => i["pid"]}

    pane =
      for t <- targets, pids = MapSet.to_list(tree[t.name]), pids != [] do
        %{
          "target" => t.name,
          "count" => length(pids),
          "bytes" => pids |> Enum.map(&(by_pid[&1] || %{mem: 0}).mem) |> Enum.sum(),
          "pids" => Enum.sort(pids),
          "agent_pids" => pids |> Enum.filter(&(kind[&1] == "agent")) |> Enum.sort()
        }
      end

    stop_pids = MapSet.new(stop, &elem(&1, 0))

    {%{stop: stop_items, kept: kept_items, unsure: unsure_items, pane: pane, shells: shells},
     stop_pids, gone_pids}
  end

  @shells ~w(sh bash zsh fish dash ksh tcsh csh nu)

  defp terminal_shell?(nil, _protected), do: false

  defp terminal_shell?(p, protected) do
    MapSet.member?(protected, p.ppid) and
      (p.comm |> String.trim_leading("-") |> Path.basename()) in @shells
  end

  # The "started by" and "in use" rules depend on what else stops, so they
  # are applied again until nothing changes.
  defp settle(items, by_pid, gone_pids, tcp) do
    {stop, kept} = Enum.split_with(items, fn {_, _, _, r} -> r == nil end)
    settle_loop(stop, kept, by_pid, gone_pids, tcp)
  end

  defp settle_loop(stop, kept, by_pid, gone_pids, tcp) do
    going = MapSet.union(gone_pids, MapSet.new(stop, &elem(&1, 0)))

    {still, newly} =
      Enum.reduce(stop, {[], []}, fn {pid, t, ev, nil} = i, {s, k} ->
        p = by_pid[pid]

        reason =
          cond do
            tcp == nil ->
              "the connections could not be read"

            r = in_use(tcp.listen[pid] || [], going, tcp, by_pid) ->
              r

            p.ppid > 1 and not MapSet.member?(going, p.ppid) ->
              parent = by_pid[p.ppid]
              name = if parent, do: Hq.Mem.display_name(parent.comm), else: "a process"
              "started by #{name} (pid #{p.ppid}), which keeps running"

            true ->
              nil
          end

        if reason, do: {s, [{pid, t, ev, reason} | k]}, else: {[i | s], k}
      end)

    if newly == [],
      do: {Enum.reverse(still), kept},
      else: settle_loop(Enum.reverse(still), kept ++ newly, by_pid, gone_pids, tcp)
  end

  # A client is a socket whose far end is one of `ports` on this machine.
  defp in_use([], _going, _tcp, _by_pid), do: nil

  defp in_use(ports, going, tcp, by_pid) do
    clients =
      for c <- tcp.conns,
          c.remote_port in ports,
          c.remote_host in @loopback,
          not MapSet.member?(going, c.pid),
          uniq: true,
          do: c.pid

    case clients do
      [] ->
        nil

      pids ->
        names =
          pids
          |> Enum.map(fn pid ->
            comm = (by_pid[pid] || %{comm: ""}).comm

            if String.contains?(comm, "com.docker"),
              do: @through_docker,
              else: "#{Hq.Mem.display_name(comm)} (pid #{pid})"
          end)
          |> Enum.uniq()

        "in use by " <> Enum.join(Enum.take(names, 2), ", ")
    end
  end

  # Leftovers that no target covers: processes in an `:unsure` folder, and
  # processes whose folder is gone inside a `:gone_scope` folder.
  defp unsure_processes(procs, cwd, kind, protected, gone_pids, matched, opts, item) do
    unsure = Keyword.get(opts, :unsure, [])
    scope = Keyword.get(opts, :gone_scope, [])
    exists? = Keyword.get(opts, :exists?, &File.dir?/1)
    canonical = Keyword.get(opts, :canonical, &Hq.Cleanup.canonical/1)
    unsure = for {root, reason} <- unsure, do: {canonical.(root), reason}
    scope = Enum.map(scope, canonical)
    seen = MapSet.new(matched, &elem(&1, 0))

    for p <- procs,
        not MapSet.member?(seen, p.pid),
        not MapSet.member?(gone_pids, p.pid),
        not MapSet.member?(protected, p.pid),
        p.pid > 1,
        kind[p.pid] != "agent",
        c = cwd[p.pid],
        reason = unsure_reason(c, unsure, scope, exists?) do
      label = Path.basename(c)
      t = %{name: label, stray: true}
      Map.put(item.(p.pid, t, "folder"), "reason", reason)
    end
  end

  defp unsure_reason(c, unsure, scope, exists?) do
    case Enum.find(unsure, fn {root, _} -> within?(c, root) end) do
      {_, reason} ->
        reason

      nil ->
        if Enum.any?(scope, &within?(c, &1)) and not exists?.(c),
          do: "its folder is gone, and hq has no record of it"
    end
  end

  # -- Compose projects -------------------------------------------------------------------

  defp plan_compose(targets, containers, facts, stop_pids, gone_pids, canonical, opts) do
    rooted = Enum.filter(targets, & &1.root)
    going = MapSet.union(stop_pids, gone_pids)
    by_pid = Map.new(facts.processes || [], &{&1.pid, &1})
    unsure = for {root, reason} <- Keyword.get(opts, :unsure, []), do: {canonical.(root), reason}

    projects =
      containers
      |> Enum.filter(& &1.project)
      |> Enum.group_by(& &1.project)

    Enum.reduce(projects, %{stop: [], kept: [], unsure: []}, fn {name, cs}, acc ->
      dirs = Enum.map(cs, &(&1.working_dir && canonical.(&1.working_dir)))
      hits = Enum.filter(rooted, fn t -> Enum.any?(dirs, &(&1 && within?(&1, t.root))) end)

      item = fn t ->
        %{
          "target" => t.name,
          "stray" => t.stray,
          "type" => "compose",
          "project" => name,
          "services" => cs |> Enum.map(&(&1.service || &1.name)) |> Enum.uniq() |> Enum.sort(),
          "bytes" => compose_bytes(cs, facts.container_mem)
        }
      end

      case hits do
        [] ->
          case Enum.find(unsure, fn {root, _} -> Enum.all?(dirs, &(&1 && within?(&1, root))) end) do
            nil ->
              acc

            {root, reason} ->
              t = %{name: Path.basename(root), stray: true}
              %{acc | unsure: [Map.put(item.(t), "reason", reason) | acc.unsure]}
          end

        [%{occupied: why, stray: true} = t] when why != nil ->
          %{acc | unsure: [Map.put(item.(t), "reason", why) | acc.unsure]}

        [t] ->
          reason =
            cond do
              t.occupied ->
                t.occupied

              not Enum.all?(dirs, &(&1 && within?(&1, t.root))) ->
                "some of its containers started outside this worktree"

              per_checkout?(name, cs, t.root, canonical) ->
                port_reason(cs, facts, going, by_pid)

              default_name?(name, cs) ->
                "its name is the default for its folder, the same in every checkout, " <>
                  "so it can run only once on this machine and others may share it"

              true ->
                "its name is not made from this worktree's name, so it may be shared"
            end

          cond do
            reason == nil ->
              %{acc | stop: [item.(t) | acc.stop]}

            # Only containers use it, maybe the project's own (an app that
            # starts helper containers). The person can check and stop it.
            reason == "in use by " <> @through_docker ->
              kept =
                item.(t)
                |> Map.put("reason", reason)
                |> Map.put("command", "(cd / && docker compose -p #{name} down)")

              %{acc | kept: [kept | acc.kept]}

            true ->
              %{acc | kept: [Map.put(item.(t), "reason", reason) | acc.kept]}
          end

        [t | _] ->
          kept = Map.put(item.(t), "reason", "its containers started in several worktrees")
          %{acc | kept: [kept | acc.kept]}
      end
    end)
  end

  defp port_reason(cs, facts, going, by_pid) do
    cond do
      facts.tcp == nil ->
        "the connections could not be read"

      Enum.any?(cs, &(&1.ports == :unknown)) ->
        "its ports could not be read"

      r = in_use(Enum.flat_map(cs, & &1.ports), going, facts.tcp, by_pid) ->
        r

      true ->
        nil
    end
  end

  defp compose_bytes(cs, mem) do
    sizes = Enum.map(cs, &mem[&1.id])
    if Enum.any?(sizes, &is_nil/1), do: nil, else: Enum.sum(sizes)
  end

  # Compose names a project after its folder unless told otherwise, so
  # that name is the same in every checkout.
  defp default_name?(name, cs) do
    Enum.any?(cs, &(&1.working_dir && name == compose_name(Path.basename(&1.working_dir))))
  end

  # A name made for this checkout: the worktree's own name, or the folder's
  # default name joined with it ("app-web" + "-" + "ca-general"). Any other
  # name -- a fixed one that merely contains the worktree's name, such as
  # "agent-host" in a worktree called "agent" -- is not taken as its own.
  defp per_checkout?(name, cs, root, canonical) do
    folder = compose_name(Path.basename(root))

    folder != "" and
      Enum.all?(cs, fn c ->
        case c.working_dir && compose_name(Path.basename(c.working_dir)) do
          nil ->
            false

          base ->
            made =
              for sep <- ["-", "_"], n <- [base <> sep <> folder, folder <> sep <> base], do: n

            # The bare worktree name is a per-checkout name only when the
            # Compose folder is the worktree's top folder.
            name in made or (name == folder and canonical.(c.working_dir) == root)
        end
      end)
  end

  defp compose_name(text), do: text |> String.downcase() |> String.replace(~r/[^a-z0-9_-]/, "")

  # -- text ----------------------------------------------------------------------------------

  @doc """
  The section of `hq cleanup`'s output for processes and containers: the
  plan, or what `--yes` did when the plan has `"executed"`. nil when there
  was nothing to check.
  """
  @spec render(map() | nil) :: String.t() | nil
  def render(nil), do: nil

  def render(plan) do
    stop = plan["stop"] || []
    kept = plan["kept"] || []
    unsure = plan["unsure"] || []
    pane = plan["pane"] || []
    executed? = plan["executed"] == true

    pane_line = fn p ->
      "#{pad(p["target"], 20)} #{p["count"]} processes, #{Hq.Mem.bytes(p["bytes"])}"
    end

    head =
      if executed? do
        {done, missed} = Enum.split_with(stop, &(&1["outcome"] in ["stopped", "ended"]))

        group("stopped (#{length(done)}, #{total(done)})", done, &(item_line(&1) <> outcome(&1))) ++
          group(
            "could not stop (#{length(missed)})",
            missed,
            &(item_line(&1) <> "  " <> (&1["detail"] || &1["outcome"]))
          ) ++
          group("ended with their panes", pane, pane_line)
      else
        group("would stop (#{length(stop)}, #{total(stop)})", stop, &item_line/1) ++
          group("end with their panes", pane, pane_line)
      end

    lines =
      head ++
        group(
          "not stopped (#{length(kept)})",
          kept,
          &(item_line(&1) <> "  " <> &1["reason"] <> command(&1))
        ) ++
        group(
          "not sure, never stopped (#{length(unsure)})",
          unsure,
          &(item_line(&1) <> "  " <> &1["reason"])
        ) ++
        shells_line(plan["shells"] || []) ++
        Enum.map(plan["notes"] || [], &"  note: #{&1}")

    lines = if lines == [], do: ["  nothing found"], else: lines
    Enum.join(["processes and containers:" | lines], "\n") <> "\n"
  end

  defp outcome(%{"outcome" => "ended"}), do: "  had already ended"
  defp outcome(%{"type" => "compose"}), do: "  compose down, volumes kept"
  defp outcome(%{"detail" => "KILL"}), do: "  forced (KILL) after TERM"
  defp outcome(_), do: ""

  defp shells_line([]), do: []

  defp shells_line(shells) do
    names = shells |> Enum.map(& &1["target"]) |> Enum.uniq() |> Enum.sort()

    [
      "  open terminal shells, never stopped (close their panes yourself) " <>
        "(#{length(shells)}): " <> Enum.join(names, ", ")
    ]
  end

  defp group(_title, [], _fun), do: []
  defp group(title, items, fun), do: ["  #{title}:" | Enum.map(items, &("    " <> fun.(&1)))]

  defp item_line(%{"type" => "compose"} = i) do
    tag(i) <>
      pad(i["target"], 20) <>
      " " <>
      pad("#{i["project"]}: #{Enum.join(i["services"], ", ")} (containers)", 44) <>
      " " <> String.pad_leading(Hq.Mem.bytes(i["bytes"]), 7)
  end

  defp item_line(i) do
    what = if i["kind"], do: "#{i["name"]} (#{i["kind"]})", else: i["name"]

    tag(i) <>
      pad(i["target"], 20) <>
      " " <>
      pad("#{what} pid #{i["pid"]}", 44) <>
      " " <>
      String.pad_leading(Hq.Mem.bytes(i["bytes"]), 7) <>
      if(i["evidence"], do: "  by #{i["evidence"]}", else: "") <>
      if(i["also"], do: ", also open in #{Enum.join(i["also"], ", ")}", else: "")
  end

  defp command(%{"command" => c}), do: "\n      to stop it when no container needs it: " <> c
  defp command(_), do: ""

  defp tag(%{"stray" => true}), do: "[stray] "
  defp tag(_), do: ""

  defp total(items), do: items |> Enum.map(&(&1["bytes"] || 0)) |> Enum.sum() |> Hq.Mem.bytes()

  defp pad(text, n), do: String.pad_trailing(to_string(text), n)

  # -- helpers -------------------------------------------------------------------------------

  defp tree_pids(shells, children) do
    shells
    |> Enum.filter(&is_integer/1)
    |> Enum.flat_map(&descendants(&1, children))
    |> MapSet.new()
  end

  defp descendants(root, children) do
    Stream.unfold([root], fn
      [] -> nil
      [pid | rest] -> {pid, Map.get(children, pid, []) ++ rest}
    end)
    |> Enum.take(100_000)
  end

  defp ancestors(pid, by_pid), do: ancestors(pid, by_pid, [], 0)
  defp ancestors(_pid, _by_pid, acc, depth) when depth > 64, do: acc

  defp ancestors(pid, by_pid, acc, depth) do
    case by_pid[pid] do
      %{ppid: ppid} when ppid > 1 -> ancestors(ppid, by_pid, [ppid | acc], depth + 1)
      _ -> acc
    end
  end

  defp memo_canonical(cwds, canonical) do
    paths = cwds |> Map.values() |> Enum.uniq() |> Map.new(&{&1, canonical.(&1)})
    Map.new(cwds, fn {pid, path} -> {pid, paths[path]} end)
  end

  defp safe_files(fun, pids) do
    fun.(pids)
  catch
    _, _ -> %{}
  end

  # Each folder of an open file, and the worktree it counts for: the deepest
  # target that holds it, else the linked worktree `locate` finds. A file in
  # a main checkout counts for nobody, as in `hq mem`.
  defp memo_dir_roots(files, rooted, locate, canonical) do
    files
    |> Map.values()
    |> List.flatten()
    |> Enum.map(&Path.dirname/1)
    |> Enum.uniq()
    |> Map.new(fn dir ->
      c = canonical.(dir)

      root =
        case Enum.filter(rooted, &within?(c, &1.root)) do
          [] ->
            case locate.(dir) do
              {:root, r, :linked} -> canonical.(r)
              _ -> nil
            end

          hits ->
            Enum.max_by(hits, &String.length(&1.root)).root
        end

      {dir, root}
    end)
  end

  # The target where `paths` has the most files open, or nil when the most
  # are in a worktree that is not a target.
  defp most_files(paths, dir_root, rooted) do
    counts =
      paths
      |> Enum.flat_map(&List.wrap(dir_root[Path.dirname(&1)]))
      |> Enum.frequencies()

    case Enum.max_by(counts, &elem(&1, 1), &>=/2, fn -> nil end) do
      nil -> nil
      {root, _} -> Enum.find(rooted, &(&1.root == root))
    end
  end

  # The checkouts other than `root` where `paths` has files open.
  defp other_checkouts(paths, root, locate, canonical) do
    paths
    |> Enum.map(&Path.dirname/1)
    |> Enum.uniq()
    |> Enum.flat_map(fn dir ->
      case locate.(dir) do
        {:root, r, _} -> [canonical.(r)]
        _ -> []
      end
    end)
    |> Enum.uniq()
    |> Enum.reject(&(&1 == root))
    |> Enum.map(&Path.basename/1)
  end

  defp within?(inner, outer), do: inner == outer or String.starts_with?(inner, outer <> "/")
end
