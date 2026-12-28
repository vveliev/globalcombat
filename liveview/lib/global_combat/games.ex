defmodule GlobalCombat.Games do
  @moduledoc """
  Port of the live-table slice of `Web/Models/GameServer.cs` -- both mutation (`SaveNewGame`,
  `PlayerJoined`, `GetGame`, just enough to let a tourney bracket round create games
  and seat players in them) and the read-side game listings for Home/PlayerInfo
  (`GetNewGames`/`GetPlayerGames`) against `gc_games.game`/`player` (renamed `games`/
  `game_players` in this single-repo port, docs/schema-map.md §1.1). Turn resolution, the board
  LiveView, and the ProtoBuf blob's actual play-state semantics belong to the engine and
  live-game modules, not this one -- the read side only ever decodes `serialized` for display, via
  `GlobalCombat.Games.GameSummary`. The in-memory board lives in `GlobalCombat.Games.Live`
  (renamed from an original `GlobalCombat.Games` to avoid colliding with this module once the
  two landed together); the two don't share state yet -- see `GlobalCombat.Games.Server`'s
  moduledoc for that follow-up.
  """

  import Ecto.Query

  alias GlobalCombat.Accounts.Account
  alias GlobalCombat.Games.{Game, GamePlayer, GameSummary}
  alias GlobalCombat.Repo
  alias GlobalCombat.Tourneys.TourneyGame

  @doc """
  Port of `GameServer.SaveNewGame` for a freshly-created game (insert only, no blob to save).

  `turn_length` (minutes) is optional and opts this game into the periodic turn
  scheduler once it's `mark_active/1`'d -- a `nil` `turn_length` (the default) leaves it outside
  `GlobalCombat.Games.Scheduling.list_due/1` entirely, same as today.
  """
  def create_game(attrs \\ %{}) do
    %Game{}
    |> Ecto.Changeset.cast(attrs, [
      :status,
      :private,
      :turn_length,
      :map_name,
      :is_fogged,
      :is_non_random,
      :reverse_attack_order,
      :minimum_armies
    ])
    |> Repo.insert()
  end

  @doc "Port of `GameServer.GetGame`."
  def get_game(id), do: Repo.get(Game, id)

  @doc "Same as `get_game/1` but raises if `id` has no row — for callers where a missing row is an invariant violation, not a normal outcome (e.g. `GlobalCombat.Games.Server` acting on the DB row it was started against)."
  def get_game!(id), do: Repo.get!(Game, id)

  @doc """
  Games currently `:active` — the boot-time rehydration set: every row a resolved
  turn-scheduler claim might target, so `GlobalCombat.Games.Supervisor` knows which
  `GlobalCombat.Games.Server` children to restart from persisted state after a node restart.
  """
  def list_active_games, do: Repo.all(from(g in Game, where: g.status == :active))

  @doc """
  Overwrites `serialized` for `game_id` — every lobby/order mutation
  (`GlobalCombat.Games.Server`'s `persist_lobby/1`/`apply_order/2`/`eliminate_and_broadcast/2`)
  calls this so `games.serialized` always holds the live board's latest snapshot for boot-time
  rehydration/offline resolution to read back. Turn resolution itself goes through
  `persist_turn/4` instead, which also stamps `last_turn_events` — see its moduledoc. A plain
  `update_all` by id rather than a fetch-then-update: the caller (`Games.Server`) is the sole
  writer for its own `game_id` by construction (one GenServer per game,
  `GlobalCombat.Games.TurnScheduler`'s live-process resolve path also routes through it rather
  than writing directly), so there is no concurrent writer to race.

  Pass the snapshot's engine `turn` for a started game so `games.turn` always names the turn
  `serialized` holds; a lobby snapshot has no turn and leaves the column alone.
  """
  def persist_serialized(game_id, serialized, turn \\ nil) do
    set = if turn, do: [serialized: serialized, turn: turn], else: [serialized: serialized]

    from(g in Game, where: g.id == ^game_id)
    |> Repo.update_all(set: set)

    :ok
  end

  @doc """
  Overwrites both `serialized` and `last_turn_events` for `game_id` in a single statement —
  `GlobalCombat.Games.Server` and `GlobalCombat.Games.LiveResolver`'s offline path call this
  every time a turn resolves, so a crash/rehydrate never leaves the resolution log stale
  relative to the state it describes. A single `UPDATE ... SET serialized = ?, last_turn_events
  = ?` on one row lands both columns or neither — unlike two separate `update_all` calls, which
  could persist one and crash before the other. `turn_log` is a
  `GlobalCombat.Games.TurnLog.encode/1`-produced blob. `turn` is the resolved engine's turn,
  written in the same statement so `games.turn` can't disagree with the snapshot.
  """
  def persist_turn(game_id, serialized, turn_log, turn) do
    from(g in Game, where: g.id == ^game_id)
    |> Repo.update_all(set: [serialized: serialized, last_turn_events: turn_log, turn: turn])

    :ok
  end

  @doc """
  Advances `games.turn`/`prev_turn_time`/`last_turn_time` for a turn `GlobalCombat.Games.Server`
  ran on its own initiative (a player forcing the turn, or every seat marking done) rather than
  one `GlobalCombat.Games.TurnScheduler` already claimed via `GlobalCombat.Games.Scheduling.
  claim_turn/2` — that path already advanced the clock columns before handing off to the resolver,
  so `Games.Server` must not double-advance them there. (`turn` is the engine's own value, the same
  one `persist_turn/4` writes, so setting it here is a no-op repeat, not an advance.) Same reasoning as `persist_serialized/2` for
  why this is a plain `update_all`, not an optimistically-locked claim: `Games.Server` is the
  sole writer of its own game's clock columns outside a scheduler claim.
  """
  def advance_turn(game_id, turn, prev_turn_time, now) do
    from(g in Game, where: g.id == ^game_id)
    |> Repo.update_all(set: [turn: turn, prev_turn_time: prev_turn_time, last_turn_time: now])

    :ok
  end

  @doc "Marks `game_id` `:finished` — once `GlobalCombat.Engine.Game.run_turn/1` sets `ended: true`, the game must stop showing up in `GlobalCombat.Games.Scheduling.list_due/1`, or the scheduler would keep claiming and bumping its turn counter forever on a game with no more turns to run."
  def finish_game(game_id) do
    from(g in Game, where: g.id == ^game_id and g.status != :finished)
    |> Repo.update_all(set: [status: :finished])

    :ok
  end

  @doc """
  Port of `GameServer.PlayerJoined`'s persistence half (the seat itself -- the live code's
  `Game.Join` in-memory roster mutation belongs to the not-yet-ported board/blob layer).
  """
  def join(%Game{} = game, account_id) do
    %GamePlayer{}
    |> Ecto.Changeset.cast(%{game_id: game.id, account_id: account_id}, [:game_id, :account_id])
    |> Ecto.Changeset.unique_constraint([:account_id, :game_id])
    |> Repo.insert()
  end

  @doc """
  Sets a game active once its bracket slot has filled -- there is no in-memory `Game.Start()`
  yet to do this implicitly. Stamps `last_turn_time` the same way `Game.cs`'s `Start()` does
  (`LastTurnTime = DateTime.UtcNow`), so a `turn_length`-bearing game becomes schedulable the
  moment it goes active rather than needing a first turn to run manually before the scheduler
  can see it.
  """
  def mark_active(%Game{} = game) do
    game
    |> Ecto.Changeset.change(
      status: :active,
      last_turn_time: DateTime.utc_now() |> DateTime.truncate(:second)
    )
    |> Repo.update()
  end

  @doc "Accounts seated in a game, in join order (mirrors `Game.Players` list order pre-play)."
  def players(%Game{} = game) do
    from(gp in GamePlayer,
      join: a in assoc(gp, :account),
      where: gp.game_id == ^game.id,
      order_by: gp.id,
      select: a
    )
    |> Repo.all()
  end

  @doc "Number of seats currently filled in a game."
  def player_count(%Game{} = game) do
    Repo.aggregate(from(gp in GamePlayer, where: gp.game_id == ^game.id), :count)
  end

  @doc """
  Ports `GameServer.GetNewGames()` — open, public games, most recent first.

  Rows with no `serialized` snapshot are excluded: a lobby is persisted on its first join
  (`GlobalCombat.Games.Server`), so a `:new` row still at `nil` is either mid-creation or an
  orphan from before lobbies were persisted at all — nothing can rehydrate it, so listing it
  would advertise a game that 404s on click and renders as "0/ players".

  Tourney bracket games are excluded too: their seats are filled by the bracket, not by
  whoever joins (`GlobalCombat.Games.Server` refuses such a join).
  """
  def list_new_games do
    from(g in Game,
      where: g.status == :new and g.private == false and not is_nil(g.serialized),
      where: g.id not in subquery(from(tg in TourneyGame, select: tg.game_id)),
      order_by: [desc: g.id]
    )
    |> Repo.all()
    |> Enum.map(&GameSummary.from_row/1)
  end

  @doc """
  Port of `GameServer.KillGame` — removes a game row (and, via `on_delete: :delete_all`, its
  `game_players` seats/invites). `GlobalCombat.Games.Server` calls this when the last seat
  leaves a lobby, matching `GameServer.PlayerUnjoined`'s `if (game.Players.Count <= 0)
  KillGame(game.Id)`, so abandoned lobbies don't pile up in `list_new_games/0` forever.
  """
  def delete_game(game_id) do
    from(g in Game, where: g.id == ^game_id) |> Repo.delete_all()
    :ok
  end

  @doc """
  Records an accepted seat (`game_players.is_invite = false`) by game id — the persistence half
  of `GameServer.PlayerJoined` for a live `GlobalCombat.Games.Server` lobby, so
  `list_player_games/2` ("Your Current Games" on Home/PlayerInfo) sees a game the moment an
  account joins it rather than never.

  `:ok` when the seat row exists afterwards, or legitimately can't: this table is a listing
  mirror of the roster `GlobalCombat.Games.Server` holds (the authoritative copy, also
  snapshotted into `games.serialized`). A repeat insert hitting the `(account_id, game_id)`
  unique index means the account is already seated, and an account with no `account` row (the
  synthetic ids `Games.Server`'s own tests join with) has nothing to list. Any other failure is
  returned as `{:error, changeset}` rather than silently dropped.
  """
  def seat(game_id, account_id) do
    # The existence check is deliberate, not just an optimisation: letting the insert fail its
    # FK check makes InnoDB take a gap lock on `account`'s primary key where the missing id
    # would sit — for an id past the last row that is the supremum gap, which blocks every
    # concurrent account insert and deadlocks (MyXQL 1213) under parallel transactions.
    if Repo.exists?(from(a in Account, where: a.id == ^account_id)) do
      %GamePlayer{game_id: game_id, account_id: account_id, is_invite: false}
      |> Ecto.Changeset.change()
      |> Ecto.Changeset.unique_constraint([:account_id, :game_id])
      |> Ecto.Changeset.foreign_key_constraint(:game_id)
      |> Repo.insert()
      |> case do
        {:ok, _} ->
          :ok

        {:error, %Ecto.Changeset{} = changeset} ->
          if already_seated?(changeset), do: :ok, else: {:error, changeset}
      end
    else
      :ok
    end
  end

  defp already_seated?(%Ecto.Changeset{errors: errors}) do
    Enum.any?(errors, fn {_field, {_message, opts}} -> opts[:constraint] == :unique end)
  end

  @doc "Port of `GameServer.PlayerUnjoined`'s row delete — drops an account's accepted seat in a lobby (quit/kick)."
  def unseat(game_id, account_id) do
    from(gp in GamePlayer,
      where: gp.game_id == ^game_id and gp.account_id == ^account_id and gp.is_invite == false
    )
    |> Repo.delete_all()

    :ok
  end

  @doc """
  Ports `GameServer.GetPlayerGames(accountId, allGames, invites)`.

    * default (`invites: false, all_games: false`) — the account's accepted, still-open seats
      (`is_invite = false and status != finished`), matching `HomeController.Index`'s "Your
      Current Games".
    * `all_games: true` — every accepted seat regardless of status, most recent first, capped
      at 100 (matches the C#'s `limit 100`), used by `PlayerInfo?AllGames=1`.
    * `invites: true` — pending invites, matching "Games Invites" / `list_invited_games/1`.
  """
  def list_player_games(account_id, opts \\ []) do
    all_games = Keyword.get(opts, :all_games, false)
    invites = Keyword.get(opts, :invites, false)

    base =
      from gp in GamePlayer,
        join: g in Game,
        on: g.id == gp.game_id,
        where: gp.account_id == ^account_id,
        select: g

    query =
      cond do
        invites ->
          from [gp, g] in base,
            where: gp.is_invite == true and g.status != :finished,
            order_by: [desc: g.id]

        all_games ->
          from [gp, g] in base,
            where: gp.is_invite == false,
            order_by: [desc: g.id],
            limit: 100

        true ->
          from [gp, g] in base,
            where: gp.is_invite == false and g.status != :finished,
            order_by: [desc: g.id]
      end

    query |> Repo.all() |> Enum.map(&GameSummary.from_row/1)
  end

  @doc "Ports `GetPlayerGames(accountId, false, true)` — the account's pending invites."
  def list_invited_games(account_id), do: list_player_games(account_id, invites: true)

  @doc """
  Persists a pending invite (`GamePlayer.is_invite = true`) — the DB half of
  `GameServer.PlayerInvited`. `GlobalCombat.Games.Server` holds the in-memory
  pending-invite list that actually gates joining a private game; this only keeps
  `list_invited_games/1` (the Home dashboard's "Games Invites" panel) in sync with it.
  """
  def invite(game_id, account_id) do
    # Every field is set by the server, never cast from input.
    %GamePlayer{game_id: game_id, account_id: account_id, is_invite: true}
    |> Ecto.Changeset.change()
    |> Ecto.Changeset.unique_constraint([:account_id, :game_id])
    |> Repo.insert()
  end

  @doc """
  Clears a pending invite once it's been accepted (joined) or is otherwise no longer
  relevant — keeps `list_invited_games/1` from showing a game the account already joined.
  """
  def clear_invite(game_id, account_id) do
    from(gp in GamePlayer,
      where: gp.game_id == ^game_id and gp.account_id == ^account_id and gp.is_invite == true
    )
    |> Repo.delete_all()

    :ok
  end
end
