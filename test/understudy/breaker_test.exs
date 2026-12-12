defmodule Understudy.BreakerTest do
  use ExUnit.Case, async: true

  alias Understudy.Breaker

  defp fail(breaker) do
    Understudy.run(fn -> {:error, :down} end, fallback: fn -> {:ok, :rules} end, breaker: breaker)
  end

  defp succeed(breaker) do
    Understudy.run(fn -> {:ok, :model} end, fallback: fn -> {:ok, :rules} end, breaker: breaker)
  end

  defp tracked(breaker) do
    test_pid = self()

    Understudy.run(
      fn ->
        send(test_pid, :primary_called)
        {:ok, :model}
      end,
      fallback: fn reason -> {:ok, {:rules, reason}} end,
      breaker: breaker
    )
  end

  describe "a breaker used by run/2" do
    test "starts closed" do
      assert Breaker.status(make_ref()) == :closed
    end

    test "opens after three failures in a row" do
      name = make_ref()

      fail(name)
      fail(name)
      assert Breaker.status(name) == :closed

      fail(name)
      assert Breaker.status(name) == :open
    end

    test "skips the primary call while open" do
      name = make_ref()
      for _ <- 1..3, do: fail(name)

      assert tracked(name) == {:ok, {:rules, :circuit_open}, {:fallback, :circuit_open}}
      refute_received :primary_called
    end

    test "counts only failures in a row" do
      name = make_ref()

      fail(name)
      fail(name)
      succeed(name)
      fail(name)
      fail(name)

      assert Breaker.status(name) == :closed
    end

    test "counts timeouts and rejected answers as failures" do
      name = make_ref()
      fallback = fn -> {:ok, :rules} end

      Understudy.run(fn -> Process.sleep(:infinity) end,
        fallback: fallback,
        timeout: 10,
        breaker: {name, threshold: 2}
      )

      Understudy.run(fn -> {:ok, :made_up} end,
        validate: fn _value -> {:error, :unknown} end,
        fallback: fallback,
        breaker: {name, threshold: 2}
      )

      assert Breaker.status(name) == :open
    end

    test "uses the :threshold option" do
      name = make_ref()

      fail({name, threshold: 1})

      assert Breaker.status(name) == :open
    end

    test "lets a call through after the cool-off, and closes on success" do
      name = make_ref()
      for _ <- 1..3, do: fail({name, cool_off: 0})
      assert Breaker.status(name) == :half_open

      assert tracked({name, cool_off: 0}) == {:ok, :model, :primary}
      assert_received :primary_called
      assert Breaker.status(name) == :closed
    end

    test "opens again on a failure after the cool-off" do
      name = make_ref()
      for _ <- 1..3, do: fail({name, cool_off: 0})
      assert Breaker.status(name) == :half_open

      fail(name)

      assert Breaker.status(name) == :open
    end

    test "is shared by calls with the same name only" do
      name = make_ref()
      for _ <- 1..3, do: fail(name)

      assert Breaker.status(name) == :open
      assert succeed(make_ref()) == {:ok, :model, :primary}
    end
  end

  describe "the :ignore option" do
    defp fail_with(reason, breaker) do
      Understudy.run(fn -> {:error, reason} end,
        fallback: fn reason -> {:ok, {:rules, reason}} end,
        breaker: breaker
      )
    end

    test "keeps the breaker closed on ignored failures, and passes on the real reason" do
      name = make_ref()
      breaker = {name, threshold: 1, ignore: &(&1 == :missing_api_key)}

      assert fail_with(:missing_api_key, breaker) ==
               {:ok, {:rules, :missing_api_key}, {:fallback, :missing_api_key}}

      assert fail_with(:missing_api_key, breaker) ==
               {:ok, {:rules, :missing_api_key}, {:fallback, :missing_api_key}}

      assert Breaker.status(name) == :closed
    end

    test "still counts the other failures" do
      name = make_ref()

      fail_with(:down, {name, threshold: 1, ignore: &(&1 == :missing_api_key)})

      assert Breaker.status(name) == :open
    end

    test "neither counts an ignored failure nor clears the count" do
      name = make_ref()
      breaker = {name, threshold: 2, ignore: &(&1 == :missing_api_key)}

      fail_with(:down, breaker)
      fail_with(:missing_api_key, breaker)
      assert Breaker.status(name) == :closed

      fail_with(:down, breaker)
      assert Breaker.status(name) == :open
    end

    test "gets the same reason as the fallback" do
      name = make_ref()

      Understudy.run(fn -> {:ok, :made_up} end,
        validate: fn _value -> {:error, :unknown_tag} end,
        fallback: fn -> {:ok, :rules} end,
        breaker: {name, threshold: 1, ignore: &match?({:invalid, _reason}, &1)}
      )

      assert Breaker.status(name) == :closed
    end
  end

  describe "reset/1" do
    test "closes an open breaker" do
      name = make_ref()
      for _ <- 1..3, do: fail(name)

      assert Breaker.reset(name) == :ok
      assert Breaker.status(name) == :closed
      assert tracked(name) == {:ok, :model, :primary}
    end
  end

  describe "breaker options" do
    test "reject a :threshold that is not a positive integer" do
      assert_raise ArgumentError, ~r/:threshold to be a positive integer/, fn ->
        succeed({make_ref(), threshold: 0})
      end
    end

    test "reject a :cool_off that is not a non-negative integer" do
      assert_raise ArgumentError, ~r/:cool_off to be a non-negative integer/, fn ->
        succeed({make_ref(), cool_off: -1})
      end
    end

    test "reject an :ignore that is not a function of 1 argument" do
      assert_raise ArgumentError, ~r/:ignore to be a function of 1 argument/, fn ->
        succeed({make_ref(), ignore: [:missing_api_key]})
      end
    end

    test "reject unknown options" do
      assert_raise ArgumentError, fn -> succeed({make_ref(), retries: 3}) end
    end
  end
end
