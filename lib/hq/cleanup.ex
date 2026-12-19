defmodule Hq.Cleanup do
  @moduledoc """
  `hq cleanup`: at the end of a feature, close the calling orchestrator's
  worker panes, stop what they left running (`Hq.Cleanup.Stop` plans it,
  `Hq.Cleanup.Stopper` does it) and remove their worktrees.

  This is the one destructive verb hq has, so it is built to keep whenever it
  is in doubt:

    * **Dry run by default.** Without `"yes" => true` nothing is closed or
      removed; the result is the plan.
    * **Only the caller's own workers** — the union of `Hq.Runs` (the durable
      spawn record) and live sessions whose `spawned_by` is the caller.
      Name-matched legacy worktrees (`.worktree/<caller>-*`) are considered
      only with `"include_unrecorded" => true`, and are marked as such.
    * **Never the caller's own pane**, never a pane whose agent is not idle,
      and never a close Herdr says needs worktree-group confirmation — hq
      never forces one.
    * **A worker whose session has exited** leaves a bare shell pane. It is
      closed only when that shell is the pane's only process and is still
      inside the worker's own worktree.
    * **Worktrees go only through plain `git worktree remove`** (never
      `--force`), and only when the worktree is linked (not the primary
      checkout), is not the caller's own, is clean, is not in `--keep`, is not
      in use by anyone outside the caller's workers, and its branch is NOT on
      `origin`. Workers never push, so a branch on `origin` is the one the
      user pushed for review: the PR's worktree.
    * **Branches are never deleted.** Removing a clean worktree loses nothing;
      every commit stays on its branch.
    * **Stops come from two readings.** `--yes` closes the panes, reads the
      processes and containers again, and stops only what both readings
      list (or what outlived a closed pane). An item that does not stop
      keeps its worktree and the worker's record.
    * **Herdr unreachable means nothing happens.** Panes cannot be judged
      without `agent.list`, exactly as `Hq.Roster.reconcile/0` refuses to
      reap on a Herdr failure.
  """

  # Anything else -- working, blocked, and also `unknown`, which is Herdr
  # failing to classify the agent, not the agent being finished -- keeps the
  # pane and its worktree.
  @closable_statuses ~w(idle done)

  @ls_remote_timeout_ms 20_000
  @git_env [{"GIT_TERMINAL_PROMPT", "0"}]

  @group_confirmation "close needs worktree-group confirmation"
  @primary_reason "the repository's primary checkout"
  @own_reason "orchestrator's own worktree"

  @spec run(map()) :: {:ok, map()} | {:error, map()}
  def run(args) do
    opts = %{
      yes: args["yes"] == true,
      keep: args |> Map.get("keep", []) |> List.wrap() |> Enum.filter(&is_binary/1),
      include_unrecorded: args["include_unrecorded"] == true,
      strays: args["strays"] == true
    }

    with {:ok, caller} <- caller(args),
         {:ok, git} <- find_git(),
         {:ok, repo} <- locate_repo(git, args["cwd"]),
         {:ok, agents} <- herdr_agents() do
      plan = plan(caller, git, repo, agents, opts)
      plan = if opts.yes, do: execute(plan, git, repo, caller), else: plan
      {:ok, result(plan, caller, repo, opts)}
    end
  end

  # -- preconditions --------------------------------------------------------

  # `Hq.Control.Handler.resolve_from/1` has already turned the caller's pane
  # id into its session name, falling back to "operator" for a pane hq does
  # not supervise. "operator" is every unregistered pane at once, so cleaning
  # up "its" workers would reach into runs nobody here owns.
  defp caller(%{"pane_id" => pane_id, "from" => name})
       when is_binary(pane_id) and is_binary(name) and name != "operator" do
    info =
      try do
        if Hq.Session.alive?(name), do: Hq.Session.info(name), else: nil
      catch
        :exit, _ -> nil
      end

    case info do
      %{"pane_id" => ^pane_id} ->
        {:ok, %{name: name, pane_id: pane_id}}

      _ ->
        not_registered(pane_id)
    end
  end

  defp caller(%{"pane_id" => pane_id}) when is_binary(pane_id), do: not_registered(pane_id)

  defp caller(_args) do
    {:error,
     %{
       "code" => "no_pane",
       "message" => "hq cleanup must be run from the orchestrator's own Herdr pane"
     }}
  end

  defp not_registered(pane_id) do
    {:error,
     %{
       "code" => "not_registered",
       "message" =>
         "pane #{pane_id} is not registered with hq, so it has no workers to clean up.\n" <>
           "     Run `hq cleanup` from the orchestrator that spawned them."
     }}
  end

  defp find_git do
    case System.find_executable("git") do
      nil ->
        {:error,
         %{"code" => "git_missing", "message" => "git is not on the daemon's PATH; nothing done"}}

      git ->
        {:ok, git}
    end
  end

  defp locate_repo(git, cwd) when is_binary(cwd) do
    with true <- File.dir?(cwd) || {:error, "#{cwd} is not a directory"},
         {:ok, common} <- git_out(git, ["-C", cwd, "rev-parse", "--git-common-dir"]),
         {:ok, listing} <- git_out(git, ["-C", cwd, "worktree", "list", "--porcelain", "-z"]),
         [primary | _] = worktrees <- parse_worktrees(listing) do
      toplevel =
        case git_out(git, ["-C", cwd, "rev-parse", "--show-toplevel"]) do
          {:ok, top} -> canonical(String.trim(top))
          _ -> nil
        end

      {:ok,
       %{
         cwd: cwd,
         common_dir: canonical(Path.expand(String.trim(common), cwd)),
         primary: primary.path,
         toplevel: toplevel,
         worktrees: worktrees
       }}
    else
      [] -> bad_repo(cwd, "git listed no worktrees")
      {:error, reason} -> bad_repo(cwd, reason)
    end
  end

  defp locate_repo(_git, _cwd), do: bad_repo(nil, "the request carried no working directory")

  defp bad_repo(cwd, reason) do
    {:error,
     %{
       "code" => "not_a_repo",
       "message" => "could not locate a git repository from #{inspect(cwd)}: #{reason}"
     }}
  end

  defp herdr_agents do
    case Hq.Herdr.call("agent.list", %{}) do
      {:ok, %{"agents" => agents}} when is_list(agents) ->
        {:ok, Enum.filter(agents, &is_map/1)}

      other ->
        reason =
          case other do
            {:error, r} -> r
            {:ok, r} -> {:unexpected_response, r}
          end

        {:error,
         %{
           "code" => "herdr_unreachable",
           "message" =>
             "Herdr could not be reached (#{inspect(reason)}), so no pane can be judged safe " <>
               "to close.\n     Nothing was closed and nothing was removed. Run `hq cleanup` " <>
               "again once Herdr answers."
         }}
    end
  end

  # -- plan -----------------------------------------------------------------

  defp plan(caller, git, repo, agents, opts) do
    sessions = Hq.SessionSup.list()
    {workers, notes} = workers(caller, sessions)
    keep = keep_matcher(opts.keep, repo.cwd)

    panes =
      workers
      |> Enum.map(&pane_item(&1, agents, caller, sessions, keep))
      |> Enum.reject(&is_nil/1)

    worker_paths =
      workers
      |> Enum.filter(&is_binary(&1["worktree"]))
      |> Enum.group_by(&canonical(&1["worktree"]), & &1["name"])

    unrecorded =
      if opts.include_unrecorded,
        do: unrecorded_worktrees(caller, repo, sessions, Map.keys(worker_paths)),
        else: []

    closing_panes = for p <- panes, p["action"] == "close", do: p["pane_id"]

    ctx = %{
      git: git,
      repo: repo,
      caller: caller,
      sessions: sessions,
      agents: agents,
      panes: panes,
      closing_panes: closing_panes,
      keep: keep
    }

    candidates =
      Enum.map(worker_paths, fn {path, names} -> {path, names, nil} end) ++
        Enum.map(unrecorded, fn {path, reason} -> {path, [], reason} end)

    remote = remote_branches(git, repo, candidates)

    worktrees =
      candidates
      |> Enum.map(fn {path, names, name_reason} ->
        worktree_item(path, names, name_reason, remote, ctx)
      end)
      |> Enum.sort_by(& &1["path"])

    notes =
      notes ++
        remote_notes(remote) ++
        unmatched_keep_notes(opts.keep, workers, worktrees, repo.cwd)

    stop = stop_plan(workers, panes, worktrees, ctx, opts)

    %{
      workers: workers,
      panes: panes,
      worktrees: worktrees,
      notes: notes,
      remote: remote,
      stop: stop.result,
      stop_targets: stop.targets,
      stop_opts: stop.opts
    }
  end

  # -- processes and containers ---------------------------------------------

  # A worktree kept only for one of these is still retired: nobody works in
  # it any more, so what runs there is left over. Any other reason (in use,
  # --keep, a pane that stays, the primary checkout) keeps what runs there.
  @retired_prefixes [
    "dirty",
    "locked",
    "detached HEAD",
    "PR branch pushed to origin",
    "could not read its git status"
  ]

  defp stop_plan(workers, panes, worktrees, ctx, opts) do
    targets =
      for w <- workers, t = stop_target(w, panes, worktrees, ctx), do: t

    worker_roots = for t <- targets, t.root, do: t.root

    {strays, unsure} =
      if opts.strays, do: stray_targets(ctx, worker_roots), else: {[], []}

    scope =
      if opts.strays do
        [ctx.repo.primary | for(e <- ctx.repo.worktrees, do: Path.dirname(e.path))]
        |> Enum.uniq()
      else
        []
      end

    stop_opts = [unsure: unsure, gone_scope: scope]

    if targets == [] and strays == [] and unsure == [] do
      %{result: nil, targets: [], opts: stop_opts}
    else
      result =
        case gather_and_plan(targets ++ strays, stop_opts) do
          {:ok, _facts, plan} -> plan
          {:error, why} -> failed_stop_plan(why)
        end

      %{result: result, targets: targets ++ strays, opts: stop_opts}
    end
  end

  # The pane and worktree plan must not depend on this part: a fault here
  # gives an empty part with a note, never a failed cleanup.
  defp gather_and_plan(targets, stop_opts) do
    facts = Application.get_env(:hq, :cleanup_stop_facts, &Hq.Cleanup.Stop.gather/0).()
    open_files = Application.get_env(:hq, :cleanup_open_files, &Hq.Mem.Probe.open_files/1)
    {:ok, facts, Hq.Cleanup.Stop.plan(targets, facts, [open_files: open_files] ++ stop_opts)}
  rescue
    e -> {:error, Exception.message(e)}
  catch
    kind, reason -> {:error, Exception.format_banner(kind, reason)}
  end

  defp failed_stop_plan(why) do
    %{
      "stop" => [],
      "kept" => [],
      "unsure" => [],
      "pane" => [],
      "shells" => [],
      "notes" => ["The plan for processes and containers failed, so it lists nothing: #{why}"]
    }
  end

  # nil: the worker stays (its pane or worktree is kept for a reason that
  # means someone may still use it), so nothing of it is stopped.
  defp stop_target(w, panes, worktrees, ctx) do
    pane = Enum.find(panes, &(&1["name"] == w["name"]))
    path = w["worktree"] && canonical(w["worktree"])
    wt = path && Enum.find(worktrees, &(&1["path"] == path))

    cond do
      pane && pane["action"] != "close" ->
        nil

      ctx.keep.(w["name"], w["worktree"]) ->
        nil

      (wt && wt["action"] == "kept") and
          Enum.any?(wt["reasons"], &(&1 in [@primary_reason, @own_reason])) ->
        # It ran in a checkout that stays: only what runs under its pane.
        %{name: w["name"], root: nil, shell_pids: shell_pids(pane), stray: false}

      (wt && wt["action"] == "kept") and not Enum.all?(wt["reasons"], &retired_reason?/1) ->
        nil

      true ->
        %{name: w["name"], root: path, shell_pids: shell_pids(pane), stray: false}
    end
  end

  defp retired_reason?(reason), do: Enum.any?(@retired_prefixes, &String.starts_with?(reason, &1))

  defp shell_pids(nil), do: []

  defp shell_pids(pane) do
    case Hq.Herdr.call("pane.process_info", %{"pane_id" => pane["pane_id"]}) do
      {:ok, %{"process_info" => %{"shell_pid" => pid}}} when is_integer(pid) -> [pid]
      _ -> []
    end
  end

  # --strays: leftover worktrees that no worker of the caller covers.
  # A worktree is a stray target only with strong evidence that it was an
  # hq worker's and nobody uses it: a spawn record of an orchestrator that
  # is gone, or the caller's own name. Every other leftover is shown as
  # "not sure" and never stopped: it may be a worktree the person uses.
  defp stray_targets(ctx, worker_roots) do
    %{caller: caller, repo: repo, sessions: sessions} = ctx
    records = Hq.Runs.all()
    orchestrators = other_orchestrators(caller, sessions)

    recorded =
      for r <- records, is_binary(r["worktree"]), into: %{} do
        {canonical(r["worktree"]), r}
      end

    in_use? = fn path ->
      Enum.any?(sessions, &(is_binary(&1["cwd"]) and within?(canonical(&1["cwd"]), path))) or
        Enum.any?(ctx.agents, fn a ->
          cwd = a["foreground_cwd"] || a["cwd"]
          is_binary(cwd) and within?(canonical(cwd), path)
        end)
    end

    # The caller's own feature worktree is never a leftover.
    listed =
      for e <- repo.worktrees,
          e.path != repo.primary,
          !(repo.toplevel && within?(repo.toplevel, e.path)),
          not feature_worktree?(e.path, caller),
          e.path not in worker_roots,
          not in_use?.(e.path),
          do: e.path

    gone =
      for {path, r} <- recorded,
          path not in worker_roots,
          path not in listed,
          not feature_worktree?(path, caller),
          not File.dir?(path),
          not Hq.Session.alive?(r["name"] || ""),
          do: path

    Enum.reduce(listed ++ gone, {[], []}, fn path, {targets, unsure} ->
      base = Path.basename(path)
      r = recorded[path]

      verdict =
        cond do
          r && r["parent"] in [nil, "operator"] ->
            {:unsure, "recorded for no orchestrator"}

          r && r["parent"] != caller.name && Hq.Session.alive?(r["parent"] || "") ->
            {:unsure, "recorded as #{r["parent"]}'s worker"}

          r ->
            {:stray, r["name"] || base}

          o = Enum.find(orchestrators, &(base == &1 or String.starts_with?(base, &1 <> "-"))) ->
            {:unsure, "matches orchestrator #{o}'s naming"}

          String.starts_with?(base, caller.name <> "-") ->
            {:stray, base}

          true ->
            {:unsure, "hq has no record of this worktree"}
        end

      case verdict do
        {:stray, name} ->
          {targets ++ [%{name: name, root: path, shell_pids: [], stray: true}], unsure}

        {:unsure, reason} ->
          {targets, unsure ++ [{path, reason}]}
      end
    end)
  end

  # The orchestrator's feature worktree: the skill has it check out the
  # feature branch in `.worktree/<its-name>` and merge the work there, so the
  # PR and often the dev server live in it. It is the caller's own, even
  # when the orchestrator itself runs in the primary checkout.
  defp feature_worktree?(path, caller), do: Path.basename(path) == caller.name

  # The caller's workers: every recorded spawn of theirs, plus every live
  # session whose spawned_by names them. A recorded name now held by a live
  # session that is NOT the caller's (the name was reused by another run, or
  # the session is too busy to say whose it is) is left alone.
  defp workers(caller, sessions) do
    live = Map.new(sessions, &{&1["name"], &1})

    live_workers =
      for s <- sessions, s["spawned_by"] == caller.name, s["name"] != caller.name do
        %{"name" => s["name"], "pane_id" => s["pane_id"], "worktree" => s["cwd"]}
      end

    {recorded, notes} =
      Hq.Runs.for_parent(caller.name)
      |> Enum.reject(&(&1["name"] == caller.name))
      |> Enum.reduce({[], []}, fn r, {acc, notes} ->
        case Map.get(live, r["name"]) do
          nil ->
            {[r | acc], notes}

          %{"spawned_by" => parent} when parent == caller.name ->
            {[r | acc], notes}

          %{"status" => "busy"} ->
            {acc,
             notes ++
               [
                 "#{r["name"]}: left alone -- its session is busy, so hq " <>
                   "could not confirm it is still yours"
               ]}

          %{"spawned_by" => other} ->
            {acc,
             notes ++
               [
                 "#{r["name"]}: left alone -- that name now belongs to " <>
                   "#{other || "a registered session"}"
               ]}
        end
      end)

    merged =
      Enum.reduce(Enum.reverse(recorded), %{}, fn r, acc ->
        Map.put(acc, r["name"], %{
          "name" => r["name"],
          "pane_id" => r["pane_id"],
          "worktree" => r["worktree"]
        })
      end)

    merged =
      Enum.reduce(live_workers, merged, fn w, acc ->
        Map.update(acc, w["name"], w, fn rec ->
          %{
            rec
            | "pane_id" => w["pane_id"] || rec["pane_id"],
              "worktree" => rec["worktree"] || w["worktree"]
          }
        end)
      end)

    {merged |> Map.values() |> Enum.sort_by(& &1["name"]), notes}
  end

  # nil when the worker has no live pane left (nothing to close).
  defp pane_item(worker, agents, caller, sessions, keep) do
    name = worker["name"]
    by_name = Enum.find(agents, &(&1["name"] == name))
    recorded_pane = worker["pane_id"]

    cond do
      by_name ->
        pane_id = by_name["pane_id"]
        status = by_name["agent_status"]
        holder = Enum.find(sessions, &(&1["pane_id"] == pane_id and &1["name"] != name))

        reason =
          cond do
            pane_id == caller.pane_id -> "orchestrator's own pane"
            holder && holder["name"] != caller.name -> "in use by #{holder["name"]}"
            status not in @closable_statuses -> "agent is #{status || "of unknown status"}"
            keep.(name, worker["worktree"]) -> "--keep"
            true -> nil
          end

        pane_entry(name, pane_id, reason)

      recorded_pane && Enum.find(agents, &(&1["pane_id"] == recorded_pane)) ->
        other = Enum.find(agents, &(&1["pane_id"] == recorded_pane))
        pane_entry(name, recorded_pane, "pane now hosts #{other["name"] || "another agent"}")

      is_binary(recorded_pane) ->
        agentless_pane_item(worker, caller, sessions, keep)

      true ->
        nil
    end
  end

  # A worker whose Claude session has exited is no longer in `agent.list`,
  # but its pane stays open as a bare shell and keeps its Herdr workspace in
  # the sidebar. Close it only when it is plainly the worker's leftover: the
  # shell is the pane's only foreground process, and that shell is still
  # inside the worker's own worktree (Herdr reports the old path even after
  # the directory is removed). Anything else -- a dev server, an editor, a
  # shell somewhere else -- may be the user's, so the pane is kept.
  defp agentless_pane_item(worker, caller, sessions, keep) do
    name = worker["name"]
    pane_id = worker["pane_id"]
    holder = Enum.find(sessions, &(&1["pane_id"] == pane_id and &1["name"] != name))

    case Hq.Herdr.call("pane.process_info", %{"pane_id" => pane_id}) do
      {:error, %{"code" => "pane_not_found"}} ->
        nil

      {:ok, %{"process_info" => info}} when is_map(info) ->
        reason =
          cond do
            pane_id == caller.pane_id -> "orchestrator's own pane"
            holder -> "in use by #{holder["name"]}"
            reason = foreign_process(info) -> reason
            reason = foreign_cwd(info, worker["worktree"]) -> reason
            keep.(name, worker["worktree"]) -> "--keep"
            true -> nil
          end

        pane_entry(name, pane_id, reason)

      {:error, %{"code" => code} = err} ->
        pane_entry(name, pane_id, "could not read the pane: #{err["message"] || code}")

      other ->
        pane_entry(name, pane_id, "could not read the pane: #{inspect(other)}")
    end
  end

  # The same structural match as `Hq.Spawner`'s ready check: exactly one
  # foreground process, and it is the pane's own shell.
  defp foreign_process(%{"foreground_processes" => [%{"pid" => pid}], "shell_pid" => pid}),
    do: nil

  defp foreign_process(%{"foreground_processes" => [_ | _] = procs, "shell_pid" => shell}) do
    names =
      for p <- procs, p["pid"] != shell, uniq: true, do: p["name"] || p["argv0"] || "a process"

    "pane runs #{Enum.join(names, ", ")}"
  end

  defp foreign_process(_info), do: "pane's processes are unknown"

  defp foreign_cwd(_info, nil), do: "no worktree to confirm the pane is the worker's"

  defp foreign_cwd(%{"foreground_processes" => [%{"cwd" => cwd}]}, worktree)
       when is_binary(cwd) do
    if within?(canonical(cwd), canonical(worktree)),
      do: nil,
      else: "pane's shell is in #{cwd}, not the worker's worktree"
  end

  defp foreign_cwd(_info, _worktree), do: "pane's shell directory is unknown"

  defp pane_entry(name, pane_id, nil),
    do: %{"name" => name, "pane_id" => pane_id, "action" => "close", "reason" => nil}

  defp pane_entry(name, pane_id, reason),
    do: %{"name" => name, "pane_id" => pane_id, "action" => "kept", "reason" => reason}

  defp worktree_item(path, names, name_reason, remote, ctx) do
    entry = Enum.find(ctx.repo.worktrees, &(&1.path == path))

    base = %{
      "path" => path,
      "branch" => entry && entry.branch,
      "workers" => names,
      "name_only" => names == [],
      "match" => name_reason
    }

    cond do
      entry == nil and not File.dir?(path) ->
        Map.merge(base, %{"action" => "gone", "reasons" => []})

      entry != nil and entry.prunable and not File.dir?(path) ->
        Map.merge(base, %{"action" => "gone", "reasons" => []})

      true ->
        reasons = worktree_reasons(path, entry, names, name_reason, remote, ctx)
        action = if reasons == [], do: "remove", else: "kept"
        Map.merge(base, %{"action" => action, "reasons" => reasons})
    end
  end

  # Every reason that applies, not just the first: a worktree kept for being
  # dirty AND pushed should say both, so nobody "fixes" one and is surprised.
  defp worktree_reasons(path, entry, names, name_reason, remote, ctx) do
    %{repo: repo, git: git} = ctx

    structural =
      cond do
        entry == nil -> ["not a worktree of #{repo.primary}"]
        entry.path == repo.primary or entry.bare -> [@primary_reason]
        true -> []
      end

    own =
      if (repo.toplevel && within?(repo.toplevel, path)) or feature_worktree?(path, ctx.caller),
        do: [@own_reason],
        else: []

    keep =
      if Enum.any?(names, &ctx.keep.(&1, path)) or ctx.keep.(nil, path),
        do: ["--keep"],
        else: []

    from_panes =
      for p <- ctx.panes, p["name"] in names, p["action"] == "kept", uniq: true, do: p["reason"]

    in_use = in_use_reasons(path, names, ctx)

    git_reasons =
      if entry == nil do
        []
      else
        locked = if entry.locked, do: ["locked"], else: []

        detached =
          if entry.branch == nil and not entry.bare,
            do: ["detached HEAD (its commits may be on no branch)"],
            else: []

        dirty =
          case worktree_status(git, path) do
            :clean -> []
            :dirty -> ["dirty"]
            {:error, why} -> ["could not read its git status (#{why})"]
          end

        locked ++ detached ++ dirty ++ pushed_reasons(git, repo, entry.branch, remote)
      end

    Enum.uniq(
      List.wrap(name_reason) ++ structural ++ own ++ keep ++ from_panes ++ in_use ++ git_reasons
    )
  end

  # Anyone other than this worktree's own workers whose working directory is
  # inside it: another hq session (the caller included), or any Herdr pane
  # that is not a caller's worker pane about to be closed. This worktree's own
  # workers are judged by their pane's reason instead.
  defp in_use_reasons(path, names, ctx) do
    hq_users =
      for s <- ctx.sessions,
          s["name"] not in names,
          is_binary(s["cwd"]),
          within?(canonical(s["cwd"]), path),
          do: s["name"]

    herdr_users =
      for a <- ctx.agents,
          a["pane_id"] not in ctx.closing_panes,
          a["name"] not in names,
          cwd = a["foreground_cwd"] || a["cwd"],
          is_binary(cwd),
          within?(canonical(cwd), path),
          do: a["name"] || "pane #{a["pane_id"]}"

    (hq_users ++ herdr_users) |> Enum.uniq() |> Enum.map(&"in use by #{&1}")
  end

  defp pushed_reasons(_git, _repo, nil, _remote), do: []

  defp pushed_reasons(_git, _repo, branch, {:reachable, on_origin}) do
    if MapSet.member?(on_origin, branch), do: ["PR branch pushed to origin"], else: []
  end

  defp pushed_reasons(git, repo, branch, {:unreachable, _why}) do
    if local_push_evidence?(git, repo, branch),
      do: ["PR branch pushed to origin (judged from local refs: origin was unreachable)"],
      else: []
  end

  defp pushed_reasons(_git, _repo, _branch, :none), do: []

  # `.worktree/<caller>-<suffix>` worktrees no record or live session ties to
  # the caller. Returned as {path, reason-or-nil}; a non-nil reason keeps it.
  defp unrecorded_worktrees(caller, repo, sessions, known_paths) do
    prefix = caller.name <> "-"
    orchestrators = other_orchestrators(caller, sessions)
    records = Hq.Runs.all()

    for e <- repo.worktrees,
        e.path != repo.primary,
        e.path not in known_paths,
        Path.basename(Path.dirname(e.path)) == ".worktree",
        base = Path.basename(e.path),
        String.starts_with?(base, prefix) do
      reason =
        cond do
          base in orchestrators ->
            "named after orchestrator #{base}"

          o = Enum.find(orchestrators, &String.starts_with?(base, &1 <> "-")) ->
            "matches orchestrator #{o}'s naming"

          r = Enum.find(records, &(&1["name"] == base and &1["parent"] != caller.name)) ->
            "recorded as #{r["parent"]}'s worker"

          true ->
            nil
        end

      {e.path, reason}
    end
  end

  # Every orchestrator hq knows of other than the caller: anything that has
  # spawned a worker (live or recorded) and any registered session.
  defp other_orchestrators(caller, sessions) do
    parents =
      Enum.map(Hq.Runs.all(), & &1["parent"]) ++
        Enum.map(sessions, & &1["spawned_by"]) ++
        Enum.map(Hq.Roster.remembered(), & &1["spawned_by"])

    registered =
      for s <- sessions ++ Hq.Roster.remembered(),
          s["spawned_by"] == nil,
          s["status"] != "busy",
          do: s["name"]

    (parents ++ registered)
    |> Enum.filter(&is_binary/1)
    |> Enum.reject(&(&1 in [caller.name, "operator"]))
    |> Enum.uniq()
  end

  # --keep <worker-or-dir>: a worker name, a worktree's directory name, or a
  # path (absolute, or relative to the caller's cwd). Over-matching here only
  # ever keeps more.
  defp keep_matcher([], _cwd), do: fn _name, _path -> false end

  defp keep_matcher(values, cwd) do
    paths = Enum.map(values, &canonical(Path.expand(&1, cwd)))

    fn name, path ->
      (name != nil and name in values) or
        (is_binary(path) and
           (Path.basename(canonical(path)) in values or canonical(path) in paths))
    end
  end

  defp unmatched_keep_notes(values, workers, worktrees, cwd) do
    for v <- values,
        single = keep_matcher([v], cwd),
        not Enum.any?(workers, &single.(&1["name"], &1["worktree"])),
        not Enum.any?(worktrees, &single.(nil, &1["path"])),
        do: "--keep #{v} matched nothing"
  end

  # -- origin ---------------------------------------------------------------

  # One `git ls-remote --heads origin <refs...>` for every candidate branch:
  # authoritative, and a single network round trip for a whole cleanup.
  defp remote_branches(git, repo, candidates) do
    branches =
      for {path, _, _} <- candidates,
          e = Enum.find(repo.worktrees, &(&1.path == path)),
          e && e.branch,
          uniq: true,
          do: e.branch

    if branches == [] do
      :none
    else
      args = [
        "-C",
        repo.cwd,
        "ls-remote",
        "--heads",
        "origin" | Enum.map(branches, &"refs/heads/#{&1}")
      ]

      task =
        Task.async(fn -> System.cmd(git, args, stderr_to_stdout: true, env: @git_env) end)

      case Task.yield(task, ls_remote_timeout()) || Task.shutdown(task, :brutal_kill) do
        {:ok, {out, 0}} ->
          heads =
            for line <- String.split(out, "\n"),
                [_, ref] <- [Regex.run(~r/^[0-9a-f]{40,64}\trefs\/heads\/(.+)$/, line)],
                into: MapSet.new(),
                do: ref

          {:reachable, heads}

        {:ok, {out, code}} ->
          {:unreachable, "git ls-remote exited #{code}: #{first_line(out)}"}

        _ ->
          {:unreachable, "git ls-remote timed out after #{ls_remote_timeout()}ms"}
      end
    end
  end

  defp ls_remote_timeout,
    do: Application.get_env(:hq, :ls_remote_timeout_ms, @ls_remote_timeout_ms)

  defp local_push_evidence?(git, repo, branch) do
    upstream? =
      match?(
        {:ok, remote} when remote != "",
        git_out(git, ["-C", repo.cwd, "config", "--get", "branch.#{branch}.remote"])
      )

    tracking? =
      match?(
        {:ok, _},
        git_out(git, [
          "-C",
          repo.cwd,
          "rev-parse",
          "--verify",
          "--quiet",
          "refs/remotes/origin/#{branch}"
        ])
      )

    upstream? or tracking?
  end

  defp remote_notes({:unreachable, why}) do
    [
      "origin was unreachable (#{why}). \"Pushed to origin\" was judged from local refs " <>
        "only: a configured upstream or a refs/remotes/origin/<branch> ref."
    ]
  end

  defp remote_notes(_), do: []

  # -- execute --------------------------------------------------------------

  defp execute(plan, git, repo, caller) do
    {panes, aborted} = close_panes(plan.panes)

    # Stop before removing: a process must not lose its folder while it
    # runs, and a worktree whose items did not all stop stays, so the next
    # cleanup finds them again.
    {stop, blocked} = run_stops(plan, panes, aborted)

    kept_pane_reasons =
      for p <- panes, p["action"] == "kept", into: %{}, do: {p["name"], p["reason"]}

    worktrees =
      Enum.map(plan.worktrees, fn wt ->
        late = for n <- wt["workers"], r = kept_pane_reasons[n], uniq: true, do: r

        cond do
          wt["action"] != "remove" ->
            wt

          aborted ->
            kept(wt, ["Herdr became unreachable mid-cleanup (#{aborted}); nothing removed"])

          late != [] ->
            kept(wt, late)

          blocked[wt["path"]] ->
            kept(wt, blocked[wt["path"]])

          # Re-read right before removing: the plan's status is a moment old.
          worktree_status(git, wt["path"]) != :clean ->
            kept(wt, ["dirty"])

          true ->
            remove_worktree(git, repo, wt)
        end
      end)

    prune =
      case git_out(git, ["-C", repo.cwd, "worktree", "prune"]) do
        {:ok, _} -> :ok
        {:error, why} -> {:error, why}
      end

    cleaned = cleaned_workers(plan.workers, panes, worktrees)
    Hq.Runs.drop(caller.name, cleaned)

    notes =
      case prune do
        :ok -> plan.notes
        {:error, why} -> plan.notes ++ ["git worktree prune failed: #{why}"]
      end

    %{plan | panes: panes, worktrees: worktrees, notes: notes, stop: stop}
  end

  @pane_exit_ms 15_000

  # --yes: stop what the plan listed, from a second look taken after the
  # panes closed. Only targets whose pane really closed (or had none) and
  # strays take part, and an item stops only when both looks list it, or
  # when it ran under a closed pane and keeps running without it. Returns
  # the section to show and, per worktree, the reasons to keep it.
  defp run_stops(%{stop: nil}, _panes, _aborted), do: {nil, %{}}

  # The panes are closed by now, so a fault here must not end the cleanup:
  # every listed item counts as not stopped, its worktree stays, and the
  # pane and worktree work goes on as before.
  defp run_stops(plan, panes, aborted) do
    do_run_stops(plan, panes, aborted)
  rescue
    e -> failed_stops(plan, Exception.message(e))
  catch
    kind, reason -> failed_stops(plan, Exception.format_banner(kind, reason))
  end

  defp failed_stops(plan, why) do
    first = plan.stop
    missed = for i <- first["stop"], do: outcome(i, "skipped", "the stop step failed: #{why}")

    section = %{
      "executed" => true,
      "stop" => missed,
      "kept" => first["kept"],
      "unsure" => first["unsure"],
      "shells" => first["shells"] || [],
      "pane" => [],
      "notes" =>
        (first["notes"] || []) ++
          [
            "The stop step failed part way (#{why}), so some items may have stopped. " <>
              "Run `hq cleanup` again to see what still runs."
          ]
    }

    {section, blocked_roots(missed, plan.stop_targets)}
  end

  # For each worker worktree, why it stays: the items of it that did not stop.
  defp blocked_roots(items, targets) do
    roots = Map.new(targets, &{&1.name, &1})

    for i <- items,
        i["outcome"] in ["skipped", "failed"],
        t = roots[i["target"]],
        t != nil and not t.stray and is_binary(t.root),
        reduce: %{} do
      acc -> Map.update(acc, t.root, [not_stopped(i)], &(&1 ++ [not_stopped(i)]))
    end
  end

  defp do_run_stops(plan, panes, aborted) do
    first = plan.stop
    closed = for p <- panes, p["action"] == "closed", into: MapSet.new(), do: p["name"]
    listed = MapSet.new(plan.panes, & &1["name"])

    targets =
      if aborted do
        []
      else
        for t <- plan.stop_targets,
            t.stray or MapSet.member?(closed, t.name) or not MapSet.member?(listed, t.name),
            do: %{t | shell_pids: []}
      end

    closed_panes = Enum.filter(first["pane"], &MapSet.member?(closed, &1["target"]))
    pane_pids = closed_panes |> Enum.flat_map(& &1["pids"]) |> MapSet.new()
    allowed = MapSet.new(first["stop"], &stop_key/1)

    # A worker's agent takes a moment to exit after its pane closes; seen
    # still running, it would count as someone working in the worktree.
    agents = Enum.flat_map(closed_panes, & &1["agent_pids"])
    wait_ms = Application.get_env(:hq, :cleanup_pane_exit_ms, @pane_exit_ms)
    still = Hq.Cleanup.Stopper.wait_for_exit(agents, wait_ms)

    wait_notes =
      if still == [],
        do: [],
        else: [
          "an agent still ran under a closed pane after #{div(wait_ms, 1000)} s " <>
            "(pid #{Enum.join(still, ", ")}), so nothing of its worktree was stopped."
        ]

    second =
      cond do
        aborted -> {:error, "Herdr became unreachable mid-cleanup (#{aborted})"}
        targets == [] or (MapSet.size(allowed) == 0 and MapSet.size(pane_pids) == 0) -> :none
        true -> gather_and_plan(targets, plan.stop_opts)
      end

    {attempted, base, facts} =
      case second do
        {:ok, facts, again} ->
          to_stop =
            Enum.filter(again["stop"], fn i ->
              MapSet.member?(allowed, stop_key(i)) or
                (i["type"] == "process" and MapSet.member?(pane_pids, i["pid"]))
            end)

          {stop_now(to_stop, facts), again, facts}

        _ ->
          {[], first, nil}
      end

    done = MapSet.new(attempted, &stop_key/1)
    names = MapSet.new(targets, & &1.name)

    missed =
      for i <- first["stop"], not MapSet.member?(done, stop_key(i)) do
        Map.merge(i, why_not(i, second, names, facts, base))
      end

    blocked = blocked_roots(attempted ++ missed, plan.stop_targets)

    second_notes =
      case {second, first["stop"]} do
        {{:error, why}, [_ | _]} -> ["The second check failed, so nothing was stopped: #{why}"]
        _ -> []
      end

    section = %{
      "executed" => true,
      "stop" => Enum.sort_by(attempted ++ missed, &{not (&1["stray"] == true), &1["target"]}),
      "kept" => base["kept"],
      "unsure" => base["unsure"],
      "shells" => base["shells"] || [],
      "pane" => closed_panes,
      "notes" => (base["notes"] || []) ++ wait_notes ++ second_notes
    }

    {section, blocked}
  end

  defp stop_key(%{"type" => "compose", "project" => p}), do: {:compose, p}
  defp stop_key(%{"pid" => pid}), do: {:process, pid}

  defp stop_now(items, facts) do
    comm = Map.new(facts.processes || [], &{&1.pid, &1.comm})
    procs = for i <- items, i["type"] == "process", do: %{pid: i["pid"], comm: comm[i["pid"]]}
    projects = for i <- items, i["type"] == "compose", do: i["project"]

    p_out = Hq.Cleanup.Stopper.stop_processes(procs)
    c_out = Hq.Cleanup.Stopper.compose_down_all(projects)

    Enum.map(items, fn
      %{"type" => "compose"} = i ->
        case c_out[i["project"]] do
          :ok -> Map.put(i, "outcome", "stopped")
          {:error, why} -> outcome(i, "failed", "docker compose down failed: #{why}")
        end

      i ->
        case p_out[i["pid"]] do
          {:stopped, :term} -> Map.put(i, "outcome", "stopped")
          {:stopped, :kill} -> outcome(i, "stopped", "KILL")
          :ended -> Map.put(i, "outcome", "ended")
          {:skipped, why} -> outcome(i, "skipped", why)
          {:failed, why} -> outcome(i, "failed", why)
        end
    end)
  end

  # Why an item the dry run listed was not stopped.
  defp why_not(i, second, names, facts, base) do
    cond do
      match?({:error, _}, second) ->
        {:error, why} = second
        %{"outcome" => "skipped", "detail" => why}

      not MapSet.member?(names, i["target"]) ->
        %{"outcome" => "skipped", "detail" => "its pane was not closed"}

      facts == nil ->
        %{"outcome" => "skipped", "detail" => "it was not checked again"}

      i["type"] == "compose" and facts.containers == nil ->
        %{"outcome" => "skipped", "detail" => "the containers could not be read again"}

      i["type"] == "compose" and not Enum.any?(facts.containers, &(&1.project == i["project"])) ->
        %{"outcome" => "ended"}

      i["type"] == "process" and facts.processes == nil ->
        %{"outcome" => "skipped", "detail" => "the processes could not be read again"}

      i["type"] == "process" and not Enum.any?(facts.processes, &(&1.pid == i["pid"])) ->
        %{"outcome" => "ended"}

      found = Enum.find(base["kept"] ++ base["unsure"], &(stop_key(&1) == stop_key(i))) ->
        %{"outcome" => "skipped", "detail" => found["reason"]}

      true ->
        %{"outcome" => "skipped", "detail" => "the second check did not list it"}
    end
  end

  defp outcome(i, outcome, detail), do: Map.merge(i, %{"outcome" => outcome, "detail" => detail})

  defp not_stopped(%{"type" => "compose"} = i),
    do: "#{i["project"]} (containers) did not stop: #{i["detail"]}"

  defp not_stopped(i), do: "#{i["name"]} pid #{i["pid"]} did not stop: #{i["detail"]}"

  defp close_panes(panes) do
    {closed, aborted} =
      Enum.reduce(panes, {[], nil}, fn
        %{"action" => "close"} = p, {acc, nil} ->
          case Hq.Herdr.call("pane.close", %{"pane_id" => p["pane_id"]}) do
            {:ok, _} ->
              {[%{p | "action" => "closed"} | acc], nil}

            {:error, %{"code" => "confirmation_required"}} ->
              {[%{p | "action" => "kept", "reason" => @group_confirmation} | acc], nil}

            {:error, %{"code" => code} = err} ->
              reason = "pane close failed: #{err["message"] || code}"
              {[%{p | "action" => "kept", "reason" => reason} | acc], nil}

            {:error, transport} ->
              why = inspect(transport)
              {[%{p | "action" => "kept", "reason" => "Herdr unreachable (#{why})"} | acc], why}
          end

        %{"action" => "close"} = p, {acc, aborted} ->
          reason = "not attempted: Herdr became unreachable (#{aborted})"
          {[%{p | "action" => "kept", "reason" => reason} | acc], aborted}

        p, {acc, aborted} ->
          {[p | acc], aborted}
      end)

    {Enum.reverse(closed), aborted}
  end

  # Plain `git worktree remove` -- never --force, so git itself refuses a
  # dirty or locked worktree even if every check above were wrong.
  defp remove_worktree(git, repo, wt) do
    case System.cmd(git, ["-C", repo.cwd, "worktree", "remove", wt["path"]],
           stderr_to_stdout: true,
           env: @git_env
         ) do
      {_, 0} -> Map.merge(wt, %{"action" => "removed", "reasons" => []})
      {out, _} -> kept(wt, ["git refused: #{first_line(out)}"])
    end
  end

  defp kept(wt, reasons), do: Map.merge(wt, %{"action" => "kept", "reasons" => reasons})

  # A worker is done with once its pane is closed (or already gone) and every
  # worktree it used is removed (or already gone). Anything kept stays in the
  # record so the next cleanup still finds it.
  defp cleaned_workers(workers, panes, worktrees) do
    for w <- workers,
        pane_done?(Enum.find(panes, &(&1["name"] == w["name"]))),
        Enum.all?(worktrees, &(w["name"] not in &1["workers"] or worktree_done?(&1))),
        do: w["name"]
  end

  # The primary checkout and the orchestrator's own worktree are never
  # cleanup's to remove, so a worker that only ever ran there is finished
  # once its pane is; keeping its record would list it again every time.
  defp worktree_done?(wt) do
    wt["action"] in ["removed", "gone"] or
      Enum.any?(wt["reasons"], &(&1 in [@primary_reason, @own_reason]))
  end

  defp pane_done?(nil), do: true
  defp pane_done?(pane), do: pane["action"] == "closed"

  # -- result + rendering ---------------------------------------------------

  defp result(plan, caller, repo, opts) do
    %{
      "dry_run" => not opts.yes,
      "caller" => caller.name,
      "caller_pane" => caller.pane_id,
      "repo" => repo.primary,
      "panes" => plan.panes,
      "worktrees" => plan.worktrees,
      "stop" => plan.stop,
      "notes" => plan.notes,
      "command" => yes_command(opts)
    }
  end

  defp yes_command(opts) do
    flags =
      ["--yes"] ++
        if(opts.include_unrecorded, do: ["--include-unrecorded"], else: []) ++
        if(opts.strays, do: ["--strays"], else: []) ++
        Enum.flat_map(opts.keep, &["--keep", shell_quote(&1)])

    Enum.join(["hq", "cleanup" | flags], " ")
  end

  defp shell_quote(s) do
    if Regex.match?(~r/^[A-Za-z0-9_.\/:@%+=,-]+$/, s),
      do: s,
      else: "'" <> String.replace(s, "'", "'\\''") <> "'"
  end

  @doc "Renders a cleanup result for the terminal."
  @spec render(map()) :: String.t()
  def render(r) do
    dry? = r["dry_run"]
    repo = r["repo"]
    panes = r["panes"] || []
    worktrees = Enum.reject(r["worktrees"] || [], &(&1["action"] == "gone"))

    {close_word, remove_word} =
      if dry?, do: {"will close", "will remove"}, else: {"closed", "removed"}

    {close_action, remove_action} = if dry?, do: {"close", "remove"}, else: {"closed", "removed"}

    to_close = Enum.filter(panes, &(&1["action"] == close_action))
    to_remove = Enum.filter(worktrees, &(&1["action"] == remove_action))
    kept_panes = Enum.filter(panes, &(&1["action"] == "kept"))
    kept_worktrees = Enum.filter(worktrees, &(&1["action"] == "kept"))

    header =
      if dry?,
        do: "hq cleanup -- DRY RUN for `#{r["caller"]}` in #{repo}. Nothing has been changed.",
        else: "hq cleanup for `#{r["caller"]}` in #{repo}."

    own = %{
      "name" => r["caller"],
      "pane_id" => r["caller_pane"],
      "reason" => "orchestrator's own pane"
    }

    kept_lines =
      Enum.map([own | kept_panes], fn p ->
        "  pane      #{pad(p["name"], 22)} #{pad(p["pane_id"], 8)} #{p["reason"]}"
      end) ++
        Enum.map(kept_worktrees, fn wt ->
          "  worktree  #{pad(rel(wt["path"], repo), 30)} #{pad(wt["branch"] || "-", 24)} " <>
            name_only_tag(wt) <> Enum.join(wt["reasons"], "; ")
        end)

    sections = [
      header,
      "",
      section(
        "#{close_word} (#{count(to_close, "pane")})",
        Enum.map(to_close, fn p ->
          "  #{pad(p["name"], 22)} #{p["pane_id"]}"
        end)
      ),
      section(
        "#{remove_word} (#{count(to_remove, "worktree")})",
        Enum.map(to_remove, fn wt ->
          "  #{pad(rel(wt["path"], repo), 30)} #{pad(wt["branch"] || "-", 24)} " <>
            String.trim_trailing(name_only_tag(wt))
        end)
      ),
      section("kept (#{length(kept_lines)})", kept_lines),
      Hq.Cleanup.Stop.render(r["stop"]),
      "branches: none deleted. Removing a clean worktree loses nothing -- every commit " <>
        "stays on its branch."
    ]

    notes =
      case r["notes"] || [] do
        [] -> []
        notes -> ["", "notes:" | Enum.map(notes, &"  - #{&1}")]
      end

    tail =
      if dry?,
        do: ["", "To run this plan:", "  #{r["command"]}"],
        else: []

    (Enum.reject(sections, &is_nil/1) ++ notes ++ tail)
    |> Enum.join("\n")
    |> String.replace(~r/[ \t]+\n/, "\n")
  end

  defp section(title, []), do: "#{title}: nothing\n"
  defp section(title, lines), do: Enum.join(["#{title}:" | lines], "\n") <> "\n"

  defp count(list, noun), do: "#{length(list)} #{noun}#{if length(list) == 1, do: "", else: "s"}"

  defp name_only_tag(%{"name_only" => true}), do: "[matched by name only] "
  defp name_only_tag(_), do: ""

  defp pad(nil, n), do: String.pad_trailing("-", n)
  defp pad(s, n), do: String.pad_trailing(to_string(s), n)

  defp rel(path, repo) do
    if is_binary(repo) and String.starts_with?(path, repo <> "/"),
      do: Path.relative_to(path, repo),
      else: path
  end

  # -- git ------------------------------------------------------------------

  defp git_out(git, args) do
    case System.cmd(git, args, stderr_to_stdout: true, env: @git_env) do
      {out, 0} -> {:ok, String.trim(out)}
      {out, code} -> {:error, "git #{Enum.join(args, " ")} exited #{code}: #{first_line(out)}"}
    end
  end

  defp worktree_status(git, path) do
    case System.cmd(git, ["-C", path, "status", "--porcelain"],
           stderr_to_stdout: true,
           env: @git_env
         ) do
      {"", 0} -> :clean
      {out, 0} -> if String.trim(out) == "", do: :clean, else: :dirty
      {out, _} -> {:error, first_line(out)}
    end
  end

  # `git worktree list --porcelain -z`: NUL-terminated lines, records
  # separated by an empty line. The first record is always the primary.
  defp parse_worktrees(listing) do
    listing
    |> String.split("\0")
    |> Enum.chunk_by(&(&1 == ""))
    |> Enum.reject(&(&1 == [] or hd(&1) == ""))
    |> Enum.map(&parse_worktree/1)
    |> Enum.reject(&is_nil(&1.path))
  end

  defp parse_worktree(lines) do
    Enum.reduce(
      lines,
      %{path: nil, branch: nil, bare: false, locked: false, prunable: false},
      fn
        "worktree " <> path, acc -> %{acc | path: canonical(path)}
        "branch refs/heads/" <> branch, acc -> %{acc | branch: branch}
        "bare", acc -> %{acc | bare: true}
        "locked" <> _, acc -> %{acc | locked: true}
        "prunable" <> _, acc -> %{acc | prunable: true}
        _, acc -> acc
      end
    )
  end

  defp first_line(out), do: out |> String.trim() |> String.split("\n") |> hd()

  # -- paths ----------------------------------------------------------------

  defp within?(inner, outer), do: inner == outer or String.starts_with?(inner, outer <> "/")

  # Symlinks resolved component by component: git reports worktree paths with
  # symlinks resolved (/tmp is /private/tmp on macOS), while a session's cwd is
  # whatever it was given. Comparing un-resolved paths would miss a match --
  # which, for an "in use" or "own worktree" check, would mean removing
  # something that should have been kept.
  @doc false
  @spec canonical(String.t()) :: String.t()
  def canonical(path), do: canonical(Path.expand(path), 0)

  defp canonical(path, depth) when depth > 32, do: path

  defp canonical(path, depth) do
    [root | parts] = Path.split(path)
    walk(root, parts, depth)
  end

  defp walk(acc, [], _depth), do: acc

  defp walk(acc, [part | rest], depth) do
    next = Path.join(acc, part)

    case :file.read_link(next) do
      {:ok, target} ->
        resolved = Path.expand(to_string(target), acc)
        canonical(Path.join([resolved | rest]), depth + 1)

      {:error, _} ->
        walk(next, rest, depth)
    end
  end
end
