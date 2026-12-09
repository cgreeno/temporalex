defmodule Temporalex.CoreExecutorTest do
  use ExUnit.Case, async: false

  import ExUnit.CaptureLog

  alias Temporalex.Core.Command
  alias Temporalex.Core.Job
  alias Temporalex.Core.Nondeterminism
  alias Temporalex.Core.TestHarness
  alias Temporalex.Core.TraceGuard.Violation, as: TraceViolation
  alias Temporalex.Failure.ApplicationError
  alias Temporalex.Failure.CancelledError
  alias Temporalex.SearchAttribute
  alias Temporalex.Workflow.API

  defmodule Activities do
    use Temporalex.Activity

    defactivity echo(value), timeout: 1_000 do
      {:ok, value}
    end
  end

  defmodule CompleteWorkflow do
    use Temporalex.Workflow

    def run(input), do: {:ok, {:done, input}}
  end

  defmodule ErrorWorkflow do
    use Temporalex.Workflow

    def run(reason), do: {:error, reason}
  end

  defmodule StructuredErrorWorkflow do
    use Temporalex.Workflow

    def run(_) do
      {:error,
       Temporalex.Failure.application("planned", type: "PlannedFailure", retryable?: false)}
    end
  end

  defmodule RaisedStructuredErrorWorkflow do
    use Temporalex.Workflow

    def run(_) do
      Temporalex.Failure.application!("raised", type: "RaisedFailure", retryable?: false)
    end
  end

  defmodule ContinueWorkflow do
    use Temporalex.Workflow

    def run(input) do
      API.continue_as_new!(input)
      {:ok, :unreachable}
    end
  end

  defmodule ContinueWithOptionsWorkflow do
    use Temporalex.Workflow

    def run(input) do
      API.continue_as_new!(%{next: input},
        workflow_type: CompleteWorkflow,
        task_queue: "next-task-queue",
        run_timeout: 20_000,
        task_timeout: 3_000,
        memo: %{generation: input},
        headers: %{trace: "continue"},
        search_attributes: %{
          "CustomKeywordField" => SearchAttribute.keyword("continued"),
          "CustomIntField" => SearchAttribute.int(9)
        },
        retry_policy: [initial_interval: 10, maximum_attempts: 3],
        versioning_intent: :compatible,
        initial_versioning_behavior: :auto_upgrade
      )

      {:ok, :unreachable}
    end
  end

  defmodule InvalidContinueOptionsWorkflow do
    use Temporalex.Workflow

    def run(input) do
      API.continue_as_new!(input, run_timeout: -1)
    end
  end

  defmodule ContinueFromParallelWorkflow do
    use Temporalex.Workflow

    def run(input) do
      {:error,
       API.parallel!([
         fn ->
           API.continue_as_new!(input)
           :unreachable
         end
       ])}
    end
  end

  defmodule CancelledWorkflow do
    use Temporalex.Workflow

    def run(_), do: {:cancelled, :requested}
  end

  defmodule UnsupportedReturnWorkflow do
    use Temporalex.Workflow

    def run(_), do: :bad_return
  end

  defmodule RaisingWorkflow do
    use Temporalex.Workflow

    def run(_), do: raise("boom")
  end

  defmodule NonYieldingWorkflow do
    use Temporalex.Workflow

    def run(parent) do
      send(parent, {:non_yielding_thread, self()})
      Process.sleep(:infinity)
      {:ok, :never}
    end
  end

  defmodule ActivityWorkflow do
    use Temporalex.Workflow

    def run(value) do
      case Activities.echo(value) do
        {:ok, result} -> {:ok, result}
        other -> {:ok, other}
      end
    end
  end

  defmodule InvalidActivityOptionsWorkflow do
    use Temporalex.Workflow

    def run(value) do
      API.execute_activity!("#{inspect(Activities)}.echo", [value],
        retry_policy: [backoff_coefficient: 0.5]
      )
    end
  end

  defmodule ActivityBangWorkflow do
    use Temporalex.Workflow

    def run(value) do
      {:ok, Activities.echo!(value)}
    end
  end

  defmodule SleepWorkflow do
    use Temporalex.Workflow

    def run(duration_ms) do
      :ok = API.sleep(duration_ms)
      {:ok, :slept}
    end
  end

  defmodule ActivityThenTimerWorkflow do
    use Temporalex.Workflow

    def run(value) do
      {:ok, _} = Activities.echo(value)
      :ok = API.sleep(10)
      {:ok, :done}
    end
  end

  defmodule InfoWorkflow do
    use Temporalex.Workflow

    def run(_) do
      {:ok, %{info: API.workflow_info(), cancelled?: API.cancelled?(), now: API.now()}}
    end
  end

  defmodule RandomWorkflow do
    use Temporalex.Workflow

    def run(_) do
      {:ok, %{random: [API.random(), API.random()], uuid: API.uuid4()}}
    end
  end

  defmodule PatchWorkflow do
    use Temporalex.Workflow

    def run(_) do
      enabled? = API.patched?("new-path")
      API.deprecate_patch("old-path")
      {:ok, enabled?}
    end
  end

  defmodule SearchAttributesWorkflow do
    use Temporalex.Workflow

    def run(_) do
      :ok =
        API.upsert_search_attributes(%{
          "CustomIntField" => 7,
          CustomKeywordField: Temporalex.SearchAttribute.keyword("alpha")
        })

      {:ok, :done}
    end
  end

  defmodule ContextKeysWorkflow do
    use Temporalex.Workflow

    def run(_) do
      {:ok, Process.get_keys()}
    end
  end

  defmodule ParallelWorkflow do
    use Temporalex.Workflow

    def run(_) do
      results =
        API.parallel!([
          fn ->
            {:ok, :a1} = Activities.echo(:a1)
            {:ok, :a2} = Activities.echo(:a2)
            :a_done
          end,
          fn ->
            {:ok, :b1} = Activities.echo(:b1)
            {:ok, :b2} = Activities.echo(:b2)
            :b_done
          end
        ])

      {:ok, results}
    end
  end

  defmodule NestedParallelWorkflow do
    use Temporalex.Workflow

    def run(_) do
      result =
        API.parallel!([
          fn ->
            API.parallel!([
              fn -> Activities.echo(:a_nested) end,
              fn -> Activities.echo(:b_nested) end
            ])
          end
        ])

      {:ok, result}
    end
  end

  defmodule PhaseSignalWorkflow do
    use Temporalex.Workflow

    def run(_) do
      state =
        API.phase!(0,
          signal: %{
            "inc" => fn [amount], state -> {:noreply, state + amount} end,
            "done" => fn _args, state -> {:stop, state} end
          }
        )

      {:ok, state}
    end
  end

  defmodule WaitSignalWorkflow do
    use Temporalex.Workflow

    def run(_) do
      first = API.wait_for_signal!("go")
      second = API.wait_for_signal!("go")
      {:ok, [first, second]}
    end
  end

  defmodule CancelledSignalWaitWorkflow do
    use Temporalex.Workflow

    def run(_) do
      API.wait_for_signal!("go")
      {:ok, :not_cancelled}
    rescue
      error in CancelledError ->
        {:ok, %{cancelled?: API.cancelled?(), cancellation: API.cancellation(), error: error}}
    end
  end

  defmodule CancellableTimerWorkflow do
    use Temporalex.Workflow

    def run(_) do
      API.sleep!(60_000)
      {:ok, :slept}
    rescue
      error in CancelledError -> {:cancelled, error}
    end
  end

  defmodule PhaseAfterCancelWorkflow do
    use Temporalex.Workflow

    def run(_) do
      try do
        API.sleep!(60_000)
      rescue
        CancelledError ->
          API.non_cancellable(fn -> :ok end)
      end

      {:ok, {:second, API.phase(%{}, signal: %{"x" => fn _a, s -> {:noreply, s} end})}}
    end
  end

  defmodule ParallelAfterCancelWorkflow do
    use Temporalex.Workflow

    def run(_) do
      try do
        API.sleep!(60_000)
      rescue
        CancelledError -> :ok
      end

      {:ok, {:second, API.parallel([fn -> :a end])}}
    end
  end

  defmodule StopsOnSignalPhaseWorkflow do
    use Temporalex.Workflow

    def run(_) do
      {:ok,
       API.phase(%{},
         signal: %{
           "settled" => fn [id], acc ->
             acc = Map.put(acc, id, :captured)
             if map_size(acc) == 2, do: {:stop, acc}, else: {:noreply, acc}
           end
         },
         timeout: 60_000
       )}
    end
  end

  defmodule StopThenCancelWorkflow do
    use Temporalex.Workflow

    def run(_) do
      {:ok,
       {:phase_result,
        API.phase(%{},
          signal: %{"settled" => fn [id], acc -> {:stop, Map.put(acc, id, :captured)} end}
        )}}
    end
  end

  defmodule SlowHandlerPhaseWorkflow do
    use Temporalex.Workflow

    def run(_) do
      {:ok,
       API.phase(%{},
         signal: %{
           "settled" => fn [id], acc ->
             {:ok, _} = Activities.echo(id)
             {:noreply, Map.put(acc, id, :captured)}
           end
         }
       )}
    end
  end

  defmodule TwoPhaseTimeoutWorkflow do
    use Temporalex.Workflow

    def run(_) do
      first =
        API.phase(%{},
          signal: %{"settled" => fn [id], acc -> {:stop, Map.put(acc, id, :captured)} end},
          timeout: 60_000
        )

      second =
        API.phase(:second_initial,
          signal: %{"later" => fn _a, s -> {:stop, s} end},
          timeout: 60_000
        )

      {:ok, {first, second}}
    end
  end

  defmodule TimedOutPhaseWorkflow do
    use Temporalex.Workflow

    def run(_) do
      {:ok,
       API.phase(%{},
         signal: %{"settled" => fn [id], acc -> {:noreply, Map.put(acc, id, :captured)} end},
         timeout: 60_000
       )}
    end
  end

  defmodule CancelledPhaseWorkflow do
    use Temporalex.Workflow

    def run(_) do
      case API.phase(%{},
             signal: %{
               "settled" => fn [id], acc -> {:noreply, Map.put(acc, id, :captured)} end
             }
           ) do
        {:cancelled, _error, partial} -> {:ok, {:partial, partial}}
        other -> {:ok, {:unexpected, other}}
      end
    end
  end

  defmodule CancelledParallelWorkflow do
    use Temporalex.Workflow

    def run(_) do
      result =
        API.parallel([
          fn -> Activities.echo(:first) end,
          fn -> API.sleep!(60_000) end
        ])

      case result do
        {:cancelled, _error, partial} -> {:ok, {:partial, partial}}
        other -> {:ok, {:unexpected, other}}
      end
    end
  end

  defmodule NonBangCancellableTimerWorkflow do
    use Temporalex.Workflow

    def run(_) do
      case API.sleep(60_000) do
        :ok -> {:ok, :slept}
        {:cancelled, error} -> {:ok, {:cancelled, error.message}}
      end
    end
  end

  defmodule NonCancellableCleanupWorkflow do
    use Temporalex.Workflow

    def run(_) do
      state = %{reserved: true}

      try do
        API.sleep!(60_000)
        {:ok, :slept}
      rescue
        error in CancelledError ->
          API.non_cancellable(fn ->
            {:ok, _cleanup} = Activities.echo({:cleanup, state})
            :ok
          end)

          {:cancelled, error}
      end
    end
  end

  defmodule CancellableCleanupWorkflow do
    use Temporalex.Workflow

    def run(_) do
      try do
        API.sleep!(60_000)
        {:ok, :slept}
      rescue
        _error in CancelledError ->
          API.sleep!(1)
          {:ok, :cleanup_completed}
      end
    rescue
      error in CancelledError ->
        {:ok, {:cleanup_blocked, error.message}}
    end
  end

  defmodule ActivityWaitCancellationWorkflow do
    use Temporalex.Workflow

    def run(_) do
      {:ok, _result} =
        API.execute_activity!("#{inspect(Activities)}.echo", [:work],
          cancellation_type: :wait_cancellation_completed
        )

      {:ok, :activity_completed}
    rescue
      error in CancelledError -> {:cancelled, error}
    end
  end

  defmodule ActivityTryCancelWorkflow do
    use Temporalex.Workflow

    def run(_) do
      {:ok, _result} =
        API.execute_activity!("#{inspect(Activities)}.echo", [:work],
          cancellation_type: :try_cancel
        )

      {:ok, :activity_completed}
    rescue
      error in CancelledError -> {:cancelled, error}
    end
  end

  defmodule ActivityNonBangTryCancelWorkflow do
    use Temporalex.Workflow

    def run(_) do
      case API.execute_activity("#{inspect(Activities)}.echo", [:work],
             cancellation_type: :try_cancel
           ) do
        {:ok, _result} -> {:ok, :activity_completed}
        {:cancelled, error} -> {:ok, {:activity_cancelled, error.message}}
      end
    end
  end

  defmodule ParallelCancellationWorkflow do
    use Temporalex.Workflow

    def run(_) do
      API.parallel!([
        fn ->
          API.sleep!(10_000)
          :a
        end,
        fn ->
          API.sleep!(20_000)
          :b
        end
      ])

      {:ok, :parallel_completed}
    rescue
      error in CancelledError -> {:cancelled, error}
    end
  end

  defmodule TimeoutPhaseCancellationWorkflow do
    use Temporalex.Workflow

    def run(_) do
      API.phase!(:open,
        timeout: 60_000,
        signal: %{"done" => fn _args, state -> {:stop, state} end}
      )

      {:ok, :phase_completed}
    rescue
      error in CancelledError -> {:cancelled, error}
    end
  end

  defmodule BufferedSignalWorkflow do
    use Temporalex.Workflow

    def run(_) do
      {:ok, :gate} = Activities.echo(:gate)

      state =
        API.phase!(0,
          signal: %{
            "inc" => fn [amount], state -> {:noreply, state + amount} end,
            "done" => fn _args, state -> {:stop, state} end
          }
        )

      {:ok, state}
    end
  end

  defmodule SyncSignalWorkflow do
    use Temporalex.Workflow

    def run(_) do
      state =
        API.phase!([],
          signal: %{
            "work" => fn [name], state ->
              {:ok, result} = Activities.echo(name)
              {:noreply, state ++ [result]}
            end,
            "done" => fn _args, state -> {:stop, state} end
          }
        )

      {:ok, state}
    end
  end

  defmodule AsyncSignalWorkflow do
    use Temporalex.Workflow

    def run(_) do
      state =
        API.phase!(0,
          signal: %{
            "slow" => fn _args, state ->
              {:async,
               fn ->
                 :ok = API.sleep!(10)
                 API.update_state(fn current -> {:updated, current + 1} end)
                 :done
               end, state}
            end,
            "done" => fn _args, state -> {:stop, state} end
          }
        )

      {:ok, state}
    end
  end

  defmodule RaisingSignalWorkflow do
    use Temporalex.Workflow

    def run(_) do
      settled =
        API.phase!(%{},
          signal: %{
            "payment_settled" => fn [%{"payment_id" => id}], acc ->
              {:noreply, Map.put(acc, id, :settled)}
            end,
            "refund" => fn [id], acc -> {:async, fn -> raise "refund #{id} failed" end, acc} end,
            "void" => fn [id], _acc -> throw({:void, id}) end,
            "late" => fn [id], acc ->
              :ok = API.sleep!(10)
              {:noreply, Map.put(acc, id, :late)}
            end,
            "done" => fn _args, acc -> {:stop, acc} end
          }
        )

      {:ok, settled}
    end
  end

  defmodule UpdateWorkflow do
    use Temporalex.Workflow

    def run(_) do
      state =
        API.phase!(0,
          update: %{
            "add" =>
              {fn [amount], state ->
                 {:reply, state + amount, state + amount}
               end,
               validator: fn
                 [amount], _state when amount > 0 -> :ok
                 _args, _state -> {:error, :invalid_amount}
               end},
            "activity" => fn _args, state ->
              {:ok, :activity_done} = Activities.echo(:update_activity)
              {:reply, :activity_done, state}
            end,
            "skip_validator" =>
              {fn _args, state -> {:reply, :validator_skipped, state} end,
               validator: fn _args, _state -> raise("validator should be skipped") end},
            "stop" => fn _args, state -> {:stop, :stopped, state} end
          },
          signal: %{"done" => fn _args, state -> {:stop, state} end}
        )

      {:ok, state}
    end
  end

  defmodule AsyncUpdateWorkflow do
    use Temporalex.Workflow

    def run(_) do
      state =
        API.phase!(0,
          update: %{
            "slow" => fn [amount], state ->
              {:async,
               fn ->
                 :ok = API.sleep!(10)
                 API.update_state(fn current -> {current + amount, current + amount} end)
               end, state}
            end,
            "bad_state" => fn _args, state ->
              {:async,
               fn ->
                 API.update_state(fn current ->
                   API.sleep(1)
                   {:ok, current}
                 end)
               end, state}
            end,
            "stop" => fn _args, state -> {:stop, :stopped, state} end
          }
        )

      {:ok, state}
    end
  end

  defmodule TimeoutPhaseWorkflow do
    use Temporalex.Workflow

    def run(_) do
      result =
        API.phase!(:open,
          timeout: 50,
          signal: %{"done" => fn _args, state -> {:stop, state} end}
        )

      {:ok, result}
    end
  end

  defmodule QueryWorkflow do
    use Temporalex.Workflow

    def handle_query("state", _args, state), do: {:reply, state}

    def run(_) do
      API.publish_state(%{step: :before_activity})
      {:ok, :activity} = Activities.echo(:activity)
      API.publish_state(%{step: :after_activity})
      {:ok, :done}
    end
  end

  defmodule BadQueryWorkflow do
    use Temporalex.Workflow

    def handle_query("bad", _args, _state) do
      API.sleep(1)
      {:reply, :impossible}
    end

    def run(_) do
      API.publish_state(:ready)
      {:ok, :done}
    end
  end

  defmodule UnsafeTimeWorkflow do
    use Temporalex.Workflow

    def run(_) do
      {:ok, DateTime.utc_now()}
    end
  end

  defmodule UnsafeSendWorkflow do
    use Temporalex.Workflow

    def run(parent) do
      send(parent, {:unsafe_workflow_message, self()})
      {:ok, :sent}
    end
  end

  defp monitor_thread(exec, thread_id \\ []) do
    thread = Temporalex.Core.Executor.inspect_state(exec.pid).threads[thread_id]

    assert thread != nil
    {thread.pid, Process.monitor(thread.pid)}
  end

  defp assert_runtime_teardown(exec, runner_pid, runner_ref) do
    assert_receive {:DOWN, ^runner_ref, :process, ^runner_pid, :killed}, 1_000

    state = Temporalex.Core.Executor.inspect_state(exec.pid)
    assert state.threads == %{}
    assert state.pending == %{}
    assert state.signal_waiters == %{}
    assert state.phase == nil
    assert state.parallel_scopes == %{}
  end

  defp wait_until(fun, timeout_ms \\ 1_000) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    do_wait_until(fun, deadline)
  end

  defp do_wait_until(fun, deadline) do
    if fun.() do
      :ok
    else
      if System.monotonic_time(:millisecond) >= deadline do
        flunk("condition did not become true before timeout")
      else
        Process.sleep(10)
        do_wait_until(fun, deadline)
      end
    end
  end

  describe "Slice 1 sequential core" do
    test "terminal workflow return shapes become terminal commands" do
      assert {:ok, exec} = TestHarness.start_workflow(CompleteWorkflow, :input)
      assert {:complete, {:ok, {:done, :input}}} = TestHarness.next(exec)

      assert {:ok, exec} = TestHarness.start_workflow(ErrorWorkflow, :bad)
      assert {:complete, {:error, :bad}} = TestHarness.next(exec)

      assert {:ok, exec} = TestHarness.start_workflow(StructuredErrorWorkflow, nil)

      assert {:complete, {:error, %ApplicationError{} = error}} = TestHarness.next(exec)

      assert error.message == "planned"
      assert error.type == "PlannedFailure"
      assert error.retryable? == false

      assert {:ok, exec} = TestHarness.start_workflow(RaisedStructuredErrorWorkflow, nil)

      assert {:complete, {:error, %ApplicationError{} = error}} = TestHarness.next(exec)

      assert error.message == "raised"
      assert error.type == "RaisedFailure"
      assert error.retryable? == false

      assert {:ok, exec} = TestHarness.start_workflow(ContinueWorkflow, [:next])
      assert {:continue_as_new, [:next]} = TestHarness.next(exec)
      assert TestHarness.thread_states(exec) == %{}

      assert {:ok, exec} = TestHarness.start_workflow(CancelledWorkflow, nil)
      assert {:yield, [%Command.CancelWorkflow{}]} = TestHarness.next(exec)

      assert {:ok, exec} = TestHarness.start_workflow(UnsupportedReturnWorkflow, :ignored)

      assert {:complete, {:error, {:unsupported_workflow_return, :bad_return}}} =
               TestHarness.next(exec)

      assert {:ok, exec} = TestHarness.start_workflow(RaisingWorkflow, :ignored)

      # Raised exceptions surface as the underlying struct (not wrapped) so
      # the Rust encoder can map them to the right Temporal Failure variant.
      assert {:complete, {:error, %RuntimeError{message: "boom"}}} =
               TestHarness.next(exec)
    end

    test "continue_as_new! emits a terminal command with explicit options" do
      assert {:ok, exec} = TestHarness.start_workflow(ContinueWithOptionsWorkflow, 1)

      completion =
        TestHarness.activate_raw(exec, [
          %Job.InitializeWorkflow{
            workflow_type: inspect(ContinueWithOptionsWorkflow),
            workflow_id: "wf-continue-options",
            arguments: [1],
            workflow_info: %{},
            randomness_seed: 0
          }
        ])

      assert {:ok, [%Command.ContinueAsNew{} = command]} = completion.status
      assert command.input == %{next: 1}
      assert command.workflow_type == CompleteWorkflow.__workflow_type__()
      assert command.task_queue == "next-task-queue"

      assert command.memo == %{"generation" => 1}
      assert command.headers == %{"trace" => "continue"}

      assert command.search_attributes == %{
               "CustomKeywordField" => SearchAttribute.keyword("continued"),
               "CustomIntField" => SearchAttribute.int(9)
             }

      assert command.retry_policy == %Command.RetryPolicy{
               initial_interval_ms: 10,
               maximum_attempts: 3
             }

      assert command.versioning_intent == :compatible
      assert command.initial_versioning_behavior == :auto_upgrade
      assert TestHarness.thread_states(exec) == %{}
    end

    test "continue_as_new! replay identity includes options" do
      expected = %Command.ContinueAsNew{
        input: %{next: 1},
        workflow_type: CompleteWorkflow.__workflow_type__(),
        task_queue: "next-task-queue",
        workflow_run_timeout_ms: 20_001,
        workflow_task_timeout_ms: 3_000,
        memo: %{"generation" => 1},
        headers: %{"trace" => "continue"},
        search_attributes: %{
          "CustomKeywordField" => SearchAttribute.keyword("continued"),
          "CustomIntField" => SearchAttribute.int(9)
        },
        retry_policy: %Command.RetryPolicy{initial_interval_ms: 10, maximum_attempts: 3},
        versioning_intent: :compatible,
        initial_versioning_behavior: :auto_upgrade
      }

      assert {:ok, exec} = TestHarness.start_workflow(ContinueWithOptionsWorkflow, 1)

      assert {:failed, %Nondeterminism{}} =
               TestHarness.next(exec, replay: true, expected_commands: [expected])
    end

    test "continue_as_new! is rejected outside the root workflow thread" do
      assert {:ok, exec} = TestHarness.start_workflow(ContinueFromParallelWorkflow, :next)

      assert {:complete, {:error, results}} = TestHarness.next(exec)
      assert [{:error, {:exception, %RuntimeError{} = error, _stack}}] = results
      assert error.message =~ "may only be called from the root workflow thread"
    end

    test "continue_as_new! options are validated before command emission" do
      assert {:ok, exec} = TestHarness.start_workflow(InvalidContinueOptionsWorkflow, :next)

      assert {:complete, {:error, %ArgumentError{} = error}} = TestHarness.next(exec)

      assert error.message == "continue_as_new! workflow_run_timeout must be non-negative"
    end

    test "activity commands block and resume by sequence number" do
      assert {:ok, exec} = TestHarness.start_workflow(ActivityWorkflow, :value)

      assert {:yield, [%Command.ScheduleActivity{} = command]} = TestHarness.next(exec)
      assert command.seq == 0
      assert command.thread_id == []
      assert command.activity_id == "activity-0"
      assert command.type == "#{inspect(Activities)}.echo"
      assert command.input == [:value]

      assert {:complete, {:ok, :result}} =
               TestHarness.resolve(exec, %Job.ActivityResolved{
                 seq: command.seq,
                 result: {:ok, :result}
               })
    end

    test "activity options are validated before command emission" do
      assert {:ok, exec} = TestHarness.start_workflow(InvalidActivityOptionsWorkflow, :value)

      assert {:complete, {:error, %ArgumentError{} = error}} = TestHarness.next(exec)

      assert error.message == "retry_policy.backoff_coefficient must be 1.0 or larger"
    end

    test "activity bang dispatch unwraps successful results" do
      assert {:ok, exec} = TestHarness.start_workflow(ActivityBangWorkflow, :value)
      assert {:yield, [%Command.ScheduleActivity{} = command]} = TestHarness.next(exec)

      assert {:complete, {:ok, :result}} =
               TestHarness.resolve(exec, %Job.ActivityResolved{
                 seq: command.seq,
                 result: {:ok, :result}
               })
    end

    test "blocked runner remains alive while waiting for activity resolution" do
      assert {:ok, exec} = TestHarness.start_workflow(ActivityWorkflow, :value)
      assert {:yield, [%Command.ScheduleActivity{}]} = TestHarness.next(exec)

      state = Temporalex.Core.Executor.inspect_state(exec.pid)
      runner = state.threads[[]]

      assert runner.status == :blocked
      assert Process.alive?(runner.pid)
    end

    test "runtime abort tears down blocked runner on unknown command resolution" do
      assert {:ok, exec} = TestHarness.start_workflow(ActivityWorkflow, :value)
      assert {:yield, [%Command.ScheduleActivity{}]} = TestHarness.next(exec)

      {runner_pid, runner_ref} = monitor_thread(exec)

      assert {:failed, %Nondeterminism{}} =
               TestHarness.resolve(exec, %Job.ActivityResolved{
                 seq: 999,
                 result: {:ok, :late}
               })

      assert_runtime_teardown(exec, runner_pid, runner_ref)
    end

    test "runtime abort tears down blocked runner on replay mismatch" do
      assert {:ok, exec} = TestHarness.start_workflow(ActivityThenTimerWorkflow, :value)
      assert {:yield, [%Command.ScheduleActivity{seq: activity_seq}]} = TestHarness.next(exec)

      {runner_pid, runner_ref} = monitor_thread(exec)

      assert {:failed, %Nondeterminism{}} =
               TestHarness.resolve(
                 exec,
                 %Job.ActivityResolved{seq: activity_seq, result: {:ok, :value}},
                 replay: true,
                 expected_commands: [%Command.StartTimer{seq: 99, thread_id: [], duration_ms: 10}]
               )

      assert_runtime_teardown(exec, runner_pid, runner_ref)
    end

    test "unexpected runner exit is reported as next activation failure" do
      assert {:ok, exec} = TestHarness.start_workflow(ActivityWorkflow, :value)
      assert {:yield, [%Command.ScheduleActivity{}]} = TestHarness.next(exec)

      {runner_pid, runner_ref} = monitor_thread(exec)
      Process.exit(runner_pid, :kill)
      assert_receive {:DOWN, ^runner_ref, :process, ^runner_pid, :killed}, 1_000

      wait_until(fn ->
        state = Temporalex.Core.Executor.inspect_state(exec.pid)
        state.threads == %{} and match?(%RuntimeError{}, state.activation_failed)
      end)

      assert {:failed, %RuntimeError{message: message}} = TestHarness.resolve(exec, [])
      assert message =~ "workflow thread [] exited unexpectedly: :killed"
    end

    test "a thread that does not yield within five seconds fails the activation with the watchdog's reason" do
      assert {:ok, exec} =
               TestHarness.start_workflow(NonYieldingWorkflow, self(), safe_mode: :off)

      activation = Task.async(fn -> TestHarness.next(exec) end)
      assert_receive {:non_yielding_thread, runner_pid}, 1_000
      runner_ref = Process.monitor(runner_pid)

      assert {:failed, %RuntimeError{message: "workflow thread [] did not yield"}} =
               Task.await(activation, 10_000)

      assert_runtime_teardown(exec, runner_pid, runner_ref)
    end

    test "runtime abort tears down signal waiters on missing replay command" do
      assert {:ok, exec} = TestHarness.start_workflow(WaitSignalWorkflow, nil)

      assert {:failed, %Nondeterminism{}} =
               TestHarness.next(exec,
                 replay: true,
                 expected_commands: [%Command.StartTimer{seq: 0, thread_id: [], duration_ms: 10}]
               )

      state = Temporalex.Core.Executor.inspect_state(exec.pid)
      assert state.threads == %{}
      assert state.signal_waiters == %{}
    end

    test "safe mode catches common unsafe time calls by default" do
      assert {:ok, exec} = TestHarness.start_workflow(UnsafeTimeWorkflow, nil)

      assert {:failed,
              %TraceViolation{
                kind: :unsafe_call,
                thread_id: [],
                detail: {DateTime, :utc_now, 0}
              }} = TestHarness.next(exec)
    end

    test "safe mode catches unexpected sends from workflow runners" do
      parent = self()
      assert {:ok, exec} = TestHarness.start_workflow(UnsafeSendWorkflow, parent)

      assert {:failed,
              %TraceViolation{
                kind: :unexpected_send,
                thread_id: [],
                detail: %{destination: ^parent}
              }} = TestHarness.next(exec)

      assert_receive {:unsafe_workflow_message, _pid}, 1_000
    end

    test "safe mode can be disabled explicitly" do
      assert {:ok, exec} =
               TestHarness.start_workflow(UnsafeTimeWorkflow, nil, safe_mode: :off)

      assert {:complete, {:ok, %DateTime{}}} = TestHarness.next(exec)
    end

    test "executor shutdown tears down linked blocked runner" do
      previous_flag = Process.flag(:trap_exit, true)

      try do
        assert {:ok, exec} = TestHarness.start_workflow(ActivityWorkflow, :value)
        assert {:yield, [%Command.ScheduleActivity{}]} = TestHarness.next(exec)

        runner_pid = Temporalex.Core.Executor.inspect_state(exec.pid).threads[[]].pid
        assert Process.alive?(runner_pid)

        Process.exit(exec.pid, :shutdown)
        assert_receive {:EXIT, pid, :shutdown} when pid == exec.pid

        refute Process.alive?(runner_pid)
      after
        Process.flag(:trap_exit, previous_flag)
      end
    end

    test "activity failures are workflow-visible values" do
      assert {:ok, exec} = TestHarness.start_workflow(ActivityWorkflow, :value)
      assert {:yield, [%Command.ScheduleActivity{} = command]} = TestHarness.next(exec)

      assert {:complete, {:ok, {:error, :activity_failed}}} =
               TestHarness.resolve(exec, %Job.ActivityResolved{
                 seq: command.seq,
                 result: {:error, :activity_failed}
               })
    end

    test "timer commands block and resume by sequence number" do
      assert {:ok, exec} = TestHarness.start_workflow(SleepWorkflow, 25)

      assert {:yield, [%Command.StartTimer{} = command]} = TestHarness.next(exec)
      assert command.seq == 0
      assert command.thread_id == []
      assert command.duration_ms == 25

      assert {:complete, {:ok, :slept}} =
               TestHarness.resolve(exec, %Job.TimerFired{seq: command.seq})
    end

    test "search attribute upsert is a non-pausing workflow command" do
      assert {:ok, exec} = TestHarness.start_workflow(SearchAttributesWorkflow, nil)

      completion =
        TestHarness.activate_raw(exec, [
          %Job.InitializeWorkflow{
            workflow_type: inspect(SearchAttributesWorkflow),
            workflow_id: "wf-search-attrs",
            arguments: [nil],
            workflow_info: %{},
            randomness_seed: 0
          }
        ])

      assert {:ok,
              [
                %Command.UpsertSearchAttributes{
                  attrs: %{
                    "CustomKeywordField" => %SearchAttribute{type: :keyword, value: "alpha"},
                    "CustomIntField" => 7
                  }
                },
                %Command.CompleteWorkflow{result: :done}
              ]} = completion.status
    end

    test "activity followed by timer keeps monotonic command sequence" do
      assert {:ok, exec} = TestHarness.start_workflow(ActivityThenTimerWorkflow, :value)
      assert {:yield, [%Command.ScheduleActivity{seq: 0} = activity]} = TestHarness.next(exec)

      assert {:yield, [%Command.StartTimer{seq: 1} = timer]} =
               TestHarness.resolve(exec, %Job.ActivityResolved{
                 seq: activity.seq,
                 result: {:ok, :value}
               })

      assert {:complete, {:ok, :done}} =
               TestHarness.resolve(exec, %Job.TimerFired{seq: timer.seq})
    end

    test "workflow info, cancellation, and activation time are executor-owned" do
      assert {:ok, exec} =
               TestHarness.start_workflow(InfoWorkflow, nil, timestamp: ~U[2026-05-07 12:00:00Z])

      assert {:complete, {:ok, result}} =
               TestHarness.activate(
                 exec,
                 [
                   %Job.InitializeWorkflow{
                     workflow_type: inspect(InfoWorkflow),
                     workflow_id: "wf-info",
                     arguments: [nil],
                     workflow_info: %{task_queue: "test"},
                     randomness_seed: 0
                   },
                   %Job.CancelWorkflow{reason: :requested}
                 ],
                 history_length: 42,
                 history_size_bytes: 4_200,
                 continue_as_new_suggested: true
               )

      assert result.cancelled? == true
      assert result.now == ~U[2026-05-07 12:00:00Z]
      assert result.info.workflow_id == "wf-info"
      assert result.info.task_queue == "test"
      assert result.info.history_length == 42
      assert result.info.history_size_bytes == 4_200
      assert result.info.continue_as_new_suggested == true
      assert result.info.timestamp == ~U[2026-05-07 12:00:00Z]
    end

    test "deterministic random and UUID derive from replayed seed" do
      assert {:ok, first} = TestHarness.start_workflow(RandomWorkflow, nil)
      assert {:ok, second} = TestHarness.start_workflow(RandomWorkflow, nil)

      assert {:complete, {:ok, first_result}} =
               TestHarness.next(first, randomness_seed: 123_456_789)

      assert {:complete, {:ok, second_result}} =
               TestHarness.next(second, randomness_seed: 123_456_789)

      assert first_result == second_result
      assert [a, b] = first_result.random
      assert is_float(a)
      assert is_float(b)
      assert a >= 0.0 and a < 1.0
      assert b >= 0.0 and b < 1.0

      assert first_result.uuid =~
               ~r/^[0-9a-f]{8}-[0-9a-f]{4}-4[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$/
    end

    test "patch APIs emit markers on new executions and respect replay notifications" do
      assert {:ok, exec} = TestHarness.start_workflow(PatchWorkflow, nil)

      assert {:ok,
              [
                %Command.SetPatchMarker{id: "new-path", deprecated: false},
                %Command.SetPatchMarker{id: "old-path", deprecated: true},
                %Command.CompleteWorkflow{result: true}
              ]} =
               TestHarness.activate_raw(exec, [
                 %Job.InitializeWorkflow{
                   workflow_type: inspect(PatchWorkflow),
                   workflow_id: "wf-patch",
                   arguments: [nil],
                   workflow_info: %{},
                   randomness_seed: 0
                 }
               ]).status

      assert {:ok, exec} = TestHarness.start_workflow(PatchWorkflow, nil)

      assert {:ok,
              [
                %Command.SetPatchMarker{id: "new-path", deprecated: false},
                %Command.CompleteWorkflow{result: true}
              ]} =
               TestHarness.activate_raw(
                 exec,
                 [
                   %Job.NotifyPatch{id: "new-path"},
                   %Job.InitializeWorkflow{
                     workflow_type: inspect(PatchWorkflow),
                     workflow_id: "wf-patch-replay",
                     arguments: [nil],
                     workflow_info: %{},
                     randomness_seed: 0
                   }
                 ],
                 replay: true
               ).status

      assert {:ok, exec} = TestHarness.start_workflow(PatchWorkflow, nil)

      assert {:ok, [%Command.CompleteWorkflow{result: false}]} =
               TestHarness.activate_raw(
                 exec,
                 [
                   %Job.InitializeWorkflow{
                     workflow_type: inspect(PatchWorkflow),
                     workflow_id: "wf-patch-old-replay",
                     arguments: [nil],
                     workflow_info: %{},
                     randomness_seed: 0
                   }
                 ],
                 replay: true
               ).status
    end

    test "workflow processes carry only the Temporalex context key" do
      assert {:ok, exec} = TestHarness.start_workflow(ContextKeysWorkflow, nil)
      assert {:complete, {:ok, keys}} = TestHarness.next(exec)
      assert keys == [:__temporal_context__]
    end

    test "eviction activations run no workflow code" do
      assert {:ok, exec} = TestHarness.start_workflow(RaisingWorkflow, nil)

      assert {:yield, []} =
               TestHarness.resolve(exec, %Job.RemoveFromCache{reason: :evict, message: "test"})
    end

    test "replay accepts matching command decisions and fails mismatches" do
      expected = [
        %Command.ScheduleActivity{
          seq: 0,
          thread_id: [],
          activity_id: "activity-0",
          type: "#{inspect(Activities)}.echo",
          input: [:value],
          schedule_to_close_timeout_ms: nil,
          start_to_close_timeout_ms: 1_000
        }
      ]

      assert {:ok, exec} = TestHarness.start_workflow(ActivityWorkflow, :value)

      assert {:yield, expected} ==
               TestHarness.next(exec, replay: true, expected_commands: expected)

      wrong = [%Command.StartTimer{seq: 0, thread_id: [], duration_ms: 10}]
      assert {:ok, exec} = TestHarness.start_workflow(ActivityWorkflow, :value)

      assert {:failed, %Nondeterminism{}} =
               TestHarness.next(exec, replay: true, expected_commands: wrong)

      assert {:ok, exec} = TestHarness.start_workflow(ActivityWorkflow, :value)

      assert {:failed, %Nondeterminism{}} =
               TestHarness.next(exec, replay: true, expected_commands: [])

      assert {:ok, exec} = TestHarness.start_workflow(ActivityWorkflow, :value)

      assert {:failed, %Nondeterminism{}} =
               TestHarness.next(exec,
                 replay: true,
                 expected_commands:
                   expected ++ [%Command.StartTimer{seq: 1, thread_id: [], duration_ms: 1}]
               )
    end

    test "test harness can record and replay a command transcript" do
      assert {:ok, transcript, :done} =
               TestHarness.record(ActivityThenTimerWorkflow, :value, fn
                 %Command.ScheduleActivity{} -> {:ok, :value}
               end)

      assert {:ok, {:ok, :done}} =
               TestHarness.replay(ActivityThenTimerWorkflow, :value, transcript)
    end
  end

  describe "workflow cancellation semantics" do
    test "signal waits are interrupted with structured cancellation" do
      assert {:ok, exec} = TestHarness.start_workflow(CancelledSignalWaitWorkflow, nil)
      assert {:yield, []} = TestHarness.next(exec)

      assert {:complete, {:ok, result}} =
               TestHarness.resolve(exec, %Job.CancelWorkflow{reason: "requested"})

      assert result.cancelled? == true
      assert %CancelledError{message: "requested"} = result.cancellation
      assert %CancelledError{message: "requested"} = result.error
    end

    test "timer cancellation emits CancelTimer and terminal CancelWorkflow" do
      assert {:ok, exec} = TestHarness.start_workflow(CancellableTimerWorkflow, nil)
      assert {:yield, [%Command.StartTimer{seq: timer_seq}]} = TestHarness.next(exec)

      assert {:yield,
              [
                %Command.CancelTimer{seq: ^timer_seq},
                %Command.CancelWorkflow{reason: %CancelledError{message: "requested"}}
              ]} = TestHarness.resolve(exec, %Job.CancelWorkflow{reason: "requested"})

      state = Temporalex.Core.Executor.inspect_state(exec.pid)
      assert state.pending == %{}

      assert {:yield, []} = TestHarness.resolve(exec, %Job.TimerFired{seq: timer_seq})
    end

    test "a phase started after cancellation returns the same shape as one cancelled mid-flight" do
      assert {:ok, exec} = TestHarness.start_workflow(PhaseAfterCancelWorkflow, nil)
      assert {:yield, [%Command.StartTimer{seq: seq}]} = TestHarness.next(exec)

      completion = TestHarness.activate_raw(exec, [%Job.CancelWorkflow{reason: "requested"}])

      assert {:ok, [_cancel_timer, %Command.CompleteWorkflow{result: {:second, result}}]} =
               completion.status

      assert {:cancelled, _error, %{}} = result
      _ = seq
    end

    test "a parallel started after cancellation returns the same shape" do
      assert {:ok, exec} = TestHarness.start_workflow(ParallelAfterCancelWorkflow, nil)
      assert {:yield, [%Command.StartTimer{}]} = TestHarness.next(exec)

      completion = TestHarness.activate_raw(exec, [%Job.CancelWorkflow{reason: "requested"}])

      assert {:ok, [_cancel_timer, %Command.CompleteWorkflow{result: {:second, result}}]} =
               completion.status

      assert {:cancelled, _error, [{:error, %CancelledError{}}]} = result
    end

    test "a handler that stops the phase wins over a timeout in the same activation" do
      assert {:ok, exec} = TestHarness.start_workflow(StopsOnSignalPhaseWorkflow, nil)
      assert {:yield, [%Command.StartTimer{seq: seq}]} = TestHarness.next(exec)

      completion =
        TestHarness.activate_raw(exec, [
          %Job.SignalReceived{name: "settled", args: ["pay-1"]},
          %Job.SignalReceived{name: "settled", args: ["pay-2"]},
          %Job.TimerFired{seq: seq}
        ])

      assert {:ok, [%Command.CompleteWorkflow{result: settled}]} = completion.status
      assert settled == %{"pay-1" => :captured, "pay-2" => :captured}
    end

    test "a cancel with no phase open is still visible to the workflow body" do
      assert {:ok, exec} = TestHarness.start_workflow(InfoWorkflow, nil)

      assert {:complete, {:ok, result}} =
               TestHarness.activate(exec, [
                 %Job.InitializeWorkflow{
                   workflow_type: inspect(InfoWorkflow),
                   workflow_id: "wf-defer",
                   arguments: [nil],
                   workflow_info: %{task_queue: "test"},
                   randomness_seed: 0
                 },
                 %Job.CancelWorkflow{reason: :requested}
               ])

      assert result.cancelled? == true
    end

    test "a signal arriving before the phase opens is buffered, then consumed" do
      assert {:ok, exec} = TestHarness.start_workflow(CancelledPhaseWorkflow, nil)

      assert {:yield, []} =
               TestHarness.resolve(exec, %Job.SignalReceived{name: "settled", args: ["early"]})

      assert {:waiting, _} = TestHarness.next(exec)

      completion = TestHarness.activate_raw(exec, [%Job.CancelWorkflow{reason: "requested"}])

      assert {:ok, [%Command.CompleteWorkflow{result: {:partial, partial}}]} = completion.status
      assert partial == %{"early" => :captured}
    end

    # The signal is ordered ahead of the cancel, so the handler's {:stop, _}
    # completes the phase on its own terms and the cancel finds nothing to
    # stop. The workflow stays cancelled — state.cancelled? is set, so the next
    # cancellable operation refuses — but the phase reports its own result
    # rather than a cancellation.
    test "a handler that stops the phase beats a cancel in the same activation" do
      assert {:ok, exec} = TestHarness.start_workflow(StopThenCancelWorkflow, nil)
      assert {:waiting, _} = TestHarness.next(exec)

      completion =
        TestHarness.activate_raw(exec, [
          %Job.SignalReceived{name: "settled", args: ["pay-1"]},
          %Job.CancelWorkflow{reason: "requested"}
        ])

      assert {:ok, [%Command.CompleteWorkflow{result: {:phase_result, settled}}]} =
               completion.status

      assert settled == %{"pay-1" => :captured}
    end

    test "a signal queued behind an in-flight handler is warned about, not dropped silently" do
      assert {:ok, exec} = TestHarness.start_workflow(SlowHandlerPhaseWorkflow, nil)
      assert {:waiting, _} = TestHarness.next(exec)

      assert {:yield, [%Command.ScheduleActivity{}]} =
               TestHarness.resolve(exec, %Job.SignalReceived{name: "settled", args: ["pay-1"]})

      log =
        capture_log(fn ->
          TestHarness.activate_raw(exec, [
            %Job.SignalReceived{name: "settled", args: ["pay-2"]},
            %Job.CancelWorkflow{reason: "requested"}
          ])
        end)

      assert log =~ "abandoned 1 undispatched signal(s)"
      assert log =~ "settled"
    end

    test "a deferred timeout does not stop the phase that opens after it" do
      assert {:ok, exec} = TestHarness.start_workflow(TwoPhaseTimeoutWorkflow, nil)
      assert {:yield, [%Command.StartTimer{seq: seq}]} = TestHarness.next(exec)

      assert {:yield, [%Command.StartTimer{}]} =
               TestHarness.resolve(exec, [
                 %Job.SignalReceived{name: "settled", args: ["pay-1"]},
                 %Job.TimerFired{seq: seq}
               ])
    end

    test "a cancel outranks a timeout arriving in the same activation" do
      assert {:ok, exec} = TestHarness.start_workflow(TimedOutPhaseWorkflow, nil)
      assert {:yield, [%Command.StartTimer{seq: seq}]} = TestHarness.next(exec)

      completion =
        TestHarness.activate_raw(exec, [
          %Job.SignalReceived{name: "settled", args: ["pay-1"]},
          %Job.TimerFired{seq: seq},
          %Job.CancelWorkflow{reason: "requested"}
        ])

      assert {:ok, [%Command.CompleteWorkflow{result: {:cancelled, _error, partial}}]} =
               completion.status

      assert partial == %{"pay-1" => :captured}
    end

    test "signals in the same activation as a cancel still reach the handler" do
      assert {:ok, exec} = TestHarness.start_workflow(CancelledPhaseWorkflow, nil)
      assert {:waiting, _} = TestHarness.next(exec)

      completion =
        TestHarness.activate_raw(exec, [
          %Job.SignalReceived{name: "settled", args: ["pay-1"]},
          %Job.SignalReceived{name: "settled", args: ["pay-2"]},
          %Job.CancelWorkflow{reason: "requested"}
        ])

      assert {:ok, [%Command.CompleteWorkflow{result: {:partial, partial}}]} = completion.status
      assert partial == %{"pay-1" => :captured, "pay-2" => :captured}
    end

    test "signals in the same activation as the phase timeout still reach the handler" do
      assert {:ok, exec} = TestHarness.start_workflow(TimedOutPhaseWorkflow, nil)
      assert {:yield, [%Command.StartTimer{seq: seq}]} = TestHarness.next(exec)

      completion =
        TestHarness.activate_raw(exec, [
          %Job.SignalReceived{name: "settled", args: ["pay-1"]},
          %Job.SignalReceived{name: "settled", args: ["pay-2"]},
          %Job.TimerFired{seq: seq}
        ])

      assert {:ok, [%Command.CompleteWorkflow{result: {:timeout, settled}}]} = completion.status
      assert settled == %{"pay-1" => :captured, "pay-2" => :captured}
    end

    test "a cancelled phase hands back what it accumulated" do
      assert {:ok, exec} = TestHarness.start_workflow(CancelledPhaseWorkflow, nil)
      assert {:waiting, _} = TestHarness.next(exec)

      assert {:waiting, _} =
               TestHarness.resolve(exec, %Job.SignalReceived{name: "settled", args: ["pay-1"]})

      assert {:waiting, _} =
               TestHarness.resolve(exec, %Job.SignalReceived{name: "settled", args: ["pay-2"]})

      completion = TestHarness.activate_raw(exec, [%Job.CancelWorkflow{reason: "requested"}])

      assert {:ok, [%Command.CompleteWorkflow{result: {:partial, partial}}]} =
               completion.status

      assert partial == %{"pay-1" => :captured, "pay-2" => :captured}
    end

    test "a phase cancelled before any signal hands back its initial state" do
      assert {:ok, exec} = TestHarness.start_workflow(CancelledPhaseWorkflow, nil)
      assert {:waiting, _} = TestHarness.next(exec)

      completion = TestHarness.activate_raw(exec, [%Job.CancelWorkflow{reason: "requested"}])

      assert {:ok, [%Command.CompleteWorkflow{result: {:partial, %{}}}]} =
               completion.status
    end

    test "a cancelled parallel hands back the branches that finished" do
      assert {:ok, exec} = TestHarness.start_workflow(CancelledParallelWorkflow, nil)

      assert {:yield, [%Command.ScheduleActivity{seq: activity_seq}, %Command.StartTimer{}]} =
               TestHarness.next(exec)

      assert {:yield, []} =
               TestHarness.resolve(exec, %Job.ActivityResolved{
                 seq: activity_seq,
                 result: {:ok, :first}
               })

      completion = TestHarness.activate_raw(exec, [%Job.CancelWorkflow{reason: "requested"}])

      assert {:ok, [_cancel_timer, %Command.CompleteWorkflow{result: {:partial, partial}}]} =
               completion.status

      assert [{:ok, :first}, {:error, %CancelledError{message: "requested"}}] = partial
    end

    test "non-bang timer cancellation returns cancellation as a value" do
      assert {:ok, exec} = TestHarness.start_workflow(NonBangCancellableTimerWorkflow, nil)
      assert {:yield, [%Command.StartTimer{seq: timer_seq}]} = TestHarness.next(exec)

      completion = TestHarness.activate_raw(exec, [%Job.CancelWorkflow{reason: "requested"}])

      assert {:ok,
              [
                %Command.CancelTimer{seq: ^timer_seq},
                %Command.CompleteWorkflow{result: {:cancelled, "requested"}}
              ]} = completion.status
    end

    test "non_cancellable cleanup can schedule durable work after cancellation" do
      assert {:ok, exec} = TestHarness.start_workflow(NonCancellableCleanupWorkflow, nil)
      assert {:yield, [%Command.StartTimer{seq: timer_seq}]} = TestHarness.next(exec)

      assert {:yield,
              [
                %Command.CancelTimer{seq: ^timer_seq},
                %Command.ScheduleActivity{seq: activity_seq, input: [cleanup: %{reserved: true}]}
              ]} = TestHarness.resolve(exec, %Job.CancelWorkflow{reason: "cleanup requested"})

      assert {:yield,
              [
                %Command.CancelWorkflow{
                  reason: %CancelledError{message: "cleanup requested"}
                }
              ]} =
               TestHarness.resolve(exec, %Job.ActivityResolved{
                 seq: activity_seq,
                 result: {:ok, {:cleanup, %{reserved: true}}}
               })
    end

    test "new cancellable blocking work raises immediately after cancellation" do
      assert {:ok, exec} = TestHarness.start_workflow(CancellableCleanupWorkflow, nil)
      assert {:yield, [%Command.StartTimer{seq: timer_seq}]} = TestHarness.next(exec)

      completion =
        TestHarness.activate_raw(exec, [%Job.CancelWorkflow{reason: "requested"}])

      assert {:ok,
              [
                %Command.CancelTimer{seq: ^timer_seq},
                %Command.CompleteWorkflow{result: {:cleanup_blocked, "requested"}}
              ]} = completion.status
    end

    test "activity cancellation waits by default until activity resolves cancelled" do
      assert {:ok, exec} = TestHarness.start_workflow(ActivityWaitCancellationWorkflow, nil)
      assert {:yield, [%Command.ScheduleActivity{seq: activity_seq}]} = TestHarness.next(exec)

      assert {:yield, [%Command.RequestCancelActivity{seq: ^activity_seq}]} =
               TestHarness.resolve(exec, %Job.CancelWorkflow{reason: "requested"})

      assert %{^activity_seq => %{cancel_requested?: true}} = TestHarness.pending_calls(exec)

      assert {:yield,
              [
                %Command.CancelWorkflow{
                  reason: %CancelledError{message: "activity cancelled"}
                }
              ]} =
               TestHarness.resolve(exec, %Job.ActivityResolved{
                 seq: activity_seq,
                 result: {:cancelled, Temporalex.Failure.cancelled("activity cancelled")}
               })
    end

    test "try_cancel activity cancellation raises immediately and ignores late resolution" do
      assert {:ok, exec} = TestHarness.start_workflow(ActivityTryCancelWorkflow, nil)
      assert {:yield, [%Command.ScheduleActivity{seq: activity_seq}]} = TestHarness.next(exec)

      assert {:yield,
              [
                %Command.RequestCancelActivity{seq: ^activity_seq},
                %Command.CancelWorkflow{reason: %CancelledError{message: "requested"}}
              ]} = TestHarness.resolve(exec, %Job.CancelWorkflow{reason: "requested"})

      assert {:yield, []} =
               TestHarness.resolve(exec, %Job.ActivityResolved{
                 seq: activity_seq,
                 result: {:ok, :late}
               })
    end

    test "non-bang try_cancel activity cancellation returns cancellation as a value" do
      assert {:ok, exec} = TestHarness.start_workflow(ActivityNonBangTryCancelWorkflow, nil)
      assert {:yield, [%Command.ScheduleActivity{seq: activity_seq}]} = TestHarness.next(exec)

      completion = TestHarness.activate_raw(exec, [%Job.CancelWorkflow{reason: "requested"}])

      assert {:ok,
              [
                %Command.RequestCancelActivity{seq: ^activity_seq},
                %Command.CompleteWorkflow{result: {:activity_cancelled, "requested"}}
              ]} = completion.status
    end

    test "parallel cancellation cancels branch timers before cancelling the workflow" do
      assert {:ok, exec} = TestHarness.start_workflow(ParallelCancellationWorkflow, nil)

      assert {:yield,
              [
                %Command.StartTimer{seq: first_timer},
                %Command.StartTimer{seq: second_timer}
              ]} = TestHarness.next(exec)

      assert {:yield,
              [
                %Command.CancelTimer{seq: ^first_timer},
                %Command.CancelTimer{seq: ^second_timer},
                %Command.CancelWorkflow{reason: %CancelledError{message: "requested"}}
              ]} = TestHarness.resolve(exec, %Job.CancelWorkflow{reason: "requested"})
    end

    test "phase cancellation cancels phase timer and raises to the workflow" do
      assert {:ok, exec} = TestHarness.start_workflow(TimeoutPhaseCancellationWorkflow, nil)
      assert {:yield, [%Command.StartTimer{seq: timeout_seq}]} = TestHarness.next(exec)

      assert {:yield,
              [
                %Command.CancelTimer{seq: ^timeout_seq},
                %Command.CancelWorkflow{reason: %CancelledError{message: "requested"}}
              ]} = TestHarness.resolve(exec, %Job.CancelWorkflow{reason: "requested"})
    end

    test "phase async handler cancellation cancels handler work before root cancellation" do
      assert {:ok, exec} = TestHarness.start_workflow(AsyncSignalWorkflow, nil)
      assert {:waiting, _info} = TestHarness.next(exec)

      assert {:yield, [%Command.StartTimer{seq: handler_timer}]} =
               TestHarness.send_signal(exec, "slow", [])

      assert {:yield,
              [
                %Command.CancelTimer{seq: ^handler_timer},
                %Command.CancelWorkflow{reason: %CancelledError{message: "requested"}}
              ]} = TestHarness.resolve(exec, %Job.CancelWorkflow{reason: "requested"})
    end
  end

  describe "Slice 2 deterministic scheduler and parallel" do
    test "parallel branches emit first commands in input order" do
      assert {:ok, exec} = TestHarness.start_workflow(ParallelWorkflow, nil)

      assert {:yield,
              [
                %Command.ScheduleActivity{thread_id: [{:p, 0}], input: [:a1]},
                %Command.ScheduleActivity{thread_id: [{:p, 1}], input: [:b1]}
              ]} = TestHarness.next(exec)
    end

    test "one resolved branch can continue without waiting for unresolved siblings" do
      assert {:ok, exec} = TestHarness.start_workflow(ParallelWorkflow, nil)

      assert {:yield,
              [
                %Command.ScheduleActivity{seq: a_seq, input: [:a1]},
                %Command.ScheduleActivity{seq: b_seq, input: [:b1]}
              ]} = TestHarness.next(exec)

      assert {:yield, [%Command.ScheduleActivity{seq: c_seq, thread_id: [{:p, 0}], input: [:a2]}]} =
               TestHarness.resolve(exec, %Job.ActivityResolved{seq: a_seq, result: {:ok, :a1}})

      assert b_seq == 1
      assert c_seq == 2
    end

    test "branches resolved in one activation continue in stable branch order" do
      assert {:ok, exec} = TestHarness.start_workflow(ParallelWorkflow, nil)

      assert {:yield,
              [
                %Command.ScheduleActivity{seq: a_seq},
                %Command.ScheduleActivity{seq: b_seq}
              ]} = TestHarness.next(exec)

      assert {:yield,
              [
                %Command.ScheduleActivity{thread_id: [{:p, 0}], input: [:a2]},
                %Command.ScheduleActivity{thread_id: [{:p, 1}], input: [:b2]}
              ]} =
               TestHarness.resolve(exec, [
                 %Job.ActivityResolved{seq: b_seq, result: {:ok, :b1}},
                 %Job.ActivityResolved{seq: a_seq, result: {:ok, :a1}}
               ])
    end

    test "parallel returns results in input order after every branch finishes" do
      assert {:ok, exec} = TestHarness.start_workflow(ParallelWorkflow, nil)

      assert {:yield, [%Command.ScheduleActivity{seq: a1}, %Command.ScheduleActivity{seq: b1}]} =
               TestHarness.next(exec)

      assert {:yield, [%Command.ScheduleActivity{seq: a2}, %Command.ScheduleActivity{seq: b2}]} =
               TestHarness.resolve(exec, [
                 %Job.ActivityResolved{seq: a1, result: {:ok, :a1}},
                 %Job.ActivityResolved{seq: b1, result: {:ok, :b1}}
               ])

      assert {:complete, {:ok, [:a_done, :b_done]}} =
               TestHarness.resolve(exec, [
                 %Job.ActivityResolved{seq: b2, result: {:ok, :b2}},
                 %Job.ActivityResolved{seq: a2, result: {:ok, :a2}}
               ])
    end

    test "nested parallel uses hierarchical thread ids" do
      assert {:ok, exec} = TestHarness.start_workflow(NestedParallelWorkflow, nil)

      assert {:yield,
              [
                %Command.ScheduleActivity{thread_id: [{:p, 0}, {:p, 0}], input: [:a_nested]},
                %Command.ScheduleActivity{thread_id: [{:p, 0}, {:p, 1}], input: [:b_nested]}
              ]} = TestHarness.next(exec)
    end

    test "parallel command order is stable across repeated runs" do
      orders =
        for _ <- 1..25 do
          {:ok, exec} = TestHarness.start_workflow(ParallelWorkflow, nil)
          {:yield, commands} = TestHarness.next(exec)
          Enum.map(commands, & &1.thread_id)
        end

      assert Enum.uniq(orders) == [[[{:p, 0}], [{:p, 1}]]]
    end
  end

  describe "Slice 2 phase, signals, updates, and queries" do
    test "signal before phase is buffered and consumed by the matching phase handler" do
      assert {:ok, exec} = TestHarness.start_workflow(BufferedSignalWorkflow, nil)
      assert {:yield, [%Command.ScheduleActivity{seq: gate_seq}]} = TestHarness.next(exec)
      assert {:yield, []} = TestHarness.send_signal(exec, "inc", [2])

      assert {:waiting, %{state: 2}} =
               TestHarness.resolve(exec, %Job.ActivityResolved{
                 seq: gate_seq,
                 result: {:ok, :gate}
               })

      assert {:complete, {:ok, 2}} = TestHarness.send_signal(exec, "done", [])
    end

    test "non-matching signal inside phase remains buffered" do
      assert {:ok, exec} = TestHarness.start_workflow(PhaseSignalWorkflow, nil)
      assert {:waiting, _info} = TestHarness.next(exec)

      assert {:waiting, _info} = TestHarness.send_signal(exec, "other", [:value])

      state = Temporalex.Core.Executor.inspect_state(exec.pid)
      assert [%Job.SignalReceived{name: "other", args: [:value]}] = state.signal_buffer
    end

    test "wait_for_signal consumes buffered signals in arrival order" do
      assert {:ok, exec} = TestHarness.start_workflow(WaitSignalWorkflow, nil)

      completion =
        TestHarness.activate_raw(exec, [
          %Job.SignalReceived{name: "go", args: [:first]},
          %Job.SignalReceived{name: "go", args: [:second]},
          %Job.InitializeWorkflow{
            workflow_type: inspect(WaitSignalWorkflow),
            workflow_id: "wf-wait",
            arguments: [nil],
            workflow_info: %{},
            randomness_seed: 0
          }
        ])

      assert {:ok, [%Command.CompleteWorkflow{result: [[:first], [:second]]}]} = completion.status
    end

    test "sync signal handlers serialize message processing" do
      assert {:ok, exec} = TestHarness.start_workflow(SyncSignalWorkflow, nil)
      assert {:waiting, _info} = TestHarness.next(exec)

      assert {:yield, [%Command.ScheduleActivity{seq: first_seq, input: [:first]}]} =
               TestHarness.resolve(exec, [
                 %Job.SignalReceived{name: "work", args: [:first]},
                 %Job.SignalReceived{name: "work", args: [:second]}
               ])

      assert {:yield, [%Command.ScheduleActivity{seq: second_seq, input: [:second]}]} =
               TestHarness.resolve(exec, %Job.ActivityResolved{
                 seq: first_seq,
                 result: {:ok, :first}
               })

      assert {:waiting, %{state: [:first, :second]}} =
               TestHarness.resolve(exec, %Job.ActivityResolved{
                 seq: second_seq,
                 result: {:ok, :second}
               })
    end

    test "async signal handler can block while phase dispatches later messages" do
      assert {:ok, exec} = TestHarness.start_workflow(AsyncSignalWorkflow, nil)
      assert {:waiting, _info} = TestHarness.next(exec)

      assert {:yield, [%Command.StartTimer{seq: timer_seq, thread_id: [{:h, 0}, {:a, 0}]}]} =
               TestHarness.resolve(exec, [
                 %Job.SignalReceived{name: "slow", args: []},
                 %Job.SignalReceived{name: "done", args: []}
               ])

      assert {:complete, {:ok, 1}} = TestHarness.resolve(exec, %Job.TimerFired{seq: timer_seq})
    end

    test "a raising signal handler is logged with its signal name, and the phase carries on" do
      assert {:ok, exec} =
               TestHarness.start_workflow(RaisingSignalWorkflow, nil, workflow_id: "wf-raising")

      assert {:waiting, _info} = TestHarness.next(exec)

      log =
        capture_log(fn ->
          assert {:waiting, %{state: state}} =
                   TestHarness.send_signal(exec, "payment_settled", [%{"status" => "settled"}])

          assert state == %{}
        end)

      assert log =~ ~s(signal handler for "payment_settled" failed\n)
      assert log =~ "FunctionClauseError"
      assert log =~ "signal_name=payment_settled"
      assert log =~ "workflow_id=wf-raising"

      assert {:complete, {:ok, settled}} = TestHarness.send_signal(exec, "done")
      assert settled == %{}
    end

    test "a raising async signal handler is logged with its signal name" do
      assert {:ok, exec} = TestHarness.start_workflow(RaisingSignalWorkflow, nil)
      assert {:waiting, _info} = TestHarness.next(exec)

      log =
        capture_log(fn ->
          assert {:waiting, _info} = TestHarness.send_signal(exec, "refund", ["r-1"])
        end)

      assert log =~ ~s(signal handler for "refund" failed\n)
      assert log =~ "refund r-1 failed"
    end

    test "a throwing signal handler is logged as a throw" do
      assert {:ok, exec} = TestHarness.start_workflow(RaisingSignalWorkflow, nil)
      assert {:waiting, _info} = TestHarness.next(exec)

      log =
        capture_log(fn ->
          assert {:waiting, _info} = TestHarness.send_signal(exec, "void", ["v-1"])
        end)

      assert log =~ ~s(signal handler for "void" failed\n** (throw\) {:void, "v-1"})
    end

    test "a raising signal handler is not logged again on replay" do
      assert {:ok, exec} = TestHarness.start_workflow(RaisingSignalWorkflow, nil)
      assert {:waiting, _info} = TestHarness.next(exec)

      log =
        capture_log(fn ->
          assert {:waiting, _info} =
                   TestHarness.send_signal(exec, "payment_settled", [%{}], replay: true)
        end)

      refute log =~ "signal handler"
    end

    test "a signal handler cut short by workflow cancellation is not logged as a failure" do
      assert {:ok, exec} = TestHarness.start_workflow(RaisingSignalWorkflow, nil)
      assert {:waiting, _info} = TestHarness.next(exec)

      {completion, log} =
        with_log(fn ->
          TestHarness.activate_raw(exec, [
            %Job.SignalReceived{name: "late", args: ["l-1"]},
            %Job.CancelWorkflow{reason: "requested"}
          ])
        end)

      assert {:ok, [%Command.CancelWorkflow{}]} = completion.status
      refute log =~ "signal handler"
    end

    test "updates emit accepted before handler commands and complete after handler result" do
      assert {:ok, exec} = TestHarness.start_workflow(UpdateWorkflow, nil)
      assert {:waiting, _info} = TestHarness.next(exec)

      assert {:yield,
              [
                %Command.RespondToUpdate{protocol_instance_id: "p1", response: :accepted},
                %Command.ScheduleActivity{seq: activity_seq, input: [:update_activity]}
              ]} =
               TestHarness.send_update(exec, "activity", [], protocol_instance_id: "p1")

      assert {:yield,
              [
                %Command.RespondToUpdate{
                  protocol_instance_id: "p1",
                  response: {:completed, :activity_done}
                }
              ]} =
               TestHarness.resolve(exec, %Job.ActivityResolved{
                 seq: activity_seq,
                 result: {:ok, :activity_done}
               })
    end

    test "async update handler accepts before work and completes after its durable wait" do
      assert {:ok, exec} = TestHarness.start_workflow(AsyncUpdateWorkflow, nil)
      assert {:waiting, _info} = TestHarness.next(exec)

      assert {:yield,
              [
                %Command.RespondToUpdate{protocol_instance_id: "async", response: :accepted},
                %Command.StartTimer{seq: timer_seq, thread_id: [{:h, 0}, {:a, 0}]}
              ]} =
               TestHarness.send_update(exec, "slow", [3], protocol_instance_id: "async")

      assert {:yield,
              [%Command.RespondToUpdate{protocol_instance_id: "async", response: {:completed, 3}}]} =
               TestHarness.resolve(exec, %Job.TimerFired{seq: timer_seq})

      assert {:complete, {:ok, 3}} =
               TestHarness.send_update(exec, "stop", [], protocol_instance_id: "stop")
    end

    test "update_state closures that call workflow APIs fail the async update" do
      assert {:ok, exec} = TestHarness.start_workflow(AsyncUpdateWorkflow, nil)
      assert {:waiting, _info} = TestHarness.next(exec)

      assert {:yield,
              [
                %Command.RespondToUpdate{protocol_instance_id: "bad-state", response: :accepted},
                %Command.RespondToUpdate{
                  protocol_instance_id: "bad-state",
                  response: {:rejected, %RuntimeError{}}
                }
              ]} =
               TestHarness.send_update(exec, "bad_state", [], protocol_instance_id: "bad-state")
    end

    test "update validators reject invalid updates and run_validator false skips validation" do
      assert {:ok, exec} = TestHarness.start_workflow(UpdateWorkflow, nil)
      assert {:waiting, _info} = TestHarness.next(exec)

      assert {:yield,
              [
                %Command.RespondToUpdate{
                  protocol_instance_id: "bad",
                  response: {:rejected, :invalid_amount}
                }
              ]} =
               TestHarness.send_update(exec, "add", [-1], protocol_instance_id: "bad")

      assert {:yield,
              [
                %Command.RespondToUpdate{protocol_instance_id: "skip", response: :accepted},
                %Command.RespondToUpdate{
                  protocol_instance_id: "skip",
                  response: {:completed, :validator_skipped}
                }
              ]} =
               TestHarness.send_update(exec, "skip_validator", [],
                 protocol_instance_id: "skip",
                 run_validator: false
               )
    end

    test "updates outside matching phase are rejected" do
      assert {:ok, exec} = TestHarness.start_workflow(CompleteWorkflow, nil)

      completion =
        TestHarness.activate_raw(exec, [
          %Job.InitializeWorkflow{
            workflow_type: inspect(CompleteWorkflow),
            workflow_id: "wf",
            arguments: [nil],
            workflow_info: %{},
            randomness_seed: 0
          },
          %Job.UpdateReceived{
            name: "add",
            args: [1],
            protocol_instance_id: "outside",
            run_validator: true
          }
        ])

      # Two-phase activation processing means the workflow runs to its
      # terminal CompleteWorkflow command (phase 1: input jobs + scheduler)
      # BEFORE the update is dispatched (phase 2). The update sees no
      # phase, is rejected.
      assert {:ok,
              [
                %Command.CompleteWorkflow{},
                %Command.RespondToUpdate{
                  protocol_instance_id: "outside",
                  response: {:rejected, {:not_accepting_update, "add"}}
                }
              ]} = completion.status
    end

    test "phase timeout uses durable timer and returns timeout tuple" do
      assert {:ok, exec} = TestHarness.start_workflow(TimeoutPhaseWorkflow, nil)

      assert {:yield, [%Command.StartTimer{seq: timeout_seq, duration_ms: 50}]} =
               TestHarness.next(exec)

      assert {:complete, {:ok, {:timeout, :open}}} =
               TestHarness.resolve(exec, %Job.TimerFired{seq: timeout_seq})
    end

    test "phase stop before timeout emits CancelTimer" do
      assert {:ok, exec} = TestHarness.start_workflow(TimeoutPhaseWorkflow, nil)
      assert {:yield, [%Command.StartTimer{seq: timeout_seq}]} = TestHarness.next(exec)

      completion = TestHarness.activate_raw(exec, [%Job.SignalReceived{name: "done", args: []}])

      assert {:ok,
              [
                %Command.CancelTimer{seq: ^timeout_seq},
                %Command.CompleteWorkflow{result: :open}
              ]} = completion.status

      state = Temporalex.Core.Executor.inspect_state(exec.pid)
      assert state.pending == %{}
      assert Enum.any?(state.threads, fn {_id, thread} -> thread.status == :done end)
    end

    test "query handlers read published state and query-only activation does not advance workflow units" do
      assert {:ok, exec} = TestHarness.start_workflow(QueryWorkflow, nil)
      assert {:yield, [%Command.ScheduleActivity{seq: activity_seq}]} = TestHarness.next(exec)

      assert {:yield,
              [%Command.RespondToQuery{query_id: "q1", result: {:ok, %{step: :before_activity}}}]} =
               TestHarness.query(exec, "state", [], query_id: "q1")

      assert %{[] => :blocked} = TestHarness.thread_states(exec)

      assert {:complete, {:ok, :done}} =
               TestHarness.resolve(exec, %Job.ActivityResolved{
                 seq: activity_seq,
                 result: {:ok, :activity}
               })
    end

    test "query failures become query responses instead of workflow failures" do
      assert {:ok, exec} = TestHarness.start_workflow(BadQueryWorkflow, nil)
      assert {:complete, {:ok, :done}} = TestHarness.next(exec)

      assert {:yield,
              [%Command.RespondToQuery{query_id: "bad", result: {:error, %RuntimeError{}}}]} =
               TestHarness.query(exec, "bad", [], query_id: "bad")
    end
  end

  describe "Slice 2 replay coverage" do
    test "branch command mismatch fails activation nondeterministically" do
      wrong = [
        %Command.ScheduleActivity{
          seq: 0,
          thread_id: [{:p, 1}],
          activity_id: "activity-0",
          type: "#{inspect(Activities)}.echo",
          input: [:b1],
          schedule_to_close_timeout_ms: nil,
          start_to_close_timeout_ms: 1_000
        }
      ]

      assert {:ok, exec} = TestHarness.start_workflow(ParallelWorkflow, nil)

      assert {:failed, %Nondeterminism{}} =
               TestHarness.next(exec, replay: true, expected_commands: wrong)
    end

    test "handler command mismatch fails activation nondeterministically" do
      assert {:ok, exec} = TestHarness.start_workflow(UpdateWorkflow, nil)
      assert {:waiting, _info} = TestHarness.next(exec)

      wrong = [
        %Command.RespondToUpdate{protocol_instance_id: "p1", response: :accepted},
        %Command.StartTimer{seq: 0, thread_id: [{:h, 0}], duration_ms: 1}
      ]

      assert {:failed, %Nondeterminism{}} =
               TestHarness.send_update(exec, "activity", [],
                 protocol_instance_id: "p1",
                 replay: true,
                 expected_commands: wrong
               )
    end
  end
end
