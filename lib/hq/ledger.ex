defmodule Hq.Ledger do
  @moduledoc """
  Local Epic Ledger storage and replay engine.

  Initial state is loaded from `<root>/ledger-export/epics/*.json` (one JSON
  file per epic, whose basename without `.json` is its `doc_id`). Subsequent
  writes live as append-only JSON lines in `<root>/ledger-pending.jsonl`, each
  shaped:

      {"doc_id": "<epic>", "op": "set" | "update", "data": {...}}

  Replaying the pending log in order on top of the exported snapshots yields
  the current state of every epic:

  - `"set"` replaces the epic document.
  - `"update"` deep-merges nested objects into the existing document.
  - `%{"__delete__" => true}` at any nesting depth deletes that key (used to
    remove `priority` on closed questions).

  Writes via `append/3` are serialized under a lock and notify
  `Hq.Ledger.Server` immediately; external appends straight to
  `ledger-pending.jsonl` are picked up by `fingerprint/0` as well.
  """
  require Logger

  @lock {__MODULE__, :write}

  @spec export_dir() :: String.t()
  def export_dir, do: Path.join([Hq.Mailbox.root(), "ledger-export", "epics"])

  @spec pending_path() :: String.t()
  def pending_path, do: Path.join(Hq.Mailbox.root(), "ledger-pending.jsonl")

  @doc """
  Loads exported epic snapshots and replays `ledger-pending.jsonl` in order.
  Returns a map of `%{doc_id => doc}`.
  """
  @spec load_all() :: %{optional(String.t()) => map()}
  def load_all do
    export_dir()
    |> load_exports()
    |> replay_pending(pending_path())
  end

  @doc """
  Returns all epics as a list of maps, each containing `"id" => doc_id`, sorted
  newest activity first (`updated_at || started_at`).
  """
  @spec list() :: [map()]
  def list do
    load_all()
    |> Enum.map(fn {id, doc} -> Map.put(doc, "id", id) end)
    |> Enum.sort_by(
      fn doc -> {doc["updated_at"] || doc["started_at"] || "", doc["id"]} end,
      :desc
    )
  end

  @doc """
  Returns `{:ok, doc}` (with `"id" => doc_id`) or `:error` if no epic with
  `doc_id` exists.
  """
  @spec get(String.t()) :: {:ok, map()} | :error
  def get(doc_id) when is_binary(doc_id) do
    case Map.fetch(load_all(), doc_id) do
      {:ok, doc} -> {:ok, Map.put(doc, "id", doc_id)}
      :error -> :error
    end
  end

  @doc """
  Appends one `set` or `update` entry to `ledger-pending.jsonl` and returns
  the resulting merged epic document.
  """
  @spec append(String.t(), String.t(), map()) :: {:ok, map()} | {:error, map()}
  def append(doc_id, op, data)
      when is_binary(doc_id) and op in ["set", "update"] and is_map(data) do
    cond do
      String.trim(doc_id) == "" or String.contains?(doc_id, ["\n", "\r", "/"]) ->
        {:error, %{"code" => "bad_doc_id", "message" => "invalid doc_id: #{inspect(doc_id)}"}}

      true ->
        line = [JSON.encode!(%{"doc_id" => doc_id, "op" => op, "data" => data}), ?\n]

        result =
          locked(fn ->
            path = pending_path()
            File.mkdir_p!(Path.dirname(path))
            File.write!(path, line, [:append])
            Map.fetch!(load_all(), doc_id) |> Map.put("id", doc_id)
          end)

        Hq.Ledger.Server.notify_change()
        {:ok, result}
    end
  end

  def append(doc_id, op, _data) when op not in ["set", "update"] do
    {:error,
     %{
       "code" => "bad_op",
       "message" => "op must be \"set\" or \"update\" for #{inspect(doc_id)}; got #{inspect(op)}"
     }}
  end

  def append(_doc_id, _op, _data) do
    {:error, %{"code" => "bad_data", "message" => "data must be a JSON object"}}
  end

  @doc """
  Deep-merges `patch` into `base`.

  - Nested maps merge recursively.
  - `%{"__delete__" => true}` removes that key (even inside a newly added map).
  - Non-map values (including lists) replace the existing value.
  """
  @spec deep_merge(map(), map()) :: map()
  def deep_merge(base, patch) when is_map(base) and is_map(patch) do
    Enum.reduce(patch, base, fn {k, v}, acc ->
      cond do
        delete_sentinel?(v) ->
          Map.delete(acc, k)

        is_map(v) ->
          existing = Map.get(acc, k)
          merged = if is_map(existing), do: deep_merge(existing, v), else: deep_merge(%{}, v)
          Map.put(acc, k, merged)

        true ->
          Map.put(acc, k, v)
      end
    end)
  end

  @doc """
  Cheap stat-based fingerprint of the export directory and pending log, used by
  `Hq.Ledger.Server` to detect external writes without re-parsing all JSON
  files on every poll tick.
  """
  @spec fingerprint() :: term()
  def fingerprint do
    exports =
      case File.ls(export_dir()) do
        {:ok, names} ->
          names
          |> Enum.filter(&String.ends_with?(&1, ".json"))
          |> Enum.sort()
          |> Enum.map(fn name ->
            path = Path.join(export_dir(), name)

            case File.stat(path, time: :posix) do
              {:ok, %{mtime: mtime, size: size}} -> {name, mtime, size}
              _ -> {name, :error}
            end
          end)

        {:error, _} ->
          :missing
      end

    pending =
      case File.stat(pending_path(), time: :posix) do
        {:ok, %{mtime: mtime, size: size}} -> {mtime, size}
        {:error, _} -> :missing
      end

    {exports, pending}
  end

  # -- Internals ------------------------------------------------------------

  defp delete_sentinel?(%{"__delete__" => true} = m) when map_size(m) == 1, do: true
  defp delete_sentinel?(_), do: false

  defp load_exports(dir) do
    case File.ls(dir) do
      {:ok, names} ->
        names
        |> Enum.filter(&String.ends_with?(&1, ".json"))
        |> Enum.sort()
        |> Enum.reduce(%{}, fn name, acc ->
          path = Path.join(dir, name)
          doc_id = String.trim_trailing(name, ".json")

          with {:ok, body} <- File.read(path),
               {:ok, doc} when is_map(doc) <- JSON.decode(body) do
            Map.put(acc, doc_id, doc)
          else
            other ->
              Logger.warning("hq ledger: skipping #{path}: #{inspect(other)}")
              acc
          end
        end)

      {:error, _} ->
        %{}
    end
  end

  defp replay_pending(docs, path) do
    case File.read(path) do
      {:ok, body} ->
        body
        |> String.split("\n", trim: true)
        |> Enum.with_index(1)
        |> Enum.reduce(docs, fn {line, line_no}, acc ->
          case JSON.decode(line) do
            {:ok, %{"doc_id" => doc_id, "op" => op, "data" => data}}
            when is_binary(doc_id) and doc_id != "" and is_map(data) ->
              apply_entry(acc, doc_id, op, data, path, line_no)

            other ->
              Logger.warning("hq ledger: ignoring #{path}:#{line_no}: #{inspect(other)}")
              acc
          end
        end)

      {:error, _} ->
        docs
    end
  end

  defp apply_entry(docs, doc_id, "set", data, _path, _line_no) do
    Map.put(docs, doc_id, deep_merge(%{}, data))
  end

  defp apply_entry(docs, doc_id, "update", data, _path, _line_no) do
    existing = Map.get(docs, doc_id, %{})
    Map.put(docs, doc_id, deep_merge(existing, data))
  end

  defp apply_entry(docs, _doc_id, op, _data, path, line_no) do
    Logger.warning("hq ledger: unknown op #{inspect(op)} at #{path}:#{line_no}")
    docs
  end

  defp locked(fun) do
    :global.trans({@lock, self()}, fun)
  end
end
