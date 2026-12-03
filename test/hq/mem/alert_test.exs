defmodule Hq.Mem.AlertTest do
  # Every outside effect is a fake: no notification shows and no Herdr pane
  # changes.
  use ExUnit.Case, async: true

  alias Hq.Mem.Alert

  @gib 1024 ** 3
  @mib 1024 ** 2

  defp snapshot do
    %{
      "system" => %{"pressure" => "critical"},
      "owners" => [
        %{"name" => "worker-a", "state" => "working", "total" => round(4.4 * @gib)},
        %{"name" => "old-b", "state" => "no agent", "total" => round(2.4 * @gib)},
        %{"name" => "worker-c", "state" => "idle", "total" => round(1.5 * @gib)},
        %{"name" => "worker-d", "state" => "idle", "total" => 300 * @mib}
      ],
      "others" => [
        %{"label" => "Safari", "bytes" => 20 * @gib},
        %{"label" => "x", "bytes" => @gib}
      ],
      "notes" => []
    }
  end

  defp fakes(over \\ []) do
    me = self()

    Keyword.merge(
      [
        snapshot: fn -> {:ok, snapshot()} end,
        notify: fn title, body -> send(me, {:notify, title, body}) end,
        token: fn pane, text -> send(me, {:token, pane, text}) end,
        sessions: fn ->
          [
            %{"name" => "worker-a", "pane_id" => "w1:p1"},
            %{"name" => "worker-c", "pane_id" => "w3:p1"},
            %{"name" => "worker-d", "pane_id" => "w4:p1"}
          ]
        end
      ],
      over
    )
  end

  test "the notification names the 3 largest workers first, then the rest" do
    assert {"Memory critical: the Mac may stall", body} =
             Alert.message(:critical, {:ok, snapshot()})

    assert body ==
             "worker-a 4.4 GB · old-b 2.4 GB (no agent) · worker-c 1.5 GB\n" <>
               "Not workers 21.0 GB. Details: hq mem"
  end

  test "a test says so in its title, and no workers says so in its body" do
    empty = %{snapshot() | "owners" => []}

    assert {"Memory alert (test)", "No worker holds memory.\n" <> _} =
             Alert.message(:test, {:ok, empty})
  end

  test "the alert sends the notification and a token to each live worker with 1 GB or more" do
    result = Alert.fire(:critical, fakes())

    assert_received {:notify, "Memory critical: the Mac may stall", "worker-a 4.4 GB" <> _}
    assert_received {:token, "w1:p1", "🧠 4.4 GB"}
    assert_received {:token, "w3:p1", "🧠 1.5 GB"}
    # Below 1 GB: no token. No agent: no pane.
    refute_received {:token, "w4:p1", _}

    assert result["panes"] == ["w1:p1", "w3:p1"]

    assert result["workers"] == [
             ["worker-a", round(4.4 * @gib)],
             ["old-b", round(2.4 * @gib)],
             ["worker-c", round(1.5 * @gib)]
           ]
  end

  test "a snapshot that does not answer in time still sends the notification, without tokens" do
    result =
      Alert.fire(
        :critical,
        fakes(snapshot: fn -> Process.sleep(:infinity) end, snapshot_timeout_ms: 50)
      )

    assert_received {:notify, _, "The worker list did not come in 0 s. Run hq mem."}
    refute_received {:token, _, _}
    assert result["panes"] == []
  end

  test "a snapshot that fails still sends the notification" do
    Alert.fire(:critical, fakes(snapshot: fn -> raise "top broke" end))
    assert_received {:notify, _, "No worker list: ** (RuntimeError) top broke"}

    Alert.fire(:critical, fakes(snapshot: fn -> {:error, %{"message" => "macOS only"}} end))
    assert_received {:notify, _, "No worker list: macOS only"}
  end

  test "a failed notification or token is reported, and only panes that took a token count" do
    me = self()

    result =
      Alert.fire(
        :critical,
        fakes(
          notify: fn _, _ -> {:error, "osascript: execution error"} end,
          token: fn
            "w1:p1", _ ->
              {:error, "herdr: pane not found"}

            pane, text ->
              send(me, {:token, pane, text})
              :ok
          end
        )
      )

    assert result["notify_error"] == "osascript: execution error"
    assert result["panes"] == ["w3:p1"]
    assert result["token_errors"] == ["herdr: pane not found"]
  end

  test "a session list that hangs costs the tokens, not the notification" do
    result = Alert.fire(:critical, fakes(sessions: fn -> Process.sleep(:infinity) end))

    assert_received {:notify, _, _}
    assert result["panes"] == []
  end

  test "clear takes the token off each pane" do
    Alert.clear(["w1:p1", "w3:p1"], fakes())
    assert_received {:token, "w1:p1", nil}
    assert_received {:token, "w3:p1", nil}
  end
end
