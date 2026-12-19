defmodule Hq.LedgerTest do
  use ExUnit.Case, async: false

  setup do
    root = Path.join(System.tmp_dir!(), "hq-ledger-test-#{System.unique_integer([:positive])}")
    File.mkdir_p!(root)
    previous = Application.get_env(:hq, :root)
    Application.put_env(:hq, :root, root)

    on_exit(fn ->
      if previous,
        do: Application.put_env(:hq, :root, previous),
        else: Application.delete_env(:hq, :root)

      File.rm_rf(root)
    end)

    %{root: root}
  end

  defp write_export!(root, doc_id, data) do
    dir = Path.join([root, "ledger-export", "epics"])
    File.mkdir_p!(dir)
    File.write!(Path.join(dir, "#{doc_id}.json"), JSON.encode!(data))
  end

  defp append_raw_pending!(root, line) do
    File.write!(Path.join(root, "ledger-pending.jsonl"), line <> "\n", [:append])
  end

  describe "load_all/0, get/1, list/0" do
    test "returns empty when export dir and pending file do not exist" do
      assert Hq.Ledger.load_all() == %{}
      assert Hq.Ledger.list() == []
      assert Hq.Ledger.get("missing") == :error
    end

    test "loads exported epics and injects doc id from filename", %{root: root} do
      write_export!(root, "epic-old", %{
        "epic" => "epic-old",
        "title" => "Older epic",
        "started_at" => "2026-10-01T00:00:00Z",
        "updated_at" => "2026-10-02T00:00:00Z"
      })

      write_export!(root, "epic-new", %{
        "epic" => "epic-new",
        "title" => "Newer epic",
        "started_at" => "2026-12-01T00:00:00Z",
        "updated_at" => "2026-12-10T00:00:00Z"
      })

      assert {:ok, doc} = Hq.Ledger.get("epic-new")
      assert doc["id"] == "epic-new"
      assert doc["title"] == "Newer epic"

      assert Enum.map(Hq.Ledger.list(), & &1["id"]) == ["epic-new", "epic-old"]
    end

    test "replays pending jsonl in order: set replaces, update deep-merges, __delete__ removes keys",
         %{root: root} do
      write_export!(root, "fit-a18", %{
        "epic" => "fit-a18",
        "status" => "ended",
        "orchestrator" => "old-orch",
        "sessions" => %{
          "claude-1" => %{"cwd" => "/repo", "started_at" => "2026-12-01T00:00:00Z"}
        },
        "questions" => %{
          "100" => %{
            "id" => "100",
            "status" => "open",
            "priority" => 1,
            "text" => "Deploy?"
          },
          "101" => %{
            "id" => "101",
            "status" => "open",
            "priority" => 2,
            "text" => "Merge?"
          }
        }
      })

      # 1. Update adds a second session (agy), closes Q 100 deleting priority,
      #    adds new already-closed Q 102 with __delete__ priority, and renumbers Q 101.
      append_raw_pending!(
        root,
        JSON.encode!(%{
          "doc_id" => "fit-a18",
          "op" => "update",
          "data" => %{
            "status" => "running",
            "orchestrator" => "fitto",
            "sessions" => %{
              "agy-2" => %{
                "cwd" => "/repo",
                "started_at" => "2026-12-19T17:44:27Z",
                "kind" => "agy"
              }
            },
            "questions" => %{
              "100" => %{
                "status" => "answered",
                "answer" => "yes",
                "priority" => %{"__delete__" => true}
              },
              "101" => %{"priority" => 1},
              "102" => %{
                "id" => "102",
                "status" => "done",
                "priority" => %{"__delete__" => true}
              }
            }
          }
        })
      )

      # 2. Set creates a brand-new epic, then a second set replaces it completely.
      append_raw_pending!(
        root,
        JSON.encode!(%{
          "doc_id" => "fresh-1",
          "op" => "set",
          "data" => %{"title" => "First", "extra" => "gone-after-replace"}
        })
      )

      append_raw_pending!(
        root,
        JSON.encode!(%{
          "doc_id" => "fresh-1",
          "op" => "set",
          "data" => %{"title" => "Replaced", "status" => "running"}
        })
      )

      # 3. Malformed line and unknown op are safely skipped.
      append_raw_pending!(root, "not json at all")

      append_raw_pending!(
        root,
        JSON.encode!(%{"doc_id" => "fresh-1", "op" => "bogus", "data" => %{}})
      )

      assert {:ok, fit} = Hq.Ledger.get("fit-a18")
      assert fit["status"] == "running"
      assert fit["orchestrator"] == "fitto"
      assert Map.has_key?(fit["sessions"], "claude-1")
      assert fit["sessions"]["agy-2"]["kind"] == "agy"

      q100 = fit["questions"]["100"]
      assert q100["status"] == "answered"
      assert q100["answer"] == "yes"
      assert q100["text"] == "Deploy?"
      refute Map.has_key?(q100, "priority")

      q101 = fit["questions"]["101"]
      assert q101["priority"] == 1
      assert q101["text"] == "Merge?"

      q102 = fit["questions"]["102"]
      assert q102["status"] == "done"
      refute Map.has_key?(q102, "priority")

      assert {:ok, fresh} = Hq.Ledger.get("fresh-1")
      assert fresh["title"] == "Replaced"
      refute Map.has_key?(fresh, "extra")
    end
  end

  describe "append/3" do
    test "writes JSON lines and updates state", %{root: root} do
      assert {:ok, doc} =
               Hq.Ledger.append("ep-1", "set", %{
                 "epic" => "ep-1",
                 "title" => "Local ledger",
                 "status" => "running",
                 "workers" => %{}
               })

      assert doc["id"] == "ep-1"
      assert doc["title"] == "Local ledger"

      assert {:ok, doc2} =
               Hq.Ledger.append("ep-1", "update", %{
                 "workers" => %{
                   "w1" => %{"name" => "w1", "kind" => "agy", "status" => "running"}
                 }
               })

      assert doc2["title"] == "Local ledger"
      assert doc2["workers"]["w1"]["kind"] == "agy"

      lines =
        Path.join(root, "ledger-pending.jsonl")
        |> File.read!()
        |> String.split("\n", trim: true)

      assert length(lines) == 2
      assert %{"doc_id" => "ep-1", "op" => "set"} = JSON.decode!(Enum.at(lines, 0))
      assert %{"doc_id" => "ep-1", "op" => "update"} = JSON.decode!(Enum.at(lines, 1))
    end

    test "rejects invalid doc_id, op, and non-map data" do
      assert {:error, %{"code" => "bad_doc_id"}} = Hq.Ledger.append("", "set", %{})
      assert {:error, %{"code" => "bad_doc_id"}} = Hq.Ledger.append("a/b", "set", %{})
      assert {:error, %{"code" => "bad_op"}} = Hq.Ledger.append("ep-1", "delete", %{})
      assert {:error, %{"code" => "bad_data"}} = Hq.Ledger.append("ep-1", "set", "not-a-map")
    end
  end

  describe "CLI parsing, rendering, and Control.Handler" do
    test "parses ledger subcommands" do
      assert {"ledger_url", %{}} = Hq.CLI.parse(["ledger"])
      assert {"ledger_url", %{}} = Hq.CLI.parse(["ledger", "url"])
      assert {"ledger_open", %{}} = Hq.CLI.parse(["ledger", "open"])
      assert {"ledger_ls", %{}} = Hq.CLI.parse(["ledger", "ls"])
      assert {"ledger_ls_json", %{}} = Hq.CLI.parse(["ledger", "ls", "--json"])
      assert {"ledger_get", %{"doc_id" => "fit-a18"}} = Hq.CLI.parse(["ledger", "get", "fit-a18"])

      assert {"ledger_set", %{"doc_id" => "e1", "data" => %{"status" => "running"}}} =
               Hq.CLI.parse(["ledger", "set", "e1", ~s({"status":"running"})])

      assert {"ledger_update", %{"doc_id" => "e1", "data" => %{"status" => "landed"}}} =
               Hq.CLI.parse(["ledger", "update", "e1", ~s({"status":"landed"})])

      assert {:error, msg} = Hq.CLI.parse(["ledger", "set", "e1", "[1,2,3]"])
      assert msg =~ "JSON object"

      assert {:error, msg} = Hq.CLI.parse(["ledger", "update", "e1", "{bad"])
      assert msg =~ "invalid JSON"

      assert {:error, msg} = Hq.CLI.parse(["ledger", "bogus"])
      assert msg =~ "ledger: expected"
    end

    test "parses ledger --file payloads", %{root: root} do
      payload_path = Path.join(root, "payload.json")
      File.write!(payload_path, ~s({"status":"running"}))

      assert {"ledger_update", %{"doc_id" => "e1", "data" => %{"status" => "running"}}} =
               Hq.CLI.parse(["ledger", "update", "e1", "--file", payload_path])
    end

    test "handler executes ledger_set, ledger_update, ledger_get, ledger_ls" do
      assert {:error, %{"code" => "not_found"}} =
               Hq.Control.Handler.handle(%{"verb" => "ledger_get", "args" => %{"doc_id" => "e1"}})

      assert {:ok, %{"doc_id" => "e1", "op" => "set"}} =
               Hq.Control.Handler.handle(%{
                 "verb" => "ledger_set",
                 "args" => %{
                   "doc_id" => "e1",
                   "data" => %{
                     "title" => "Demo",
                     "orchestrator" => "demo",
                     "status" => "running",
                     "questions" => %{
                       "1" => %{"status" => "open", "priority" => 1},
                       "2" => %{"status" => "answered"}
                     }
                   }
                 }
               })

      assert {:ok, %{"doc_id" => "e1", "op" => "update"}} =
               Hq.Control.Handler.handle(%{
                 "verb" => "ledger_update",
                 "args" => %{
                   "doc_id" => "e1",
                   "data" => %{
                     "questions" => %{
                       "1" => %{"status" => "answered", "priority" => %{"__delete__" => true}}
                     }
                   }
                 }
               })

      assert {:ok, %{"epic" => epic}} =
               Hq.Control.Handler.handle(%{"verb" => "ledger_get", "args" => %{"doc_id" => "e1"}})

      assert epic["id"] == "e1"
      assert epic["questions"]["1"]["status"] == "answered"
      refute Map.has_key?(epic["questions"]["1"], "priority")

      assert {:ok, %{"epics" => [listed]}} = Hq.Control.Handler.handle(%{"verb" => "ledger_ls"})
      assert listed["id"] == "e1"

      rendered = Hq.CLI.render("ledger_ls", %{"epics" => [listed]})
      assert rendered =~ "e1"
      assert rendered =~ "running"
      assert rendered =~ "open:0"
      assert rendered =~ "demo"
      assert rendered =~ "Demo"
    end
  end

  describe "index.html resumeCmd" do
    test "supports claude (default), agy (--conversation), and omits kinds without session ids" do
      case System.find_executable("node") do
        nil ->
          :ok

        node ->
          script = """
          const fs = require("fs");
          const assert = require("assert");
          const html = fs.readFileSync("lib/hq/ledger/index.html", "utf8");
          const m = html.match(/function shq[\\s\\S]*?function copyRow/);
          assert(m, "resumeCmd block not found");
          const { resumeCmd } = new Function(m[0].replace(/function copyRow$/, "") + "\\nreturn { resumeCmd };")();
          assert.strictEqual(resumeCmd("sid-1", "/repo"), "cd /repo && claude --resume sid-1");
          assert.strictEqual(resumeCmd("sid-1", "/repo", { kind: "claude" }), "cd /repo && claude --resume sid-1");
          assert.strictEqual(resumeCmd("sid-2", "/repo", { kind: "agy" }), "cd /repo && agy --conversation sid-2");
          assert.strictEqual(
            resumeCmd("sid-2", "/repo/.worktree/w1", { kind: "agy", removed: true, branch: "agent/w1", repo: "/repo" }),
            "git -C /repo worktree add /repo/.worktree/w1 agent/w1 && cd /repo/.worktree/w1 && agy --conversation sid-2"
          );
          assert.strictEqual(resumeCmd("sid-3", "/repo", { kind: "gemini" }), null);
          assert.strictEqual(resumeCmd(null, "/repo", { kind: "gemini" }), null);
          assert.strictEqual(resumeCmd(null, "/repo", { kind: "agy" }), null);
          assert.strictEqual(resumeCmd("sid-4", "/repo", { kind: "codex" }), null);
          """

          {out, status} = System.cmd(node, ["-e", script], stderr_to_stdout: true)
          assert status == 0, out
      end
    end
  end
end
