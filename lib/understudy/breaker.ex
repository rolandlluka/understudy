defmodule Understudy.Breaker do
  @moduledoc """
  A circuit breaker shared by every `Understudy.run/2` call that names it.

  After `:threshold` failures in a row the breaker opens, and calls skip the
  primary function and go straight to the fallback with the reason
  `:circuit_open`. After `:cool_off` milliseconds calls go through again: one
  success closes the breaker, and one failure opens it again.

  Some failures say nothing about whether the service is up, such as a
  missing API key, which no retry can fix. Pass `:ignore`, a function that
  returns `true` for those reasons, and the breaker neither counts them nor
  clears the count. The fallback still gets the real reason, so you can show
  it, instead of `:circuit_open`:

      Understudy.run(fn -> MyApp.AI.suggest_tags(post) end,
        fallback: fn -> {:ok, MyApp.Tags.from_keywords(post)} end,
        breaker: {:tag_suggestions, ignore: &(&1 == :missing_api_key)}
      )

  Breakers need no setup. Name one in the `:breaker` option of
  `Understudy.run/2` and it is created on first use. The state lives in an
  ETS table, so checking a breaker does not wait on a process.
  """

  use GenServer

  @table __MODULE__
  @defaults [threshold: 3, cool_off: 60_000, ignore: nil]

  @typedoc "Any term that names a breaker, such as an atom."
  @type name :: term()

  @typedoc """
  `:closed` lets calls through, `:open` skips them, and `:half_open` lets
  them through again after the cool-off until the next result.
  """
  @type status :: :closed | :open | :half_open

  @typedoc false
  @type config :: %{
          name: name(),
          threshold: pos_integer(),
          cool_off: non_neg_integer(),
          ignore: (term() -> as_boolean(term())) | nil
        }

  @doc false
  def start_link(opts), do: GenServer.start_link(__MODULE__, opts, name: __MODULE__)

  @doc """
  Returns the status of the breaker named `name`.

  A breaker that was never used is `:closed`.
  """
  @spec status(name()) :: status()
  def status(name) do
    case :ets.lookup(@table, name) do
      [{^name, _failures, open_until}] when is_integer(open_until) ->
        if now() >= open_until, do: :half_open, else: :open

      _closed ->
        :closed
    end
  end

  @doc "Closes the breaker named `name` and clears its failure count."
  @spec reset(name()) :: :ok
  def reset(name) do
    :ets.delete(@table, name)
    :ok
  end

  @doc false
  @spec config(nil | name() | {name(), keyword()}) :: config() | nil
  def config(nil), do: nil

  def config({name, opts}) when is_list(opts) do
    opts = Keyword.validate!(opts, @defaults)

    %{
      name: name,
      threshold: fetch!(opts, :threshold, &(is_integer(&1) and &1 > 0), "a positive integer"),
      cool_off: fetch!(opts, :cool_off, &(is_integer(&1) and &1 >= 0), "a non-negative integer"),
      ignore:
        fetch!(opts, :ignore, &(is_nil(&1) or is_function(&1, 1)), "a function of 1 argument")
    }
  end

  def config(name), do: config({name, []})

  @doc false
  @spec allow?(config() | nil) :: boolean()
  def allow?(nil), do: true
  def allow?(%{name: name}), do: status(name) != :open

  @doc false
  @spec record(config() | nil, {:ok, term()} | {:error, term()}) :: :ok
  def record(nil, _result), do: :ok
  def record(%{name: name}, {:ok, _value}), do: reset(name)

  def record(%{ignore: ignore} = config, {:error, reason}) do
    if ignore && ignore.(reason) do
      :ok
    else
      add_failure(config)
    end
  end

  @impl true
  def init(_opts) do
    :ets.new(@table, [
      :named_table,
      :public,
      :set,
      read_concurrency: true,
      write_concurrency: true
    ])

    {:ok, nil}
  end

  defp add_failure(%{name: name, threshold: threshold, cool_off: cool_off}) do
    failures = :ets.update_counter(@table, name, {2, 1}, {name, 0, nil})

    if failures >= threshold do
      :ets.update_element(@table, name, {3, now() + cool_off})
    end

    :ok
  end

  defp fetch!(opts, key, valid?, expected) do
    value = Keyword.fetch!(opts, key)

    if valid?.(value) do
      value
    else
      raise ArgumentError,
            "expected the breaker's #{inspect(key)} to be #{expected}, got: #{inspect(value)}"
    end
  end

  defp now, do: System.monotonic_time(:millisecond)
end
