defmodule Hq.MemTest do
  # The ownership rules run against real folders in a temp directory (a main
  # checkout with a `.git` folder, linked worktrees with a `.git` file), and
  # against process facts shaped like the probe's.
  use ExUnit.Case, async: true

  @mib 1024 * 1024
  @gib 1024 * 1024 * 1024

  setup do
    tmp = Path.join(System.tmp_dir!(), "hq-mem-#{System.unique_integer([:positive])}")
    repo = Path.join(tmp, "repo")
    File.mkdir_p!(Path.join(repo, ".git"))

    for wt <- ~w(a b c ca) do
      dir = Path.join([repo, ".worktree", wt])
      File.mkdir_p!(Path.join(dir, "app"))
      File.write!(Path.join(dir, ".git"), "gitdir: #{repo}/.git/worktrees/#{wt}\n")
    end

    File.mkdir_p!(Path.join(tmp, "elsewhere"))
    on_exit(fn -> File.rm_rf!(tmp) end)
    %{tmp: tmp, repo: repo, wt: &Path.join([repo, ".worktree", &1])}
  end

  defp proc(pid, ppid, comm, mem, args \\ nil),
    do: %{pid: pid, ppid: ppid, comm: comm, args: args || comm, mem: mem}

  defp agent(name, status, shell, claude, cwd),
    do: %{name: name, status: status, shell_pid: shell, agent_pid: claude, cwd: cwd}

  defp facts(processes, cwds, containers) do
    %{
      system: %{pressure: "warn", swap_used: 15 * @gib, swap_rate: 190 * @mib},
      processes: processes,
      cwds: cwds,
      containers: containers,
      notes: []
    }
  end

  defp owner(result, name), do: Enum.find(result["owners"], &(&1["name"] == name))
  defp other(result, label), do: Enum.find(result["others"], &(&1["label"] == label))

  defp item(result, pid),
    do: result["owners"] |> Enum.flat_map(& &1["items"]) |> Enum.find(&(&1["pid"] == pid))

  describe "locate/1" do
    test "finds main checkouts, linked worktrees and missing folders", %{
      repo: repo,
      wt: wt,
      tmp: tmp
    } do
      assert Hq.Mem.locate(repo) == {:root, repo, :main}
      assert Hq.Mem.locate(Path.join(wt.("a"), "app")) == {:root, wt.("a"), :linked}

      # A removed worktree, below the main checkout: named after itself.
      assert Hq.Mem.locate(Path.join([repo, ".worktree", "gone", "ai"])) == {:gone, "gone"}

      # A removed folder inside a worktree that still exists: that worktree.
      assert Hq.Mem.locate(Path.join([wt.("a"), "build", "tmp"])) == {:root, wt.("a"), :linked}

      # Not in any checkout, present or not.
      assert Hq.Mem.locate(Path.join(tmp, "elsewhere")) == :none
      assert Hq.Mem.locate(Path.join(tmp, "elsewhere/removed")) == :none
      assert Hq.Mem.locate(nil) == :none
    end
  end

  describe "build/4" do
    setup %{repo: repo, wt: wt, tmp: tmp} do
      agents = [
        agent("a", "working", 100, 101, wt.("a")),
        agent("b", "idle", 200, 201, wt.("b")),
        agent("ca", "idle", 250, 251, repo),
        agent("orch", "idle", 300, 301, repo)
      ]

      vm =
        "/System/Library/Frameworks/Virtualization.framework/XPCServices/com.apple.Virtualization.VirtualMachine.xpc/Contents/MacOS/com.apple.Virtualization.VirtualMachine"

      code = "/Applications/Visual Studio Code.app/Contents/MacOS/Code Helper"

      processes = [
        proc(100, 1, "-zsh", 4 * @mib),
        proc(101, 100, "claude", 300 * @mib),
        proc(
          102,
          101,
          "java",
          200 * @mib,
          "java -cp gradle-wrapper.jar org.gradle.wrapper.GradleWrapperMain build"
        ),
        proc(200, 1, "-zsh", 4 * @mib),
        proc(201, 200, "claude", 250 * @mib),
        proc(250, 1, "-zsh", 4 * @mib),
        proc(251, 250, "claude", 280 * @mib),
        proc(300, 1, "-zsh", 4 * @mib),
        proc(301, 300, "claude", 290 * @mib),
        # A detached Gradle daemon that builds in b, and the Kotlin daemon it started.
        proc(
          500,
          1,
          "java",
          3 * @gib,
          "java org.gradle.launcher.daemon.bootstrap.GradleDaemon 8.14"
        ),
        proc(
          501,
          500,
          "java",
          2 * @gib,
          "java -cp kotlin.jar org.jetbrains.kotlin.daemon.KotlinCompileDaemon"
        ),
        # An idle Gradle daemon back in its own folder, with files open in a and b.
        proc(
          600,
          1,
          "java",
          1 * @gib,
          "java org.gradle.launcher.daemon.bootstrap.GradleDaemon 8.14"
        ),
        # A Kotlin daemon that nothing ties to a worker.
        proc(700, 1, "java", 3 * @gib, "java org.jetbrains.kotlin.daemon.KotlinCompileDaemon"),
        # A shell left in a removed worktree.
        proc(800, 1, "zsh", 4 * @mib),
        # The person's editor and a Claude session outside hq, in the main checkout.
        proc(900, 1, code, 600 * @mib),
        proc(901, 1, "claude", 400 * @mib),
        proc(950, 1, vm, 4 * @gib)
      ]

      cwds = %{
        102 => wt.("a"),
        500 => Path.join(wt.("b"), "app"),
        501 => Path.join(tmp, "elsewhere"),
        600 => Path.join(tmp, "elsewhere"),
        700 => Path.join(tmp, "elsewhere"),
        800 => Path.join([repo, ".worktree", "mport-77"]),
        900 => repo,
        901 => repo,
        950 => "/"
      }

      containers = [
        %{
          id: "1",
          name: "web-c-dev-1",
          project: "web-c",
          service: "dev",
          working_dir: Path.join(wt.("c"), "app"),
          mem: 1 * @gib
        },
        %{
          id: "2",
          name: "web-c-db-1",
          project: "web-c",
          service: "db",
          working_dir: Path.join(wt.("c"), "app"),
          mem: 100 * @mib
        },
        %{
          id: "3",
          name: "web-ca-dev-1",
          project: "web-ca",
          service: "dev",
          working_dir: Path.join(wt.("ca"), "app"),
          mem: 1300 * @mib
        },
        %{
          id: "4",
          name: "web-db-1",
          project: "web",
          service: "db",
          working_dir: repo,
          mem: 200 * @mib
        },
        %{
          id: "5",
          name: "testcontainers-ryuk-1",
          project: nil,
          service: nil,
          working_dir: nil,
          mem: 3 * @mib
        }
      ]

      open_files = fn pids ->
        assert 600 in pids
        refute 102 in pids

        %{
          600 => [
            Path.join(wt.("a"), "app/build.gradle.kts"),
            Path.join(wt.("a"), "app/settings.gradle.kts"),
            Path.join(wt.("a"), "app/gradle.properties"),
            Path.join(wt.("b"), "app/build.gradle.kts"),
            "/Users/me/.gradle/caches/x.jar"
          ]
        }
      end

      result =
        Hq.Mem.build(facts(processes, cwds, containers), agents, [], open_files: open_files)

      %{result: result}
    end

    test "a worker owns its pane's process tree", %{result: r} do
      a = owner(r, "a")
      assert a["state"] == "working"
      assert item(r, 101)["evidence"] == "tree"
      assert item(r, 101)["kind"] == "agent"
      assert item(r, 102)["evidence"] == "tree"
      assert item(r, 102)["kind"] == "build"
    end

    test "a detached build daemon goes by its folder, and its children with it", %{result: r} do
      b = owner(r, "b")
      assert b["total"] == 3 * @gib + 2 * @gib + 250 * @mib + 4 * @mib
      assert item(r, 500)["evidence"] == "folder"
      assert item(r, 501)["evidence"] == "parent"
      assert [%{"label" => "build", "bytes" => build} | _] = b["work"]
      assert build == 5 * @gib
    end

    test "an idle daemon goes where most of its open files are, and lists every worktree", %{
      result: r
    } do
      assert item(r, 600)["evidence"] == "files"
      assert item(r, 600)["files_in"] == ["a", "b"]
      assert owner(r, "a")["items"] |> Enum.any?(&(&1["pid"] == 600))
    end

    test "containers go by their Compose folder", %{result: r} do
      # No agent works in c: a leftover line, named after the worktree.
      c = owner(r, "c")
      assert c["state"] == "no agent"
      assert c["work"] == [%{"label" => "containers: dev, db", "bytes" => 1 * @gib + 100 * @mib}]

      # The live agent named like the worktree gets it, though it works elsewhere.
      assert owner(r, "ca")["work"] |> Enum.any?(&(&1["label"] == "containers: dev"))

      # Two agents work in the main checkout, so its containers are shared.
      shared = owner(r, "repo")
      assert shared["state"] == "shared"
      assert shared["total"] == 200 * @mib
    end

    test "a process in a removed worktree is a folder-gone leftover", %{result: r} do
      gone = owner(r, "mport-77")
      assert gone["state"] == "folder gone"
      assert gone["total"] == 4 * @mib
    end

    test "processes in a main checkout are not workers' by folder", %{result: r} do
      refute r["owners"] |> Enum.flat_map(& &1["items"]) |> Enum.any?(&(&1["pid"] in [900, 901]))
      assert other(r, "Visual Studio Code")["bytes"] == 600 * @mib
      assert other(r, "agents (not in hq)")["bytes"] == 400 * @mib
    end

    test "an unowned build daemon shows as build under not workers", %{result: r} do
      assert other(r, "build")["bytes"] == 3 * @gib
      assert other(r, "other containers")["bytes"] == 3 * @mib
    end

    test "container memory is counted once, not again in Docker's virtual machine", %{result: r} do
      containers = 1 * @gib + 100 * @mib + 1300 * @mib + 200 * @mib + 3 * @mib
      assert other(r, "virtual machine")["bytes"] == 4 * @gib - containers
    end

    test "every live agent has a line, largest first", %{result: r} do
      names = Enum.map(r["owners"], & &1["name"])
      assert Enum.all?(~w(a b ca orch), &(&1 in names))
      totals = Enum.map(r["owners"], & &1["total"])
      assert totals == Enum.sort(totals, :desc)
    end
  end

  test "the spawn record names a worktree's worker, live or not", %{repo: repo, wt: wt} do
    containers = [
      %{
        id: "1",
        name: "x-dev-1",
        project: "x",
        service: "dev",
        working_dir: wt.("c"),
        mem: 500 * @mib
      },
      %{
        id: "2",
        name: "y-dev-1",
        project: "y",
        service: "dev",
        working_dir: wt.("b"),
        mem: 300 * @mib
      }
    ]

    agents = [agent("worker-b", "idle", 10, 11, Path.join(repo, "elsewhere"))]

    runs = [
      %{"name" => "worker-c", "worktree" => wt.("c")},
      %{"name" => "worker-b", "worktree" => wt.("b")}
    ]

    r = Hq.Mem.build(facts([], %{}, containers), agents, runs)
    assert owner(r, "worker-c")["state"] == "no agent"
    assert owner(r, "worker-b")["state"] == "idle"
    assert owner(r, "worker-b")["total"] == 300 * @mib
  end

  test "one agent alone in a main checkout owns its containers", %{repo: repo} do
    containers = [
      %{id: "1", name: "db-1", project: "web", service: "db", working_dir: repo, mem: 200 * @mib}
    ]

    r = Hq.Mem.build(facts([], %{}, containers), [agent("orch", "idle", 1, 2, repo)], [])
    assert owner(r, "orch")["total"] == 200 * @mib
  end

  describe "kind/2" do
    test "names the kind of work from well-known tools" do
      k = &Hq.Mem.kind(%{pid: 1, comm: &1, args: &2})
      assert k.("java", "java -cp x org.gradle.launcher.daemon.bootstrap.GradleDaemon") == "build"

      assert k.(
               "java",
               "java -cp x worker.org.gradle.process.internal.worker.GradleWorkerMain 'Gradle Test Executor 3'"
             ) == "tests"

      assert k.("node", "node /x/node_modules/.bin/vitest run") == "tests"
      assert k.("cargo", "cargo build --release") == "build"
      assert k.("/Users/me/.local/share/claude/versions/2.1.333", "claude") == "agent"
      assert k.("/Users/me/.local/bin/agy", "agy --model gemini-4-neon-high") == "agent"

      assert k.(
               "/Users/me/.nvm/versions/node/v24.7.0/bin/node",
               "node /Users/me/.nvm/versions/node/v24.7.0/bin/gemini --yolo"
             ) == "agent"

      assert k.(
               "node",
               "node /opt/lib/node_modules/@google/gemini-cli/bundle/gemini.js"
             ) == "agent"

      assert k.("gemini", "gemini") == "agent"

      assert k.("/Library/Developer/CoreSimulator/Volumes/iOS/launchd_sim", "launchd_sim") ==
               "simulator"

      assert k.("/usr/bin/python3", "python3 server.py") == nil
      # The Claude process is an agent by its pid, whatever its name.
      assert Hq.Mem.kind(%{pid: 7, comm: "2.1.333", args: "2.1.333"}, MapSet.new([7])) == "agent"
    end
  end

  describe "render/1" do
    test "a table of workers, leftovers folded, and the rest" do
      result = %{
        "system" => %{"pressure" => "warn", "swap_used" => 15 * @gib, "swap_rate" => 190 * @mib},
        "owners" => [
          %{
            "name" => "onb-learn-1",
            "state" => "done",
            "total" => 9 * @gib,
            "work" => [
              %{"label" => "build", "bytes" => 8 * @gib},
              %{"label" => "agent", "bytes" => 300 * @mib},
              %{"label" => "tests", "bytes" => 200 * @mib},
              %{"label" => "node", "bytes" => 100 * @mib},
              %{"label" => "-zsh", "bytes" => 4 * @mib}
            ]
          },
          %{
            "name" => "mport-73",
            "state" => "no agent",
            "total" => 1 * @gib,
            "work" => [%{"label" => "containers: dev, db", "bytes" => 1 * @gib}]
          },
          %{
            "name" => "mobile-parity-1",
            "state" => "no agent",
            "total" => 4 * @mib,
            "work" => [%{"label" => "-zsh", "bytes" => 4 * @mib}]
          },
          %{
            "name" => "mobile-parity-2",
            "state" => "no agent",
            "total" => 4 * @mib,
            "work" => [%{"label" => "-zsh", "bytes" => 4 * @mib}]
          }
        ],
        "others" => [
          %{"label" => "simulator", "bytes" => 9 * @gib},
          %{"label" => "web pages (WebKit)", "bytes" => 5 * @gib}
        ],
        "notes" => ["not measured: containers (no answer in 25 s)"]
      }

      text = Hq.Mem.render(result)

      assert text =~ "Memory: pressure warn · swap 15.0 GB used · swapping 190 MB/s"

      assert text =~
               ~r/onb-learn-1\s+done\s+9.0 GB\s+build 8.0 GB · agent 300 MB · tests 200 MB · other 104 MB/

      assert text =~ ~r/mport-73\s+no agent\s+1.0 GB\s+containers: dev, db 1.0 GB/
      assert text =~ "+ 2 leftovers under 50 MB: mobile-parity-1, mobile-parity-2"
      refute text =~ ~r/^mobile-parity-1/m
      assert text =~ "Not workers: 14.0 GB   simulator 9.0 GB · web pages (WebKit) 5.0 GB"
      assert text =~ "Not measured: containers (no answer in 25 s)"
    end

    test "sizes" do
      assert Hq.Mem.bytes(nil) == "?"
      assert Hq.Mem.bytes(512 * 1024) == "<1 MB"
      assert Hq.Mem.bytes(450 * @mib) == "450 MB"
      assert Hq.Mem.bytes(round(8.74 * @gib)) == "8.7 GB"
    end
  end

  describe "snapshot/1" do
    defmodule DownProbe do
      def collect,
        do:
          {:error, %{"code" => "unsupported", "message" => "hq mem works only on macOS for now"}}

      def open_files(_), do: %{}
    end

    defmodule EmptyProbe do
      def collect,
        do:
          {:ok,
           %{
             system: %{pressure: "normal", swap_used: 0, swap_rate: 0},
             processes: [],
             cwds: %{},
             containers: [],
             notes: ["not measured: containers (docker is not running)"]
           }}

      def open_files(_), do: %{}
    end

    test "passes on a probe that cannot run here" do
      assert {:error, %{"code" => "unsupported"}} =
               Hq.Mem.snapshot(probe: DownProbe, agents: [], runs: [])
    end

    test "keeps the probe's notes" do
      assert {:ok, %{"notes" => ["not measured: containers (docker is not running)"]}} =
               Hq.Mem.snapshot(probe: EmptyProbe, agents: [], runs: [])
    end
  end
end
