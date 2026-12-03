defmodule Hq.OrderTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  setup do
    {:ok, fake} = FakeHerdr.start_link()
    root = Path.join(System.tmp_dir!(), "hq-order-#{System.unique_integer([:positive])}")
    Application.put_env(:hq, :herdr_socket, FakeHerdr.path(fake))
    Application.put_env(:hq, :root, root)

    on_exit(fn ->
      File.rm_rf(root)
      Application.delete_env(:hq, :order_settle_ms)
    end)

    # Real Herdr answers a move with the new list; a reply without one makes
    # Hq.Order work the new order out itself.
    FakeHerdr.stub(fake, "workspace.move", %{"type" => "ok"})

    %{fake: fake, root: root}
  end

  # -- helpers ----------------------------------------------------------------

  defp write_json!(root, file, data) do
    File.mkdir_p!(root)
    File.write!(Path.join(root, file), JSON.encode!(data))
  end

  # Remembered sessions: {name, spawned_by}.
  defp sessions!(root, entries) do
    write_json!(
      root,
      "sessions.json",
      for(
        {name, by} <- entries,
        do: %{"name" => name, "pane_id" => "#{name}:p", "spawned_by" => by}
      )
    )
  end

  defp places!(root, names) do
    write_json!(root, "orchestrators.json", for(n <- names, do: %{"name" => n}))
  end

  # Live agents: {name, workspace id}.
  defp agents!(fake, pairs) do
    FakeHerdr.stub(fake, "agent.list", %{
      "type" => "agent_list",
      "agents" =>
        for(
          {name, ws} <- pairs,
          do: %{"name" => name, "pane_id" => "#{ws}:p1", "workspace_id" => ws}
        )
    })
  end

  defp list(ids),
    do: %{"type" => "workspace_list", "workspaces" => for(id <- ids, do: %{"workspace_id" => id})}

  defp workspaces!(fake, ids), do: FakeHerdr.stub(fake, "workspace.list", list(ids))

  defp moves(fake) do
    for %{"method" => "workspace.move", "params" => p} <- FakeHerdr.calls(fake),
        do: {p["workspace_id"], p["insert_index"]}
  end

  defp count(fake, method), do: Enum.count(FakeHerdr.calls(fake), &(&1["method"] == method))

  defp eventually(fun, tries \\ 50) do
    Enum.reduce_while(1..tries, false, fn _, _ ->
      if fun.() do
        {:halt, true}
      else
        Process.sleep(20)
        {:cont, false}
      end
    end)
  end

  # -- the order ----------------------------------------------------------------

  test "moves the orchestrators to the top in the order they first registered", %{
    fake: fake,
    root: root
  } do
    places!(root, ["boss-b", "boss-a"])
    sessions!(root, [{"boss-a", nil}, {"boss-b", nil}, {"boss-a-1", "boss-a"}])
    agents!(fake, [{"boss-a", "w3"}, {"boss-b", "w5"}, {"boss-a-1", "w4"}])
    workspaces!(fake, ~w(w1 w2 w3 w4 w5))

    assert {:ok, ["w5", "w3"]} = Hq.Order.apply_order()
    assert moves(fake) == [{"w5", 0}, {"w3", 1}]
  end

  test "makes no move when the orchestrators are already at the top", %{fake: fake, root: root} do
    places!(root, ["boss-b", "boss-a"])
    sessions!(root, [{"boss-a", nil}, {"boss-b", nil}])
    agents!(fake, [{"boss-a", "w3"}, {"boss-b", "w5"}])
    workspaces!(fake, ~w(w5 w3 w1 w2 w4))

    assert {:ok, ["w5", "w3"]} = Hq.Order.apply_order()
    assert moves(fake) == []
  end

  test "a resumed orchestrator goes back to the place of its first register", %{
    fake: fake,
    root: root
  } do
    places!(root, ["old", "new"])
    # `old` registers again after a resume: its place does not change.
    Hq.Order.registered("old")
    assert Hq.Order.names() == ["old", "new"]

    # The resumed session runs in the newest workspace.
    sessions!(root, [{"new", nil}, {"old", nil}])
    agents!(fake, [{"old", "w9"}, {"new", "w2"}])
    workspaces!(fake, ~w(w2 w7 w9))

    assert {:ok, ["w9", "w2"]} = Hq.Order.apply_order()
    assert moves(fake) == [{"w9", 0}]
  end

  test "an orchestrator with no place gets one in its workspace order, after those with a place",
       %{fake: fake, root: root} do
    places!(root, ["boss-c"])
    sessions!(root, [{"boss-a", nil}, {"boss-b", nil}, {"boss-c", nil}])
    agents!(fake, [{"boss-a", "w4"}, {"boss-b", "w2"}, {"boss-c", "w6"}])
    workspaces!(fake, ~w(w1 w2 w3 w4 w5 w6))

    assert {:ok, ["w6", "w2", "w4"]} = Hq.Order.apply_order()
    assert Hq.Order.names() == ["boss-c", "boss-b", "boss-a"]

    # A later first register goes after all of them.
    Hq.Order.registered("boss-d")
    assert Hq.Order.names() == ["boss-c", "boss-b", "boss-a", "boss-d"]
  end

  test "a spawned worker never moves, even one that registered again", %{
    fake: fake,
    root: root
  } do
    places!(root, ["boss"])
    # `boss-2` registered itself after a resume, so its `spawned_by` is nil,
    # but hq's record of spawns still lists it as boss's worker.
    write_json!(root, "runs.json", [%{"parent" => "boss", "name" => "boss-2"}])
    sessions!(root, [{"boss", nil}, {"boss-1", "boss"}, {"boss-2", nil}])
    agents!(fake, [{"boss", "w3"}, {"boss-1", "w1"}, {"boss-2", "w2"}])
    workspaces!(fake, ~w(w1 w2 w3))

    assert {:ok, ["w3"]} = Hq.Order.apply_order()
    assert moves(fake) == [{"w3", 0}]
    assert Hq.Order.names() == ["boss"]
  end

  test "two orchestrators in one workspace move it once", %{fake: fake, root: root} do
    places!(root, ["boss-a", "boss-b"])
    sessions!(root, [{"boss-a", nil}, {"boss-b", nil}])
    agents!(fake, [{"boss-a", "w4"}, {"boss-b", "w4"}])
    workspaces!(fake, ~w(w1 w2 w3 w4))

    assert {:ok, ["w4"]} = Hq.Order.apply_order()
    assert moves(fake) == [{"w4", 0}]
  end

  test "a remembered orchestrator that Herdr does not list is skipped", %{
    fake: fake,
    root: root
  } do
    places!(root, ["gone", "boss"])
    sessions!(root, [{"gone", nil}, {"boss", nil}])
    agents!(fake, [{"boss", "w2"}])
    workspaces!(fake, ~w(w1 w2))

    assert {:ok, ["w2"]} = Hq.Order.apply_order()
    assert moves(fake) == [{"w2", 0}]
  end

  test "uses the order Herdr reports after each move", %{fake: fake, root: root} do
    places!(root, ["boss-a", "boss-b"])
    sessions!(root, [{"boss-a", nil}, {"boss-b", nil}])
    agents!(fake, [{"boss-a", "w3"}, {"boss-b", "w2"}])
    workspaces!(fake, ~w(w1 w2 w3))

    # After the first move Herdr reports w2 already in place, so no second move.
    FakeHerdr.stub(fake, "workspace.move", list(~w(w3 w2 w1)))

    assert {:ok, ["w3", "w2"]} = Hq.Order.apply_order()
    assert moves(fake) == [{"w3", 0}]
  end

  test "logs when Herdr does not show the order after the moves", %{fake: fake, root: root} do
    places!(root, ["boss"])
    sessions!(root, [{"boss", nil}])
    agents!(fake, [{"boss", "w2"}])
    workspaces!(fake, ~w(w1 w2))
    FakeHerdr.stub(fake, "workspace.move", list(~w(w1 w2)))

    log = capture_log(fn -> assert {:ok, ["w2"]} = Hq.Order.apply_order() end)
    assert log =~ "not at the top after the moves"
  end

  test "a Herdr error stops the reorder and says why", %{fake: fake, root: root} do
    places!(root, ["boss"])
    sessions!(root, [{"boss", nil}])
    agents!(fake, [{"boss", "w2"}])

    FakeHerdr.stub_error(fake, "workspace.list", %{"code" => "boom"})
    assert {:error, {"workspace.list", _}} = Hq.Order.apply_order()

    workspaces!(fake, ~w(w1 w2))
    FakeHerdr.stub_error(fake, "workspace.move", %{"code" => "boom"})
    assert {:error, {:move, "w2", _}} = Hq.Order.apply_order()
  end

  test "registered/1 gives a name its place once", %{root: _root} do
    Hq.Order.registered("boss-a")
    Hq.Order.registered("boss-b")
    Hq.Order.registered("boss-a")

    assert Hq.Order.names() == ["boss-a", "boss-b"]
  end

  # -- the process ----------------------------------------------------------------

  test "reorders at start, and runs requests that come close together once", %{
    fake: fake,
    root: root
  } do
    Application.put_env(:hq, :order_settle_ms, 30)
    sessions!(root, [])
    agents!(fake, [])
    workspaces!(fake, ~w(w1))

    start_supervised!(Hq.Order)
    assert eventually(fn -> count(fake, "workspace.list") == 1 end)

    Hq.Order.refresh()
    Hq.Order.refresh()
    Hq.Order.refresh()

    assert eventually(fn -> count(fake, "workspace.list") == 2 end)
    Process.sleep(100)
    assert count(fake, "workspace.list") == 2
  end

  test "a failed reorder is logged and the process keeps running", %{fake: fake, root: root} do
    Application.put_env(:hq, :order_settle_ms, 10)
    sessions!(root, [])
    FakeHerdr.stub_error(fake, "agent.list", %{"code" => "down"})

    log =
      capture_log(fn ->
        pid = start_supervised!(Hq.Order)
        assert eventually(fn -> count(fake, "agent.list") >= 1 end)
        Process.sleep(50)
        assert Process.alive?(pid)
      end)

    assert log =~ "could not reorder the workspaces"
  end
end
