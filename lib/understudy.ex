defmodule Understudy do
  @moduledoc """
  Runs a call that may fail, such as a request to an AI model, and falls back
  to another function when it does.

  The primary call runs in a supervised task with a deadline, and its result
  can be checked before it is used. When the call times out, crashes, returns
  an error or fails the check, the fallback runs instead. The result says
  which of the two answered and, for the fallback, why.

      Understudy.run(fn -> MyApp.AI.suggest_tags(post) end,
        validate: &MyApp.Tags.known_only/1,
        fallback: fn -> {:ok, MyApp.Tags.from_keywords(post)} end,
        timeout: 20_000,
        breaker: :tag_suggestions
      )
      #=> {:ok, tags, :primary}
      #=> {:ok, tags, {:fallback, :timeout}}

  With a `:breaker`, failures in a row open a circuit breaker, and later
  calls skip the primary function for a while. See `Understudy.Breaker`.

  ## Telemetry

  `run/2` wraps each call in a `:telemetry.span/3` with the prefix
  `[:understudy, :run]`, so it emits these events:

    * `[:understudy, :run, :start]` - when the call starts.
      Measurements: `:system_time`, `:monotonic_time`.
      Metadata: `:breaker`, the breaker's name or `nil`, plus
      `:telemetry_metadata`.

    * `[:understudy, :run, :stop]` - when the call returns.
      Measurements: `:duration` for the whole call, and `:primary_duration`
      for the primary call and `:validate`, which is missing when an open
      breaker skipped the primary call. Both are in native time units.
      Metadata: the start metadata, plus `:source` (`:primary`, `:fallback`
      or `:none` when both failed), `:reason`, the `t:reason/0` the primary
      call failed with or `nil`, and `:fallback_reason`, the fallback's error
      reason or `nil`.

    * `[:understudy, :run, :exception]` - when the call raises, such as when
      the fallback raises. Measurements: `:duration`. Metadata: the start
      metadata, plus `:kind`, `:reason` and `:stacktrace`.

  The values the calls return are never added to the metadata.
  """

  alias Understudy.Breaker

  @default_timeout 30_000

  @typedoc """
  Why the primary call was not used.

    * `:timeout` - it did not answer before the deadline and was stopped.
    * `:circuit_open` - its breaker is open, so it was not called.
    * `{:crashed, reason}` - it raised or exited. `reason` is the exit
      reason of its task, such as `{exception, stacktrace}`.
    * `{:invalid, reason}` - `:validate` rejected its value.
    * `{:bad_return, value}` - it returned something other than
      `{:ok, value}` or `{:error, reason}`.
    * any other term - the `reason` from its own `{:error, reason}`.
  """
  @type reason ::
          :timeout
          | :circuit_open
          | {:crashed, term()}
          | {:invalid, term()}
          | {:bad_return, term()}
          | term()

  @type result ::
          {:ok, term(), :primary}
          | {:ok, term(), {:fallback, reason()}}
          | {:error, %{primary: reason(), fallback: term()}}

  @doc """
  Runs `primary` and falls back to the `:fallback` function if it fails.

  `primary` is a function of no arguments that returns `{:ok, value}` or
  `{:error, reason}`. It runs in a task under `Understudy.TaskSupervisor`,
  so a crash or a timeout never takes the caller down.

  Returns `{:ok, value, :primary}` when the primary call succeeds, and
  `{:ok, value, {:fallback, reason}}` when the fallback answered instead. If
  the fallback returns `{:error, reason}` too, returns
  `{:error, %{primary: primary_reason, fallback: fallback_reason}}`.

  ## Options

    * `:fallback` (required) - a function that returns `{:ok, value}` or
      `{:error, reason}`. It takes no arguments, or one: the `t:reason/0`
      the primary call failed with. It runs in the calling process with no
      deadline, so keep it fast and local, such as rules or a cache lookup.

    * `:validate` - a function that takes the primary value and returns
      `{:ok, value}` to accept it, possibly changed, or `{:error, reason}` to
      reject it. It runs inside the task, within the same deadline.

    * `:timeout` - the deadline for the primary call and `:validate`
      together, in milliseconds. Defaults to `#{@default_timeout}`.

    * `:breaker` - the name of a circuit breaker, or `{name, options}`. Calls
      that share a name share a breaker. The options are `:threshold`, the
      failures in a row that open it (default 3), `:cool_off`, how long it
      stays open in milliseconds (default 60 000), and `:ignore`, a function
      that returns `true` for the `t:reason/0`s that should not count. Every
      other failure of the primary call counts. See `Understudy.Breaker`.

    * `:task_supervisor` - the `Task.Supervisor` to run the primary call
      under. Defaults to `Understudy.TaskSupervisor`.

    * `:telemetry_metadata` - a map added to the metadata of every telemetry
      event for this call, such as `%{feature: :tag_suggestions}`. See
      "Telemetry" in the module docs.

  ## Examples

      iex> Understudy.run(fn -> {:ok, "from the model"} end,
      ...>   fallback: fn -> {:ok, "from the rules"} end
      ...> )
      {:ok, "from the model", :primary}

      iex> Understudy.run(fn -> {:error, :rate_limited} end,
      ...>   fallback: fn -> {:ok, "from the rules"} end
      ...> )
      {:ok, "from the rules", {:fallback, :rate_limited}}

  """
  @spec run((-> {:ok, term()} | {:error, term()}), keyword()) :: result()
  def run(primary, opts) when is_function(primary, 0) and is_list(opts) do
    opts =
      Keyword.validate!(opts, [
        :fallback,
        :validate,
        :breaker,
        timeout: @default_timeout,
        task_supervisor: Understudy.TaskSupervisor,
        telemetry_metadata: %{}
      ])

    fallback = fetch_fallback!(opts)
    validate = fetch_validate!(opts)
    breaker = Breaker.config(opts[:breaker])
    metadata = opts |> fetch_telemetry_metadata!() |> Map.put(:breaker, breaker && breaker.name)

    :telemetry.span([:understudy, :run], metadata, fn ->
      {primary_result, measurements} = attempt(primary, validate, breaker, opts)

      result =
        case primary_result do
          {:ok, value} -> {:ok, value, :primary}
          {:error, reason} -> call_fallback(fallback, reason)
        end

      {result, measurements, Map.merge(metadata, stop_metadata(result))}
    end)
  end

  @doc """
  Returns a short explanation of `reason` that you can show to users.

  The text is a lowercase phrase about the primary call, meant to follow your
  own words, such as `"The assistant couldn't help this time: "`. A reason
  of your own, from the primary call's `{:error, reason}`, gets a general
  phrase. To explain those too, match them first and pass the rest on:

      def explain({:http_status, 401}), do: "the API key was rejected"
      def explain(reason), do: Understudy.describe(reason)

  ## Examples

      iex> Understudy.describe(:timeout)
      "it took too long to answer"

      iex> Understudy.describe(:circuit_open)
      "it failed several times in a row, so it is paused for a while"

      iex> Understudy.describe({:crashed, :killed})
      "it stopped with an unexpected error"

      iex> Understudy.describe({:invalid, :unknown_tag})
      "its answer could not be used"

      iex> Understudy.describe({:bad_return, %{}})
      "its answer was not in the expected format"

      iex> Understudy.describe(:rate_limited)
      "something went wrong"

  """
  @spec describe(reason()) :: String.t()
  def describe(:timeout), do: "it took too long to answer"
  def describe(:circuit_open), do: "it failed several times in a row, so it is paused for a while"
  def describe({:crashed, _reason}), do: "it stopped with an unexpected error"
  def describe({:invalid, _reason}), do: "its answer could not be used"
  def describe({:bad_return, _value}), do: "its answer was not in the expected format"
  def describe(_reason), do: "something went wrong"

  defp attempt(primary, validate, breaker, opts) do
    if Breaker.allow?(breaker) do
      started_at = System.monotonic_time()
      result = call_primary(primary, validate, opts)
      Breaker.record(breaker, result)
      {result, %{primary_duration: System.monotonic_time() - started_at}}
    else
      {{:error, :circuit_open}, %{}}
    end
  end

  defp stop_metadata({:ok, _value, :primary}),
    do: %{source: :primary, reason: nil, fallback_reason: nil}

  defp stop_metadata({:ok, _value, {:fallback, reason}}),
    do: %{source: :fallback, reason: reason, fallback_reason: nil}

  defp stop_metadata({:error, %{primary: reason, fallback: fallback_reason}}),
    do: %{source: :none, reason: reason, fallback_reason: fallback_reason}

  defp call_primary(primary, validate, opts) do
    task =
      Task.Supervisor.async_nolink(opts[:task_supervisor], fn ->
        primary.() |> check(validate)
      end)

    case Task.yield(task, opts[:timeout]) || Task.shutdown(task, :brutal_kill) do
      {:ok, result} -> result
      {:exit, reason} -> {:error, {:crashed, reason}}
      nil -> {:error, :timeout}
    end
  end

  defp check({:ok, value}, nil), do: {:ok, value}

  defp check({:ok, value}, validate) do
    case validate.(value) do
      {:ok, value} -> {:ok, value}
      {:error, reason} -> {:error, {:invalid, reason}}
    end
  end

  defp check({:error, reason}, _validate), do: {:error, reason}
  defp check(other, _validate), do: {:error, {:bad_return, other}}

  defp call_fallback(fallback, reason) do
    case apply_fallback(fallback, reason) do
      {:ok, value} ->
        {:ok, value, {:fallback, reason}}

      {:error, fallback_reason} ->
        {:error, %{primary: reason, fallback: fallback_reason}}

      other ->
        raise ArgumentError,
              "expected the :fallback function to return {:ok, value} or {:error, reason}, " <>
                "got: #{inspect(other)}"
    end
  end

  defp apply_fallback(fallback, _reason) when is_function(fallback, 0), do: fallback.()
  defp apply_fallback(fallback, reason), do: fallback.(reason)

  defp fetch_fallback!(opts) do
    case opts[:fallback] do
      fun when is_function(fun, 0) or is_function(fun, 1) ->
        fun

      nil ->
        raise ArgumentError, "the :fallback option is required"

      other ->
        raise ArgumentError,
              "expected :fallback to be a function of 0 or 1 arguments, got: #{inspect(other)}"
    end
  end

  defp fetch_validate!(opts) do
    case opts[:validate] do
      nil ->
        nil

      fun when is_function(fun, 1) ->
        fun

      other ->
        raise ArgumentError,
              "expected :validate to be a function of 1 argument, got: #{inspect(other)}"
    end
  end

  defp fetch_telemetry_metadata!(opts) do
    case opts[:telemetry_metadata] do
      %{} = metadata ->
        metadata

      other ->
        raise ArgumentError,
              "expected :telemetry_metadata to be a map, got: #{inspect(other)}"
    end
  end
end
