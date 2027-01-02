defmodule GlobalCombat.Games.Server do
  @moduledoc """
  One process per live game — the runtime replacement for the combination of
  `Web/Models/GameServer.cs`'s in-memory `MemoryCache<Game>` and the `GlobalCombat.Core.Game`
  instance it cached. Owns the canonical `%GlobalCombat.Engine.Game{}` and is the only
  thing in the system allowed to touch it unfiltered — everyone else (`GameLive` included)
  goes through `GlobalCombat.Games.Live.player_view/2`, which calls back in here for state and
  returns `GlobalCombat.Games.PlayerView.build/3`'s fog-filtered projection instead of the
  struct itself. See `PlayerView`'s moduledoc for why that boundary has to be enforced here
  rather than trusted to callers.

  ## Scope cut this ticket makes on purpose

  `GlobalCombat.Core/Game.cs`'s `Start()` — the RNG-driven, retry-until-balanced area deal —
  is explicitly not ported to Elixir (`GlobalCombat.Engine.Game`'s moduledoc: "the harness
  always sources a game's starting state from the .NET oracle's own `NewGame` response").
  ADR-0001 already settled that real game creation should ask the .NET engine over
  gRPC for that starting state, not reimplement its balancing algorithm here. Standing up that
  integration (a live `GlobalCombat.GrpcHost` process as a runtime dependency of the Phoenix
  app, plus the `games`/`game_players` Ecto persistence schema-map.md already designed in
  §1.1 but nothing has implemented yet) is its own substantial task, orthogonal to "replace
  the SignalR transport with LiveView/PubSub" — so `deal_areas/2` below is a simple, clearly-
  labeled round-robin dealer that produces *a* valid starting position (enough to prove turns
  resolve and broadcast live), not *the* oracle's balanced one. Tracked as a follow-up.
  """

  use GenServer

  alias GlobalCombat.Accounts
  alias GlobalCombat.Engine.DotnetRandom
  alias GlobalCombat.Engine.Game, as: Engine
  alias GlobalCombat.Engine.MapInfo
  alias GlobalCombat.Engine.RandomAi
  alias GlobalCombat.Engine.Wire
  alias GlobalCombat.Games, as: GamesDb
  alias GlobalCombat.Games.PlayerView
  alias GlobalCombat.Games.PubSub, as: GamePubSub
  alias GlobalCombat.Games.TurnLog
  alias GlobalCombat.Messaging
  alias GlobalCombat.GrpcHost
  alias GlobalCombat.Tourneys

  @registry GlobalCombat.Games.Registry
  @max_messages 150

  defstruct [
    :game_id,
    :map_name,
    :is_fogged,
    :is_training,
    :is_non_random,
    :reverse_attack_order,
    :minimum_armies,
    :max_players,
    :turn_length_minutes,
    :turn_started_at,
    :is_private,
    :db_last_turn_time,
    idle_turns: 0,
    status: :lobby,
    players: [],
    invites: [],
    engine: nil,
    messages: [],
    last_turn_log: %TurnLog{}
  ]

  # --- client API --------------------------------------------------------

  # `:temporary`, not `:transient`: a supervisor restart replays the opts this child was first
  # started with — `Games.Live.create_game/1`'s empty-lobby opts, or a `rehydrate_from:` snapshot
  # that may be many turns stale — so a crashed game came back as the wrong game. Left down
  # instead, the next access (`Games.Supervisor.ensure_started/1`) or scheduled claim
  # (`Games.LiveResolver`'s offline path) works from the current `games` row.
  def child_spec(opts) do
    game_id = Keyword.fetch!(opts, :game_id)

    %{
      id: {__MODULE__, game_id},
      start: {__MODULE__, :start_link, [opts]},
      restart: :temporary
    }
  end

  def start_link(opts) do
    game_id = Keyword.fetch!(opts, :game_id)
    GenServer.start_link(__MODULE__, opts, name: via(game_id))
  end

  def via(game_id), do: {:via, Registry, {@registry, game_id}}

  def alive?(game_id), do: Registry.lookup(@registry, game_id) != []

  @doc """
  Returns `{:lobby, view}` before `start_game/2`, or `{:playing, %PlayerView{}}` after,
  for the player `account_id` resolves to (or a spectator's view if `account_id` is `nil`
  or isn't seated in this game). `account_id` is resolved to a player number *inside* the
  server, never accepted as a caller-supplied player number — the web layer only ever
  knows the logged-in account, never "which seat am I," so a click handler can't be
  tricked into acting as a different player by forging a player-number param.
  """
  def player_view(game_id, account_id) do
    GenServer.call(via(game_id), {:player_view, account_id})
  end

  @doc "Joins `account_id` to the game's lobby. Returns `{:ok, player_number}` or `{:error, reason}`."
  def join(game_id, account_id, name) do
    GenServer.call(via(game_id), {:join, account_id, name})
  end

  @doc "Seats a bracket player in a tourney game, which `join/3` refuses (`{:error, :tourney_game}`)."
  def seat_tourney_player(game_id, account_id, name) do
    GenServer.call(via(game_id), {:join, account_id, name, :tourney_seat})
  end

  @doc """
  Port of `GameController.Invite` + `Game.Invites`/`GameServer.PlayerInvited`.
  `account_id` must already be seated (matches the intended rule "a player can invite another
  account" — the original C# action had no such check, but let any logged-in visitor
  invite strangers into someone else's lobby). `login` is resolved the same way
  `AccountController` resolves a name-or-email login. Lobby-only: once a game is playing,
  `join/3` would refuse the invitee anyway. Returns `{:ok, invitee}` or `{:error, reason}`
  with `reason` one of `:not_playing`, `:account_not_found`, `:cannot_invite_self`,
  `:already_playing`, `:already_invited`, `:not_in_lobby`.

  Each successful invite also posts "<inviter> invited <invitee> to this game." to the game's
  chat, like the original's `game.SendForumMessage`.
  """
  def invite(game_id, account_id, login) do
    [{_login, result}] = GenServer.call(via(game_id), {:invite, account_id, [login]})
    result
  end

  @doc """
  `invite/3` for the original's whole input box: `logins` is split on commas and newlines
  (`inviteEmail.Split(',', '\\n')`), each piece trimmed, blanks dropped. Each login is invited
  independently — one bad name doesn't stop the rest, matching the original's per-invite
  `AddErrorMessage(...); continue;`. Returns `[{login, {:ok, invitee} | {:error, reason}}]` in
  input order, with the same reasons as `invite/3`.
  """
  def invite_many(game_id, account_id, logins) do
    GenServer.call(via(game_id), {:invite, account_id, split_logins(logins)})
  end

  @doc false
  def split_logins(logins) do
    logins
    |> String.split([",", "\n"])
    |> Enum.map(&String.trim/1)
    |> Enum.reject(&(&1 == ""))
  end

  @doc """
  Port of `GameController.Quit` + `Game.Unjoin` (lobby) / `Game.EliminatePlayer` (mid-play).
  Refused in a tourney game's lobby, like the original. Returns `:ok` or `{:error, reason}` with
  `reason` one of `:not_playing`, `:tourney_game`, `:already_eliminated`, `:game_ended`.
  """
  def quit(game_id, account_id) do
    GenServer.call(via(game_id), {:quit, account_id})
  end

  @doc """
  Port of `GameController.Kick` + `Game.Unjoin` — host only (`account_id` must resolve to
  seat 1), lobby only, never a tourney game, same restrictions as the original (`IsHost &&
  !game.Started && game.TourneyId == 0`); the host can't kick their own seat. Returns `:ok` or
  `{:error, reason}` with `reason` one of `:not_host`, `:cannot_kick_host`, `:not_found`,
  `:tourney_game`, `:not_in_lobby`.
  """
  def kick(game_id, account_id, player_number) do
    GenServer.call(via(game_id), {:kick, account_id, player_number})
  end

  @doc "Starts the game (host/player 1 only, matching `GameController.Start`'s `player.Number == 1` check)."
  def start_game(game_id, account_id) do
    GenServer.call(via(game_id), {:start_game, account_id})
  end

  @doc """
  Starts the game once it has enough seats, without checking who's calling — mirrors `Game.cs`'s
  `Join`-driven auto-start (`if (Players.Count >= MaxPlayers) Start()`), for callers like tourney
  bracket seeding where no single seat is a "host" to authorize `start_game/2`'s check.
  """
  def force_start(game_id) do
    GenServer.call(via(game_id), :force_start)
  end

  @doc "Port of `GameController.Send` + `Game.SendForumMessage` — broadcasts to everyone on the board."
  def send_chat(game_id, account_id, name, text) do
    GenServer.cast(via(game_id), {:chat, account_id, name, text})
  end

  @doc "Port of `GameController.Done` + `Game.Done`. `account_id` is resolved to a seat server-side, same reasoning as `player_view/2`."
  def set_done(game_id, account_id) do
    GenServer.cast(via(game_id), {:done, account_id})
  end

  @doc "Port of `GameController.ForceTurn` + `Game.ForceTurn`."
  def force_turn(game_id, account_id) do
    GenServer.cast(via(game_id), {:force_turn, account_id})
  end

  @doc """
  Port of `GameController.Assign` + `Game.SetAssigned`. `account_id` is resolved to a
  seat and `area_number` ownership-checked inside the server, mirroring
  `GameController.Assign`'s `area.Owner != player` guard — same reasoning as
  `set_done/2`, a click handler can't be trusted to hand over a player number.
  """
  def assign(game_id, account_id, area_number, amount) do
    GenServer.cast(via(game_id), {:assign, account_id, area_number, amount})
  end

  @doc "Port of `GameController.Unassign` + `Game.ClearAssigned`."
  def unassign(game_id, account_id, area_number) do
    GenServer.cast(via(game_id), {:unassign, account_id, area_number})
  end

  @doc """
  Port of `GameController.Transfer` + `Game.SetTransfer`. Requires `account_id`'s seat
  to own both `area_number` and `target_area_number`, matching `GameController.Transfer`.
  """
  def transfer(game_id, account_id, area_number, target_area_number, amount) do
    GenServer.cast(via(game_id), {:transfer, account_id, area_number, target_area_number, amount})
  end

  @doc """
  Port of `GameController.Attack` + `Game.SetAttack`. Requires `account_id`'s seat to
  own `area_number` and *not* own `target_area_number`, matching `GameController.Attack`.
  """
  def attack(game_id, account_id, area_number, target_area_number, amount) do
    GenServer.cast(via(game_id), {:attack, account_id, area_number, target_area_number, amount})
  end

  @doc """
  Runs the turn `GlobalCombat.Games.TurnScheduler` already claimed for this game —
  `claimed_last_turn_time` is the `last_turn_time` `GlobalCombat.Games.Scheduling.claim_turn/2`
  just wrote, so this process's own clock bookkeeping stays in sync with the DB without
  re-advancing it a second time (see `GlobalCombat.Games.advance_turn/4`'s moduledoc).
  `prev_turn_time` is the `last_turn_time` the claim replaced: if this process already ran a turn
  since then (the last player clicked Done as the claim landed), the call is a stale duplicate and
  returns `{:error, :stale_claim}`. Returns `{:error, :not_playing}` if this game isn't mid-play — the scheduler shouldn't have found it
  due otherwise, but a stale claim racing a since-ended game is a caller bug to report, not
  something to crash the scheduler sweep over.
  """
  def run_scheduled_turn(game_id, claimed_last_turn_time, prev_turn_time) do
    GenServer.call(via(game_id), {:run_scheduled_turn, claimed_last_turn_time, prev_turn_time})
  end

  # --- server callbacks ---------------------------------------------------
  #
  # Once the engine reports `ended`, the game is read-only: every mutating clause below matches
  # only `%{status: :playing, engine: %Engine{ended: false}}`, so done/force_turn/orders/quit and
  # a stale scheduler claim on a finished game fall through to their no-op/error clause instead
  # of reaching `run_turn`. `engine.ended` (persisted in the snapshot, so it survives
  # rehydration) is the single source of truth; `status` stays `:playing`, which is what
  # `player_view/2` reports for a game past its lobby, finished or not.

  @impl true
  def init(opts) do
    if callers = Keyword.get(opts, :callers) do
      Process.put(:"$callers", callers)
    end

    state =
      case Keyword.get(opts, :rehydrate_from) do
        nil -> fresh_state(opts)
        serialized -> rehydrated_state(opts, serialized)
      end

    {:ok, state}
  end

  defp fresh_state(opts) do
    %__MODULE__{
      game_id: Keyword.fetch!(opts, :game_id),
      map_name: Keyword.get(opts, :map_name, :original),
      is_fogged: Keyword.get(opts, :is_fogged, false),
      is_training: Keyword.get(opts, :is_training, false),
      is_non_random: Keyword.get(opts, :is_non_random, false),
      reverse_attack_order: Keyword.get(opts, :reverse_attack_order, false),
      minimum_armies: Keyword.get(opts, :minimum_armies, 3),
      max_players: Keyword.get(opts, :max_players, 6),
      turn_length_minutes: Keyword.get(opts, :turn_length_minutes, 1440),
      is_private: Keyword.get(opts, :is_private, false)
    }
  end

  # Boot-time reconstruction: rebuilds a live, :playing Games.Server straight
  # from its last persisted wire snapshot instead of an empty lobby — the roster comes back out
  # of the engine's own Players (Wire.from_wire_snapshot/2 needs no separate lobby-roster
  # persistence: a rehydrated game is always already past start_game). The RNG is freshly
  # reseeded (see Wire.to_wire_game/2's moduledoc) — a discontinuity only a differential-harness
  # comparison would notice, never a production player.
  defp rehydrated_state(opts, serialized) do
    wire = GrpcHost.Game.decode(serialized)

    if Wire.started?(wire) do
      rehydrated_playing_state(opts, wire)
    else
      rehydrated_lobby_state(opts, wire)
    end
  end

  # A lobby that was persisted on its last roster change (`persist_lobby/1`) comes back as a
  # `:lobby` with the same seats, pending invites and ruleset — so a dev-server restart or a
  # deploy no longer strands every open game as "Game not found" / "0/ players" on Home.
  defp rehydrated_lobby_state(opts, wire) do
    # `Wire.from_wire_lobby/1`'s keys are this struct's field names by design.
    wire
    |> Wire.from_wire_lobby()
    |> Map.merge(%{
      game_id: Keyword.fetch!(opts, :game_id),
      turn_length_minutes: Keyword.fetch!(opts, :turn_length_minutes),
      messages: Messaging.list_game_messages(Keyword.fetch!(opts, :game_id), @max_messages),
      status: :lobby
    })
    |> then(&struct!(__MODULE__, &1))
  end

  defp rehydrated_playing_state(opts, wire) do
    rng = DotnetRandom.new(:rand.uniform(2_147_483_646))

    %{engine: engine, is_fogged: is_fogged, max_players: max_players} =
      Wire.from_wire_snapshot(wire, rng)

    %__MODULE__{
      game_id: Keyword.fetch!(opts, :game_id),
      map_name: engine.map_name,
      is_fogged: is_fogged,
      is_training: engine.is_training,
      is_non_random: engine.is_non_random,
      reverse_attack_order: engine.reverse_attack_order,
      minimum_armies: engine.minimum_armies,
      max_players: max_players,
      turn_length_minutes: Keyword.fetch!(opts, :turn_length_minutes),
      turn_started_at: DateTime.utc_now(),
      db_last_turn_time: Keyword.fetch!(opts, :last_turn_time),
      status: :playing,
      engine: engine,
      messages: Messaging.list_game_messages(Keyword.fetch!(opts, :game_id), @max_messages),
      players: rehydrated_players(engine),
      last_turn_log: TurnLog.decode(Keyword.get(opts, :last_turn_events))
    }
  end

  defp rehydrated_players(engine) do
    Enum.map(Engine.players_in_order(engine), fn p ->
      {p.number, %{account_id: p.account_id, name: p.name}}
    end)
  end

  @impl true
  def handle_call({:player_view, account_id}, _from, %{status: :lobby} = state) do
    view = %{
      status: :lobby,
      game_id: state.game_id,
      map_name: state.map_name,
      is_fogged: state.is_fogged,
      max_players: state.max_players,
      viewer_number: find_player_number(state, account_id),
      players:
        Enum.map(state.players, fn {number, p} ->
          %{
            number: number,
            name: p.name,
            done: false,
            eliminated: false,
            place: nil,
            areas: nil,
            armies: nil
          }
        end)
    }

    {:reply, {:lobby, view}, state}
  end

  def handle_call({:player_view, account_id}, _from, state) do
    viewer_number = find_player_number(state, account_id)

    view =
      PlayerView.build(state.engine, viewer_number,
        game_id: state.game_id,
        is_fogged: state.is_fogged,
        messages: state.messages,
        last_turn_log: state.last_turn_log
      )

    {:reply, {:playing, view}, state}
  end

  def handle_call({:join, account_id, name}, from, state),
    do: handle_call({:join, account_id, name, :public}, from, state)

  # `seat` is `:public` for a player clicking Join, `:tourney_seat` for bracket seeding
  # (`seat_tourney_player/3`): a bracket game's seats belong to the bracket, never to whoever
  # opens its URL first.
  def handle_call({:join, account_id, name, seat}, _from, %{status: :lobby} = state) do
    cond do
      Enum.any?(state.players, fn {_n, p} -> p.account_id == account_id end) ->
        {:reply, {:error, :already_joined}, state}

      seat == :public and Tourneys.tourney_game?(state.game_id) ->
        {:reply, {:error, :tourney_game}, state}

      length(state.players) >= state.max_players ->
        {:reply, {:error, :full}, state}

      # `players != []` exempts the founding join: `GameCreateLive` seats the creator via this
      # same `join/3` right after `create_game/1`, mirroring `GameController.Create`'s
      # `model.Join(...)` in the .NET original, which calls `Game.Join` directly and never runs
      # the `IsPrivate` check that only lives in the controller's separate `Join` action.
      state.players != [] and state.is_private and not Accounts.computer_account?(account_id) and
          not Enum.any?(state.invites, &(&1.account_id == account_id)) ->
        {:reply, {:error, :not_invited}, state}

      true ->
        seat_player(state, account_id, name)
    end
  end

  def handle_call({:join, _account_id, _name, _seat}, _from, state) do
    {:reply, {:error, :already_started}, state}
  end

  def handle_call({:invite, account_id, logins}, _from, %{status: :lobby} = state) do
    if inviter = find_player(state, account_id) do
      {results, state} =
        Enum.map_reduce(logins, state, fn login, state ->
          {result, state} = invite_one(state, inviter, login)
          {{login, result}, state}
        end)

      {:reply, results, state}
    else
      {:reply, Enum.map(logins, &{&1, {:error, :not_playing}}), state}
    end
  end

  def handle_call({:invite, _account_id, logins}, _from, state) do
    {:reply, Enum.map(logins, &{&1, {:error, :not_in_lobby}}), state}
  end

  def handle_call({:quit, account_id}, _from, %{status: :lobby} = state) do
    cond do
      is_nil(find_player_number(state, account_id)) ->
        {:reply, {:error, :not_playing}, state}

      # `GameController.Quit`'s "Unable to quit a tournament game." — the bracket seated this
      # player; leaving would strand the slot (or, as the last seat, delete the game and with it
      # the bracket's `tourneygame` row).
      Tourneys.tourney_game?(state.game_id) ->
        {:reply, {:error, :tourney_game}, state}

      true ->
        remove_from_lobby(state, find_player_number(state, account_id))
    end
  end

  def handle_call(
        {:quit, account_id},
        _from,
        %{status: :playing, engine: %Engine{ended: false}} = state
      ) do
    case find_player_number(state, account_id) do
      nil ->
        {:reply, {:error, :not_playing}, state}

      number ->
        if Engine.eliminated?(Engine.player!(state.engine, number)) do
          {:reply, {:error, :already_eliminated}, state}
        else
          {:reply, :ok, eliminate_and_broadcast(state, number)}
        end
    end
  end

  def handle_call({:quit, _account_id}, _from, state), do: {:reply, {:error, :game_ended}, state}

  def handle_call({:kick, account_id, player_number}, _from, %{status: :lobby} = state) do
    cond do
      find_player_number(state, account_id) != 1 ->
        {:reply, {:error, :not_host}, state}

      # The host leaves through `quit/2`, never by kicking seat 1 — which would also hand the
      # lobby to whoever renumbers into it.
      player_number == 1 ->
        {:reply, {:error, :cannot_kick_host}, state}

      not Enum.any?(state.players, fn {n, _p} -> n == player_number end) ->
        {:reply, {:error, :not_found}, state}

      # `GameController.Kick`'s `game.TourneyId == 0`: bracket seats aren't the host's to clear.
      Tourneys.tourney_game?(state.game_id) ->
        {:reply, {:error, :tourney_game}, state}

      true ->
        remove_from_lobby(state, player_number)
    end
  end

  def handle_call({:kick, _account_id, _player_number}, _from, state) do
    {:reply, {:error, :not_in_lobby}, state}
  end

  def handle_call({:start_game, account_id}, _from, %{status: :lobby} = state) do
    with 1 <- find_player_number(state, account_id),
         true <- length(state.players) >= 2 do
      {:reply, :ok, do_start(state)}
    else
      _ -> {:reply, {:error, :cannot_start}, state}
    end
  end

  def handle_call({:start_game, _account_id}, _from, state) do
    {:reply, {:error, :already_started}, state}
  end

  def handle_call(:force_start, _from, %{status: :lobby} = state) do
    if length(state.players) >= 2 do
      {:reply, :ok, do_start(state)}
    else
      {:reply, {:error, :not_enough_players}, state}
    end
  end

  def handle_call(:force_start, _from, state) do
    {:reply, {:error, :already_started}, state}
  end

  def handle_call(
        {:run_scheduled_turn, claimed_last_turn_time, prev_turn_time},
        _from,
        %{status: :playing, engine: %Engine{ended: false}} = state
      ) do
    # Fresh (the claim hasn't been seen: still at `prev`) or just rehydrated from the claimed row
    # (already at `claimed`); anything else means this process ran a turn since the claim.
    claim_times = [prev_turn_time, claimed_last_turn_time]

    if Enum.any?(claim_times, &same_time?(state.db_last_turn_time, &1)) do
      state = %{state | db_last_turn_time: claimed_last_turn_time}
      idle_turns = if human_acted?(state.engine), do: 0, else: state.idle_turns + 1
      state = %{state | idle_turns: idle_turns}

      state =
        if idle_turns >= abandon_after_turns(state),
          do: force_end(state),
          else: run_turn(state, advance_clock: false)

      {:reply, :ok, state}
    else
      {:reply, {:error, :stale_claim}, state}
    end
  end

  def handle_call({:run_scheduled_turn, _claimed, _prev}, _from, state) do
    {:reply, {:error, :not_playing}, state}
  end

  @impl true
  def handle_cast({:chat, account_id, name, text}, state) do
    {:noreply, post_message(state, account_id, name, text)}
  end

  def handle_cast({:done, account_id}, %{status: :playing, engine: %Engine{ended: false}} = state) do
    case find_player_number(state, account_id) do
      nil -> {:noreply, state}
      player_number -> {:noreply, mark_done(state, player_number)}
    end
  end

  def handle_cast({:done, _account_id}, state), do: {:noreply, state}

  def handle_cast(
        {:force_turn, account_id},
        %{status: :playing, engine: %Engine{ended: false}} = state
      ) do
    player_number = find_player_number(state, account_id)

    if player_number && time_left(state) <= 0 do
      player = Engine.player!(state.engine, player_number)
      state = post_system_message(state, "#{player.name} forced the turn to run.")
      {:noreply, run_turn(state)}
    else
      {:noreply, state}
    end
  end

  def handle_cast({:force_turn, _account_id}, state), do: {:noreply, state}

  # The four order-setters a player's territory clicks drive. Every clause
  # re-derives the acting seat from `account_id` and re-checks ownership against the
  # live engine state before touching it — a `phx-value-area` is just a number a
  # browser sent us, never trusted the way `GameController`'s session-bound `player`
  # was. An unauthorized/invalid order is a silent no-op, matching `GameController`'s
  # own `return 0` guards, not a crash — `Map.fetch!`-based `Engine.area!/2` would
  # take the whole game's GenServer down (every seated player, not just the sender)
  # on a bad area number, which a raw client param absolutely can be.
  def handle_cast(
        {:assign, account_id, area_number, amount},
        %{status: :playing, engine: %Engine{ended: false}} = state
      ) do
    with player_number when not is_nil(player_number) <- find_player_number(state, account_id),
         true <- valid_amount?(amount),
         true <- owns_area?(state, player_number, area_number) do
      {_amount, engine} = Engine.set_assigned(state.engine, area_number, amount)
      {:noreply, apply_order(state, engine)}
    else
      _ -> {:noreply, state}
    end
  end

  def handle_cast({:assign, _account_id, _area_number, _amount}, state), do: {:noreply, state}

  def handle_cast(
        {:unassign, account_id, area_number},
        %{status: :playing, engine: %Engine{ended: false}} = state
      ) do
    with player_number when not is_nil(player_number) <- find_player_number(state, account_id),
         true <- owns_area?(state, player_number, area_number) do
      {_amount, engine} = Engine.clear_assigned(state.engine, area_number)
      {:noreply, apply_order(state, engine)}
    else
      _ -> {:noreply, state}
    end
  end

  def handle_cast({:unassign, _account_id, _area_number}, state), do: {:noreply, state}

  def handle_cast(
        {:transfer, account_id, area_number, target_area_number, amount},
        %{status: :playing, engine: %Engine{ended: false}} = state
      ) do
    with player_number when not is_nil(player_number) <- find_player_number(state, account_id),
         true <- valid_amount?(amount),
         true <- owns_area?(state, player_number, area_number),
         true <- owns_area?(state, player_number, target_area_number) do
      {_amount, engine} =
        Engine.set_transfer(state.engine, area_number, target_area_number, amount)

      {:noreply, apply_order(state, engine)}
    else
      _ -> {:noreply, state}
    end
  end

  def handle_cast({:transfer, _account_id, _area_number, _target_area_number, _amount}, state),
    do: {:noreply, state}

  def handle_cast(
        {:attack, account_id, area_number, target_area_number, amount},
        %{status: :playing, engine: %Engine{ended: false}} = state
      ) do
    with player_number when not is_nil(player_number) <- find_player_number(state, account_id),
         true <- valid_amount?(amount),
         true <- owns_area?(state, player_number, area_number),
         true <- valid_area?(state, target_area_number),
         false <- owns_area?(state, player_number, target_area_number) do
      {_amount, engine} = Engine.set_attack(state.engine, area_number, target_area_number, amount)
      {:noreply, apply_order(state, engine)}
    else
      _ -> {:noreply, state}
    end
  end

  def handle_cast({:attack, _account_id, _area_number, _target_area_number, _amount}, state),
    do: {:noreply, state}

  # --- internals -----------------------------------------------------------

  # Port of `Game.SendForumMessage`: appends a line to the game's chat and pushes it to every
  # subscriber.
  defp post_message(state, source_id, source_name, text) do
    text = String.slice(text, 0, 2000)

    message = %{
      source_id: source_id,
      source_name: source_name,
      text: text,
      sent: DateTime.utc_now()
    }

    # Legacy rule: game chat is a `message` row addressed to `-game_id` (never emailed/pushed).
    Messaging.send_message(-state.game_id, source_id, source_name, text)
    GamePubSub.broadcast_add_message(state.game_id, message)
    %{state | messages: Enum.take([message | state.messages], @max_messages)}
  end

  # `SendForumMessage`'s default author: the game's own announcements come from the Computer.
  defp post_system_message(state, text),
    do: post_message(state, Accounts.computer_account_id(), Accounts.computer_name(), text)

  # Shared by {:start_game, account_id} (host-authorized) and :force_start (unconditional,
  # for tourney seeding) — everything past "who's allowed to start this" is identical.
  defp do_start(state) do
    engine = state |> new_engine() |> run_ai_turns()
    {:ok, db_game} = state.game_id |> GamesDb.get_game!() |> GamesDb.mark_active()

    state = %{
      state
      | status: :playing,
        engine: engine,
        turn_started_at: DateTime.utc_now(),
        db_last_turn_time: db_game.last_turn_time
    }

    persist_snapshot(state)
    GamePubSub.broadcast_reload(state.game_id)
    state
  end

  # The accepting half of `{:join, ...}`. A seat-row write that fails for any reason other than
  # "already seated" (see `GamesDb.seat/2`) refuses the join, so the roster and `game_players`
  # never disagree.
  defp seat_player(state, account_id, name) do
    # The invite row shares the seat's `(account_id, game_id)` unique index, so it has to go
    # first. Only touch it when this seat actually had one: an unconditional `DELETE ... WHERE`
    # for a row that doesn't exist takes an InnoDB gap lock on that index, which deadlocks
    # against the seat insert under concurrent transactions (seen as MyXQL 1213 across async
    # tests).
    invited? = Enum.any?(state.invites, &(&1.account_id == account_id))
    if invited?, do: GamesDb.clear_invite(state.game_id, account_id)

    case GamesDb.seat(state.game_id, account_id) do
      :ok ->
        number = length(state.players) + 1
        players = state.players ++ [{number, %{account_id: account_id, name: name}}]
        invites = Enum.reject(state.invites, &(&1.account_id == account_id))
        state = commit_lobby(%{state | players: players, invites: invites})
        {:reply, {:ok, number}, state}

      {:error, _changeset} ->
        if invited?, do: {:ok, _} = GamesDb.invite(state.game_id, account_id)
        {:reply, {:error, :seat_failed}, state}
    end
  end

  # One invite of an `{:invite, ...}` call, once the inviter's own seat is confirmed. Returns
  # `{result, state}` so a whole comma-separated list folds through one call.
  defp invite_one(state, inviter, login) do
    case Accounts.get_account_by_login(String.trim(login)) do
      nil ->
        {{:error, :account_not_found}, state}

      %{id: id} when id == inviter.account_id ->
        {{:error, :cannot_invite_self}, state}

      invitee ->
        cond do
          find_player_number(state, invitee.id) ->
            {{:error, :already_playing}, state}

          Enum.any?(state.invites, &(&1.account_id == invitee.id)) ->
            {{:error, :already_invited}, state}

          true ->
            {:ok, _} = GamesDb.invite(state.game_id, invitee.id)
            invites = state.invites ++ [%{account_id: invitee.id, name: invitee.name}]

            state =
              %{state | invites: invites}
              |> post_system_message("#{inviter.name} invited #{invitee.name} to this game.")
              |> commit_lobby()

            GamePubSub.broadcast_notification(
              invitee.id,
              "Game Invite",
              "You've been invited to a game of Global Combat.",
              "/Game-#{state.game_id}/"
            )

            {{:ok, invitee}, state}
        end
    end
  end

  # Port of `Game.EliminatePlayer` called mid-play (a live Quit) rather than from
  # `run_turn/1`'s own reinforcement pass — same engine call either way (the fix
  # direction: reuse the engine equivalent rather than reimplementing elimination here).
  # Doesn't advance games.turn/last_turn_time: this isn't a turn resolving, just a seat
  # dropping out mid-turn, so `run_turn/2`'s clock-advance machinery doesn't apply.
  #
  # The quitter is eliminated (and the game may end) exactly as if a turn had done it, so the
  # same results and tourney bookkeeping runs (`Game.EliminatePlayer` fires `OnEliminated` and,
  # via `End()`, `OnEnd` whichever path eliminated the player).
  defp eliminate_and_broadcast(state, player_number) do
    old_engine = state.engine
    engine = Engine.eliminate_player(old_engine, player_number)
    state = %{state | engine: engine}
    persist_snapshot(state)
    settle_results(state, old_engine)
    GamePubSub.broadcast_reload(state.game_id)
    state
  end

  # Shared tail of a lobby quit/kick: port of `Game.Unjoin` + `GameServer.PlayerUnjoined`. An
  # emptied lobby is deleted outright (`if (game.Players.Count <= 0) KillGame(...)`) rather than
  # persisted as an empty row — which would also let the next visitor take seat 1 of a private
  # game through `join/3`'s founding-join exemption. `:normal` keeps the `:transient` child from
  # being restarted by the supervisor.
  defp remove_from_lobby(state, number) do
    {^number, leaving} = Enum.find(state.players, fn {n, _p} -> n == number end)
    players = renumber_players(Enum.reject(state.players, fn {n, _p} -> n == number end))
    state = %{state | players: players}
    GamesDb.unseat(state.game_id, leaving.account_id)

    if players == [] do
      GamesDb.delete_game(state.game_id)
      GamePubSub.broadcast_reload(state.game_id)
      {:stop, :normal, :ok, state}
    else
      {:reply, :ok, commit_lobby(state)}
    end
  end

  # Port of `Game.UpdatePlayerNumbers` — reassigns 1..n by list position after a lobby
  # departure, so a later join's `length(players) + 1` never collides with a number a
  # remaining player still holds (e.g. players [1,2,3], 2 leaves: without renumbering the
  # next join would compute 3, colliding with the existing player 3).
  defp renumber_players(players) do
    players
    |> Enum.map(fn {_n, p} -> p end)
    |> Enum.with_index(1)
    |> Enum.map(fn {p, i} -> {i, p} end)
  end

  defp find_player(state, account_id) do
    case Enum.find(state.players, fn {_n, p} -> p.account_id == account_id end) do
      {_number, player} -> player
      nil -> nil
    end
  end

  defp find_player_number(state, account_id) do
    case Enum.find(state.players, fn {_n, p} -> p.account_id == account_id end) do
      {number, _p} -> number
      nil -> nil
    end
  end

  defp valid_amount?(amount), do: is_integer(amount) and amount >= 0

  defp valid_area?(state, number),
    do: is_integer(number) and Map.has_key?(state.engine.areas, number)

  defp owns_area?(state, player_number, area_number) do
    valid_area?(state, area_number) and
      Engine.area!(state.engine, area_number).owner_number == player_number
  end

  # Common tail of every order-setter above: land the new engine state, persist it
  # (so a crash/rehydrate mid-turn doesn't silently drop a queued order — same
  # `persist_snapshot/1` `start_game`/`run_turn` already use), and reload every
  # subscriber, including the sender's own view.
  defp apply_order(state, engine) do
    state = %{state | engine: engine}
    persist_snapshot(state)
    GamePubSub.broadcast_reload(state.game_id)
    state
  end

  defp time_left(%{turn_started_at: nil}), do: 0

  defp time_left(state) do
    deadline = DateTime.add(state.turn_started_at, state.turn_length_minutes * 60, :second)
    DateTime.diff(deadline, DateTime.utc_now(), :second)
  end

  @doc false
  def new_engine(state) do
    player_count = length(state.players)
    num_areas = MapInfo.num_areas(state.map_name)
    dealt = deal_areas(num_areas, player_count)

    areas =
      Map.new(dealt, fn {area_number, owner_number} ->
        {area_number, %Engine.Area{number: area_number, owner_number: owner_number, armies: 5}}
      end)

    # Port of `Game.cs Start()`'s "give initial armies to place and give army bonus for
    # players who didn't get country" loop (line ~327): every player starts with 20
    # unassigned armies, +5 more if they only got the base `NumAreas / CurrentPlayers`
    # share (no extra area from divvying up the remainder). `Player.Armies` folds that
    # pending pool in immediately, before any turn resolves — an earlier display bug was
    # `PlayerView`'s total not doing the same.
    initial_area_count = div(num_areas, player_count)

    players =
      Map.new(state.players, fn {number, p} ->
        owned = Enum.count(areas, fn {_n, a} -> a.owner_number == number end)
        unassigned = if owned == initial_area_count, do: 25, else: 20

        {number,
         %Engine.Player{
           number: number,
           account_id: p.account_id,
           name: p.name,
           areas: owned,
           armies: owned * 5 + unassigned,
           unassigned_armies: unassigned
         }}
      end)

    %Engine{
      map_name: state.map_name,
      rng: DotnetRandom.new(:rand.uniform(2_147_483_646)),
      turn: 1,
      is_non_random: state.is_non_random,
      reverse_attack_order: state.reverse_attack_order,
      minimum_armies: state.minimum_armies,
      is_training: state.is_training,
      areas: areas,
      players: players
    }
  end

  @doc "Round-robin deals `num_areas` areas across `player_count` players — see moduledoc for why this isn't the oracle's balanced `Start()`."
  def deal_areas(num_areas, player_count) do
    for area_number <- 1..num_areas do
      {area_number, rem(area_number - 1, player_count) + 1}
    end
  end

  # `RandomAi` was validated by the differential harness in isolation but
  # never wired into live play — a seat's `done` flag only ever flipped via a human's
  # `set_done`/`force_turn` cast, which never arrives for the reserved "Computer" account
  # (`Accounts.computer_account_id/0`, see `Engine.reset_done_flags/1`), so training games stuck
  # on turn 1 forever.
  # Ports `GameController.Create`'s `model.Join(1, "Computer", 0).Done = true` — the Computer
  # seat is marked done the instant its turn starts, not waited on — but additionally runs
  # `RandomAi.think/2` first (the oracle-side-only `RandomAiPlayer.Think` call in
  # `GameEngineService.cs` was never ported to the live .NET web app either, leaving that
  # "AI" a purely passive placeholder there; this wires it up for real so Training Mode's
  # opponent actually plays instead of just rubber-stamping "done").
  #
  # Passes `player.number` so `RandomAi` only draws from the Computer seat's own
  # areas — the unscoped `think/1` (no player number) is whole-board-random by design, but
  # that's only correct for `Harness`'s oracle-lockstep diffing, not for a live opponent
  # whose orders should be constrained to its own territories like a real player's would be.
  @doc """
  Queues the Computer seat's orders for the turn that just started and marks it done (see the
  comment above). Every path that starts a turn must call this — this server's own `run_turn`
  and `GlobalCombat.Games.LiveResolver`'s offline resolution alike — or a training game's
  Computer sits out the next turn.
  """
  def run_ai_turns(%Engine{ended: true} = engine), do: engine

  def run_ai_turns(engine) do
    Enum.reduce(Engine.players_in_order(engine), engine, fn player, engine ->
      if computer_seat?(player) and not Engine.eliminated?(player) do
        engine
        |> RandomAi.think(player.number)
        |> then(&put_in(&1.players[player.number].done, true))
      else
        engine
      end
    end)
  end

  defp computer_seat?(%Engine.Player{account_id: account_id}),
    do: Accounts.computer_account?(account_id)

  defp mark_done(state, player_number) do
    player = Engine.player!(state.engine, player_number)

    if player.done do
      state
    else
      state = update_in(state.engine.players[player_number], &%{&1 | done: true})

      if all_done?(state.engine) do
        run_turn(state)
      else
        GamePubSub.broadcast_set_done(state.game_id, player_number)
        state
      end
    end
  end

  defp all_done?(engine) do
    Engine.players_in_order(engine) |> Enum.all?(& &1.done)
  end

  # `advance_clock: true` (the default — every self-triggered run: all-players-done, force_turn)
  # advances games.prev_turn_time/last_turn_time itself, mirroring what
  # GlobalCombat.Games.Scheduling.claim_turn/2 would have done had the scheduler gotten there
  # first. `advance_clock: false` is only passed from the {:run_scheduled_turn, _} handler, whose
  # caller already advanced those columns via an actual claim_turn/2 call before handing off —
  # games.turn isn't one of them either way: persist_turn/4 writes it from the engine —
  # see GlobalCombat.Games.advance_turn/4's moduledoc for why running it again here would be a
  # double-advance, not idempotent.
  #
  # A finished game never runs another turn (`Game.RunTurn`'s `if (Ended) return;`) — the
  # callers are already gated on it, this is the last line of defence against re-running the
  # end-of-game side effects (tourney advancement, notifications, an empty turn log).
  defp run_turn(state, opts \\ [])
  defp run_turn(%{engine: %Engine{ended: true}} = state, _opts), do: state

  defp run_turn(state, opts) do
    advance_clock? = Keyword.get(opts, :advance_clock, true)
    old_engine = state.engine

    {resolved_engine, events} = Engine.resolve_turn(old_engine)
    turn_log = TurnLog.snapshot(old_engine, resolved_engine, events)
    engine = run_ai_turns(resolved_engine)
    now = DateTime.utc_now() |> DateTime.truncate(:second)

    state = %{
      state
      | engine: engine,
        turn_started_at: now,
        last_turn_log: turn_log
    }

    state =
      if advance_clock? do
        GamesDb.advance_turn(state.game_id, engine.turn, state.db_last_turn_time, now)
        %{state | db_last_turn_time: now, idle_turns: 0}
      else
        state
      end

    GamesDb.persist_turn(state.game_id, build_wire(state), TurnLog.encode(turn_log), engine.turn)

    settle_results(state, old_engine)

    # `engine.turn` has already advanced past the turn that just ran; name the one that ran,
    # matching the board's "Turn N results" label.
    for {number, account_id} <- notifiable_accounts(state) do
      GamePubSub.broadcast_notification(
        account_id,
        "Turn #{engine.turn - 1} Run",
        player_turn_summary(engine, number),
        "/Game-#{state.game_id}/"
      )
    end

    GamePubSub.broadcast_reload(state.game_id)
    state
  end

  defp same_time?(_a, nil), do: false
  defp same_time?(a, b), do: DateTime.compare(a, b) == :eq

  # Abandoned-game rule (legacy `ForceEndCheck`, 14 days): shortcut: counted in memory from
  # scheduler-run turns only, so a node restart resets it; upgrade to a persisted column if
  # deploys within 14 days of an abandoned game matter.
  defp abandon_after_turns(state) do
    len = state.turn_length_minutes
    div(14 * 24 * 60 + len - 1, len)
  end

  # A human seat is done or has queued orders (the Computer is always done, so it never counts).
  defp human_acted?(engine) do
    humans =
      engine
      |> Engine.players_in_order()
      |> Enum.reject(&(Engine.eliminated?(&1) or computer_seat?(&1)))

    Enum.any?(humans, fn p ->
      p.done or
        Enum.any?(Engine.areas_in_order(engine), fn a ->
          a.owner_number == p.number and (a.assigned_armies > 0 or a.command != :none)
        end)
    end)
  end

  # Port of the legacy `ForceEnd`: eliminate everyone still alive, weakest (areas, armies) first,
  # until the game ends; then the usual end-of-game bookkeeping.
  defp force_end(state) do
    old_engine = state.engine

    engine =
      old_engine
      |> Engine.players_in_order()
      |> Enum.reject(&Engine.eliminated?/1)
      |> Enum.sort_by(&{&1.areas, &1.armies})
      |> Enum.reduce_while(old_engine, fn p, e ->
        if e.ended, do: {:halt, e}, else: {:cont, Engine.eliminate_player(e, p.number)}
      end)

    state = %{state | engine: engine}
    persist_snapshot(state)
    settle_results(state, old_engine)
    GamePubSub.broadcast_reload(state.game_id)
    state
  end

  # The end-of-turn bookkeeping shared by `run_turn/2` and a mid-turn quit
  # (`eliminate_and_broadcast/2`): per-player results for anyone eliminated since
  # `old_engine`, and, once the game has ended, the finished flag plus tourney advancement.
  defp settle_results(state, old_engine) do
    engine = state.engine
    record_game_results(old_engine, engine)

    if engine.ended and not old_engine.ended do
      GamesDb.finish_game(state.game_id)

      # Wires the seam `Tourneys.finish_game/2`'s moduledoc documents but nothing
      # ever called outside tests -- mirrors `Web/Models/GameServer.cs`'s `Game.OnEnd` calling
      # into `Tourney.PlayerFinishedCheck`/`TourneyFinishedCheck`. Unconditional: `finish_game/2`
      # already no-ops (via `record_player_result/3`'s `Repo.get_by(TourneyGame, ...)` lookup)
      # for a game_id that isn't part of any tourney, so a plain lobby/training game costs one
      # harmless extra query rather than needing this call gated on a tourney_id this schema
      # doesn't have.
      Tourneys.finish_game(state.game_id, tourney_results(engine))
    end

    :ok
  end

  # Port of `GameServer.OnEliminated`/`OnEnd`'s non-training DB writes. `Engine.Game`
  # is deliberately pure (see its moduledoc), so unlike the C# original — which fires these as
  # side effects straight out of `EliminatePlayer`/`End` — this diffs `old_engine` against the
  # freshly-resolved `engine` to find the same two events: a player crossing from "in the game"
  # to `Engine.eliminated?/1` this turn (`OnEliminated`'s `games + 1`, for every loser except the
  # eventual winner, who also flips `eliminated?` true the instant `End()` sets `Place = 1`), and
  # the game itself transitioning to `ended` (`OnEnd`'s winner `wins + 1, games + 1` plus every
  # player's `rating + RatingChange`). `Engine.run_turn/1` no-ops once `ended`, so `old_engine`
  # and `engine` are identical on any later call and this naturally fires exactly once per event.
  defp record_game_results(_old_engine, %{is_training: true}), do: :ok

  defp record_game_results(old_engine, engine) do
    just_ended? = engine.ended and not old_engine.ended
    winner = if just_ended?, do: find_winner(engine)
    winner_number = winner && winner.number

    for player <- Engine.players_in_order(engine),
        player.number != winner_number,
        not Engine.eliminated?(Engine.player!(old_engine, player.number)),
        Engine.eliminated?(player) do
      Accounts.record_game_played(player.account_id)
    end

    if winner do
      Accounts.record_win(winner.account_id)

      for player <- Engine.players_in_order(engine), player.rating_change != 0 do
        Accounts.apply_rating_change(player.account_id, player.rating_change)
      end
    end

    :ok
  end

  defp find_winner(engine), do: Engine.players_in_order(engine) |> Enum.find(&(&1.place == 1))

  # Lobby counterpart of `persist_snapshot/1`: written on every roster/invite change so the
  # `:new` row can be rehydrated by `GlobalCombat.Games.Supervisor.ensure_started/1` after this
  # process dies — the original called `SaveGame` from `PlayerJoined`/`PlayerInvited` for the
  # same reason. Also what makes `GlobalCombat.Games.GameSummary` render a real "n/m players"
  # on Home instead of "0/ players" for a lobby.
  defp persist_lobby(%{status: :lobby} = state) do
    GamesDb.persist_serialized(state.game_id, GrpcHost.Game.encode(Wire.to_wire_lobby(state)))
  end

  # The common tail of every lobby mutation (join/quit/kick/invite): snapshot the new roster
  # and tell every subscriber — the lobby analogue of `apply_order/2` for the board.
  defp commit_lobby(%{status: :lobby} = state) do
    persist_lobby(state)
    GamePubSub.broadcast_reload(state.game_id)
    state
  end

  defp persist_snapshot(state) do
    GamesDb.persist_serialized(state.game_id, build_wire(state), state.engine.turn)
  end

  defp build_wire(state) do
    wire =
      Wire.to_wire_game(state.engine,
        game_id: state.game_id,
        turn_length_minutes: state.turn_length_minutes,
        max_players: state.max_players,
        is_fogged: state.is_fogged
      )

    GrpcHost.Game.encode(wire)
  end

  defp notifiable_accounts(state) do
    Enum.map(state.players, fn {number, p} -> {number, p.account_id} end)
  end

  defp player_turn_summary(engine, number) do
    player = Engine.player!(engine, number)
    "#{player.armies} armies, #{player.areas} areas."
  end

  # `Tourneys.finish_game/2`'s `results` shape: `[{account_id, place}]`. Every player has a
  # nonzero `place` by the time `engine.ended` is true (`Engine.eliminate_player/2` assigns it
  # on the way out, the engine's own end-game path backfills the last survivor's place as 1).
  defp tourney_results(engine) do
    Enum.map(Engine.players_in_order(engine), fn p -> {p.account_id, p.place} end)
  end
end
