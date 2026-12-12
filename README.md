# Understudy

[![CI](https://github.com/rolandlluka/understudy/actions/workflows/ci.yml/badge.svg)](https://github.com/rolandlluka/understudy/actions/workflows/ci.yml)

Runs an AI call, or any call that may fail, with a deadline and a fallback.

[Documentation](https://hexdocs.pm/understudy) · [Changelog](CHANGELOG.md)

When an AI model is slow, down or rate limited, or answers with something you can't use, your feature should still work. Understudy runs the call in a supervised task with a deadline, lets you check the answer, and falls back to a function you trust, such as rules or a cache. The result says which one answered and why, so you can tell the user.

Understudy doesn't call any AI provider itself. Pass it any function: `req_llm`, `anthropix` or your own Req code. Its only dependency is `:telemetry`.

## Installation

Add `understudy` to your dependencies in `mix.exs`:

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
       timeout: 20_000,
       breaker: :tag_suggestions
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
| `:circuit_open` | Its circuit breaker is open, so it wasn't called. |
| `{:crashed, reason}` | It raised or exited. |
| `{:invalid, reason}` | `:validate` rejected its value. |
| `{:bad_return, value}` | It returned something other than `{:ok, value}` or `{:error, reason}`. |
| any other term | The `reason` from its own `{:error, reason}`. |

## Telling users why

`Understudy.describe/1` turns a reason into a short phrase you can show, so users know the answer came from the fallback:

```elixir
case Understudy.run(fn -> MyApp.AI.suggest_tags(post) end,
       fallback: fn -> {:ok, MyApp.Tags.from_keywords(post)} end
     ) do
  {:ok, tags, :primary} ->
    assign(socket, tags: tags, notice: nil)

  {:ok, tags, {:fallback, reason}} ->
    assign(socket,
      tags: tags,
      notice: "The assistant couldn't help this time: #{Understudy.describe(reason)}."
    )
end
```

`Understudy.describe(:timeout)` returns `"it took too long to answer"`, and `Understudy.describe(:circuit_open)` returns `"it failed several times in a row, so it is paused for a while"`. A reason of your own gets `"something went wrong"`. To explain your own reasons too, match them first and pass the rest on:

```elixir
def explain({:http_status, 401}), do: "the API key was rejected"
def explain(reason), do: Understudy.describe(reason)
```

The phrases are in English. For other languages, match the reasons yourself.

## Options

| Option | Default | |
|---|---|---|
| `:fallback` | required | A function that returns `{:ok, value}` or `{:error, reason}`. It takes no arguments, or one: the reason the primary call failed. It runs in your process with no deadline, so keep it fast and local. |
| `:validate` | none | A function that takes the primary value and returns `{:ok, value}` to accept it, possibly changed, or `{:error, reason}` to reject it. It runs within the deadline. |
| `:timeout` | `30_000` | The deadline for the primary call and `:validate` together, in milliseconds. |
| `:breaker` | none | The name of a circuit breaker, or `{name, options}` with `:threshold`, `:cool_off` and `:ignore`. See below. |
| `:task_supervisor` | `Understudy.TaskSupervisor` | The `Task.Supervisor` the primary call runs under. |
| `:telemetry_metadata` | `%{}` | A map added to every telemetry event for this call, such as `%{feature: :tag_suggestions}`. |

## Circuit breaker

When a model is down, every call still waits for the deadline before the fallback runs. A circuit breaker stops that: after a few failures in a row, calls skip the model for a while and go straight to the fallback with the reason `:circuit_open`.

```elixir
Understudy.run(fn -> MyApp.AI.suggest_tags(post) end,
  fallback: fn -> {:ok, MyApp.Tags.from_keywords(post)} end,
  breaker: {:tag_suggestions, threshold: 3, cool_off: 60_000}
)
```

- Calls with the same name share a breaker. Any term works as a name.
- After `:threshold` failures in a row (default 3), the breaker opens for `:cool_off` milliseconds (default 60 000).
- After the cool-off, calls go through again. One success closes the breaker, and one failure opens it again.
- Every failure of the primary call counts: errors, timeouts, crashes and answers that `:validate` rejects. To leave some out, see below.
- There's nothing to set up. Breakers are created on first use and kept in an ETS table, so checking one doesn't wait on a process.

`Understudy.Breaker.status(name)` returns `:closed`, `:open` or `:half_open`, and `Understudy.Breaker.reset(name)` closes a breaker by hand.

### Failures that shouldn't count

Some failures say nothing about whether the model is up, such as a missing API key, which no retry can fix. If they open the breaker, your users see "it failed several times in a row" instead of the real reason. Pass `:ignore`, a function that returns `true` for those reasons:

```elixir
Understudy.run(fn -> MyApp.AI.suggest_tags(post) end,
  fallback: fn -> {:ok, MyApp.Tags.from_keywords(post)} end,
  breaker: {:tag_suggestions, ignore: &(&1 == :missing_api_key)}
)
```

The breaker neither counts an ignored failure nor clears its count, and the fallback still gets the real reason. The function gets the same reason as the fallback, so it can match wrapped reasons too, such as `&match?({:http_status, 401}, &1)`.

## Telemetry

Each call to `Understudy.run/2` is a `:telemetry` span, so it emits these events:

| Event | Measurements | Metadata |
|---|---|---|
| `[:understudy, :run, :start]` | `:system_time`, `:monotonic_time` | `:breaker` and your `:telemetry_metadata` |
| `[:understudy, :run, :stop]` | `:duration`, and `:primary_duration` unless an open breaker skipped the primary call | the start metadata, plus `:source` (`:primary`, `:fallback` or `:none`), `:reason` and `:fallback_reason` |
| `[:understudy, :run, :exception]` | `:duration` | the start metadata, plus `:kind`, `:reason` and `:stacktrace` |

Durations are in native time units. The values your calls return are never added to the metadata.

For example, to log each time the fallback answered and why:

```elixir
defmodule MyApp.AIEvents do
  require Logger

  def attach do
    :telemetry.attach("my-app-fallbacks", [:understudy, :run, :stop], &__MODULE__.handle_event/4, nil)
  end

  def handle_event(_event, _measurements, %{source: :primary}, _config), do: :ok

  def handle_event(_event, _measurements, metadata, _config) do
    Logger.info("#{inspect(metadata[:feature])} used the fallback: #{inspect(metadata.reason)}")
  end
end
```

## License

MIT. See [LICENSE](LICENSE).
