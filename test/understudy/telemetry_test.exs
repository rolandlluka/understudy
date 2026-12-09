defmodule Understudy.TelemetryTest do
  use ExUnit.Case, async: true

  @start [:understudy, :run, :start]
  @stop [:understudy, :run, :stop]
  @exception [:understudy, :run, :exception]

  setup do
    handler = :telemetry_test.attach_event_handlers(self(), [@start, @stop, @exception])
    on_exit(fn -> :telemetry.detach(handler) end)
    %{handler: handler, call: make_ref()}
  end

  defp run(primary, call, opts) do
    Understudy.run(primary, Keyword.put(opts, :telemetry_metadata, %{call: call}))
  end

  test "emits start and stop when the primary call answers", %{handler: handler, call: call} do
    run(fn -> {:ok, :model} end, call, fallback: fn -> {:ok, :rules} end)

    assert_received {@start, ^handler, %{system_time: _, monotonic_time: _},
                     %{call: ^call, breaker: nil}}

    assert_received {@stop, ^handler, measurements, metadata}
    assert %{call: ^call, source: :primary, reason: nil, fallback_reason: nil} = metadata
    assert is_integer(measurements.duration)
    assert measurements.primary_duration <= measurements.duration
  end

  test "reports the fallback and the reason", %{handler: handler, call: call} do
    run(fn -> {:error, :rate_limited} end, call, fallback: fn -> {:ok, :rules} end)

    assert_received {@stop, ^handler, _measurements,
                     %{call: ^call, source: :fallback, reason: :rate_limited}}
  end

  test "reports both reasons when the fallback fails too", %{handler: handler, call: call} do
    run(fn -> {:error, :overloaded} end, call, fallback: fn -> {:error, :cache_empty} end)

    assert_received {@stop, ^handler, _measurements,
                     %{
                       call: ^call,
                       source: :none,
                       reason: :overloaded,
                       fallback_reason: :cache_empty
                     }}
  end

  test "reports the breaker and leaves out :primary_duration while it is open",
       %{handler: handler, call: call} do
    breaker = make_ref()

    run(fn -> {:error, :down} end, call,
      fallback: fn -> {:ok, :rules} end,
      breaker: {breaker, threshold: 1}
    )

    run(fn -> {:ok, :model} end, call, fallback: fn -> {:ok, :rules} end, breaker: breaker)

    assert_received {@stop, ^handler, _measurements, %{call: ^call, reason: :down}}

    assert_received {@stop, ^handler, measurements,
                     %{call: ^call, breaker: ^breaker, reason: :circuit_open}}

    refute Map.has_key?(measurements, :primary_duration)
  end

  test "emits an exception event when the fallback raises", %{handler: handler, call: call} do
    assert_raise ArgumentError, fn ->
      run(fn -> {:error, :down} end, call, fallback: fn -> :not_a_tuple end)
    end

    assert_received {@exception, ^handler, %{duration: _},
                     %{call: ^call, kind: :error, reason: %ArgumentError{}}}
  end

  test "never adds the returned values to the metadata", %{handler: handler, call: call} do
    run(fn -> {:ok, "secret answer"} end, call, fallback: fn -> {:ok, :rules} end)

    assert_received {@stop, ^handler, _measurements, %{call: ^call} = metadata}
    refute inspect(metadata) =~ "secret answer"
  end

  test "rejects :telemetry_metadata that is not a map" do
    assert_raise ArgumentError, ~r/:telemetry_metadata to be a map/, fn ->
      Understudy.run(fn -> {:ok, :model} end,
        fallback: fn -> {:ok, :rules} end,
        telemetry_metadata: [feature: :tags]
      )
    end
  end
end
