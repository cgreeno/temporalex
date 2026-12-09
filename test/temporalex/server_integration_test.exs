defmodule Temporalex.ServerIntegrationTest do
  use ExUnit.Case, async: false
  import ExUnit.CaptureLog

  alias Temporalex.Backend.Test, as: TestBackend
  alias Temporalex.Core.Activation
  alias Temporalex.Core.ActivityCompletion
  alias Temporalex.Core.ActivityTask
  alias Temporalex.Core.Command
  alias Temporalex.Core.Job
  alias Temporalex.Workflow.API

  defmodule Activities do
    use Temporalex.Activity

    defactivity echo(value) do
      {:ok, {:echo, value}}
    end

    defactivity fail(reason) do
      {:error, reason}
    end

    defactivity invalid_return(value) do
      value
    end

    defactivity crash(message) do
      raise message
    end

    defactivity charge(%{amount: amount}) do
      {:ok, amount}
    end

    defactivity positive(n) when is_integer(n) do
      {:ok, n}
    end

    defactivity parse(value) do
      {:ok, Integer.parse(value)}
    end

    defactivity total(order) do
      {:ok, amount_of(order)}
    end

    defp amount_of(%{amount: amount}), do: amount

    defactivity cancellable(ctx, parent) do
      send(parent, {:activity_started, self()})

      receive do
        :heartbeat ->
          case Temporalex.Activity.Context.heartbeat(ctx, :details) do
            :ok -> {:ok, :not_cancelled}
            {:cancelled, reason} -> throw({:cancelled, reason})
          end
      after
        1_000 -> {:error, :activity_test_timeout}
      end
    end
  end

  defmodule ActivityWorkflow do
    use Temporalex.Workflow

    def run(value) do
      {:ok, result} = Activities.echo(value)
      {:ok, result}
    end
  end

  defmodule SignalWorkflow do
    use Temporalex.Workflow

    def run(_) do
      value = API.wait_for_signal!("go")
      {:ok, value}
    end
  end

  defmodule QueryWorkflow do
    use Temporalex.Workflow

    def handle_query("state", _args, state), do: {:reply, state}

    def run(_) do
      API.publish_state(:waiting)
      {:ok, :gate} = Activities.echo(:gate)
      {:ok, :done}
    end
  end

  setup do
    name = Module.concat(__MODULE__, :"Worker#{System.unique_integer([:positive])}")
    client = Module.concat(__MODULE__, :"Client#{System.unique_integer([:positive])}")

    start_supervised!({Temporalex.Client, name: client, backend: TestBackend})

    start_supervised!(
      {Temporalex.Worker,
       name: name,
       client: client,
       test_owner: self(),
       namespace: Temporalex.TestSupport.Namespace.name(),
       task_queue: "temporalex-test",
       workflows: [ActivityWorkflow, SignalWorkflow, QueryWorkflow],
       activities: [Activities]}
    )

    %{client: client, worker: name}
  end

  test "worker starts the documented server and supervisor tree", %{worker: worker} do
    assert is_pid(Process.whereis(worker))
    assert is_pid(Process.whereis(Temporalex.Worker.server_name(worker)))
    assert is_pid(Process.whereis(Temporalex.Worker.executor_supervisor_name(worker)))
    assert is_pid(Process.whereis(Temporalex.Worker.activity_supervisor_name(worker)))
  end

  test "worker stops instead of running with a dead client" do
    previous = Process.flag(:trap_exit, true)
    client = Module.concat(__MODULE__, :"ClientDown#{System.unique_integer([:positive])}")
    worker = Module.concat(__MODULE__, :"WorkerDown#{System.unique_integer([:positive])}")

    try do
      assert {:ok, client_pid} = Temporalex.Client.start_link(name: client, backend: TestBackend)

      assert {:ok, worker_pid} =
               Temporalex.Worker.start_link(
                 name: worker,
                 client: client,
                 test_owner: self(),
                 task_queue: "dead-client-test",
                 workflows: [ActivityWorkflow],
                 activities: []
               )

      capture_log(fn ->
        GenServer.stop(client_pid, :normal)

        assert_receive {:EXIT, ^client_pid, :normal}, 1_000
        assert_receive {:EXIT, ^worker_pid, _reason}, 1_000
      end)

      refute Process.alive?(worker_pid)
    after
      if pid = Process.whereis(worker), do: Supervisor.stop(pid, :normal, 1_000)
      if pid = Process.whereis(client), do: GenServer.stop(pid, :normal, 1_000)
      Process.flag(:trap_exit, previous)
    end
  end

  test "server routes workflow activation to an executor and submits completion", %{
    worker: worker
  } do
    run_id = "run-route"
    activity_type = "#{inspect(Activities)}.echo"

    :ok =
      TestBackend.send_activation(worker, %Activation{
        run_id: run_id,
        timestamp: ~U[2026-05-07 12:00:00Z],
        jobs: [initialize(ActivityWorkflow, :one)]
      })

    assert %Temporalex.Core.Completion{
             run_id: ^run_id,
             status:
               {:ok,
                [
                  %Command.ScheduleActivity{
                    seq: 0,
                    thread_id: [],
                    type: ^activity_type,
                    input: [:one]
                  }
                ]}
           } = TestBackend.fetch_workflow_completion(worker, run_id)

    snapshot = Temporalex.Server.snapshot(Temporalex.Worker.server_pid(worker))
    assert %{^run_id => %{pid: pid}} = snapshot.executors
    assert Process.alive?(pid)
    assert snapshot.pending_activations == %{}
  end

  test "server resumes an existing executor with a resolution activation", %{worker: worker} do
    run_id = "run-resume"

    TestBackend.send_activation(worker, %Activation{
      run_id: run_id,
      jobs: [initialize(ActivityWorkflow, :one)]
    })

    assert %Temporalex.Core.Completion{status: {:ok, [%Command.ScheduleActivity{seq: seq}]}} =
             TestBackend.fetch_workflow_completion(worker, run_id)

    TestBackend.clear_completions(worker)

    TestBackend.send_activation(worker, %Activation{
      run_id: run_id,
      jobs: [%Job.ActivityResolved{seq: seq, result: {:ok, {:echo, :one}}}]
    })

    assert %Temporalex.Core.Completion{
             status: {:ok, [%Command.CompleteWorkflow{result: {:echo, :one}}]}
           } = TestBackend.fetch_workflow_completion(worker, run_id)
  end

  test "eviction activation submits an empty completion and removes the executor", %{
    worker: worker
  } do
    run_id = "run-evict"

    TestBackend.send_activation(worker, %Activation{
      run_id: run_id,
      jobs: [initialize(SignalWorkflow, nil)]
    })

    assert %Temporalex.Core.Completion{status: {:ok, []}} =
             TestBackend.fetch_workflow_completion(worker, run_id)

    TestBackend.clear_completions(worker)

    TestBackend.send_activation(worker, %Activation{
      run_id: run_id,
      jobs: [%Job.RemoveFromCache{reason: :evict, message: "test"}]
    })

    assert %Temporalex.Core.Completion{status: {:ok, []}} =
             TestBackend.fetch_workflow_completion(worker, run_id)

    snapshot = Temporalex.Server.snapshot(Temporalex.Worker.server_pid(worker))
    refute Map.has_key?(snapshot.executors, run_id)
  end

  test "eviction emits telemetry naming the reason and the evicted workflow", %{worker: worker} do
    attach_eviction_handler()
    run_id = "run-evict-telemetry"

    TestBackend.send_activation(worker, %Activation{
      run_id: run_id,
      jobs: [initialize(SignalWorkflow, nil)]
    })

    assert %Temporalex.Core.Completion{} =
             TestBackend.fetch_workflow_completion(worker, run_id)

    TestBackend.send_activation(worker, %Activation{
      run_id: run_id,
      jobs: [%Job.RemoveFromCache{reason: :cache_full, message: "cache full"}]
    })

    assert_receive {:evicted, %{count: 1}, metadata}

    assert %{
             reason: :cache_full,
             message: "cache full",
             run_id: ^run_id,
             workflow_type: workflow_type,
             worker: ^worker,
             task_queue: "temporalex-test"
           } = metadata

    assert workflow_type == SignalWorkflow.__workflow_type__()
  end

  test "eviction of a run this worker never cached still emits", %{worker: worker} do
    attach_eviction_handler()
    run_id = "run-evict-uncached"

    TestBackend.send_activation(worker, %Activation{
      run_id: run_id,
      jobs: [%Job.RemoveFromCache{reason: :cache_miss, message: "not cached"}]
    })

    assert_receive {:evicted, %{count: 1}, %{reason: :cache_miss, workflow_type: nil}}
  end

  test "a defect eviction warns, a full cache does not", %{worker: worker} do
    tuning =
      capture_log(fn ->
        TestBackend.send_activation(worker, %Activation{
          run_id: "run-evict-quiet",
          jobs: [%Job.RemoveFromCache{reason: :cache_full, message: "cache full"}]
        })

        assert %Temporalex.Core.Completion{} =
                 TestBackend.fetch_workflow_completion(worker, "run-evict-quiet")
      end)

    refute tuning =~ "evicted"

    defect =
      capture_log(fn ->
        TestBackend.send_activation(worker, %Activation{
          run_id: "run-evict-loud",
          jobs: [%Job.RemoveFromCache{reason: :nondeterminism, message: "history mismatch"}]
        })

        assert %Temporalex.Core.Completion{} =
                 TestBackend.fetch_workflow_completion(worker, "run-evict-loud")
      end)

    assert defect =~ "workflow evicted (nondeterminism): history mismatch"
  end

  test "unknown workflow type becomes activation failure completion", %{worker: worker} do
    run_id = "run-unknown"

    TestBackend.send_activation(worker, %Activation{
      run_id: run_id,
      jobs: [
        %Job.InitializeWorkflow{
          workflow_type: "Missing.Workflow",
          workflow_id: "wf-unknown",
          arguments: [nil],
          workflow_info: %{},
          randomness_seed: 0
        }
      ]
    })

    assert %Temporalex.Core.Completion{
             status:
               {:failed, {:unknown_workflow_type, "Missing.Workflow"},
                force_cause: :workflow_task_failed}
           } = TestBackend.fetch_workflow_completion(worker, run_id)
  end

  test "query-only activations route through the server without advancing workflow units", %{
    worker: worker
  } do
    run_id = "run-query"

    TestBackend.send_activation(worker, %Activation{
      run_id: run_id,
      jobs: [initialize(QueryWorkflow, nil)]
    })

    assert %Temporalex.Core.Completion{status: {:ok, [%Command.ScheduleActivity{seq: seq}]}} =
             TestBackend.fetch_workflow_completion(worker, run_id)

    TestBackend.clear_completions(worker)

    TestBackend.send_activation(worker, %Activation{
      run_id: run_id,
      jobs: [%Job.QueryReceived{query_id: "q1", query_type: "state", args: []}]
    })

    assert %Temporalex.Core.Completion{
             status: {:ok, [%Command.RespondToQuery{query_id: "q1", result: {:ok, :waiting}}]}
           } = TestBackend.fetch_workflow_completion(worker, run_id)

    snapshot = Temporalex.Server.snapshot(Temporalex.Worker.server_pid(worker))
    [executor] = Map.values(snapshot.executors)
    assert Temporalex.Core.Executor.inspect_state(executor.pid).pending |> Map.has_key?(seq)
  end

  test "server runs activity tasks and submits activity completions", %{worker: worker} do
    token = "activity-token-success"

    TestBackend.send_activity_task(
      worker,
      activity_task(token, "#{inspect(Activities)}.echo", [:value])
    )

    assert %ActivityCompletion{task_token: ^token, result: {:ok, {:echo, :value}}} =
             TestBackend.fetch_activity_completion(worker, token)
  end

  test "server normalizes activity errors, invalid returns, and exceptions", %{worker: worker} do
    TestBackend.send_activity_task(
      worker,
      activity_task("activity-fail", "#{inspect(Activities)}.fail", [:bad])
    )

    assert %ActivityCompletion{
             result:
               {:error,
                %Temporalex.Failure.ApplicationError{details: [:bad], type: "ApplicationError"}}
           } = TestBackend.fetch_activity_completion(worker, "activity-fail")

    TestBackend.send_activity_task(
      worker,
      activity_task("activity-invalid", "#{inspect(Activities)}.invalid_return", [:bad_return])
    )

    assert %ActivityCompletion{
             result:
               {:error,
                %Temporalex.Failure.ApplicationError{
                  type: "InvalidActivityReturn",
                  retryable?: false
                }}
           } = TestBackend.fetch_activity_completion(worker, "activity-invalid")

    TestBackend.send_activity_task(
      worker,
      activity_task("activity-crash", "#{inspect(Activities)}.crash", ["boom"])
    )

    assert %ActivityCompletion{
             result:
               {:error,
                %Temporalex.Failure.ApplicationError{
                  message: "boom",
                  type: "RuntimeError"
                }}
           } = TestBackend.fetch_activity_completion(worker, "activity-crash")
  end

  test "an input the activity's own pattern or guard rejects fails without a retry",
       %{worker: worker} do
    for {token, name, input} <- [
          {"activity-pattern", "charge", ["oops"]},
          {"activity-guard", "positive", ["x"]}
        ] do
      TestBackend.send_activity_task(
        worker,
        activity_task(token, "#{inspect(Activities)}.#{name}", input)
      )

      assert %ActivityCompletion{
               result:
                 {:error,
                  %Temporalex.Failure.ApplicationError{
                    type: "FunctionClauseError",
                    retryable?: false
                  }}
             } = TestBackend.fetch_activity_completion(worker, token)
    end
  end

  test "a FunctionClauseError from a function the activity calls is still retried",
       %{worker: worker} do
    for {token, name} <- [{"activity-other-module", "parse"}, {"activity-own-helper", "total"}] do
      TestBackend.send_activity_task(
        worker,
        activity_task(token, "#{inspect(Activities)}.#{name}", [1])
      )

      assert %ActivityCompletion{
               result:
                 {:error,
                  %Temporalex.Failure.ApplicationError{
                    type: "FunctionClauseError",
                    retryable?: true
                  }}
             } = TestBackend.fetch_activity_completion(worker, token)
    end
  end

  test "activity context supports cooperative cancellation", %{worker: worker} do
    token = "activity-cancel"

    TestBackend.send_activity_task(
      worker,
      activity_task(token, "#{inspect(Activities)}.cancellable", [self()])
    )

    assert_receive {:activity_started, activity_pid}

    TestBackend.send_activity_task(worker, %ActivityTask{
      task_token: token,
      activity_type: "#{inspect(Activities)}.cancellable",
      variant: :cancel,
      cancel_reason: :requested
    })

    send(activity_pid, :heartbeat)

    assert %ActivityCompletion{
             task_token: ^token,
             result: {:cancelled, %Temporalex.Failure.CancelledError{details: [:cancelled]}}
           } = TestBackend.fetch_activity_completion(worker, token)
  end

  test "executor monitor cleanup removes crashed executors from registry", %{worker: worker} do
    run_id = "run-crash-cleanup"

    TestBackend.send_activation(worker, %Activation{
      run_id: run_id,
      jobs: [initialize(SignalWorkflow, nil)]
    })

    assert %Temporalex.Core.Completion{status: {:ok, []}} =
             TestBackend.fetch_workflow_completion(worker, run_id)

    snapshot = Temporalex.Server.snapshot(Temporalex.Worker.server_pid(worker))
    executor_pid = snapshot.executors[run_id].pid

    Process.exit(executor_pid, :kill)

    assert eventually(fn ->
             snapshot = Temporalex.Server.snapshot(Temporalex.Worker.server_pid(worker))
             not Map.has_key?(snapshot.executors, run_id)
           end)
  end

  defp attach_eviction_handler do
    handler_id = "evictions-#{System.unique_integer([:positive])}"

    :ok =
      :telemetry.attach(
        handler_id,
        [:temporalex, :workflow, :evicted],
        &__MODULE__.handle_eviction/4,
        self()
      )

    on_exit(fn -> :telemetry.detach(handler_id) end)
  end

  def handle_eviction(_event, measurements, metadata, test_pid) do
    send(test_pid, {:evicted, measurements, metadata})
  end

  defp initialize(workflow, input) do
    %Job.InitializeWorkflow{
      workflow_type: workflow.__workflow_type__(),
      workflow_id: "wf-#{System.unique_integer([:positive])}",
      arguments: [input],
      workflow_info: %{},
      randomness_seed: 0
    }
  end

  defp activity_task(token, type, input) do
    %ActivityTask{
      task_token: token,
      activity_id: token,
      activity_type: type,
      workflow_id: "wf-activity",
      run_id: "run-activity",
      workflow_type: inspect(ActivityWorkflow),
      namespace: Temporalex.TestSupport.Namespace.name(),
      task_queue: "temporalex-test",
      input: input,
      attempt: 1,
      variant: :start
    }
  end

  defp eventually(fun, timeout \\ 1_000) do
    deadline = System.monotonic_time(:millisecond) + timeout
    eventually_until(fun, deadline)
  end

  defp eventually_until(fun, deadline) do
    cond do
      fun.() ->
        true

      System.monotonic_time(:millisecond) >= deadline ->
        false

      true ->
        Process.sleep(10)
        eventually_until(fun, deadline)
    end
  end
end
