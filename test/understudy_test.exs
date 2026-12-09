defmodule UnderstudyTest do
  use ExUnit.Case, async: true

  doctest Understudy

  defp fallback, do: fn -> {:ok, :fallback_value} end

  describe "run/2 when the primary call succeeds" do
    test "returns its value" do
      assert Understudy.run(fn -> {:ok, :answer} end, fallback: fallback()) ==
               {:ok, :answer, :primary}
    end

    test "does not run the fallback" do
      test_pid = self()

      Understudy.run(fn -> {:ok, :answer} end,
        fallback: fn ->
          send(test_pid, :fallback_ran)
          {:ok, :fallback_value}
        end
      )

      refute_received :fallback_ran
    end

    test "returns the value :validate gives back" do
      assert Understudy.run(fn -> {:ok, [:elixir, :made_up]} end,
               validate: fn tags -> {:ok, List.delete(tags, :made_up)} end,
               fallback: fallback()
             ) == {:ok, [:elixir], :primary}
    end
  end

  describe "run/2 falls back" do
    test "when the primary call returns an error" do
      assert Understudy.run(fn -> {:error, :rate_limited} end, fallback: fallback()) ==
               {:ok, :fallback_value, {:fallback, :rate_limited}}
    end

    test "when :validate rejects the value" do
      assert Understudy.run(fn -> {:ok, :made_up} end,
               validate: fn _value -> {:error, :unknown_tag} end,
               fallback: fallback()
             ) == {:ok, :fallback_value, {:fallback, {:invalid, :unknown_tag}}}
    end

    test "when the primary call returns something else" do
      assert Understudy.run(fn -> %{"tags" => []} end, fallback: fallback()) ==
               {:ok, :fallback_value, {:fallback, {:bad_return, %{"tags" => []}}}}
    end

    @tag :capture_log
    test "when the primary call raises" do
      assert {:ok, :fallback_value, {:fallback, {:crashed, {%RuntimeError{}, _stacktrace}}}} =
               Understudy.run(fn -> raise "boom" end, fallback: fallback())
    end

    @tag :capture_log
    test "when :validate raises" do
      assert {:ok, :fallback_value,
              {:fallback, {:crashed, {{:case_clause, :not_a_tuple}, _stacktrace}}}} =
               Understudy.run(fn -> {:ok, :answer} end,
                 validate: fn _value -> :not_a_tuple end,
                 fallback: fallback()
               )
    end

    test "when the deadline passes, and stops the primary call" do
      test_pid = self()

      result =
        Understudy.run(
          fn ->
            send(test_pid, {:primary_started, self()})
            Process.sleep(:infinity)
          end,
          fallback: fallback(),
          timeout: 50
        )

      assert result == {:ok, :fallback_value, {:fallback, :timeout}}
      assert_received {:primary_started, primary_pid}
      ref = Process.monitor(primary_pid)
      assert_receive {:DOWN, ^ref, :process, ^primary_pid, _reason}
    end

    test "with the reason when the fallback takes one argument" do
      assert Understudy.run(fn -> {:error, :overloaded} end,
               fallback: fn reason -> {:ok, {:rules, reason}} end
             ) == {:ok, {:rules, :overloaded}, {:fallback, :overloaded}}
    end
  end

  describe "run/2 when the fallback fails too" do
    test "returns both reasons" do
      assert Understudy.run(fn -> {:error, :overloaded} end,
               fallback: fn -> {:error, :cache_empty} end
             ) == {:error, %{primary: :overloaded, fallback: :cache_empty}}
    end

    test "raises if the fallback returns something else" do
      assert_raise ArgumentError, ~r/:fallback function to return/, fn ->
        Understudy.run(fn -> {:error, :overloaded} end, fallback: fn -> :oops end)
      end
    end
  end

  describe "run/2 options" do
    test "require :fallback" do
      assert_raise ArgumentError, ~r/:fallback option is required/, fn ->
        Understudy.run(fn -> {:ok, :answer} end, [])
      end
    end

    test "reject a :fallback that is not a function of 0 or 1 arguments" do
      assert_raise ArgumentError, ~r/expected :fallback/, fn ->
        Understudy.run(fn -> {:ok, :answer} end, fallback: fn _a, _b -> {:ok, :x} end)
      end
    end

    test "reject a :validate that is not a function of 1 argument" do
      assert_raise ArgumentError, ~r/expected :validate/, fn ->
        Understudy.run(fn -> {:ok, :answer} end, fallback: fallback(), validate: :yes)
      end
    end

    test "reject unknown options" do
      assert_raise ArgumentError, fn ->
        Understudy.run(fn -> {:ok, :answer} end, fallback: fallback(), retries: 3)
      end
    end

    test "run the primary call under the given task supervisor" do
      supervisor = start_supervised!(Task.Supervisor)
      test_pid = self()

      Understudy.run(
        fn ->
          send(test_pid, {:parent, Process.get(:"$ancestors")})
          {:ok, :answer}
        end,
        fallback: fallback(),
        task_supervisor: supervisor
      )

      assert_received {:parent, [^supervisor | _rest]}
    end
  end
end
