# Understudy

Runs an AI call, or any call that may fail, with a deadline and a fallback.

When an AI model is slow, down or rate limited, or answers with something you can't use, your feature should still work. Understudy runs the call in a supervised task with a deadline, lets you check the answer, and falls back to a function you trust, such as rules or a cache. The result says which one answered and why, so you can tell the user.

Understudy doesn't call any AI provider itself. Pass it any function: `req_llm`, `anthropix` or your own Req code.

## Installation

Understudy isn't on Hex yet. Once it is, add it to your dependencies in `mix.exs`:

```elixir
def deps do
  [
    {:understudy, "~> 0.1"}
  ]
end
```

## Usage

```elixir
case Understudy.run(fn -> MyApp.AI.suggest_tags(post) end,
       validate: &MyApp.Tags.known_only/1,
       fallback: fn -> {:ok, MyApp.Tags.from_keywords(post)} end,
       timeout: 20_000
     ) do
  {:ok, tags, :primary} ->
    tags

  {:ok, tags, {:fallback, reason}} ->
    Logger.info("Suggested tags without the model: #{inspect(reason)}")
    tags
end
```

The primary call returns `{:ok, value}` or `{:error, reason}`. It runs in a task, so a crash or a timeout never takes your process down.

## Results

| Result | When |
|---|---|
| `{:ok, value, :primary}` | The primary call answered in time, and `:validate` accepted it. |
| `{:ok, value, {:fallback, reason}}` | The primary call failed, and the fallback answered. |
| `{:error, %{primary: reason, fallback: reason}}` | Both failed. |

The `reason` the primary call failed with is one of:

| Reason | Meaning |
|---|---|
| `:timeout` | It didn't answer before the deadline, and its task was stopped. |
| `{:crashed, reason}` | It raised or exited. |
| `{:invalid, reason}` | `:validate` rejected its value. |
| `{:bad_return, value}` | It returned something other than `{:ok, value}` or `{:error, reason}`. |
| any other term | The `reason` from its own `{:error, reason}`. |

## Options

| Option | Default | |
|---|---|---|
| `:fallback` | required | A function that returns `{:ok, value}` or `{:error, reason}`. It takes no arguments, or one: the reason the primary call failed. It runs in your process with no deadline, so keep it fast and local. |
| `:validate` | none | A function that takes the primary value and returns `{:ok, value}` to accept it, possibly changed, or `{:error, reason}` to reject it. It runs within the deadline. |
| `:timeout` | `30_000` | The deadline for the primary call and `:validate` together, in milliseconds. |
| `:task_supervisor` | `Understudy.TaskSupervisor` | The `Task.Supervisor` the primary call runs under. |

## What's next

These are planned and not built yet:

- A circuit breaker: after several failures in a row, skip the primary call for a while and go straight to the fallback.
- Telemetry events for each run, with which one answered and why.
- `Understudy.describe/1`: a short, readable explanation of each reason, to show in the UI.

## License

MIT. See [LICENSE](LICENSE).
