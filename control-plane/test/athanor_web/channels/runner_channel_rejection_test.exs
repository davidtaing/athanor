defmodule AthanorWeb.RunnerChannelRejectionTest do
  @moduledoc """
  The join rejection-code split (PRD #35, issue #37). Two codes cross the wire:

    * `invalid_credentials` — a burned/expired/unknown Boot Token, missing
      params, or an unknown topic. Fatal: the Runner exits nonzero immediately.
    * `try_again` — a transient internal fault while *evaluating* an otherwise
      well-formed join (e.g. a DB blip). The Runner retries with a short backoff;
      the boot timeout bounds the total. Never laundered into a credential error.

  Run non-async: the transient-fault injection is a global config seam keyed on a
  unique Runner id (the `Athanor.Provisioner.Faulty` precedent), and these tests
  set/reset it.
  """
  use AthanorWeb.ChannelCase, async: false

  alias Athanor.Pipelines
  alias Athanor.Pipelines.Runner
  alias Athanor.Provisioner.Recorder
  alias Athanor.Scheduler
  alias AthanorWeb.RunnerSocket

  import ExUnit.CaptureLog

  setup do
    start_supervised!(Recorder)

    {:ok, pipeline} =
      Pipelines.create_pipeline(%{
        git_url: "https://github.com/example/repo.git",
        git_ref: "main",
        jobs: [%{name: "build", image: "alpine:3", steps: [%{"command" => "make"}]}]
      })

    [_job] = Ash.load!(pipeline, :jobs).jobs
    Scheduler.dispatch_queued()

    [{:boot, %{runner: runner}}] = Recorder.calls(:boot)
    {:ok, runner: runner}
  end

  defp connect_and_join(runner_id, params, opts \\ []) do
    {:ok, socket} = connect(RunnerSocket, %{}, opts)
    subscribe_and_join(socket, "runner:v1:#{runner_id}", params)
  end

  defp expire_boot_token(runner) do
    runner
    |> Ash.Changeset.for_update(:update, %{})
    |> Ash.Changeset.force_change_attribute(
      :boot_token_expires_at,
      DateTime.add(DateTime.utc_now(), -1, :second)
    )
    |> Ash.update!()
  end

  defp refute_contains_secret(haystack, secret) do
    if String.contains?(haystack, secret) do
      flunk("secret material appeared in captured output")
    end
  end

  defp collect_repo_query_metadata(fun) do
    handler_id = "runner-channel-rejection-#{System.unique_integer([:positive])}"
    parent = self()

    :telemetry.attach(
      handler_id,
      [:athanor, :repo, :query],
      fn _event, _measurements, metadata, _config ->
        send(parent, {handler_id, metadata})
      end,
      nil
    )

    try do
      result = fun.()
      metadata = drain_repo_query_metadata(handler_id, [], :await_first)
      assert_observed_repo_query_telemetry!(metadata)
      {result, metadata}
    after
      :telemetry.detach(handler_id)
    end
  end

  defp drain_repo_query_metadata(handler_id, metadata, mode) do
    receive do
      {^handler_id, item} -> drain_repo_query_metadata(handler_id, [item | metadata], :drain)
    after
      repo_query_metadata_timeout(mode) -> finalize_repo_query_metadata(metadata)
    end
  end

  defp repo_query_metadata_timeout(:await_first), do: 1_000
  defp repo_query_metadata_timeout(:drain), do: 50

  defp finalize_repo_query_metadata([]), do: flunk("expected repository query telemetry")
  defp finalize_repo_query_metadata(metadata), do: Enum.reverse(metadata)

  defp assert_observed_repo_query_telemetry!(metadata) do
    unless Enum.any?(metadata, &runner_query_metadata?/1) do
      flunk("expected Runner repository query telemetry")
    end
  end

  defp runner_query_metadata?(%{query: query}) when is_binary(query),
    do: String.contains?(query, ~s("runners"))

  defp runner_query_metadata?(_metadata), do: false

  defp consume_update_query_metadata?(%{query: query}) when is_binary(query) do
    String.contains?(query, ~s(UPDATE "runners")) and
      String.contains?(query, "boot_token_used_at") and
      String.contains?(query, "session_token")
  end

  defp consume_update_query_metadata?(_metadata), do: false

  defp concurrent_join(runner_id, boot_token) do
    parent = self()

    tasks =
      for _ <- 1..2 do
        Task.async(fn ->
          send(parent, {:join_ready, self()})

          receive do
            :join_now -> :ok
          end

          connect_and_join(runner_id, %{"boot_token" => boot_token}, test_process: parent)
        end)
      end

    ready_pids =
      for _ <- tasks do
        assert_receive {:join_ready, pid}, 1_000
        pid
      end

    Enum.each(ready_pids, &send(&1, :join_now))
    Task.await_many(tasks, 5_000)
  end

  describe "invalid_credentials (fatal)" do
    test "an unknown Boot Token is rejected with invalid_credentials", %{runner: runner} do
      assert {:error, reply} = connect_and_join(runner.id, %{"boot_token" => "nope"})
      assert reply.reason == "invalid_credentials"
    end

    test "a reused (burned) Boot Token is rejected with invalid_credentials", %{runner: runner} do
      {:ok, _reply, _socket} = connect_and_join(runner.id, %{"boot_token" => runner.boot_token})

      assert {:error, reply} = connect_and_join(runner.id, %{"boot_token" => runner.boot_token})
      assert reply.reason == "invalid_credentials"
    end

    test "a reused (burned) Boot Token emits an internal warning without logging the token",
         %{runner: runner} do
      {:ok, _reply, _socket} = connect_and_join(runner.id, %{"boot_token" => runner.boot_token})

      log =
        capture_log(
          [level: :warning, metadata: [:runner_id, :security_event]],
          fn ->
            assert {:error, reply} =
                     connect_and_join(runner.id, %{"boot_token" => runner.boot_token})

            assert reply.reason == "invalid_credentials"
          end
        )

      assert log =~ "burned Boot Token replay"
      assert log =~ "runner_id=#{runner.id}"
      assert log =~ "security_event=burned_boot_token_replay"
      refute_contains_secret(log, runner.boot_token)
    end

    test "unknown and expired Boot Tokens do not emit the burned-token replay warning",
         %{runner: runner} do
      unknown_log =
        capture_log(
          [level: :warning, metadata: [:runner_id, :security_event]],
          fn ->
            assert {:error, reply} = connect_and_join(runner.id, %{"boot_token" => "nope"})
            assert reply.reason == "invalid_credentials"
          end
        )

      expired = expire_boot_token(runner)

      expired_log =
        capture_log(
          [level: :warning, metadata: [:runner_id, :security_event]],
          fn ->
            assert {:error, reply} =
                     connect_and_join(expired.id, %{"boot_token" => expired.boot_token})

            assert reply.reason == "invalid_credentials"
          end
        )

      refute unknown_log =~ "burned Boot Token replay"
      refute expired_log =~ "burned Boot Token replay"
      refute unknown_log =~ "security_event=burned_boot_token_replay"
      refute expired_log =~ "security_event=burned_boot_token_replay"
      refute_contains_secret(expired_log, expired.boot_token)
    end

    test "two concurrent joins with the same Boot Token produce one session and one replay warning",
         %{runner: runner} do
      {{results, query_metadata}, log} =
        with_log(
          [level: :debug, metadata: [:runner_id, :security_event]],
          fn ->
            collect_repo_query_metadata(fn ->
              concurrent_join(runner.id, runner.boot_token)
            end)
          end
        )

      refute Enum.any?(query_metadata, &consume_update_query_metadata?/1)

      successes =
        Enum.filter(results, fn
          {:ok, _reply, _socket} -> true
          _ -> false
        end)

      failures =
        Enum.filter(results, fn
          {:error, _reply} -> true
          _ -> false
        end)

      assert [{:ok, success_reply, _socket}] = successes
      assert [{:error, failure_reply}] = failures
      assert success_reply.verdict == "continue"
      assert is_binary(success_reply.session_token)
      assert failure_reply.reason == "invalid_credentials"

      consumed = Ash.get!(Runner, runner.id)
      assert consumed.boot_token_used_at
      assert consumed.session_token == success_reply.session_token

      assert log =~ "burned Boot Token replay"
      assert log =~ "runner_id=#{runner.id}"
      assert log =~ "security_event=burned_boot_token_replay"
      assert length(Regex.scan(~r/burned Boot Token replay/, log)) == 1

      query_log_surface =
        query_metadata
        |> Enum.flat_map(fn metadata ->
          [
            metadata.query,
            inspect(metadata.params),
            inspect(metadata.cast_params),
            inspect(metadata.options)
          ]
        end)
        |> Enum.join("\n")

      refute_contains_secret(log, runner.boot_token)
      refute_contains_secret(query_log_surface, runner.boot_token)
      refute Enum.any?(failures, fn {:error, reply} -> Map.has_key?(reply, :session_token) end)
    end

    test "a classification reload fault after failed consume remains invalid_credentials",
         %{runner: runner} do
      {:ok, _reply, _socket} = connect_and_join(runner.id, %{"boot_token" => runner.boot_token})

      Application.put_env(
        :athanor,
        :runner_channel_classification_fetch_fault_runner_id,
        runner.id
      )

      on_exit(fn ->
        Application.delete_env(:athanor, :runner_channel_classification_fetch_fault_runner_id)
      end)

      assert {:error, reply} = connect_and_join(runner.id, %{"boot_token" => runner.boot_token})
      assert reply.reason == "invalid_credentials"
      refute reply.reason == "try_again"
    end

    test "missing params is rejected with invalid_credentials", %{runner: runner} do
      assert {:error, reply} = connect_and_join(runner.id, %{})
      assert reply.reason == "invalid_credentials"
    end
  end

  describe "invalid topic" do
    test "an unknown protocol-version topic is rejected at the socket (no such channel)" do
      # Only `runner:v1:*` is routed (RunnerSocket); an unknown version never
      # reaches a channel — Phoenix rejects it before any message exchange (PRD
      # Versioning: "no such topic ⇒ rejected at join"). From the Runner this is
      # a definitive, fatal rejection, the same outcome as invalid_credentials.
      {:ok, socket} = connect(RunnerSocket, %{})

      assert_raise RuntimeError, ~r/no channel found/, fn ->
        subscribe_and_join(socket, "runner:v9:#{Ash.UUID.generate()}", %{"boot_token" => "x"})
      end
    end
  end

  describe "try_again (transient)" do
    test "a transient internal fault evaluating the join is reported as try_again, never invalid_credentials",
         %{runner: runner} do
      Application.put_env(:athanor, :runner_channel_transient_fault_runner_id, runner.id)

      on_exit(fn ->
        Application.delete_env(:athanor, :runner_channel_transient_fault_runner_id)
      end)

      assert {:error, reply} = connect_and_join(runner.id, %{"boot_token" => runner.boot_token})
      assert reply.reason == "try_again"
      refute reply.reason == "invalid_credentials"
    end

    test "a non-not-found fetch fault is reported as try_again, not invalid_credentials",
         %{runner: runner} do
      # A genuine miss (unknown runner) is invalid_credentials, but any *other*
      # fetch failure (a datastore blip) must not be laundered into a fatal
      # credential rejection — it is transient and the Runner should retry.
      Application.put_env(:athanor, :runner_channel_fetch_fault_runner_id, runner.id)

      on_exit(fn ->
        Application.delete_env(:athanor, :runner_channel_fetch_fault_runner_id)
      end)

      assert {:error, reply} = connect_and_join(runner.id, %{"boot_token" => runner.boot_token})
      assert reply.reason == "try_again"
      refute reply.reason == "invalid_credentials"
    end
  end
end
