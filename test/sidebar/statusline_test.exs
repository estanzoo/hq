defmodule Hq.Sidebar.StatuslineTest do
  # Runs sidebar/statusline.sh with Claude Code and Antigravity CLI (agy)
  # JSON payloads and a fake `herdr` on PATH that records metadata calls.
  use ExUnit.Case, async: true

  @script Path.expand("../../sidebar/statusline.sh", __DIR__)

  setup do
    root = Path.join(System.tmp_dir!(), "hq-statusline-#{System.unique_integer([:positive])}")
    bin = Path.join(root, "bin")
    File.mkdir_p!(bin)

    File.write!(Path.join(bin, "herdr"), """
    #!/bin/bash
    echo "$*" >> #{root}/calls
    """)

    File.chmod!(Path.join(bin, "herdr"), 0o755)
    on_exit(fn -> File.rm_rf!(root) end)

    %{
      root: root,
      env: %{
        "PATH" => bin <> ":" <> System.get_env("PATH"),
        "HERDR_PANE_ID" => "w1:p1"
      }
    }
  end

  defp run(env, payload) do
    json = JSON.encode!(payload)

    System.cmd("bash", ["-c", ~s(printf '%s' "$JSON" | "$SCRIPT")],
      env: Map.merge(env, %{"JSON" => json, "SCRIPT" => @script}),
      stderr_to_stdout: true
    )
  end

  defp calls(root) do
    case File.read(Path.join(root, "calls")) do
      {:ok, text} -> String.split(text, "\n", trim: true)
      _ -> []
    end
  end

  defp eventually(fun, timeout \\ 2_000) do
    deadline = System.monotonic_time(:millisecond) + timeout
    do_eventually(fun, deadline)
  end

  defp do_eventually(fun, deadline) do
    if fun.() do
      :ok
    else
      if System.monotonic_time(:millisecond) > deadline do
        flunk("condition not met in time")
      else
        Process.sleep(50)
        do_eventually(fun, deadline)
      end
    end
  end

  test "renders and reports context usage for Claude Code payloads", %{root: root, env: env} do
    {out, 0} =
      run(env, %{
        "model" => %{"display_name" => "Claude Opus 4"},
        "context_window" => %{"used_percentage" => 70}
      })

    assert out == "Claude Opus 4 · ctx ▰▰▰▰▱ 70%\n"

    eventually(fn ->
      Enum.any?(
        calls(root),
        &(&1 == "pane report-metadata w1:p1 --source hq-ctx --token ctx=▰▰▰▰▱ 70%")
      )
    end)
  end

  test "renders and reports context usage for agy payloads, including zero window size", %{
    root: root,
    env: env
  } do
    {out, 0} =
      run(env, %{
        "model" => %{"id" => "gemini-4-neon-high", "display_name" => "Gemini 4 Neon (High)"},
        "context_window" => %{
          "used_percentage" => 42.4,
          "context_window_size" => 1_000_000
        }
      })

    assert out == "Gemini 4 Neon (High) · ctx ▰▰▱▱▱ 42%\n"

    eventually(fn ->
      Enum.any?(
        calls(root),
        &(&1 == "pane report-metadata w1:p1 --source hq-ctx --token ctx=▰▰▱▱▱ 42%")
      )
    end)

    # context_window_size of 0 with current_usage must not divide by zero.
    {out_zero, 0} =
      run(Map.put(env, "HERDR_PANE_ID", ""), %{
        "model" => %{"id" => "gemini-4-neon-high"},
        "context_window" => %{
          "used_percentage" => nil,
          "context_window_size" => 0,
          "current_usage" => %{"input_tokens" => 100}
        }
      })

    assert out_zero == "gemini-4-neon-high · ctx ▱▱▱▱▱ –\n"
  end

  test "computes percentage from current_usage when used_percentage is absent", %{env: env} do
    {out, 0} =
      run(Map.put(env, "HERDR_PANE_ID", ""), %{
        "model" => "Gemini 4",
        "context_window" => %{
          "context_window_size" => 200_000,
          "current_usage" => %{
            "input_tokens" => 10_000,
            "cache_read_input_tokens" => 50_000
          }
        }
      })

    assert out == "Gemini 4 · ctx ▰▰▱▱▱ 30%\n"
  end

  test "outside a Herdr pane it prints the status line and never calls herdr", %{
    root: root,
    env: env
  } do
    {out, 0} = run(Map.put(env, "HERDR_PANE_ID", ""), %{})
    assert out == "Agent · ctx ▱▱▱▱▱ –\n"
    Process.sleep(150)
    assert calls(root) == []
  end
end
