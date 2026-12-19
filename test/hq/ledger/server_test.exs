defmodule Hq.Ledger.ServerTest do
  use ExUnit.Case, async: false

  setup do
    root =
      Path.join(System.tmp_dir!(), "hq-ledger-server-test-#{System.unique_integer([:positive])}")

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

  defp http_get(port, path) do
    {:ok, sock} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false], 2_000)

    try do
      :ok =
        :gen_tcp.send(
          sock,
          "GET #{path} HTTP/1.1\r\nHost: 127.0.0.1:#{port}\r\nConnection: close\r\n\r\n"
        )

      raw = recv_all(sock, "")
      [head, body] = String.split(raw, "\r\n\r\n", parts: 2)
      {head, body}
    after
      :gen_tcp.close(sock)
    end
  end

  defp recv_all(sock, acc) do
    case :gen_tcp.recv(sock, 0, 2_000) do
      {:ok, chunk} -> recv_all(sock, acc <> chunk)
      {:error, :closed} -> acc
    end
  end

  defp recv_until(sock, pattern, acc \\ "", deadline_ms \\ 2_000) do
    if String.contains?(acc, pattern) do
      {:ok, acc}
    else
      case :gen_tcp.recv(sock, 0, deadline_ms) do
        {:ok, chunk} -> recv_until(sock, pattern, acc <> chunk, deadline_ms)
        {:error, reason} -> {:error, reason, acc}
      end
    end
  end

  test "serves index.html, /api/epics, and 404 for unknown routes", %{root: root} do
    export_dir = Path.join([root, "ledger-export", "epics"])
    File.mkdir_p!(export_dir)

    File.write!(
      Path.join(export_dir, "ep-1.json"),
      JSON.encode!(%{"epic" => "ep-1", "title" => "Initial", "status" => "running"})
    )

    server = start_supervised!({Hq.Ledger.Server, port: 0, poll_ms: 50})
    assert {:ok, port} = Hq.Ledger.Server.port(server)
    assert {:ok, "http://127.0.0.1:" <> _} = Hq.Ledger.Server.url(server)

    {head, html} = http_get(port, "/")
    assert head =~ "HTTP/1.1 200 OK"
    assert head =~ "text/html"
    assert html =~ "hq Epic Ledger"
    assert html =~ "EventSource(\"/api/events\")"
    assert html =~ "agy --conversation "
    assert html =~ "claude --resume "
    refute html =~ "window.claude"

    {api_head, api_body} = http_get(port, "/api/epics")
    assert api_head =~ "HTTP/1.1 200 OK"
    assert api_head =~ "application/json"
    assert %{"epics" => [%{"id" => "ep-1", "title" => "Initial"}]} = JSON.decode!(api_body)

    {not_found_head, _} = http_get(port, "/does-not-exist")
    assert not_found_head =~ "HTTP/1.1 404 Not Found"
  end

  test "streams SSE snapshots on connect, on Hq.Ledger.append, and on external jsonl appends", %{
    root: root
  } do
    server = start_supervised!({Hq.Ledger.Server, port: 0, poll_ms: 50})
    assert {:ok, port} = Hq.Ledger.Server.port(server)

    {:ok, sock} = :gen_tcp.connect({127, 0, 0, 1}, port, [:binary, active: false], 2_000)

    try do
      :ok =
        :gen_tcp.send(
          sock,
          "GET /api/events HTTP/1.1\r\nHost: 127.0.0.1:#{port}\r\nAccept: text/event-stream\r\n\r\n"
        )

      {:ok, initial} = recv_until(sock, "\n\n")
      assert initial =~ "text/event-stream"
      assert initial =~ "event: snapshot"
      assert initial =~ ~s("epics":[])

      # Write through Hq.Ledger.append/3 -> immediate SSE push
      assert {:ok, _} =
               Hq.Ledger.append("ep-sse", "set", %{
                 "title" => "From append",
                 "status" => "running"
               })

      {:ok, event1} = recv_until(sock, "From append")
      assert event1 =~ "event: snapshot"

      # External direct append to ledger-pending.jsonl -> picked up by poll and pushed
      line =
        JSON.encode!(%{
          "doc_id" => "ep-sse",
          "op" => "update",
          "data" => %{"status" => "landed", "title" => "Updated externally"}
        }) <> "\n"

      File.write!(Path.join(root, "ledger-pending.jsonl"), line, [:append])

      {:ok, event2} = recv_until(sock, "Updated externally")
      assert event2 =~ "event: snapshot"
      assert event2 =~ "landed"
    after
      :gen_tcp.close(sock)
    end
  end

  test "falls back to an ephemeral port if the preferred port is already in use" do
    {:ok, blocker} =
      :gen_tcp.listen(0, [:binary, {:ip, {127, 0, 0, 1}}, active: false, reuseaddr: true])

    {:ok, busy_port} = :inet.port(blocker)

    try do
      server =
        start_supervised!(
          {Hq.Ledger.Server, name: :fallback_ledger_test, port: busy_port, poll_ms: 0}
        )

      assert {:ok, actual_port} = Hq.Ledger.Server.port(server)
      assert actual_port != busy_port
      assert actual_port > 0
    after
      :gen_tcp.close(blocker)
    end
  end

  test "control handler reports ledger_url when Hq.Ledger.Server is running" do
    assert {:error, %{"code" => "ledger_not_running"}} =
             Hq.Control.Handler.handle(%{"verb" => "ledger_url"})

    server = start_supervised!({Hq.Ledger.Server, port: 0, poll_ms: 0})
    assert {:ok, expected_url} = Hq.Ledger.Server.url(server)

    assert {:ok, %{"url" => ^expected_url}} =
             Hq.Control.Handler.handle(%{"verb" => "ledger_url"})
  end
end
