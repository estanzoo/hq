defmodule Hq.Ledger.Server do
  @moduledoc """
  Local HTTP + SSE server for the hq Epic Ledger, run inside the hq daemon.

  Listens strictly on `127.0.0.1` (default port 4747, override with
  `HQ_LEDGER_PORT`, falling back to an ephemeral port if taken so the daemon
  never fails to start). Serves:

  - `GET /` — the embedded `index.html` page (compiled into the escript via
    `@external_resource` so the binary is self-contained).
  - `GET /api/epics` — JSON snapshot `{"epics": [...]}` loaded from
    `~/.hq/ledger-export/epics/*.json` with `~/.hq/ledger-pending.jsonl`
    replayed in order on top.
  - `GET /api/events` — Server-Sent Events stream pushing `event: snapshot`
    immediately on connect and whenever a write arrives (either via `hq ledger`
    or by direct append to `~/.hq/ledger-pending.jsonl`).
  """
  use GenServer
  require Logger

  @index_html_path Path.join(__DIR__, "index.html")
  @external_resource @index_html_path
  @index_html File.read!(@index_html_path)

  @default_port 4747
  @default_poll_ms 1_000
  @default_keepalive_ms 15_000
  @max_header_bytes 16_384

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    name = Keyword.get(opts, :name, __MODULE__)
    GenServer.start_link(__MODULE__, opts, name: name)
  end

  @spec html() :: String.t()
  def html, do: @index_html

  @spec url(GenServer.server()) :: {:ok, String.t()} | {:error, :not_running}
  def url(server \\ __MODULE__) do
    try do
      {:ok, GenServer.call(server, :url)}
    catch
      :exit, _ -> {:error, :not_running}
    end
  end

  @spec port(GenServer.server()) :: {:ok, non_neg_integer()} | {:error, :not_running}
  def port(server \\ __MODULE__) do
    try do
      {:ok, GenServer.call(server, :port)}
    catch
      :exit, _ -> {:error, :not_running}
    end
  end

  @spec notify_change(GenServer.server()) :: :ok
  def notify_change(server \\ __MODULE__) do
    case resolve_pid(server) do
      nil -> :ok
      pid -> GenServer.cast(pid, :reload)
    end
  end

  defp resolve_pid(pid) when is_pid(pid), do: if(Process.alive?(pid), do: pid, else: nil)
  defp resolve_pid(name) when is_atom(name), do: Process.whereis(name)
  defp resolve_pid(_), do: nil

  # -- GenServer callbacks --------------------------------------------------

  @impl true
  def init(opts) do
    Process.flag(:trap_exit, true)

    preferred_port = Keyword.get_lazy(opts, :port, &configured_port/0)

    poll_ms =
      Keyword.get(opts, :poll_ms, Application.get_env(:hq, :ledger_poll_ms, @default_poll_ms))

    keepalive_ms =
      Keyword.get(
        opts,
        :keepalive_ms,
        Application.get_env(:hq, :ledger_keepalive_ms, @default_keepalive_ms)
      )

    case listen(preferred_port) do
      {:ok, listen_sock, actual_port} ->
        server = self()
        spawn_link(fn -> accept_loop(listen_sock, server, keepalive_ms) end)

        fp = Hq.Ledger.fingerprint()
        snapshot = encode_snapshot()

        if poll_ms > 0 do
          Process.send_after(self(), :poll, poll_ms)
        end

        Logger.info("hq ledger: serving http://127.0.0.1:#{actual_port}")

        {:ok,
         %{
           listen: listen_sock,
           port: actual_port,
           poll_ms: poll_ms,
           fingerprint: fp,
           snapshot: snapshot,
           subscribers: %{}
         }}

      {:error, reason} ->
        Logger.error("hq ledger: could not bind 127.0.0.1:#{preferred_port}: #{inspect(reason)}")
        {:stop, reason}
    end
  end

  @impl true
  def terminate(_reason, state) do
    :gen_tcp.close(state.listen)
    :ok
  end

  @impl true
  def handle_call(:url, _from, state) do
    {:reply, "http://127.0.0.1:#{state.port}", state}
  end

  def handle_call(:port, _from, state) do
    {:reply, state.port, state}
  end

  def handle_call(:snapshot, _from, state) do
    state = maybe_refresh(state)
    {:reply, state.snapshot, state}
  end

  def handle_call({:subscribe, pid}, _from, state) do
    state = maybe_refresh(state)
    ref = Process.monitor(pid)
    subscribers = Map.put(state.subscribers, ref, pid)
    {:reply, state.snapshot, %{state | subscribers: subscribers}}
  end

  @impl true
  def handle_cast(:reload, state) do
    {:noreply, force_refresh(state)}
  end

  @impl true
  def handle_info(:poll, state) do
    state = maybe_refresh(state)

    if state.poll_ms > 0 do
      Process.send_after(self(), :poll, state.poll_ms)
    end

    {:noreply, state}
  end

  def handle_info({:DOWN, ref, :process, _pid, _reason}, state) do
    {:noreply, %{state | subscribers: Map.delete(state.subscribers, ref)}}
  end

  def handle_info({:EXIT, _pid, reason}, state) when reason in [:normal, :shutdown] do
    {:noreply, state}
  end

  def handle_info({:EXIT, _pid, {:shutdown, _}}, state), do: {:noreply, state}
  def handle_info({:EXIT, _pid, reason}, state), do: {:stop, reason, state}

  # -- Refresh & broadcast --------------------------------------------------

  defp maybe_refresh(state) do
    fp = Hq.Ledger.fingerprint()

    if fp == state.fingerprint do
      state
    else
      snapshot = encode_snapshot()
      if snapshot != state.snapshot, do: broadcast(state.subscribers, snapshot)
      %{state | fingerprint: fp, snapshot: snapshot}
    end
  end

  defp force_refresh(state) do
    fp = Hq.Ledger.fingerprint()
    snapshot = encode_snapshot()
    if snapshot != state.snapshot, do: broadcast(state.subscribers, snapshot)
    %{state | fingerprint: fp, snapshot: snapshot}
  end

  defp broadcast(subscribers, snapshot) do
    Enum.each(subscribers, fn {_ref, pid} ->
      send(pid, {:ledger_snapshot, snapshot})
    end)
  end

  defp encode_snapshot do
    JSON.encode!(%{"epics" => Hq.Ledger.list()})
  end

  # -- TCP listener & HTTP/1.1 handler -------------------------------------

  defp configured_port do
    case Application.get_env(:hq, :ledger_port) do
      port when is_integer(port) and port >= 0 ->
        port

      _ ->
        case System.get_env("HQ_LEDGER_PORT") do
          nil ->
            @default_port

          raw ->
            case Integer.parse(String.trim(raw)) do
              {port, ""} when port >= 0 and port <= 65_535 -> port
              _ -> @default_port
            end
        end
    end
  end

  defp listen(preferred_port) do
    opts = [:binary, {:ip, {127, 0, 0, 1}}, active: false, reuseaddr: true, backlog: 128]

    case :gen_tcp.listen(preferred_port, opts) do
      {:ok, sock} ->
        {:ok, actual_port} = :inet.port(sock)
        {:ok, sock, actual_port}

      {:error, :eaddrinuse} when preferred_port != 0 ->
        Logger.warning(
          "hq ledger: port #{preferred_port} is in use; falling back to an ephemeral port"
        )

        with {:ok, sock} <- :gen_tcp.listen(0, opts),
             {:ok, actual_port} <- :inet.port(sock) do
          {:ok, sock, actual_port}
        end

      error ->
        error
    end
  end

  defp accept_loop(listen_sock, server, keepalive_ms) do
    case :gen_tcp.accept(listen_sock) do
      {:ok, sock} ->
        pid = spawn(fn -> serve_conn(sock, server, keepalive_ms) end)
        :ok = :gen_tcp.controlling_process(sock, pid)
        send(pid, :go)
        accept_loop(listen_sock, server, keepalive_ms)

      {:error, _} ->
        :ok
    end
  end

  defp serve_conn(sock, server, keepalive_ms) do
    receive do
      :go -> :ok
    after
      1_000 -> :ok
    end

    try do
      case read_request(sock, "") do
        {:ok, method, path} ->
          route(sock, server, keepalive_ms, method, path)

        :error ->
          :ok
      end
    after
      :gen_tcp.close(sock)
    end
  end

  defp read_request(_sock, buf) when byte_size(buf) > @max_header_bytes, do: :error

  defp read_request(sock, buf) do
    case :binary.split(buf, ["\r\n\r\n", "\n\n"]) do
      [head, _rest] ->
        parse_request_line(head)

      [_incomplete] ->
        case :gen_tcp.recv(sock, 0, 5_000) do
          {:ok, chunk} -> read_request(sock, buf <> chunk)
          {:error, _} -> :error
        end
    end
  end

  defp parse_request_line(head) do
    case String.split(head, ["\r\n", "\n"], parts: 2) do
      [line | _] ->
        case String.split(line, " ") do
          [method, target | _] ->
            path = target |> String.split("?", parts: 2) |> hd()
            {:ok, method, path}

          _ ->
            :error
        end

      _ ->
        :error
    end
  end

  defp route(sock, _server, _keepalive_ms, method, path)
       when method in ["GET", "HEAD"] and path in ["/", "/index.html"] do
    send_response(sock, "200 OK", "text/html; charset=utf-8", @index_html, method == "HEAD")
  end

  defp route(sock, server, _keepalive_ms, method, "/api/epics")
       when method in ["GET", "HEAD"] do
    body = GenServer.call(server, :snapshot)
    send_response(sock, "200 OK", "application/json; charset=utf-8", body, method == "HEAD")
  end

  defp route(sock, server, keepalive_ms, "GET", "/api/events") do
    headers =
      "HTTP/1.1 200 OK\r\n" <>
        "Content-Type: text/event-stream; charset=utf-8\r\n" <>
        "Cache-Control: no-cache\r\n" <>
        "Connection: keep-alive\r\n" <>
        "X-Accel-Buffering: no\r\n\r\n"

    initial = GenServer.call(server, {:subscribe, self()})

    with :ok <- :gen_tcp.send(sock, [headers, sse_event("snapshot", initial)]),
         :ok <- :inet.setopts(sock, active: true) do
      sse_loop(sock, keepalive_ms)
    end
  end

  defp route(sock, _server, _keepalive_ms, method, "/health")
       when method in ["GET", "HEAD"] do
    send_response(
      sock,
      "200 OK",
      "application/json; charset=utf-8",
      ~s({"ok":true}),
      method == "HEAD"
    )
  end

  defp route(sock, _server, _keepalive_ms, method, _path)
       when method not in ["GET", "HEAD"] do
    send_response(
      sock,
      "405 Method Not Allowed",
      "text/plain; charset=utf-8",
      "method not allowed\n",
      false
    )
  end

  defp route(sock, _server, _keepalive_ms, method, _path) do
    send_response(
      sock,
      "404 Not Found",
      "text/plain; charset=utf-8",
      "not found\n",
      method == "HEAD"
    )
  end

  defp sse_loop(sock, keepalive_ms) do
    receive do
      {:ledger_snapshot, json} ->
        case :gen_tcp.send(sock, sse_event("snapshot", json)) do
          :ok -> sse_loop(sock, keepalive_ms)
          {:error, _} -> :ok
        end

      {:tcp_closed, ^sock} ->
        :ok

      {:tcp_error, ^sock, _reason} ->
        :ok

      {:tcp, ^sock, _data} ->
        sse_loop(sock, keepalive_ms)
    after
      keepalive_ms ->
        case :gen_tcp.send(sock, ": keepalive\n\n") do
          :ok -> sse_loop(sock, keepalive_ms)
          {:error, _} -> :ok
        end
    end
  end

  defp sse_event(name, data) do
    ["event: ", name, "\ndata: ", data, "\n\n"]
  end

  defp send_response(sock, status, content_type, body, head_only?) do
    headers =
      "HTTP/1.1 #{status}\r\n" <>
        "Content-Type: #{content_type}\r\n" <>
        "Content-Length: #{byte_size(body)}\r\n" <>
        "Cache-Control: no-store\r\n" <>
        "Connection: close\r\n\r\n"

    payload = if head_only?, do: headers, else: [headers, body]
    :gen_tcp.send(sock, payload)
  end
end
