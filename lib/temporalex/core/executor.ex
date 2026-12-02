defmodule Temporalex.Core.Executor do
  @moduledoc """
  Deterministic workflow executor for the core implementation slices.

  The executor processes one activation at a time. While an activation is open it
  grants explicit turns to workflow processes and handles their `GenServer.call/3`
  messages directly so command ordering is owned by executor state, not by BEAM
  process scheduling.
  """

  use GenServer

  import Bitwise

  require Logger

  alias Temporalex.Core.Activation
  alias Temporalex.Core.Command
  alias Temporalex.Core.CommandBuilder
  alias Temporalex.Core.Completion
  alias Temporalex.Core.Context
  alias Temporalex.Core.Job
  alias Temporalex.Core.Nondeterminism
  alias Temporalex.Core.Op
  alias Temporalex.Core.ParallelScope
  alias Temporalex.Core.Pending
  alias Temporalex.Core.Phase
  alias Temporalex.Core.SchedulerViolation
  alias Temporalex.Core.Thread
  alias Temporalex.Core.TraceGuard
  alias Temporalex.Core.TraceGuard.Violation, as: TraceViolation
  alias Temporalex.Workflow.API

  @op_reply :temporalex_op_reply

  defmodule State do
    @moduledoc false

    # The full workflow state machine lives in one struct by design;
    # splitting it would obscure the replay model.
    # credo:disable-for-next-line Credo.Check.Warning.StructFieldAmount
    defstruct run_id: nil,
              workflow_module: nil,
              workflow_id: nil,
              workflow_type: nil,
              arguments: [],
              workflow_info: %{},
              timestamp: nil,
              is_replaying: false,
              history_length: 0,
              history_size_bytes: nil,
              continue_as_new_suggested: false,
              available_internal_flags: [],
              deployment_version: nil,
              randomness_seed: 0,
              patch_ids: MapSet.new(),
              patch_markers: MapSet.new(),
              cancelled?: false,
              cancellation: nil,
              cancelled_sequences: MapSet.new(),
              initialized?: false,
              evicted?: false,
              published_state: nil,
              signal_buffer: [],
              deferred_phase_stop: nil,
              signal_waiters: %{},
              next_seq: 0,
              commands: [],
              expected_commands: nil,
              expected_index: 0,
              activation_failed: nil,
              safe_mode: :off,
              trace_guard: nil,
              pending: %{},
              threads: %{},
              running: nil,
              round: 0,
              current_round: [],
              next_round: [],
              in_round?: false,
              parallel_scopes: %{},
              next_scope_id: 0,
              phase: nil,
              next_phase_id: 0
  end

  def start_link(opts) do
    GenServer.start_link(__MODULE__, opts)
  end

  def activate(executor, %Activation{} = activation, opts \\ []) do
    GenServer.call(executor, {:activate, activation, opts}, :infinity)
  end

  def inspect_state(executor) do
    GenServer.call(executor, :inspect_state)
  end

  @impl GenServer
  def init(opts) do
    Process.flag(:trap_exit, true)

    safe_mode = normalize_safe_mode(Keyword.get(opts, :safe_mode, :off))

    case start_trace_guard(safe_mode) do
      {:ok, trace_guard} ->
        {:ok,
         %State{
           run_id: Keyword.get(opts, :run_id),
           workflow_module: Keyword.fetch!(opts, :workflow_module),
           safe_mode: safe_mode,
           trace_guard: trace_guard
         }}

      {:error, reason} ->
        {:stop, {:trace_guard_start_failed, reason}}
    end
  end

  @impl GenServer
  def handle_call(:inspect_state, _from, state) do
    {:reply, state, state}
  end

  def handle_call({:activate, %Activation{} = activation, opts}, _from, state) do
    state = prepare_activation(state, activation, opts)

    {completion, state} =
      cond do
        eviction_only?(activation.jobs) ->
          state = teardown_threads(%{state | evicted?: true})
          {%Completion{run_id: activation.run_id, status: {:ok, []}}, finish_activation(state)}

        not is_nil(state.activation_failed) ->
          {completion_from_state(state), finish_activation(state)}

        true ->
          # Two-phase job processing so that updates and signals see a fully
          # set-up workflow state (phase, handlers, published state):
          #
          # 1. Apply "input" jobs (Initialize, ActivityResolved, TimerFired,
          #    CancelWorkflow, NotifyPatch, UpdateRandomSeed, RemoveFromCache,
          #    and child-workflow resolutions). Drive the scheduler so the
          #    workflow runs to its next parked state.
          # 2. Apply "message" jobs (SignalReceived, UpdateReceived,
          #    QueryReceived). Drive the scheduler again to dispatch handlers.
          #
          # Single-pass processing would reject updates that arrive in the
          # same activation as a replay-InitializeWorkflow, because the
          # workflow runner hadn't yet entered API.phase to populate
          # state.phase.
          #
          # A stop that lands on an open phase — a cancel, or the phase's own
          # timeout — is deferred to after pass 2. sdk-core sorts SignalWorkflow
          # and DoUpdate ahead of FireTimer and CancelWorkflow
          # (`prepare_to_ship_activation`), and applying the stop first marks
          # the phase stopping?, which makes phase_accepts_signal?/2 reject
          # every signal in the same activation. A phase cancelled or timed out
          # alongside its own signals would report none of them.
          {input_jobs, message_jobs} = Enum.split_with(activation.jobs, &input_job?/1)

          {_, state} = apply_jobs(input_jobs, [], state)

          state =
            if query_only?(activation.jobs) do
              state
            else
              state |> maybe_dispatch_phase() |> drain_scheduler()
            end

          {query_jobs, state} = apply_jobs(message_jobs, [], state)

          state =
            if query_only?(activation.jobs) do
              state
            else
              state
              |> maybe_dispatch_phase()
              |> drain_scheduler()
              |> apply_deferred_phase_stop()
              |> drain_scheduler()
            end

          state =
            query_jobs
            |> Enum.reverse()
            |> Enum.reduce(state, &respond_to_query/2)

          state =
            if query_only?(activation.jobs) do
              state
            else
              state |> maybe_dispatch_phase() |> drain_scheduler()
            end

          state = maybe_abort_missing_replay_commands(state)
          completion = completion_from_state(state)
          {completion, finish_activation(state)}
      end

    {:reply, completion, state}
  end

  defp input_job?(%Job.SignalReceived{}), do: false
  defp input_job?(%Job.UpdateReceived{}), do: false
  defp input_job?(%Job.QueryReceived{}), do: false
  defp input_job?(_), do: true

  @impl GenServer
  def handle_info({:trace_guard_violation, %TraceViolation{} = violation}, state) do
    {:noreply, apply_trace_violation(state, violation)}
  end

  def handle_info({:EXIT, pid, reason}, state) do
    cond do
      pid == state.trace_guard and reason in [:normal, :shutdown] ->
        {:noreply, %{state | trace_guard: nil}}

      pid == state.trace_guard ->
        {:noreply,
         runtime_abort(
           state,
           %RuntimeError{message: "workflow trace guard exited: #{inspect(reason)}"}
         )}

      true ->
        {:noreply, handle_thread_exit(state, pid, reason)}
    end
  end

  def handle_info(_message, state) do
    {:noreply, state}
  end

  defp prepare_activation(state, activation, opts) do
    %{
      state
      | run_id: activation.run_id || state.run_id,
        timestamp: activation.timestamp,
        is_replaying: activation.is_replaying,
        history_length: activation.history_length,
        history_size_bytes: activation.history_size_bytes,
        continue_as_new_suggested: activation.continue_as_new_suggested,
        available_internal_flags: activation.available_internal_flags,
        deployment_version: activation.deployment_version,
        commands: [],
        expected_commands: Keyword.get(opts, :expected_commands),
        expected_index: 0,
        activation_failed: state.activation_failed
    }
  end

  defp finish_activation(state) do
    %{state | commands: [], expected_commands: nil, expected_index: 0, activation_failed: nil}
  end

  defp eviction_only?([%Job.RemoveFromCache{} | rest]),
    do: Enum.all?(rest, &match?(%Job.RemoveFromCache{}, &1))

  defp eviction_only?(_jobs), do: false

  defp query_only?(jobs) when jobs != [] do
    Enum.all?(jobs, &match?(%Job.QueryReceived{}, &1))
  end

  defp query_only?(_jobs), do: false

  defp apply_jobs([], query_jobs, state), do: {query_jobs, state}

  # Job dispatch over every activation variant is inherently branchy.
  # credo:disable-for-next-line Credo.Check.Refactor.CyclomaticComplexity
  defp apply_jobs([job | rest], query_jobs, state) do
    {query_jobs, state} =
      case job do
        %Job.InitializeWorkflow{} = init ->
          {query_jobs, initialize_workflow(state, init)}

        %Job.UpdateRandomSeed{randomness_seed: seed} ->
          {query_jobs, %{state | randomness_seed: seed}}

        %Job.ActivityResolved{seq: seq, result: result} ->
          {query_jobs, resolve_pending(state, seq, result)}

        %Job.TimerFired{seq: seq} ->
          {query_jobs, resolve_pending(state, seq, :timer_fired)}

        %Job.SignalReceived{} = signal ->
          {query_jobs, receive_signal(state, signal)}

        %Job.UpdateReceived{} = update ->
          {query_jobs, receive_update(state, update)}

        %Job.QueryReceived{} = query ->
          {[query | query_jobs], state}

        %Job.CancelWorkflow{reason: reason} ->
          {query_jobs, apply_workflow_cancellation(state, reason)}

        %Job.NotifyPatch{id: id} ->
          {query_jobs, %{state | patch_ids: MapSet.put(state.patch_ids, id)}}

        %Job.RemoveFromCache{} ->
          {query_jobs, teardown_threads(%{state | evicted?: true})}

        %Job.ResolveChildWorkflowExecutionStart{seq: seq, status: status} ->
          {query_jobs, resolve_child_start(state, seq, status)}

        %Job.ResolveChildWorkflowExecution{seq: seq, result: result} ->
          {query_jobs, resolve_child_completion(state, seq, result)}

        %Job.ResolveSignalExternalWorkflow{seq: seq, result: result} ->
          {query_jobs, resolve_pending(state, seq, result)}

        %Job.ResolveRequestCancelExternalWorkflow{seq: seq, result: result} ->
          {query_jobs, resolve_pending(state, seq, result)}
      end

    apply_jobs(rest, query_jobs, state)
  end

  defp initialize_workflow(%State{initialized?: true} = state, _init), do: state

  defp initialize_workflow(state, %Job.InitializeWorkflow{} = init) do
    args = init.arguments
    workflow_module = state.workflow_module

    run_fun = fn ->
      input =
        case args do
          [single] -> single
          many -> many
        end

      workflow_module.run(input)
    end

    workflow_type =
      if function_exported?(workflow_module, :__workflow_type__, 0) do
        workflow_module.__workflow_type__()
      else
        init.workflow_type || inspect(workflow_module)
      end

    state =
      %{
        state
        | workflow_id: init.workflow_id,
          workflow_type: workflow_type,
          arguments: args,
          workflow_info:
            Map.merge(init.workflow_info || %{}, %{
              workflow_id: init.workflow_id,
              workflow_type: workflow_type,
              # Start headers, so workflow code can read context a client
              # interceptor injected. Recorded in history, so reading them is
              # deterministic — but anything derived from them and placed on an
              # outbound command must be too.
              headers: init.headers || %{}
            }),
          randomness_seed: init.randomness_seed,
          initialized?: true
      }

    spawn_thread(state, [], :root, run_fun)
  end

  defp drain_scheduler(%State{activation_failed: nil} = state) do
    runnable = ready_thread_ids(state)

    state
    |> Map.put(:current_round, runnable)
    |> Map.put(:next_round, [])
    |> Map.put(:in_round?, true)
    |> drain_rounds()
  end

  defp drain_scheduler(state), do: state

  defp drain_rounds(%State{activation_failed: nil} = state) do
    drain_rounds_open(state)
  end

  defp drain_rounds(state), do: %{state | in_round?: false, running: nil}

  defp drain_rounds_open(%State{current_round: [], next_round: []} = state) do
    %{state | in_round?: false, running: nil}
  end

  defp drain_rounds_open(%State{current_round: [], next_round: next_round} = state) do
    current_round = next_round |> Enum.uniq() |> Enum.sort()
    drain_rounds(%{state | round: state.round + 1, current_round: current_round, next_round: []})
  end

  defp drain_rounds_open(%State{current_round: [thread_id | rest]} = state) do
    state = %{state | current_round: rest}

    case Map.fetch(state.threads, thread_id) do
      {:ok, %Thread{status: :ready}} ->
        state
        |> run_thread_step(thread_id)
        |> maybe_dispatch_phase()
        |> drain_rounds()

      _ ->
        drain_rounds(state)
    end
  end

  defp ready_thread_ids(state) do
    state.threads
    |> Enum.filter(fn {_id, thread} -> thread.status == :ready end)
    |> Enum.map(fn {id, _thread} -> id end)
    |> Enum.sort()
  end

  defp run_thread_step(state, thread_id) do
    thread = Map.fetch!(state.threads, thread_id)
    state = put_thread(state, %{thread | status: :running})
    state = %{state | running: thread_id}

    state =
      case thread.resume do
        {from, value} ->
          GenServer.reply(from, value)
          put_thread(state, %{thread | status: :running, resume: nil, started?: true})

        nil ->
          if thread.started? do
            state
          else
            send(thread.pid, {:temporalex_run, thread_id})
            put_thread(state, %{thread | status: :running, started?: true})
          end
      end

    wait_for_thread_event(state, thread_id)
  end

  defp wait_for_thread_event(%State{activation_failed: nil} = state, thread_id) do
    wait_for_thread_event_open(state, thread_id)
  end

  defp wait_for_thread_event(state, _thread_id), do: %{state | running: nil}

  # The receive loop dispatches every executor-thread event variant; the branch
  # count is inherent to the protocol, so complexity is accepted here.
  # credo:disable-for-next-line Credo.Check.Refactor.CyclomaticComplexity
  defp wait_for_thread_event_open(state, thread_id) do
    receive do
      {:"$gen_call", from, {:workflow_op, caller_thread_id, op}} ->
        state =
          if caller_thread_id == thread_id and state.running == thread_id do
            state = checkpoint_trace_guard(state, thread_id)

            if state.activation_failed do
              state
            else
              handle_workflow_op(state, from, caller_thread_id, op)
            end
          else
            violation =
              SchedulerViolation.exception(thread_id: caller_thread_id, running: state.running)

            runtime_abort(state, violation)
          end

        case Map.get(state.threads, thread_id) do
          %Thread{status: :running} ->
            wait_for_thread_event(state, thread_id)

          _ ->
            %{state | running: nil}
        end

      {:trace_guard_violation, %TraceViolation{} = violation} ->
        state = apply_trace_violation(state, violation)

        if state.activation_failed do
          %{state | running: nil}
        else
          wait_for_thread_event(state, thread_id)
        end

      {:temporalex_thread_completed, ^thread_id, result} ->
        state = checkpoint_trace_guard(state, thread_id)

        if state.activation_failed do
          %{state | running: nil}
        else
          state
          |> complete_thread(thread_id, result)
          |> Map.put(:running, nil)
        end

      {:temporalex_thread_failed, ^thread_id, reason} ->
        state = checkpoint_trace_guard(state, thread_id)

        if state.activation_failed do
          %{state | running: nil}
        else
          state
          |> fail_thread(thread_id, reason)
          |> Map.put(:running, nil)
        end

      {:EXIT, pid, reason} ->
        state = handle_thread_exit(state, pid, reason)

        case Map.get(state.threads, thread_id) do
          %Thread{status: :running} ->
            wait_for_thread_event(state, thread_id)

          _ ->
            %{state | running: nil}
        end
    after
      5_000 ->
        runtime_abort(state, %RuntimeError{
          message: "workflow thread #{inspect(thread_id)} did not yield"
        })
    end
  end

  defp handle_workflow_op(state, from, thread_id, %Op.ExecuteActivity{} = op) do
    if cancellable_blocked_by_workflow_cancellation?(state, thread_id) do
      reply_cancelled(from, state.cancellation)
      state
    else
      seq = state.next_seq

      case CommandBuilder.schedule_activity(seq, thread_id, op) do
        {:ok, command} ->
          state
          |> append_command(command)
          |> put_pending(seq, thread_id, from, op, cancellation_type: command.cancellation_type)
          |> block_thread(thread_id)
          |> Map.update!(:next_seq, &(&1 + 1))

        {:error, reason} ->
          reply_error(from, reason)
          state
      end
    end
  end

  defp handle_workflow_op(state, from, thread_id, %Op.ExecuteLocalActivity{} = op) do
    case CommandBuilder.validate_local_activity_opts(op.opts) do
      :ok ->
        seq = state.next_seq
        activity_id = Keyword.get(op.opts, :activity_id, "local-activity-#{seq}")

        command = %Command.ScheduleLocalActivity{
          seq: seq,
          thread_id: thread_id,
          activity_id: activity_id,
          type: op.type,
          input: op.input,
          opts: op.opts
        }

        state
        |> append_command(command)
        |> put_pending(seq, thread_id, from, op)
        |> block_thread(thread_id)
        |> Map.update!(:next_seq, &(&1 + 1))

      {:error, reason} ->
        reply_error(from, reason)
        state
    end
  end

  defp handle_workflow_op(state, from, thread_id, %Op.ExecuteChildWorkflow{} = op) do
    seq = state.next_seq

    workflow_id =
      Keyword.get(op.opts, :workflow_id, "child-#{seq}-#{state.run_id || "run"}")

    command = %Command.StartChildWorkflowExecution{
      seq: seq,
      thread_id: thread_id,
      workflow_type: op.workflow_type,
      workflow_id: workflow_id,
      input: op.input,
      opts: op.opts
    }

    state
    |> append_command(command)
    |> put_pending(seq, thread_id, from, op)
    |> block_thread(thread_id)
    |> Map.update!(:next_seq, &(&1 + 1))
  end

  defp handle_workflow_op(state, from, thread_id, %Op.SignalChildWorkflow{} = op) do
    seq = state.next_seq

    command = %Command.SignalExternalWorkflowExecution{
      seq: seq,
      thread_id: thread_id,
      target: {:child, op.workflow_id},
      signal_name: op.signal_name,
      args: op.args,
      opts: op.opts
    }

    state
    |> append_command(command)
    |> put_pending(seq, thread_id, from, op)
    |> block_thread(thread_id)
    |> Map.update!(:next_seq, &(&1 + 1))
  end

  defp handle_workflow_op(state, from, thread_id, %Op.StartChildWorkflow{} = op) do
    seq = state.next_seq

    workflow_id =
      Keyword.get(op.opts, :workflow_id, "child-#{seq}-#{state.run_id || "run"}")

    command = %Command.StartChildWorkflowExecution{
      seq: seq,
      thread_id: thread_id,
      workflow_type: op.workflow_type,
      workflow_id: workflow_id,
      input: op.input,
      opts: op.opts
    }

    state
    |> append_command(command)
    |> put_pending(seq, thread_id, from, op)
    |> block_thread(thread_id)
    |> Map.update!(:next_seq, &(&1 + 1))
  end

  defp handle_workflow_op(state, from, thread_id, %Op.AwaitChildWorkflow{seq: seq}) do
    case Map.fetch(state.pending, seq) do
      {:ok, %Pending{completion: completion}} when not is_nil(completion) ->
        # Child already completed; deliver cached result immediately.
        # Thread keeps running (no block).
        reply_ok(from, completion)
        %{state | pending: Map.delete(state.pending, seq)}

      {:ok, %Pending{} = pending} ->
        # Child still running; register awaiter and block this thread.
        updated = %{pending | awaiter: {thread_id, from}}

        %{state | pending: Map.put(state.pending, seq, updated)}
        |> block_thread(thread_id)

      :error ->
        # Unknown seq — handle is stale or wasn't created via start_child.
        # Deliver the error as the op result (op-level :ok envelope) so the
        # awaiting workflow sees `{:error, ...}` as the value of the call.
        reply_ok(
          from,
          {:error,
           %Temporalex.Failure.ApplicationError{
             message: "no pending child workflow for seq #{seq}",
             type: "UnknownChildWorkflow",
             retryable?: false
           }}
        )

        state
    end
  end

  defp handle_workflow_op(state, from, thread_id, %Op.CancelChildWorkflow{} = op) do
    seq = state.next_seq

    command = %Command.RequestCancelExternalWorkflowExecution{
      seq: seq,
      thread_id: thread_id,
      target: {:child, op.workflow_id}
    }

    state
    |> append_command(command)
    |> put_pending(seq, thread_id, from, op)
    |> block_thread(thread_id)
    |> Map.update!(:next_seq, &(&1 + 1))
  end

  defp handle_workflow_op(state, from, thread_id, %Op.Sleep{} = op) do
    if cancellable_blocked_by_workflow_cancellation?(state, thread_id) do
      reply_cancelled(from, state.cancellation)
      state
    else
      seq = state.next_seq
      command = %Command.StartTimer{seq: seq, thread_id: thread_id, duration_ms: op.duration_ms}

      state
      |> append_command(command)
      |> put_pending(seq, thread_id, from, op)
      |> block_thread(thread_id)
      |> Map.update!(:next_seq, &(&1 + 1))
    end
  end

  defp handle_workflow_op(state, from, thread_id, %Op.WaitForSignal{name: name} = op) do
    if cancellable_blocked_by_workflow_cancellation?(state, thread_id) do
      reply_cancelled(from, state.cancellation)
      state
    else
      case pop_buffered_signal(state.signal_buffer, name) do
        {:ok, args, signal_buffer} ->
          reply_ok(from, args)
          %{state | signal_buffer: signal_buffer}

        :error ->
          waiter = %{thread_id: thread_id, from: from, op: op}

          signal_waiters =
            Map.update(
              state.signal_waiters,
              name,
              :queue.from_list([waiter]),
              &:queue.in(waiter, &1)
            )

          state
          |> Map.put(:signal_waiters, signal_waiters)
          |> block_thread(thread_id)
      end
    end
  end

  defp handle_workflow_op(state, from, thread_id, %Op.ContinueAsNew{} = op) do
    case validate_continue_as_new_call(state, thread_id) do
      :ok ->
        case CommandBuilder.continue_as_new(state.workflow_type, inherit_headers(state, op)) do
          {:ok, command} ->
            state
            |> append_command(command)
            |> teardown_threads()

          {:error, reason} ->
            reply_error(from, reason)
            state
        end

      {:error, reason} ->
        reply_error(from, reason)
        state
    end
  end

  defp handle_workflow_op(state, from, _thread_id, %Op.PublishState{state: published_state}) do
    reply_ok(from, :ok)
    %{state | published_state: published_state}
  end

  defp handle_workflow_op(state, from, _thread_id, %Op.WorkflowInfo{}) do
    reply_ok(from, workflow_info(state))
    state
  end

  defp handle_workflow_op(state, from, _thread_id, %Op.Cancelled{}) do
    reply_ok(from, state.cancelled?)
    state
  end

  defp handle_workflow_op(state, from, _thread_id, %Op.Cancellation{}) do
    reply_ok(from, state.cancellation)
    state
  end

  defp handle_workflow_op(state, from, thread_id, %Op.EnterNonCancellable{}) do
    thread = Map.fetch!(state.threads, thread_id)
    state = put_thread(state, %{thread | non_cancellable_depth: thread.non_cancellable_depth + 1})
    reply_ok(from, :ok)
    state
  end

  defp handle_workflow_op(state, from, thread_id, %Op.ExitNonCancellable{}) do
    thread = Map.fetch!(state.threads, thread_id)
    depth = max(thread.non_cancellable_depth - 1, 0)
    state = put_thread(state, %{thread | non_cancellable_depth: depth})
    reply_ok(from, :ok)
    state
  end

  defp handle_workflow_op(state, from, _thread_id, %Op.Now{}) do
    reply_ok(from, state.timestamp)
    state
  end

  defp handle_workflow_op(state, from, _thread_id, %Op.Random{}) do
    {value, seed} = next_random_float(state.randomness_seed)
    reply_ok(from, value)
    %{state | randomness_seed: seed}
  end

  defp handle_workflow_op(state, from, _thread_id, %Op.UUID4{}) do
    {uuid, seed} = next_uuid4(state.randomness_seed)
    reply_ok(from, uuid)
    %{state | randomness_seed: seed}
  end

  defp handle_workflow_op(state, from, _thread_id, %Op.Patched{id: id}) do
    {patched?, state} = apply_patch_check(state, id)
    reply_ok(from, patched?)
    state
  end

  defp handle_workflow_op(state, from, _thread_id, %Op.DeprecatePatch{id: id}) do
    state = apply_patch_deprecation(state, id)
    reply_ok(from, :ok)
    state
  end

  defp handle_workflow_op(state, from, _thread_id, %Op.UpsertSearchAttributes{attrs: attrs}) do
    state = append_command(state, %Command.UpsertSearchAttributes{attrs: attrs})
    reply_ok(from, :ok)
    state
  end

  defp handle_workflow_op(state, from, _thread_id, %Op.UpsertMemo{memo: memo}) do
    state = append_command(state, %Command.UpsertMemo{memo: memo})
    reply_ok(from, :ok)
    state
  end

  defp handle_workflow_op(state, from, thread_id, %Op.Parallel{funs: []}) do
    if cancellable_blocked_by_workflow_cancellation?(state, thread_id) do
      reply_cancelled(from, state.cancellation, [])
      state
    else
      reply_ok(from, [])
      put_thread(state, %{Map.fetch!(state.threads, thread_id) | status: :running})
    end
  end

  defp handle_workflow_op(state, from, thread_id, %Op.Parallel{funs: funs}) do
    if cancellable_blocked_by_workflow_cancellation?(state, thread_id) do
      # One entry per branch, as a scope that actually ran would produce, so
      # positional access into the partial works on every path.
      partial = List.duplicate({:error, state.cancellation}, length(funs))
      reply_cancelled(from, state.cancellation, partial)
      state
    else
      scope_id = state.next_scope_id
      parent_thread = Map.fetch!(state.threads, thread_id)

      scope = %ParallelScope{
        id: scope_id,
        parent_thread_id: thread_id,
        from: from,
        size: length(funs),
        remaining: length(funs)
      }

      state =
        state
        |> Map.put(:next_scope_id, scope_id + 1)
        |> Map.update!(:parallel_scopes, &Map.put(&1, scope_id, scope))
        |> block_thread(thread_id)

      funs
      |> Enum.with_index()
      |> Enum.reduce(state, fn {fun, index}, acc ->
        child_id = thread_id ++ [{:p, index}]

        acc
        |> spawn_thread(child_id, :parallel_branch, fun,
          parent_scope: scope_id,
          index: index,
          non_cancellable_depth: parent_thread.non_cancellable_depth
        )
        |> enqueue_ready(child_id)
      end)
    end
  end

  defp handle_workflow_op(state, from, thread_id, %Op.Phase{
         initial_state: initial_state,
         opts: opts
       }) do
    cond do
      cancellable_blocked_by_workflow_cancellation?(state, thread_id) ->
        reply_cancelled(from, state.cancellation, initial_state)
        state

      state.phase ->
        error = %RuntimeError{message: "nested phases are not supported by the Slice 2 core"}
        runtime_abort(state, error)

      true ->
        phase_id = state.next_phase_id
        phase = build_phase(phase_id, thread_id, from, initial_state, opts)

        state =
          state
          |> Map.put(:next_phase_id, phase_id + 1)
          |> Map.put(:phase, phase)
          |> block_thread(thread_id)
          |> maybe_start_phase_timer()
          |> consume_buffered_phase_signals()

        state
    end
  end

  defp handle_workflow_op(state, from, thread_id, %Op.UpdateState{fun: fun}) do
    thread = Map.fetch!(state.threads, thread_id)

    cond do
      thread.kind not in [:async_signal_handler, :async_update_handler] ->
        reply_error(from, :not_async_phase_handler)
        state

      state.phase == nil ->
        reply_error(from, :no_active_phase)
        state

      true ->
        try do
          case fun.(state.phase.state) do
            {result, new_state} ->
              phase = %{state.phase | state: new_state}
              reply_ok(from, result)
              %{state | phase: phase}

            other ->
              reply_error(from, {:invalid_update_state_return, other})
              state
          end
        rescue
          error ->
            reply_error(from, error)
            state
        catch
          kind, reason ->
            reply_error(from, {kind, reason})
            state
        end
    end
  end

  defp reply_ok(from, value), do: GenServer.reply(from, op_ok(value))
  defp reply_error(from, reason), do: GenServer.reply(from, op_error(reason))
  defp reply_cancelled(from, error), do: GenServer.reply(from, op_cancelled(error))

  defp reply_cancelled(from, error, partial),
    do: GenServer.reply(from, op_cancelled(error, partial))

  defp op_ok(value), do: {@op_reply, :ok, value}
  defp op_error(reason), do: {@op_reply, :error, reason}
  defp op_cancelled(error), do: {@op_reply, :cancelled, error}

  defp op_cancelled(error, partial), do: {@op_reply, :cancelled, error, partial}

  defp cancellable_blocked_by_workflow_cancellation?(%State{cancelled?: false}, _thread_id),
    do: false

  defp cancellable_blocked_by_workflow_cancellation?(state, thread_id) do
    thread_cancellable?(state, thread_id)
  end

  defp thread_cancellable?(state, thread_id) do
    case Map.fetch(state.threads, thread_id) do
      {:ok, %Thread{non_cancellable_depth: depth}} -> depth == 0
      :error -> true
    end
  end

  defp workflow_info(state) do
    Map.merge(state.workflow_info || %{}, %{
      workflow_id: state.workflow_id,
      workflow_type: state.workflow_type,
      run_id: state.run_id,
      timestamp: state.timestamp,
      is_replaying: state.is_replaying,
      history_length: state.history_length,
      history_size_bytes: state.history_size_bytes,
      continue_as_new_suggested: state.continue_as_new_suggested
    })
  end

  # Temporal does not carry a run's headers into its continue-as-new successor —
  # the new run's headers are exactly what the command sets. So trace context
  # dies at the first continue-as-new unless it is copied forward.
  #
  # Opt-in rather than automatic, because `headers` is part of command identity:
  # inheriting by default would change the ContinueAsNew command emitted by
  # workflows already in flight and fail their replay on upgrade. The start
  # headers come from history, so copying them is itself replay-safe.
  defp inherit_headers(%State{} = state, %Op.ContinueAsNew{opts: opts} = op) do
    case Keyword.pop(opts, :inherit_headers, false) do
      {false, opts} ->
        %{op | opts: opts}

      {true, opts} ->
        start_headers = Map.get(state.workflow_info || %{}, :headers, %{})
        %{op | opts: Keyword.put_new(opts, :headers, start_headers)}
    end
  end

  defp validate_continue_as_new_call(state, thread_id) do
    cond do
      thread_id != [] ->
        {:error,
         %RuntimeError{
           message: "continue_as_new!/2 may only be called from the root workflow thread"
         }}

      state.running != [] ->
        {:error,
         %RuntimeError{
           message: "continue_as_new!/2 may only be called by the running root workflow thread"
         }}

      live_thread_ids(state) != [[]] ->
        {:error,
         %RuntimeError{
           message:
             "continue_as_new!/2 requires the root workflow thread to be the only live workflow thread"
         }}

      map_size(state.pending) != 0 ->
        {:error,
         %RuntimeError{
           message: "continue_as_new!/2 cannot run while workflow operations are pending"
         }}

      map_size(state.parallel_scopes) != 0 ->
        {:error,
         %RuntimeError{
           message: "continue_as_new!/2 cannot run while parallel branches are active"
         }}

      state.phase != nil ->
        {:error,
         %RuntimeError{message: "continue_as_new!/2 cannot run while a workflow phase is active"}}

      true ->
        :ok
    end
  end

  defp live_thread_ids(state) do
    state.threads
    |> Enum.filter(fn {_id, thread} -> thread.status in [:ready, :running, :blocked] end)
    |> Enum.map(fn {id, _thread} -> id end)
    |> Enum.sort()
  end

  defp put_pending(state, seq, thread_id, from, op, opts \\ [])

  defp put_pending(%State{activation_failed: reason} = state, _seq, _thread_id, _from, _op, _opts)
       when not is_nil(reason),
       do: state

  defp put_pending(state, seq, thread_id, from, op, opts) do
    pending =
      opts
      |> Keyword.put(:seq, seq)
      |> Keyword.put(:thread_id, thread_id)
      |> Keyword.put(:from, from)
      |> Keyword.put(:op, op)
      |> then(&struct!(Pending, &1))

    put_in(state.pending[seq], pending)
  end

  defp block_thread(%State{activation_failed: reason} = state, _thread_id)
       when not is_nil(reason),
       do: state

  defp block_thread(state, thread_id) do
    thread = Map.fetch!(state.threads, thread_id)
    put_thread(state, %{thread | status: :blocked})
  end

  # credo:disable-for-next-line Credo.Check.Refactor.CyclomaticComplexity
  defp resolve_pending(state, seq, result) do
    case Map.pop(state.pending, seq) do
      {nil, pending} ->
        if MapSet.member?(state.cancelled_sequences, seq) do
          %{
            state
            | pending: pending,
              cancelled_sequences: MapSet.delete(state.cancelled_sequences, seq)
          }
        else
          runtime_abort(%{state | pending: pending}, %Nondeterminism{
            message: "activation resolved unknown command sequence #{inspect(seq)}",
            expected: Map.keys(state.pending),
            actual: seq
          })
        end

      {%Pending{op: %Op.ExecuteActivity{}, thread_id: thread_id, from: from}, pending} ->
        state
        |> Map.put(:pending, pending)
        |> ready_thread(thread_id, {from, op_ok(result)})

      {%Pending{op: %Op.ExecuteLocalActivity{}, thread_id: thread_id, from: from}, pending} ->
        state
        |> Map.put(:pending, pending)
        |> ready_thread(thread_id, {from, op_ok(result)})

      {%Pending{op: %Op.ExecuteChildWorkflow{}, thread_id: thread_id, from: from}, pending} ->
        state
        |> Map.put(:pending, pending)
        |> ready_thread(thread_id, {from, op_ok(result)})

      {%Pending{op: %Op.StartChildWorkflow{}, thread_id: thread_id, from: from}, pending}
      when not is_nil(thread_id) ->
        # Start failure / cancellation path — wake the starter with the
        # error. Successful start uses a different path that creates a
        # post-start pending entry with thread_id: nil.
        state
        |> Map.put(:pending, pending)
        |> ready_thread(thread_id, {from, op_ok(result)})

      {%Pending{op: %Op.SignalChildWorkflow{}, thread_id: thread_id, from: from}, pending} ->
        state
        |> Map.put(:pending, pending)
        |> ready_thread(thread_id, {from, op_ok(result)})

      {%Pending{op: %Op.CancelChildWorkflow{}, thread_id: thread_id, from: from}, pending} ->
        state
        |> Map.put(:pending, pending)
        |> ready_thread(thread_id, {from, op_ok(result)})

      {%Pending{op: %Op.Sleep{}, thread_id: thread_id, from: from}, pending} ->
        state
        |> Map.put(:pending, pending)
        |> ready_thread(thread_id, {from, op_ok(:ok)})

      {%Pending{op: {:phase_timeout, phase_id}}, pending} ->
        state
        |> Map.put(:pending, pending)
        |> fire_phase_timeout(phase_id)
    end
  end

  # Child workflow start resolution. Behaviour depends on whether the
  # parent used the blocking `execute_child_workflow/3` or the non-blocking
  # `start_child_workflow/3`.
  #
  # ExecuteChildWorkflow: success leaves pending alive (parent is still
  # waiting for completion). Failure/cancellation wake the parent.
  #
  # StartChildWorkflow: success wakes the starter with a ChildHandle and
  # the pending stays alive so an eventual AwaitChildWorkflow can claim
  # the completion. Failure/cancellation wake the starter with an error
  # and the pending is removed.
  defp resolve_child_start(state, seq, {:succeeded, run_id}) do
    case Map.fetch(state.pending, seq) do
      {:ok, %Pending{op: %Op.StartChildWorkflow{} = op, thread_id: thread_id, from: from}} ->
        workflow_id =
          Keyword.get(op.opts, :workflow_id, "child-#{seq}-#{state.run_id || "run"}")

        handle = %Temporalex.ChildHandle{
          workflow_id: workflow_id,
          run_id: run_id,
          workflow_type: op.workflow_type,
          seq: seq
        }

        # Pending stays alive (no `from` so completion resolution will cache
        # or deliver to a registered awaiter).
        updated = %Pending{
          seq: seq,
          thread_id: nil,
          from: nil,
          op: op,
          awaiter: nil,
          completion: nil
        }

        %{state | pending: Map.put(state.pending, seq, updated)}
        |> ready_thread(thread_id, {from, op_ok({:ok, handle})})

      _ ->
        # ExecuteChildWorkflow path (or unknown): keep waiting for the
        # eventual ResolveChildWorkflowExecution, matching the prior
        # blocking semantics.
        state
    end
  end

  defp resolve_child_start(state, seq, {:failed, info}) do
    failure = %Temporalex.Failure.WorkflowExecutionError{
      message: "failed to start child workflow",
      workflow_id: info[:workflow_id],
      workflow_type: info[:workflow_type],
      cause: %Temporalex.Failure.ApplicationError{
        message: "child workflow start failure: #{info[:cause]}",
        type: "ChildWorkflowStartFailed",
        retryable?: false,
        details: info[:cause]
      }
    }

    resolve_pending(state, seq, {:error, failure})
  end

  defp resolve_child_start(state, seq, {:cancelled, failure}) do
    resolve_pending(state, seq, {:cancelled, failure})
  end

  defp resolve_child_completion(state, seq, result) do
    case Map.fetch(state.pending, seq) do
      {:ok, %Pending{op: %Op.StartChildWorkflow{}, awaiter: {thread_id, from}}} ->
        # Someone is already awaiting — wake them, drop the pending.
        %{state | pending: Map.delete(state.pending, seq)}
        |> ready_thread(thread_id, {from, op_ok(result)})

      {:ok, %Pending{op: %Op.StartChildWorkflow{}} = pending} ->
        # Non-blocking start, no awaiter yet — cache the completion for a
        # future AwaitChildWorkflow call.
        updated = %{pending | completion: result}
        %{state | pending: Map.put(state.pending, seq, updated)}

      _ ->
        # ExecuteChildWorkflow blocking path — existing behaviour.
        resolve_pending(state, seq, result)
    end
  end

  defp apply_workflow_cancellation(state, reason) do
    cancellation = state.cancellation || cancellation_from_reason(reason)

    state
    |> Map.put(:cancelled?, true)
    |> Map.put(:cancellation, cancellation)
    |> mark_parallel_scopes_cancelled(cancellation)
    |> defer_phase_stop({:cancelled, cancellation})
    |> cancel_signal_waiters(cancellation)
    |> cancel_pending_operations(cancellation)
    |> maybe_complete_phase()
  end

  # Recorded now, applied after this activation's signals and updates. Tagged
  # with the phase it belongs to: a handler can stop that phase during the
  # drain and the body can open another, which a bare stop would then close.
  defp defer_phase_stop(%State{phase: nil} = state, _stop), do: state

  defp defer_phase_stop(%State{phase: %Phase{id: id}} = state, stop) do
    %{state | deferred_phase_stop: resolve_deferred_stop(state.deferred_phase_stop, {stop, id})}
  end

  # Cancellation outranks a timeout: sdk-core ships FireTimer before
  # CancelWorkflow, so first-wins would let the timer suppress the cancel and
  # send the caller down its timeout branch instead of its compensation one.
  defp resolve_deferred_stop({{:cancelled, _}, _} = existing, _new), do: existing
  defp resolve_deferred_stop(_existing, new), do: new

  defp cancel_deferred_for?(%State{deferred_phase_stop: {{:cancelled, _}, id}}, %Phase{id: id}),
    do: true

  defp cancel_deferred_for?(_state, _phase), do: false

  defp apply_deferred_phase_stop(%State{deferred_phase_stop: nil} = state), do: state

  defp apply_deferred_phase_stop(%State{deferred_phase_stop: {stop, phase_id}} = state) do
    state = %{state | deferred_phase_stop: nil}

    case state.phase do
      %Phase{id: ^phase_id} -> apply_phase_stop(state, stop)
      _ -> state
    end
  end

  defp apply_phase_stop(state, {:cancelled, cancellation}) do
    state
    |> mark_phase_cancelled(cancellation)
    |> maybe_complete_phase()
  end

  defp apply_phase_stop(state, :timeout), do: stop_phase(state, :timeout)

  defp cancellation_from_reason(%Temporalex.Failure.CancelledError{} = cancellation),
    do: cancellation

  defp cancellation_from_reason(nil), do: Temporalex.Failure.cancelled()

  defp cancellation_from_reason(reason) when is_binary(reason) do
    Temporalex.Failure.cancelled(reason)
  end

  defp cancellation_from_reason(reason) do
    Temporalex.Failure.cancelled("cancelled", details: List.wrap(reason))
  end

  defp mark_parallel_scopes_cancelled(state, cancellation) do
    parallel_scopes =
      Map.new(state.parallel_scopes, fn {id, scope} ->
        scope =
          if thread_cancellable?(state, scope.parent_thread_id) do
            %{scope | cancellation: scope.cancellation || cancellation}
          else
            scope
          end

        {id, scope}
      end)

    %{state | parallel_scopes: parallel_scopes}
  end

  defp mark_phase_cancelled(%State{phase: nil} = state, _cancellation), do: state

  defp mark_phase_cancelled(%State{phase: %Phase{} = phase} = state, cancellation) do
    if thread_cancellable?(state, phase.owner_thread_id) do
      state = reject_queued_phase_updates(state, cancellation)
      warn_abandoned_phase_signals(state, %{state.phase | result: {:cancelled, cancellation}})

      phase = %{
        state.phase
        | queue: :queue.new(),
          stopping?: true,
          result: {:cancelled, cancellation},
          cancellation: cancellation
      }

      %{state | phase: phase}
    else
      state
    end
  end

  defp reject_queued_phase_updates(%State{phase: %Phase{} = phase} = state, cancellation) do
    updates =
      phase.queue
      |> :queue.to_list()
      |> Enum.filter(fn
        {:update, _name, _args, _headers, _protocol_instance_id, _handler} -> true
        _message -> false
      end)

    Enum.reduce(updates, state, fn
      {:update, _name, _args, _headers, protocol_instance_id, _handler}, acc ->
        append_command(acc, %Command.RespondToUpdate{
          protocol_instance_id: protocol_instance_id,
          response: {:rejected, cancellation}
        })
    end)
  end

  defp cancel_signal_waiters(state, cancellation) do
    waiters =
      state.signal_waiters
      |> Enum.flat_map(fn {_name, queue} -> :queue.to_list(queue) end)
      |> Enum.filter(fn waiter -> thread_cancellable?(state, waiter.thread_id) end)

    state =
      Enum.reduce(waiters, state, fn waiter, acc ->
        ready_thread(acc, waiter.thread_id, {waiter.from, op_cancelled(cancellation)})
      end)

    signal_waiters =
      Map.new(state.signal_waiters, fn {name, queue} ->
        queue =
          queue
          |> :queue.to_list()
          |> Enum.reject(fn waiter -> thread_cancellable?(state, waiter.thread_id) end)
          |> :queue.from_list()

        {name, queue}
      end)
      |> Enum.reject(fn {_name, queue} -> :queue.is_empty(queue) end)
      |> Map.new()

    %{state | signal_waiters: signal_waiters}
  end

  defp cancel_pending_operations(state, cancellation) do
    state.pending
    |> Map.keys()
    |> Enum.sort()
    |> Enum.reduce(state, fn seq, acc ->
      case Map.fetch(acc.pending, seq) do
        {:ok, %Pending{} = pending} ->
          cancel_pending_operation(acc, pending, cancellation)

        :error ->
          acc
      end
    end)
  end

  defp cancel_pending_operation(state, %Pending{} = pending, cancellation) do
    if thread_cancellable?(state, pending.thread_id) do
      do_cancel_pending_operation(state, pending, cancellation)
    else
      state
    end
  end

  defp do_cancel_pending_operation(state, %Pending{op: %Op.Sleep{}} = pending, cancellation) do
    state
    |> delete_pending(pending.seq)
    |> tombstone_sequence(pending.seq)
    |> append_command(%Command.CancelTimer{seq: pending.seq})
    |> ready_thread(pending.thread_id, {pending.from, op_cancelled(cancellation)})
  end

  defp do_cancel_pending_operation(
         state,
         %Pending{op: %Op.ExecuteActivity{}, cancel_requested?: false} = pending,
         cancellation
       ) do
    case pending.cancellation_type do
      :wait_cancellation_completed ->
        state = put_in(state.pending[pending.seq], %{pending | cancel_requested?: true})
        append_command(state, %Command.RequestCancelActivity{seq: pending.seq})

      :try_cancel ->
        state
        |> delete_pending(pending.seq)
        |> tombstone_sequence(pending.seq)
        |> append_command(%Command.RequestCancelActivity{seq: pending.seq})
        |> ready_thread(pending.thread_id, {pending.from, op_cancelled(cancellation)})

      :abandon ->
        state
        |> delete_pending(pending.seq)
        |> tombstone_sequence(pending.seq)
        |> ready_thread(pending.thread_id, {pending.from, op_cancelled(cancellation)})
    end
  end

  defp do_cancel_pending_operation(
         state,
         %Pending{op: %Op.ExecuteActivity{}} = _pending,
         _cancellation
       ) do
    state
  end

  defp do_cancel_pending_operation(
         %State{phase: %Phase{} = phase} = state,
         %Pending{op: {:phase_timeout, phase_id}} = pending,
         _cancellation
       )
       when phase.id == phase_id do
    phase = %{phase | timer_cancelled?: true}

    state
    |> Map.put(:phase, phase)
    |> delete_pending(pending.seq)
    |> tombstone_sequence(pending.seq)
    |> append_command(%Command.CancelTimer{seq: pending.seq})
  end

  defp do_cancel_pending_operation(state, _pending, _cancellation), do: state

  defp delete_pending(state, seq) do
    %{state | pending: Map.delete(state.pending, seq)}
  end

  defp tombstone_sequence(state, seq) do
    %{state | cancelled_sequences: MapSet.put(state.cancelled_sequences, seq)}
  end

  defp receive_signal(state, %Job.SignalReceived{} = signal) do
    cond do
      phase_accepts_signal?(state.phase, signal.name) ->
        enqueue_phase_message(
          state,
          {:signal, signal.name, signal.args, signal.headers, signal.identity}
        )

      has_signal_waiter?(state, signal.name) ->
        resolve_signal_waiter(state, signal.name, signal.args)

      true ->
        %{state | signal_buffer: state.signal_buffer ++ [signal]}
    end
  end

  defp has_signal_waiter?(state, name) do
    case Map.get(state.signal_waiters, name) do
      nil -> false
      queue -> not :queue.is_empty(queue)
    end
  end

  defp resolve_signal_waiter(state, name, args) do
    {queue, waiter} =
      state.signal_waiters
      |> Map.fetch!(name)
      |> :queue.out()
      |> case do
        {{:value, waiter}, queue} -> {queue, waiter}
      end

    signal_waiters =
      if :queue.is_empty(queue) do
        Map.delete(state.signal_waiters, name)
      else
        Map.put(state.signal_waiters, name, queue)
      end

    state
    |> Map.put(:signal_waiters, signal_waiters)
    |> ready_thread(waiter.thread_id, {waiter.from, op_ok(args)})
  end

  defp pop_buffered_signal(buffer, name) do
    {before_match, rest} = Enum.split_while(buffer, fn signal -> signal.name != name end)

    case rest do
      [%Job.SignalReceived{args: args} | after_match] -> {:ok, args, before_match ++ after_match}
      [] -> :error
    end
  end

  defp receive_update(state, %Job.UpdateReceived{} = update) do
    # A deferred cancel counts as stopping here, unlike for a signal. Accepting
    # would enqueue the update, and a queued update is rejected when the phase
    # is cancelled — an accepted update may only be completed, never rejected,
    # and the server fails the workflow task for the pair. Rejecting up front
    # is the response the caller got before the stop was deferred.
    with %Phase{} = phase <- state.phase,
         {:ok, handler, validator} <- update_handler(phase, update.name),
         false <- phase.stopping? or cancel_deferred_for?(state, phase) do
      case validate_update(update, validator, phase.state) do
        :ok ->
          state
          |> append_command(%Command.RespondToUpdate{
            protocol_instance_id: update.protocol_instance_id,
            response: :accepted
          })
          |> enqueue_phase_message(
            {:update, update.name, update.args, update.headers, update.protocol_instance_id,
             handler}
          )

        {:error, reason} ->
          append_command(state, %Command.RespondToUpdate{
            protocol_instance_id: update.protocol_instance_id,
            response: {:rejected, reason}
          })
      end
    else
      true ->
        reject_update_after_phase_stopped(state, update)

      _ ->
        reject_update_not_accepted(state, update)
    end
  end

  defp reject_update_after_phase_stopped(
         %State{phase: %Phase{cancellation: %Temporalex.Failure.CancelledError{} = cancellation}} =
           state,
         update
       ) do
    append_command(state, %Command.RespondToUpdate{
      protocol_instance_id: update.protocol_instance_id,
      response: {:rejected, cancellation}
    })
  end

  defp reject_update_after_phase_stopped(state, update) do
    reject_update_not_accepted(state, update)
  end

  defp reject_update_not_accepted(state, update) do
    append_command(state, %Command.RespondToUpdate{
      protocol_instance_id: update.protocol_instance_id,
      response: {:rejected, {:not_accepting_update, update.name}}
    })
  end

  defp validate_update(%Job.UpdateReceived{run_validator: false}, _validator, _state), do: :ok
  defp validate_update(_update, nil, _state), do: :ok

  defp validate_update(update, validator, state) do
    case validator.(update.args, state) do
      :ok -> :ok
      {:error, reason} -> {:error, reason}
      other -> {:error, {:invalid_validator_return, other}}
    end
  rescue
    error -> {:error, error}
  catch
    kind, reason -> {:error, {kind, reason}}
  end

  defp respond_to_query(%Job.QueryReceived{} = query, state) do
    result =
      try do
        case state.workflow_module.handle_query(
               query.query_type,
               query.args,
               state.published_state
             ) do
          {:reply, value} -> {:ok, value}
          {:error, reason} -> {:error, reason}
          other -> {:error, {:invalid_query_return, other}}
        end
      rescue
        error -> {:error, error}
      catch
        kind, reason -> {:error, {kind, reason}}
      end

    append_command(state, %Command.RespondToQuery{query_id: query.query_id, result: result})
  end

  defp build_phase(phase_id, owner_thread_id, from, initial_state, opts) do
    %Phase{
      id: phase_id,
      owner_thread_id: owner_thread_id,
      from: from,
      state: initial_state,
      signal_handlers: Keyword.get(opts, :signal, %{}),
      update_handlers: Keyword.get(opts, :update, %{}),
      timeout_ms: Keyword.get(opts, :timeout)
    }
  end

  defp maybe_start_phase_timer(%State{phase: %Phase{timeout_ms: nil}} = state), do: state

  defp maybe_start_phase_timer(%State{phase: %Phase{} = phase} = state) do
    seq = state.next_seq

    command = %Command.StartTimer{
      seq: seq,
      thread_id: phase.owner_thread_id,
      duration_ms: phase.timeout_ms
    }

    phase = %{phase | timeout_seq: seq}

    state
    |> Map.put(:phase, phase)
    |> append_command(command)
    |> put_pending(seq, phase.owner_thread_id, nil, {:phase_timeout, phase.id})
    |> Map.update!(:next_seq, &(&1 + 1))
  end

  defp consume_buffered_phase_signals(%State{phase: nil} = state), do: state

  defp consume_buffered_phase_signals(%State{phase: phase} = state) do
    {matching, remaining} =
      Enum.split_with(state.signal_buffer, fn signal ->
        phase_accepts_signal?(phase, signal.name)
      end)

    Enum.reduce(matching, %{state | signal_buffer: remaining}, fn signal, acc ->
      enqueue_phase_message(
        acc,
        {:signal, signal.name, signal.args, signal.headers, signal.identity}
      )
    end)
  end

  defp phase_accepts_signal?(%Phase{stopping?: false} = phase, name) do
    Map.has_key?(phase.signal_handlers, name)
  end

  defp phase_accepts_signal?(_phase, _name), do: false

  defp enqueue_phase_message(%State{phase: %Phase{} = phase} = state, message) do
    phase = %{phase | queue: :queue.in(message, phase.queue)}
    %{state | phase: phase}
  end

  defp maybe_dispatch_phase(%State{phase: nil} = state), do: state

  defp maybe_dispatch_phase(%State{phase: %Phase{stopping?: true}} = state) do
    maybe_complete_phase(state)
  end

  defp maybe_dispatch_phase(%State{phase: %Phase{active_dispatch: nil} = phase} = state) do
    case :queue.out(phase.queue) do
      {{:value, message}, queue} ->
        phase = %{phase | queue: queue}
        state = %{state | phase: phase}
        spawn_phase_dispatch(state, message)

      {:empty, _queue} ->
        state
    end
  end

  defp maybe_dispatch_phase(state), do: state

  defp spawn_phase_dispatch(%State{phase: phase} = state, message) do
    dispatch_id = phase.owner_thread_id ++ [{:h, phase.dispatch_counter}]

    {fun, update_protocol_instance_id, signal_name} =
      case message do
        {:signal, name, args, _headers, _identity} ->
          handler = Map.fetch!(phase.signal_handlers, name)
          {fn -> handler.(args, phase.state) end, nil, name}

        {:update, _name, args, _headers, protocol_instance_id, handler} ->
          {fn -> handler.(args, phase.state) end, protocol_instance_id, nil}
      end

    phase = %{phase | active_dispatch: dispatch_id, dispatch_counter: phase.dispatch_counter + 1}

    state
    |> Map.put(:phase, phase)
    |> spawn_thread(dispatch_id, :phase_dispatch, fun,
      phase_id: phase.id,
      update_protocol_instance_id: update_protocol_instance_id,
      signal_name: signal_name,
      non_cancellable_depth:
        Map.fetch!(state.threads, phase.owner_thread_id).non_cancellable_depth
    )
    |> enqueue_ready(dispatch_id)
  end

  defp update_handler(%Phase{} = phase, name) do
    case Map.fetch(phase.update_handlers, name) do
      {:ok, {handler, opts}} when is_function(handler, 2) and is_list(opts) ->
        {:ok, handler, Keyword.get(opts, :validator)}

      {:ok, handler} when is_function(handler, 2) ->
        {:ok, handler, nil}

      :error ->
        :error
    end
  end

  defp fire_phase_timeout(%State{phase: %Phase{id: phase_id} = phase} = state, phase_id) do
    %{state | phase: %{phase | timeout_fired?: true}}
    |> defer_phase_stop(:timeout)
  end

  defp fire_phase_timeout(state, _phase_id), do: state

  defp complete_thread(state, thread_id, result) do
    thread = Map.fetch!(state.threads, thread_id)

    state = put_thread(state, %{thread | status: :done, result: result})

    case thread.kind do
      :root ->
        complete_root_thread(state, result)

      :parallel_branch ->
        complete_parallel_branch(state, thread, result)

      :phase_dispatch ->
        complete_phase_dispatch(state, thread, result)

      :async_signal_handler ->
        complete_async_signal(state, thread)

      :async_update_handler ->
        complete_async_update(state, thread, {:completed, result})
    end
  end

  defp fail_thread(state, thread_id, reason) do
    thread = Map.fetch!(state.threads, thread_id)
    state = put_thread(state, %{thread | status: :failed, error: reason})
    :ok = log_failed_signal_handler(state, thread, reason)

    # Unwrap raised exceptions so callers (root → Rust encoder, parallel
    # branch → result list, phase handler → update response) see the
    # underlying exception struct rather than an internal
    # `{:exception, struct, stacktrace}` tuple. Bare values pass through
    # unchanged.
    unwrapped =
      case reason do
        {:exception, %_{__exception__: true} = err, _stack} -> err
        other -> other
      end

    case thread.kind do
      :root ->
        fail_root_thread(state, reason, unwrapped)

      :parallel_branch ->
        # Parallel branch results are consumed by workflow code. Structured
        # Temporalex.Failure.* causes are surfaced bare; generic exceptions keep
        # their `{:exception, struct, stacktrace}` envelope so branch handlers
        # retain the stacktrace for diagnosis.
        complete_parallel_branch(state, thread, {:error, branch_failure_reason(reason)})

      :phase_dispatch ->
        fail_phase_dispatch(state, thread, unwrapped)

      :async_signal_handler ->
        complete_async_signal(state, thread)

      :async_update_handler ->
        complete_async_update(state, thread, {:rejected, unwrapped})
    end
  end

  defp log_failed_signal_handler(%State{is_replaying: true}, _thread, _reason), do: :ok

  defp log_failed_signal_handler(_state, %Thread{signal_name: nil}, _reason), do: :ok

  defp log_failed_signal_handler(
         _state,
         _thread,
         {:exception, %Temporalex.Failure.CancelledError{}, _stack}
       ),
       do: :ok

  defp log_failed_signal_handler(state, %Thread{signal_name: name}, {kind, reason, stack}) do
    Logger.error(
      "signal handler for #{inspect(name)} failed, so the signal is dropped\n" <>
        Exception.format(erlang_kind(kind), reason, stack),
      workflow_id: state.workflow_id,
      run_id: state.run_id,
      signal_name: name
    )
  end

  defp erlang_kind(:exception), do: :error
  defp erlang_kind(kind), do: kind

  defp fail_root_thread(state, reason, unwrapped) do
    case unwrap_cancelled_failure(reason) do
      {:ok, cancellation} ->
        append_command(state, %Command.CancelWorkflow{reason: cancellation})

      :error ->
        # Root failures surface as the underlying struct (bare exception or
        # structured Temporalex.Failure) so the Rust encoder can map them to
        # the right Temporal Failure variant.
        append_command(state, %Command.FailWorkflow{
          reason: Temporalex.Failure.normalize(unwrapped)
        })
    end
  end

  defp branch_failure_reason(reason) do
    case unwrap_structured_failure(reason) do
      {:ok, failure} -> failure
      :error -> reason
    end
  end

  @failure_structs [
    Temporalex.Failure.ApplicationError,
    Temporalex.Failure.CancelledError,
    Temporalex.Failure.TimeoutError,
    Temporalex.Failure.ActivityError,
    Temporalex.Failure.WorkflowExecutionError,
    Temporalex.Failure.UnknownError
  ]

  defp unwrap_structured_failure({:exception, %mod{} = error, _stack})
       when mod in @failure_structs,
       do: {:ok, error}

  defp unwrap_structured_failure(_reason), do: :error

  defp unwrap_cancelled_failure(
         {:exception, %Temporalex.Failure.CancelledError{} = error, _stack}
       ),
       do: {:ok, error}

  defp unwrap_cancelled_failure(_reason), do: :error

  defp complete_root_thread(state, {:ok, result}) do
    append_command(state, %Command.CompleteWorkflow{result: result})
  end

  defp complete_root_thread(state, {:error, reason}) do
    append_command(state, %Command.FailWorkflow{reason: Temporalex.Failure.normalize(reason)})
  end

  defp complete_root_thread(state, {:cancelled, reason}) do
    append_command(state, %Command.CancelWorkflow{reason: cancellation_from_reason(reason)})
  end

  defp complete_root_thread(state, {:continue_as_new, input}) do
    append_command(state, %Command.ContinueAsNew{input: input})
  end

  defp complete_root_thread(state, other) do
    append_command(state, %Command.FailWorkflow{reason: {:unsupported_workflow_return, other}})
  end

  defp complete_parallel_branch(state, thread, result) do
    scope = Map.fetch!(state.parallel_scopes, thread.parent_scope)
    results = Map.put(scope.results, thread.index, result)
    remaining = scope.remaining - 1
    scope = %{scope | results: results, remaining: remaining}

    state = put_in(state.parallel_scopes[scope.id], scope)

    if remaining == 0 do
      ordered = Enum.map(0..(scope.size - 1), &Map.fetch!(results, &1))

      result =
        case scope.cancellation do
          %Temporalex.Failure.CancelledError{} = cancellation ->
            op_cancelled(cancellation, ordered)

          nil ->
            op_ok(ordered)
        end

      state
      |> Map.update!(:parallel_scopes, &Map.delete(&1, scope.id))
      |> ready_thread(scope.parent_thread_id, {scope.from, result})
    else
      state
    end
  end

  defp complete_phase_dispatch(%State{phase: %Phase{} = phase} = state, thread, result) do
    phase = %{phase | active_dispatch: nil}
    state = %{state | phase: phase}

    state =
      if thread.signal_name do
        apply_signal_handler_result(state, thread, result)
      else
        apply_update_handler_result(state, thread, result)
      end

    state
    |> maybe_dispatch_phase()
    |> maybe_complete_phase()
  end

  defp fail_phase_dispatch(%State{phase: %Phase{} = phase} = state, thread, reason) do
    phase = %{phase | active_dispatch: nil}
    state = %{state | phase: phase}

    state =
      if thread.signal_name do
        state
      else
        append_command(state, %Command.RespondToUpdate{
          protocol_instance_id: thread.update_protocol_instance_id,
          response: {:rejected, reason}
        })
      end

    state
    |> maybe_dispatch_phase()
    |> maybe_complete_phase()
  end

  defp apply_signal_handler_result(state, _thread, {:noreply, new_state}) do
    put_phase_state(state, new_state)
  end

  defp apply_signal_handler_result(state, _thread, {:stop, new_state}) do
    state
    |> put_phase_state(new_state)
    |> stop_phase(:stop)
  end

  defp apply_signal_handler_result(state, thread, {:async, fun, new_state})
       when is_function(fun) do
    state
    |> put_phase_state(new_state)
    |> spawn_async_handler(thread, fun, :async_signal_handler)
  end

  defp apply_signal_handler_result(state, _thread, other) do
    put_phase_state(state, {:invalid_signal_handler_return, other})
  end

  defp apply_update_handler_result(state, thread, {:reply, response, new_state}) do
    state
    |> append_command(%Command.RespondToUpdate{
      protocol_instance_id: thread.update_protocol_instance_id,
      response: {:completed, response}
    })
    |> put_phase_state(new_state)
  end

  defp apply_update_handler_result(state, thread, {:stop, response, new_state}) do
    state
    |> append_command(%Command.RespondToUpdate{
      protocol_instance_id: thread.update_protocol_instance_id,
      response: {:completed, response}
    })
    |> put_phase_state(new_state)
    |> stop_phase(:stop)
  end

  defp apply_update_handler_result(state, thread, {:async, fun, new_state})
       when is_function(fun) do
    state
    |> put_phase_state(new_state)
    |> spawn_async_handler(thread, fun, :async_update_handler, thread.update_protocol_instance_id)
  end

  defp apply_update_handler_result(state, thread, other) do
    append_command(state, %Command.RespondToUpdate{
      protocol_instance_id: thread.update_protocol_instance_id,
      response: {:rejected, {:invalid_update_handler_return, other}}
    })
  end

  defp put_phase_state(%State{phase: %Phase{} = phase} = state, new_state) do
    %{state | phase: %{phase | state: new_state}}
  end

  defp spawn_async_handler(state, dispatch_thread, fun, kind, protocol_instance_id \\ nil) do
    phase = state.phase
    async_id = dispatch_thread.id ++ [{:a, 0}]
    phase_state = phase.state

    async_fun = fn ->
      case :erlang.fun_info(fun, :arity) do
        {:arity, 0} -> fun.()
        {:arity, 1} -> fun.(phase_state)
      end
    end

    phase = %{phase | async_threads: MapSet.put(phase.async_threads, async_id)}

    state
    |> Map.put(:phase, phase)
    |> spawn_thread(async_id, kind, async_fun,
      phase_id: phase.id,
      update_protocol_instance_id: protocol_instance_id,
      signal_name: dispatch_thread.signal_name,
      non_cancellable_depth: dispatch_thread.non_cancellable_depth
    )
    |> enqueue_ready(async_id)
  end

  defp complete_async_signal(%State{phase: nil} = state, _thread), do: state

  defp complete_async_signal(%State{phase: phase} = state, thread) do
    phase = %{phase | async_threads: MapSet.delete(phase.async_threads, thread.id)}

    %{state | phase: phase}
    |> maybe_dispatch_phase()
    |> maybe_complete_phase()
  end

  defp complete_async_update(%State{phase: nil} = state, _thread, _response), do: state

  defp complete_async_update(%State{phase: phase} = state, thread, response) do
    state =
      append_command(state, %Command.RespondToUpdate{
        protocol_instance_id: thread.update_protocol_instance_id,
        response: response
      })

    phase = %{state.phase | async_threads: MapSet.delete(phase.async_threads, thread.id)}

    %{state | phase: phase}
    |> maybe_dispatch_phase()
    |> maybe_complete_phase()
  end

  defp stop_phase(%State{phase: %Phase{}} = state, result) do
    state = maybe_cancel_phase_timer(state)
    phase = %{state.phase | stopping?: true, result: result}

    %{state | phase: phase}
    |> maybe_complete_phase()
  end

  defp maybe_cancel_phase_timer(%State{phase: %Phase{timeout_seq: nil}} = state), do: state

  defp maybe_cancel_phase_timer(%State{phase: %Phase{timeout_fired?: true}} = state), do: state

  defp maybe_cancel_phase_timer(%State{phase: %Phase{timer_cancelled?: true}} = state), do: state

  defp maybe_cancel_phase_timer(%State{phase: %Phase{} = phase} = state) do
    phase = %{phase | timer_cancelled?: true}
    state = %{state | phase: phase}

    pending =
      case phase.timeout_seq do
        nil -> state.pending
        seq -> Map.delete(state.pending, seq)
      end

    state
    |> Map.put(:pending, pending)
    |> append_command(%Command.CancelTimer{seq: phase.timeout_seq})
  end

  defp maybe_complete_phase(%State{phase: nil} = state), do: state

  defp maybe_complete_phase(%State{phase: %Phase{stopping?: false}} = state), do: state

  defp maybe_complete_phase(%State{phase: %Phase{active_dispatch: active_dispatch}} = state)
       when active_dispatch != nil,
       do: state

  defp maybe_complete_phase(%State{phase: %Phase{} = phase} = state) do
    if MapSet.size(phase.async_threads) == 0 do
      warn_abandoned_phase_signals(state, phase)
      result = phase_completion_result(phase)

      state
      |> Map.put(:phase, nil)
      |> ready_thread(phase.owner_thread_id, {phase.from, result})
    else
      state
    end
  end

  # A phase stops with messages still queued when a handler was mid-flight, or
  # when a stop and a message land in the same activation. Queued updates are
  # rejected back to their caller; a signal has no reply channel, so the only
  # honest thing left is to say so. Matches WARN_AND_ABANDON in the TypeScript
  # and Python SDKs, which warn by default when a handler does not finish.
  defp warn_abandoned_phase_signals(%State{is_replaying: true}, _phase), do: :ok

  defp warn_abandoned_phase_signals(%State{} = state, %Phase{} = phase) do
    case abandoned_signal_names(phase.queue) do
      [] ->
        :ok

      names ->
        Logger.warning(
          "phase abandoned #{length(names)} undispatched signal(s): #{Enum.join(names, ", ")}",
          workflow_id: state.workflow_id,
          run_id: state.run_id,
          phase_result: phase_result_kind(phase)
        )
    end
  end

  defp abandoned_signal_names(queue) do
    queue
    |> :queue.to_list()
    |> Enum.flat_map(fn
      {:signal, name, _args, _headers, _identity} -> [name]
      _ -> []
    end)
  end

  defp phase_result_kind(%Phase{result: {:cancelled, _}}), do: :cancelled
  defp phase_result_kind(%Phase{result: result}), do: result

  defp phase_completion_result(%Phase{result: {:cancelled, cancellation}, state: state}),
    do: op_cancelled(cancellation, state)

  defp phase_completion_result(%Phase{result: :timeout, state: state}),
    do: op_ok({:timeout, state})

  defp phase_completion_result(%Phase{state: state}), do: op_ok(state)

  defp spawn_thread(state, thread_id, kind, fun, opts \\ []) do
    executor = self()
    phase_id = Keyword.get(opts, :phase_id)

    handler_mode =
      if kind in [:async_signal_handler, :async_update_handler], do: :async, else: nil

    pid =
      spawn_link(fn ->
        API.install_context(%Context{
          executor: executor,
          thread_id: thread_id,
          phase_id: phase_id,
          handler_mode: handler_mode
        })

        receive do
          {:temporalex_run, ^thread_id} ->
            run_thread_fun(executor, thread_id, fun)
        end
      end)

    thread = %Thread{
      id: thread_id,
      pid: pid,
      status: :ready,
      kind: kind,
      parent_scope: Keyword.get(opts, :parent_scope),
      index: Keyword.get(opts, :index),
      phase_id: phase_id,
      update_protocol_instance_id: Keyword.get(opts, :update_protocol_instance_id),
      signal_name: Keyword.get(opts, :signal_name),
      non_cancellable_depth: Keyword.get(opts, :non_cancellable_depth, 0)
    }

    state
    |> put_thread(thread)
    |> trace_thread(thread)
  end

  defp run_thread_fun(executor, thread_id, fun) do
    send(executor, {:temporalex_thread_completed, thread_id, fun.()})
  rescue
    error ->
      send(
        executor,
        {:temporalex_thread_failed, thread_id, {:exception, error, __STACKTRACE__}}
      )
  catch
    kind, reason ->
      send(executor, {:temporalex_thread_failed, thread_id, {kind, reason, __STACKTRACE__}})
  end

  defp put_thread(state, %Thread{} = thread) do
    put_in(state.threads[thread.id], thread)
  end

  defp ready_thread(%State{activation_failed: reason} = state, _thread_id, _resume)
       when not is_nil(reason),
       do: state

  defp ready_thread(state, thread_id, resume) do
    thread = Map.fetch!(state.threads, thread_id)

    state
    |> put_thread(%{thread | status: :ready, resume: resume})
    |> enqueue_ready(thread_id)
  end

  defp enqueue_ready(%State{in_round?: true} = state, thread_id) do
    %{state | next_round: [thread_id | state.next_round]}
  end

  defp enqueue_ready(state, _thread_id), do: state

  defp append_command(%State{activation_failed: nil} = state, command) do
    append_command_open(state, command)
  end

  defp append_command(state, _command), do: state

  defp append_command_open(state, command) do
    state = %{state | commands: state.commands ++ [command]}

    case state.expected_commands do
      nil ->
        state

      expected_commands ->
        expected = Enum.at(expected_commands, state.expected_index)

        cond do
          expected == nil ->
            runtime_abort(
              state,
              Nondeterminism.exception(
                message: "extra replay command",
                expected: nil,
                actual: command
              )
            )

          command_identity(expected) == command_identity(command) ->
            %{state | expected_index: state.expected_index + 1}

          true ->
            runtime_abort(
              state,
              Nondeterminism.exception(
                message: "replay command mismatch",
                expected: expected,
                actual: command
              )
            )
        end
    end
  end

  defp command_identity(%Command.ScheduleActivity{} = command) do
    {:schedule_activity, command.seq, command.thread_id, command.activity_id, command.type,
     command.task_queue, command.input, command.headers, command.schedule_to_close_timeout_ms,
     command.schedule_to_start_timeout_ms, command.start_to_close_timeout_ms,
     command.heartbeat_timeout_ms, command.retry_policy, command.cancellation_type,
     command.do_not_eagerly_execute}
  end

  defp command_identity(%Command.StartTimer{} = command) do
    {:start_timer, command.seq, command.thread_id, command.duration_ms}
  end

  defp command_identity(%Command.CancelTimer{} = command), do: {:cancel_timer, command.seq}

  defp command_identity(%Command.RequestCancelActivity{} = command),
    do: {:request_cancel_activity, command.seq}

  defp command_identity(%Command.CompleteWorkflow{} = command),
    do: {:complete_workflow, command.result}

  defp command_identity(%Command.FailWorkflow{} = command), do: {:fail_workflow, command.reason}

  defp command_identity(%Command.ContinueAsNew{} = command) do
    {:continue_as_new, command.input, command.workflow_type, command.task_queue,
     command.workflow_run_timeout_ms, command.workflow_task_timeout_ms, command.memo,
     command.headers, command.search_attributes, command.retry_policy, command.versioning_intent,
     command.initial_versioning_behavior}
  end

  defp command_identity(%Command.CancelWorkflow{} = command),
    do: {:cancel_workflow, command.reason}

  defp command_identity(%Command.RespondToUpdate{} = command),
    do: {:respond_update, command.protocol_instance_id, command.response}

  defp command_identity(%Command.RespondToQuery{} = command),
    do: {:respond_query, command.query_id, command.result}

  defp command_identity(%Command.UpsertSearchAttributes{} = command),
    do: {:upsert_search_attributes, command.attrs}

  defp command_identity(%Command.UpsertMemo{} = command),
    do: {:upsert_memo, command.memo}

  defp command_identity(command), do: command

  defp maybe_abort_missing_replay_commands(
         %State{activation_failed: nil, expected_commands: expected_commands} = state
       )
       when is_list(expected_commands) do
    if state.expected_index == length(expected_commands) do
      state
    else
      expected = Enum.at(expected_commands, state.expected_index)

      runtime_abort(
        state,
        Nondeterminism.exception(
          message: "missing replay command",
          expected: expected,
          actual: nil
        )
      )
    end
  end

  defp maybe_abort_missing_replay_commands(state), do: state

  defp runtime_abort(state, reason) do
    state
    |> fail_activation(reason)
    |> teardown_threads()
  end

  defp fail_activation(state, reason) do
    %{state | activation_failed: reason}
  end

  defp completion_from_state(%State{activation_failed: nil} = state) do
    completion_from_state_open(state)
  end

  defp completion_from_state(%State{activation_failed: reason} = state) do
    %Completion{
      run_id: state.run_id,
      status: {:failed, reason, force_cause: failure_cause(reason)}
    }
  end

  defp completion_from_state_open(state) do
    %Completion{run_id: state.run_id, status: {:ok, state.commands}}
  end

  defp failure_cause(%Nondeterminism{}), do: :non_deterministic_error
  defp failure_cause(%SchedulerViolation{}), do: :workflow_task_failed
  defp failure_cause(_reason), do: :workflow_task_failed

  defp checkpoint_trace_guard(%State{trace_guard: nil} = state, _thread_id), do: state

  defp checkpoint_trace_guard(state, thread_id) do
    with {:ok, %Thread{pid: pid}} <- Map.fetch(state.threads, thread_id),
         %TraceViolation{} = violation <- TraceGuard.checkpoint(state.trace_guard, pid) do
      apply_trace_violation(state, violation)
    else
      _ -> state
    end
  end

  defp apply_trace_violation(%State{safe_mode: :warn} = state, %TraceViolation{} = violation) do
    Logger.warning(Exception.message(violation))
    state
  end

  defp apply_trace_violation(%State{safe_mode: :fail} = state, %TraceViolation{} = violation) do
    runtime_abort(state, violation)
  end

  defp apply_trace_violation(state, _violation), do: state

  defp handle_thread_exit(%State{activation_failed: reason} = state, _pid, _reason)
       when not is_nil(reason),
       do: state

  defp handle_thread_exit(state, pid, reason) do
    case Enum.find(state.threads, fn {_id, thread} -> thread.pid == pid end) do
      nil ->
        state

      {_id, %Thread{status: status}} when status in [:done, :failed] ->
        state

      {thread_id, _thread} when reason == :normal ->
        runtime_abort(
          state,
          %RuntimeError{message: "workflow thread #{inspect(thread_id)} exited before reporting"}
        )

      {thread_id, _thread} ->
        runtime_abort(
          state,
          %RuntimeError{
            message:
              "workflow thread #{inspect(thread_id)} exited unexpectedly: #{inspect(reason)}"
          }
        )
    end
  end

  defp teardown_threads(state) do
    untrace_all(state.trace_guard)

    Enum.each(state.threads, fn {_id, thread} ->
      if is_pid(thread.pid) and Process.alive?(thread.pid) do
        Process.exit(thread.pid, :kill)
      end
    end)

    %{
      state
      | threads: %{},
        pending: %{},
        signal_waiters: %{},
        phase: nil,
        parallel_scopes: %{},
        running: nil,
        current_round: [],
        next_round: [],
        in_round?: false
    }
  end

  defp trace_thread(%State{trace_guard: nil} = state, _thread), do: state

  defp trace_thread(state, %Thread{} = thread) do
    case TraceGuard.trace_thread(state.trace_guard, thread.pid, thread.id) do
      :ok ->
        state

      {:error, reason} ->
        runtime_abort(
          state,
          %RuntimeError{
            message: "failed to trace workflow thread #{inspect(thread.id)}: #{inspect(reason)}"
          }
        )
    end
  catch
    :exit, reason ->
      runtime_abort(
        state,
        %RuntimeError{
          message: "failed to trace workflow thread #{inspect(thread.id)}: #{inspect(reason)}"
        }
      )
  end

  defp untrace_all(nil), do: :ok

  defp untrace_all(trace_guard) do
    TraceGuard.untrace_all(trace_guard)
  catch
    :exit, _reason -> :ok
  end

  defp normalize_safe_mode(value) when value in [nil, false, :off], do: :off
  defp normalize_safe_mode(value) when value in [true, :fail, :safe], do: :fail
  defp normalize_safe_mode(:warn), do: :warn

  defp normalize_safe_mode(other) do
    raise ArgumentError, "invalid workflow safe mode #{inspect(other)}"
  end

  defp start_trace_guard(:off), do: {:ok, nil}

  defp start_trace_guard(_safe_mode) do
    if TraceGuard.available?() do
      TraceGuard.start_link(executor: self())
    else
      {:error, :trace_sessions_unavailable}
    end
  end

  @u64_mask 0xFFFFFFFFFFFFFFFF
  @float_denominator 9_007_199_254_740_992

  defp next_random_float(seed) do
    seed = next_random_seed(seed)
    mantissa = bsr(seed, 11)
    {mantissa / @float_denominator, seed}
  end

  defp next_uuid4(seed) do
    first = next_random_seed(seed)
    second = next_random_seed(first)
    bytes = <<first::unsigned-size(64), second::unsigned-size(64)>>

    <<a::binary-size(6), _version_nibble::4, rest_nibble::4, byte7::binary-size(1),
      _variant_seed::2, variant_rest::6, tail::binary>> = bytes

    uuid_bytes =
      <<a::binary, 4::4, rest_nibble::4, byte7::binary, 2::2, variant_rest::6, tail::binary>>

    <<p1::binary-size(4), p2::binary-size(2), p3::binary-size(2), p4::binary-size(2),
      p5::binary-size(6)>> = uuid_bytes

    uuid = Enum.map_join([p1, p2, p3, p4, p5], "-", &Base.encode16(&1, case: :lower))

    {uuid, second}
  end

  defp next_random_seed(0), do: next_random_seed(0x9E3779B97F4A7C15)

  defp next_random_seed(seed) do
    seed = band(seed, @u64_mask)
    seed = seed |> bxor(bsl(seed, 13)) |> band(@u64_mask)
    seed = seed |> bxor(bsr(seed, 7)) |> band(@u64_mask)
    seed |> bxor(bsl(seed, 17)) |> band(@u64_mask)
  end

  defp apply_patch_check(state, id) do
    marker = {id, false}

    cond do
      MapSet.member?(state.patch_ids, id) ->
        {true, emit_patch_marker(state, marker, id, false)}

      state.is_replaying ->
        {false, state}

      true ->
        {true,
         state
         |> Map.update!(:patch_ids, &MapSet.put(&1, id))
         |> emit_patch_marker(marker, id, false)}
    end
  end

  defp apply_patch_deprecation(state, id) do
    marker = {id, true}

    if MapSet.member?(state.patch_ids, id) or not state.is_replaying do
      state
      |> Map.update!(:patch_ids, &MapSet.put(&1, id))
      |> emit_patch_marker(marker, id, true)
    else
      state
    end
  end

  defp emit_patch_marker(state, marker, id, deprecated?) do
    if MapSet.member?(state.patch_markers, marker) do
      state
    else
      state
      |> Map.update!(:patch_markers, &MapSet.put(&1, marker))
      |> append_command(%Command.SetPatchMarker{id: id, deprecated: deprecated?})
    end
  end
end
