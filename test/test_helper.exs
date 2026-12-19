# Agent CLIs set marker env vars in every command they run, so `mix test` run
# by an agent would otherwise see a different `hq spawn` caller than `mix test`
# run by a person. Tests that need them set them themselves.
System.delete_env("CLAUDECODE")
System.delete_env("ANTIGRAVITY_AGENT")
System.delete_env("GEMINI_CLI")

ExUnit.start()
