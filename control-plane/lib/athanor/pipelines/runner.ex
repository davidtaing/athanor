defmodule Athanor.Pipelines.Runner do
  @moduledoc """
  A Runner: the ephemeral, isolated environment booted to execute exactly one
  Job, then destroyed (ADR 0003; `CONTEXT.md`). The Runner record is created by
  the Provisioner *before* the container boots, carrying the credentials the
  Runner presents when it connects back over its Channel.

  - **Boot Token** (`CONTEXT.md`): the one-time credential presented on first
    join. Burned at first use (`boot_token_used_at`), rejected on reuse,
    expiry, or unknown token. Proves "the Provisioner booted me".
  - **Session Token** (`CONTEXT.md`): issued at first join, persisted so the
    reply shape is final from day one. Authenticates rejoin — but the rejoin
    machinery itself is out of scope here (issue #10).

  This slice creates the record and burns the Boot Token at first join; it does
  not model Runner lifecycle state (no per-Runner state machine yet) — the
  Job's lifecycle is the source of truth a Runner serves.
  """
  use Ash.Resource,
    otp_app: :athanor,
    domain: Athanor.Pipelines,
    data_layer: AshPostgres.DataLayer

  import Ecto.Query, only: [from: 2]

  alias Athanor.Repo

  postgres do
    table "runners"
    repo Athanor.Repo
  end

  actions do
    defaults [:read, :update, :destroy]

    # Created by the Provisioner before boot, for a specific Job. Generates a
    # single-use, short-lived Boot Token; the caller injects it into the
    # container.
    create :boot do
      primary? true
      accept [:job_id]

      change fn changeset, _context ->
        # The Boot Token TTL is *derived* from the two existing config values at
        # token creation (PRD #35): TTL = boot timeout + one sweep interval. Not
        # an independent knob — a TTL equal to the boot timeout would reject
        # legitimate late joins the sweep would still accept (deadlines are
        # sweep-enforced with ±one-interval slack).
        ttl_ms = Athanor.Pipelines.Runner.derived_boot_token_ttl_ms()

        changeset
        |> Ash.Changeset.force_change_attribute(
          :boot_token,
          Athanor.Pipelines.Runner.random_token()
        )
        |> Ash.Changeset.force_change_attribute(
          :boot_token_expires_at,
          DateTime.add(DateTime.utc_now(), ttl_ms, :millisecond)
        )
      end
    end

    # Stamp the booted container's id once the Provisioner has started it, so the
    # Provisioner can force-destroy exactly that container when the Job ends. The
    # Runner record is created before boot (ADR 0003); this fills in the handle
    # the boot produced.
    update :record_container do
      accept [:container_id]
    end

    # First join: burn the Boot Token and issue a Session Token. The filter is
    # part of the UPDATE, so exactly one unburned, unexpired matching token can
    # be consumed even when two join attempts race.
    update :join do
      # This manual action is a single guarded UPDATE, so it remains atomic even
      # though Ash cannot prove that through builtin atomic-change callbacks.
      require_atomic? false

      argument :boot_token, :string, allow_nil?: false, sensitive?: true

      manual &Athanor.Pipelines.Runner.consume_boot_token/2
    end
  end

  attributes do
    uuid_primary_key :id

    # The one-time Boot Token, presented at first join. Burned on use.
    attribute :boot_token, :string, allow_nil?: false, sensitive?: true
    attribute :boot_token_expires_at, :utc_datetime_usec, allow_nil?: false
    attribute :boot_token_used_at, :utc_datetime_usec, allow_nil?: true

    # The Session Token, issued at first join. Authenticates rejoin (#10).
    attribute :session_token, :string, allow_nil?: true, sensitive?: true

    # The id of the booted container (Docker for now). Filled in by the
    # Provisioner after it starts the container; lets it destroy exactly that
    # container when the Job reaches a terminal state.
    attribute :container_id, :string, allow_nil?: true

    # When the Runner first connected.
    attribute :joined_at, :utc_datetime_usec, allow_nil?: true

    timestamps()
  end

  relationships do
    belongs_to :job, Athanor.Pipelines.Job, allow_nil?: false
  end

  identities do
    identity :unique_boot_token, [:boot_token]

    # One Runner per Job, enforced at the data layer (ADR 0003: one Runner
    # executes exactly one Job).
    identity :unique_job, [:job_id]
  end

  @doc false
  def random_token do
    :crypto.strong_rand_bytes(32) |> Base.url_encode64(padding: false)
  end

  @doc false
  def consume_boot_token(changeset, _context) do
    runner = changeset.data
    boot_token = Ash.Changeset.get_argument(changeset, :boot_token)
    now = DateTime.utc_now()

    query =
      from db_runner in __MODULE__,
        where:
          db_runner.id == ^runner.id and
            db_runner.boot_token == ^boot_token and
            is_nil(db_runner.boot_token_used_at) and
            db_runner.boot_token_expires_at >= ^now,
        update: [
          set: [
            boot_token_used_at: ^now,
            joined_at: ^now,
            session_token: ^random_token(),
            updated_at: ^now
          ]
        ],
        select: db_runner

    case Repo.update_all(query, [], log: false, telemetry_event: false) do
      {1, [joined]} ->
        {:ok, joined}

      {0, []} ->
        {:error, Ash.Error.Changes.StaleRecord.exception(resource: __MODULE__)}
    end
  end

  @doc """
  The derived Boot Token TTL in milliseconds (PRD #35): boot timeout + one sweep
  interval. Computed from the two existing config values, never an independent
  knob. At defaults this is 60 s + 30 s = 90 s.
  """
  def derived_boot_token_ttl_ms do
    Application.fetch_env!(:athanor, :boot_timeout) +
      Application.fetch_env!(:athanor, :scheduler_sweep_interval)
  end
end
