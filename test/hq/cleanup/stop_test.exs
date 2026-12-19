defmodule Hq.Cleanup.StopTest do
  # The planner is a pure function of facts. Every fence has a test that
  # shows the item is NOT stopped. Paths are not resolved (`canonical` is
  # the identity) and checkouts come from a fake `locate`.
  use ExUnit.Case, async: true

  alias Hq.Cleanup.Stop

  @mib 1024 * 1024
  @r "/repo/.worktree"
  @gradle "/usr/bin/java -cp gradle.jar org.gradle.launcher.daemon.bootstrap.GradleDaemon 8.14"

  defp p(pid, ppid, comm, mem \\ 10, args \\ nil),
    do: %{pid: pid, ppid: ppid, comm: comm, args: args || comm, mem: mem * @mib}

  defp facts(procs, cwds, over \\ []) do
    Map.merge(
      %{
        processes: procs,
        cwds: cwds,
        containers: [],
        container_mem: %{},
        tcp: %{listen: %{}, conns: []},
        daemon_pid: 900,
        notes: []
      },
      Map.new(over)
    )
  end

  defp target(name, over \\ []),
    do:
      Map.merge(%{name: name, root: "#{@r}/#{name}", shell_pids: [], stray: false}, Map.new(over))

  # A folder's checkout: the main checkout is /repo, worktrees are under @r.
  defp locate(dir) do
    case Regex.run(~r{^(/repo/\.worktree/[^/]+)}, dir) do
      [_, root] -> {:root, root, :linked}
      _ -> if String.starts_with?(dir, "/repo"), do: {:root, "/repo", :main}, else: :none
    end
  end

  defp plan(targets, facts, opts \\ []) do
    Stop.plan(
      targets,
      facts,
      Keyword.merge([canonical: & &1, locate: &locate/1, exists?: fn _ -> true end], opts)
    )
  end

  defp pids(items), do: Enum.map(items, & &1["pid"])

  defp reason(plan, pid),
    do: Enum.find(plan["kept"] ++ plan["unsure"], &(&1["pid"] == pid))["reason"]

  describe "processes" do
    test "a leftover in the worktree's folder is stopped, and a neighbour worktree is not touched" do
      f =
        facts([p(10, 1, "node", 300), p(11, 1, "node", 300)], %{
          10 => "#{@r}/ca-general/app",
          11 => "#{@r}/ca-general-28/app"
        })

      r = plan([target("ca-general")], f)
      assert pids(r["stop"]) == [10]
      assert [%{"evidence" => "folder", "target" => "ca-general"}] = r["stop"]
    end

    test "a build daemon goes to the worktree where it has the most files open, as in hq mem" do
      daemon = p(20, 1, "java", 900, @gradle)
      f = facts([daemon], %{20 => "/Users/me/.gradle/daemon/8.14"})

      only_here = fn _ -> %{20 => ["#{@r}/a/build/x.jar", "/Users/me/.gradle/caches/y.jar"]} end
      r = plan([target("a")], f, open_files: only_here)
      assert [%{"pid" => 20, "evidence" => "files"} = item] = r["stop"]
      refute Map.has_key?(item, "also")

      # Files in other checkouts do not keep it: they are shown.
      shared = fn _ ->
        %{
          20 => [
            "#{@r}/a/build/x.jar",
            "#{@r}/a/build/w.jar",
            "#{@r}/b/build/v.jar",
            "/repo/build/z.jar",
            "/repo/build/y.jar",
            "/repo/build/u.jar"
          ]
        }
      end

      r = plan([target("a")], f, open_files: shared)
      assert [%{"pid" => 20, "also" => also}] = r["stop"]
      assert Enum.sort(also) == ["b", "repo"]

      # Most of its files are in another worktree: it is that worktree's.
      elsewhere = fn _ -> %{20 => ["#{@r}/a/x.jar", "#{@r}/b/y.jar", "#{@r}/b/z.jar"]} end
      r = plan([target("a")], f, open_files: elsewhere)
      assert r["stop"] == [] and r["kept"] == []
    end

    test "a build daemon is kept while a build from another worktree is connected to it" do
      daemon = p(20, 1, "java", 900, @gradle)
      client = p(25, 1, "java", 100, "/usr/bin/java -cp gradle-wrapper.jar GradleWrapperMain")

      tcp = %{
        listen: %{20 => [50123]},
        conns: [%{pid: 25, local_port: 61000, remote_host: "127.0.0.1", remote_port: 50123}]
      }

      f =
        facts([daemon, client], %{20 => "/Users/me/.gradle/daemon/8.14", 25 => "#{@r}/b"},
          tcp: tcp
        )

      r = plan([target("a")], f, open_files: fn _ -> %{20 => ["#{@r}/a/build/x.jar"]} end)
      assert r["stop"] == []
      assert reason(r, 20) == "in use by java (pid 25)"
    end

    test "a build process in the worktree's folder needs no open files" do
      f = facts([p(21, 1, "java", 900, @gradle)], %{21 => "#{@r}/a"})
      r = plan([target("a")], f, open_files: fn _ -> %{} end)
      assert [%{"pid" => 21, "evidence" => "folder"}] = r["stop"]
    end

    test "the hq daemon, its parents and the parents of a Claude session are never stopped" do
      procs = [
        p(500, 1, "herdr"),
        p(501, 500, "-zsh"),
        p(502, 501, "claude"),
        p(899, 1, "launcher"),
        p(900, 899, "beam.smp")
      ]

      f = facts(procs, Map.new([500, 899, 900], &{&1, "#{@r}/a"}))
      r = plan([target("a")], f)
      assert r["stop"] == []
      assert reason(r, 900) == "the hq daemon itself"
      assert reason(r, 899) == "a parent process of the hq daemon or of an agent session"
      assert reason(r, 500) == "a parent process of the hq daemon or of an agent session"
    end

    test "an agent session (claude, agy, gemini) in the worktree not under the worker's pane keeps everything" do
      f =
        facts([p(30, 1, "claude", 400), p(31, 1, "node", 200)], %{
          30 => "#{@r}/a",
          31 => "#{@r}/a"
        })

      r = plan([target("a")], f)
      assert r["stop"] == []
      assert reason(r, 30) == "an agent session works there (pid 30)"
      assert reason(r, 31) == "an agent session works there (pid 30)"

      agy_f =
        facts([p(32, 1, "/Users/me/.local/bin/agy", 400), p(33, 1, "node", 200)], %{
          32 => "#{@r}/a",
          33 => "#{@r}/a"
        })

      agy_r = plan([target("a")], agy_f)
      assert agy_r["stop"] == []
      assert reason(agy_r, 33) == "an agent session works there (pid 32)"

      gemini_f =
        facts(
          [
            p(
              34,
              1,
              "node",
              400,
              "node /opt/lib/node_modules/@google/gemini-cli/bundle/gemini.js"
            ),
            p(35, 1, "node", 200)
          ],
          %{34 => "#{@r}/a", 35 => "#{@r}/a"}
        )

      gemini_r = plan([target("a")], gemini_f)
      assert gemini_r["stop"] == []
      assert reason(gemini_r, 35) == "an agent session works there (pid 34)"
    end

    test "the worker's own Claude session, under its closing pane, does not keep the worktree" do
      procs = [p(500, 1, "herdr"), p(80, 500, "-zsh"), p(81, 80, "claude"), p(82, 1, "node")]
      f = facts(procs, %{81 => "#{@r}/a", 82 => "#{@r}/a"})
      r = plan([target("a", shell_pids: [80])], f)
      assert pids(r["stop"]) == [82]
    end

    test "an editor's language server opened in the worktree is kept with its editor" do
      editor = "/Applications/Visual Studio Code.app/Contents/MacOS/Electron"

      f =
        facts([p(40, 1, editor, 500), p(41, 40, "java", 700)], %{
          40 => "/",
          41 => "#{@r}/a"
        })

      r = plan([target("a")], f)
      assert r["stop"] == []
      assert reason(r, 41) == "started by Visual Studio Code (pid 40), which keeps running"
    end

    test "a child stops with its parent; a child of a kept parent is kept too" do
      procs = [p(50, 1, "node"), p(51, 50, "esbuild"), p(52, 1, "node"), p(53, 52, "esbuild")]
      cwds = %{50 => "#{@r}/a", 51 => "#{@r}/a", 52 => "#{@r}/a", 53 => "#{@r}/a"}
      # Something outside uses 52's port.
      tcp = %{
        listen: %{52 => [3000]},
        conns: [%{pid: 77, local_port: 5000, remote_host: "127.0.0.1", remote_port: 3000}]
      }

      r = plan([target("a")], facts(procs ++ [p(77, 1, "Safari")], cwds, tcp: tcp))

      assert Enum.sort(pids(r["stop"])) == [50, 51]
      assert reason(r, 52) == "in use by Safari (pid 77)"
      assert reason(r, 53) == "started by node (pid 52), which keeps running"
    end

    test "a connection that comes through Docker keeps the process" do
      tcp = %{
        listen: %{60 => [8652]},
        conns: [%{pid: 61, local_port: 6000, remote_host: "127.0.0.1", remote_port: 8652}]
      }

      procs = [p(60, 1, "java"), p(61, 1, "/Applications/Docker.app/x/com.docker.backend")]
      r = plan([target("a")], facts(procs, %{60 => "#{@r}/a"}, tcp: tcp))
      assert reason(r, 60) == "in use by a container (through Docker)"
    end

    test "connections that could not be read keep everything" do
      r = plan([target("a")], facts([p(70, 1, "node")], %{70 => "#{@r}/a"}, tcp: nil))
      assert r["stop"] == []
      assert reason(r, 70) == "the connections could not be read"
    end

    test "processes under the closing pane are counted, not listed, and do not count as users" do
      procs = [p(80, 500, "-zsh", 5), p(81, 80, "claude", 300), p(82, 1, "node", 200)]

      tcp = %{
        listen: %{82 => [3000]},
        conns: [%{pid: 81, local_port: 5000, remote_host: "127.0.0.1", remote_port: 3000}]
      }

      f = facts([p(500, 1, "herdr") | procs], %{82 => "#{@r}/a"}, tcp: tcp)
      r = plan([target("a", shell_pids: [80])], f)
      assert pids(r["stop"]) == [82]
      assert [%{"target" => "a", "count" => 2, "bytes" => bytes} = pane] = r["pane"]
      assert bytes == 305 * @mib
      assert pane["pids"] == [80, 81] and pane["agent_pids"] == [81]
    end

    test "nothing is stopped when the processes or their folders could not be read" do
      r = plan([target("a")], facts(nil, %{}))
      assert r["stop"] == []
      assert Enum.any?(r["notes"], &(&1 =~ "No process is stopped"))

      r = plan([target("a")], facts([p(1, 0, "x")], nil))
      assert r["stop"] == []
    end
  end

  describe "strays" do
    test "a stray worktree with a Claude session in it is only shown, as not sure" do
      procs = [p(90, 1, "claude"), p(91, 1, "node", 200)]
      f = facts(procs, %{90 => "#{@r}/old", 91 => "#{@r}/old"})
      r = plan([target("old", stray: true)], f)
      assert r["stop"] == []
      assert reason(r, 91) == "an agent session works there (pid 90)"
    end

    test "leftovers in a not-sure folder, or in a removed folder with no record, are only shown" do
      procs = [p(92, 1, "node", 200), p(93, 1, "java", 300), p(94, 1, "java", 300)]
      cwds = %{92 => "#{@r}/mine", 93 => "#{@r}/gone-one/app", 94 => "/tmp/gone"}

      r =
        plan([], facts(procs, cwds),
          unsure: [{"#{@r}/mine", "hq has no record of this worktree"}],
          gone_scope: ["/repo"],
          exists?: fn path -> not String.contains?(path, "gone") end
        )

      assert r["stop"] == []
      assert reason(r, 92) == "hq has no record of this worktree"
      assert reason(r, 93) == "its folder is gone, and hq has no record of it"
      # Outside the repository's folders: not listed at all.
      assert reason(r, 94) == nil
    end
  end

  describe "Compose projects" do
    defp c(id, project, service, dir, ports \\ []),
      do: %{
        id: id,
        name: "#{project}-#{service}-1",
        project: project,
        service: service,
        working_dir: dir,
        ports: ports
      }

    test "the worker's own project is stopped; a shared default-named one is kept" do
      cs = [
        c("a1", "app-web-a", "dev", "#{@r}/a/app-web", [5576]),
        c("a2", "app-web-a", "db", "#{@r}/a/app-web", [54892]),
        c("h1", "agent-host", "llm-proxy", "#{@r}/a/agent/agent-host", [11434]),
        c("m1", "app-web", "db", "/repo/app-web", [54321])
      ]

      f = facts([], %{}, containers: cs, container_mem: %{"a1" => @mib, "a2" => @mib})
      r = plan([target("a")], f)

      assert [%{"project" => "app-web-a", "services" => ["db", "dev"], "bytes" => bytes}] =
               r["stop"]

      assert bytes == 2 * @mib

      assert [%{"project" => "agent-host", "reason" => "its name is the default" <> _}] =
               r["kept"]
    end

    test "a folder named like the start of a project does not make it the worktree's" do
      # Worktree "agent", project "agent-host" with an explicit, fixed name.
      cs = [c("h1", "agent-host", "proxy", "#{@r}/agent/tools")]
      r = plan([target("agent")], facts([], %{}, containers: cs))

      assert [
               %{
                 "reason" => "its name is not made from this worktree's name, so it may be shared"
               }
             ] =
               r["kept"]
    end

    test "a project with containers that started elsewhere, or in use, or unreadable, is kept" do
      split = [c("s1", "x-a", "dev", "#{@r}/a/x"), c("s2", "x-a", "db", "/repo/x")]
      r = plan([target("a")], facts([], %{}, containers: split))
      assert [%{"reason" => "some of its containers started outside this worktree"}] = r["kept"]

      used = [c("u1", "x-a", "db", "#{@r}/a/x", [54892])]

      tcp = %{
        listen: %{},
        conns: [%{pid: 77, local_port: 5000, remote_host: "127.0.0.1", remote_port: 54892}]
      }

      r = plan([target("a")], facts([p(77, 1, "psql")], %{}, containers: used, tcp: tcp))
      assert [%{"reason" => "in use by psql (pid 77)"} = item] = r["kept"]
      refute Map.has_key?(item, "command")

      odd = [c("o1", "x-a", "db", "#{@r}/a/x", :unknown)]
      r = plan([target("a")], facts([], %{}, containers: odd))
      assert [%{"reason" => "its ports could not be read"}] = r["kept"]
    end

    test "a project in use only through Docker is kept, with the command to stop it by hand" do
      cs = [c("u1", "x-a", "dev", "#{@r}/a/x", [8652])]
      docker = p(61, 1, "/Applications/Docker.app/x/com.docker.backend")

      tcp = %{
        listen: %{61 => [8652]},
        conns: [%{pid: 61, local_port: 6000, remote_host: "127.0.0.1", remote_port: 8652}]
      }

      r = plan([target("a")], facts([docker], %{}, containers: cs, tcp: tcp))
      assert r["stop"] == []

      assert [%{"reason" => "in use by a container (through Docker)", "command" => command}] =
               r["kept"]

      assert command == "(cd / && docker compose -p x-a down)"
      assert Stop.render(r) =~ "\n      to stop it when no container needs it: " <> command
    end

    test "a worktree with a Claude session in it keeps its project; a stray's is only shown" do
      cs = [c("a1", "app-a", "dev", "#{@r}/a/app")]
      f = facts([p(30, 1, "claude")], %{30 => "#{@r}/a"}, containers: cs)

      compose = fn items -> Enum.filter(items, &(&1["type"] == "compose")) end

      r = plan([target("a")], f)
      assert r["stop"] == []
      assert [%{"reason" => "an agent session works there (pid 30)"}] = compose.(r["kept"])

      r = plan([target("a", stray: true)], f)
      assert r["stop"] == [] and r["kept"] == []
      assert [%{"reason" => "an agent session works there (pid 30)"}] = compose.(r["unsure"])
    end

    test "a project named only after the worktree is its own only when it starts at the top" do
      top = [c("t1", "a", "dev", "#{@r}/a")]
      assert [%{"project" => "a"}] = plan([target("a")], facts([], %{}, containers: top))["stop"]

      deeper = [c("d1", "a", "dev", "#{@r}/a/tools/a")]
      r = plan([target("a")], facts([], %{}, containers: deeper))
      assert r["stop"] == []
      assert [%{"reason" => "its name is the default for its folder" <> _}] = r["kept"]
    end

    test "containers that could not be read stop nothing, with a note" do
      r = plan([target("a")], facts([], %{}, containers: nil))
      assert r["stop"] == [] and r["kept"] == []
      assert Enum.any?(r["notes"], &(&1 =~ "No container is stopped"))
    end
  end

  test "the shell of an open terminal pane is never stopped, and one line lists them" do
    procs = [
      p(500, 1, "herdr"),
      p(501, 500, "-zsh", 4),
      p(502, 501, "claude"),
      p(510, 500, "-zsh", 4),
      p(511, 510, "node", 200),
      p(520, 500, "-zsh", 4)
    ]

    cwds = %{501 => "/repo", 510 => "#{@r}/old", 511 => "#{@r}/old", 520 => "#{@r}/mine"}

    r =
      plan([target("old", stray: true)], facts(procs, cwds),
        unsure: [{"#{@r}/mine", "hq has no record of this worktree"}]
      )

    assert r["stop"] == []
    assert Enum.sort(Enum.map(r["shells"], & &1["pid"])) == [510, 520]
    assert pids(r["kept"]) == [511]
    assert reason(r, 511) == "started by -zsh (pid 510), which keeps running"
    assert r["unsure"] == []

    assert Stop.render(r) =~
             "open terminal shells, never stopped (close their panes yourself) (2): mine, old"
  end

  test "after --yes, the text says what stopped and what could not" do
    executed = %{
      "executed" => true,
      "stop" => [
        %{
          "target" => "a",
          "type" => "process",
          "pid" => 10,
          "name" => "node",
          "bytes" => 300 * @mib,
          "outcome" => "stopped"
        },
        %{
          "target" => "a",
          "type" => "process",
          "pid" => 11,
          "name" => "java",
          "bytes" => 100 * @mib,
          "outcome" => "stopped",
          "detail" => "KILL"
        },
        %{
          "target" => "a",
          "type" => "process",
          "pid" => 12,
          "name" => "ruby",
          "bytes" => 0,
          "outcome" => "ended"
        },
        %{
          "target" => "a",
          "type" => "compose",
          "project" => "x-a",
          "services" => ["db"],
          "bytes" => @mib,
          "outcome" => "stopped"
        },
        %{
          "target" => "a",
          "type" => "process",
          "pid" => 13,
          "name" => "go",
          "bytes" => 0,
          "outcome" => "failed",
          "detail" => "still runs after a forced stop (KILL)"
        }
      ],
      "pane" => [%{"target" => "a", "count" => 2, "bytes" => 5 * @mib}]
    }

    text = Stop.render(executed)
    assert text =~ "stopped (4, 401 MB):"
    assert text =~ ~r/java pid 11 .* forced \(KILL\) after TERM/
    assert text =~ ~r/ruby pid 12 .* had already ended/
    assert text =~ ~r/x-a: db \(containers\) .* compose down, volumes kept/
    assert text =~ "could not stop (1):"
    assert text =~ ~r/go pid 13 .* still runs after a forced stop \(KILL\)/
    assert text =~ "ended with their panes:"
    refute text =~ "would stop"
  end

  test "the text lists each group" do
    editor = "/Applications/Visual Studio Code.app/Contents/MacOS/Electron"

    f =
      facts([p(10, 1, "node", 300), p(40, 1, editor), p(41, 40, "ruby", 100)], %{
        10 => "#{@r}/a",
        40 => "/",
        41 => "#{@r}/a"
      })

    text = Stop.render(plan([target("a")], f))
    assert text =~ "processes and containers:\n"
    refute text =~ "plan only"
    assert text =~ "would stop (1, 300 MB):"
    assert text =~ ~r/a\s+node pid 10\s+300 MB  by folder/
    assert text =~ "not stopped (1):"
    assert text =~ "started by Visual Studio Code (pid 40), which keeps running"
    assert Stop.render(nil) == nil
  end
end
