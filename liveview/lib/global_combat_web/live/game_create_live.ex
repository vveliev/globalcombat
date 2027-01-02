defmodule GlobalCombatWeb.GameCreateLive do
  @moduledoc """
  Port of `Views/Game/Create.cshtml` + `GameController.Create`. Creates a
  `GlobalCombat.Games.Live` lobby and joins the creating account as player 1 (mirroring
  the original's `model.Join(Account.Id, ...)` right after `GameServer.SaveNewGame`),
  then redirects to the board.

  The form now exposes all 9 of the legacy settings — `GlobalCombat.Games.Server`
  already accepted `is_training`/`minimum_armies`/`turn_length_minutes` (this module's
  moduledoc just hadn't caught up to submit them). Training Mode additionally auto-joins
  the reserved "Computer" account (`Accounts.computer_account_id/0`) and forces
  `max_players` to 2, mirroring `GameController.Create`'s `if (model.IsTraining)` branches
  — without a second seat the lobby could never reach `Server.start_game/2`'s `>= 2` guard.

  Private Invite Only is enforced by `Server`'s join check (invited accounts and the Computer
  seat only) and keeps the game out of the public new-games list.
  """

  use GlobalCombatWeb, :live_view

  import GlobalCombatWeb.Components.SiteChrome, only: [site_chrome: 1, page_header: 1]

  alias GlobalCombat.Accounts
  alias GlobalCombat.Games.Live, as: Games
  import GlobalCombatWeb.Components.InlineMessage, only: [inline_message: 1]
  alias GlobalCombatWeb.Components.Boutique.{Button, Card, Input}

  @impl true
  def mount(_params, _session, socket) do
    if socket.assigns.current_account do
      {:ok,
       assign(socket,
         page_title: "New Game",
         map_name: "original",
         max_players: 6,
         is_fogged: false,
         reverse_attack_order: false,
         is_non_random: false,
         is_training: false,
         turn_length_minutes: 1440,
         minimum_armies: 3,
         is_private: false
       )}
    else
      {:ok,
       socket
       |> put_flash(:error, "You must be logged in to create a game.")
       |> push_navigate(to: ~p"/")}
    end
  end

  @impl true
  def handle_event("create", params, socket) do
    account = socket.assigns.current_account

    case parse_settings(params) do
      {:ok, settings} ->
        game_id = Games.create_game(settings)
        {:ok, 1} = Games.join(game_id, account.id, account.name)

        if settings.is_training,
          do:
            {:ok, 2} =
              Games.join(game_id, Accounts.computer_account_id(), Accounts.computer_name())

        {:noreply, push_navigate(socket, to: ~p"/Game-#{game_id}")}

      :error ->
        {:noreply, assign(socket, :error, "Invalid game settings.")}
    end
  end

  # Form values are untrusted: accept only what the form's own options offer.
  @turn_lengths [1, 2, 5, 60, 1440, 4320]
  @maps %{"original" => :original, "elements" => :elements}

  defp parse_settings(params) do
    is_training = params["is_training"] == "true"

    with {:ok, map_name} <- Map.fetch(@maps, params["map_name"]),
         {:ok, turn_length} <- int_in(params["turn_length_minutes"], @turn_lengths),
         {:ok, minimum_armies} <- int_in(params["minimum_armies"], 0..5),
         {:ok, max_players} <-
           if(is_training, do: {:ok, 2}, else: int_in(params["max_players"], 2..8)) do
      {:ok,
       %{
         map_name: map_name,
         max_players: max_players,
         is_fogged: params["is_fogged"] == "true",
         reverse_attack_order: params["reverse_attack_order"] == "true",
         is_non_random: params["is_non_random"] == "true",
         is_training: is_training,
         turn_length_minutes: turn_length,
         minimum_armies: minimum_armies,
         is_private: params["is_private"] == "true"
       }}
    end
  end

  defp int_in(value, allowed) when is_binary(value) do
    case Integer.parse(value) do
      {n, ""} -> if n in allowed, do: {:ok, n}, else: :error
      _ -> :error
    end
  end

  defp int_in(_value, _allowed), do: :error

  @impl true
  def render(assigns) do
    ~H"""
    <.site_chrome current_account={@current_account} current_path={assigns[:current_path]}>
      <div class="mx-auto w-full max-w-md py-[var(--space-6)] sm:py-[var(--space-8)] flex flex-col gap-[var(--space-5)]">
        <.page_header title="Create a New Game" kicker="New game" />

        <Card.card>
          <div class="flex flex-col gap-[var(--space-5)]">
            <.inline_message :if={assigns[:error]} id="create-error" intent="danger">
              {@error}
            </.inline_message>

            <form id="create-game" phx-submit="create" class="flex flex-col gap-[var(--space-4)]">
              <Input.input type="checkbox" id="is_training" name="is_training" label="Training Mode" />
              <Input.input
                type="select"
                id="max_players"
                name="max_players"
                label="Max Number of Players"
                options={2..8}
                value={6}
              />
              <Input.input
                type="select"
                id="map_name"
                name="map_name"
                label="Map"
                options={[{"World War I Era", "original"}, {"Battle of the Elements", "elements"}]}
                value="original"
              />
              <Input.input
                type="select"
                id="turn_length_minutes"
                name="turn_length_minutes"
                label="Turn Timeout Length"
                options={[
                  {"1 Minute", 1},
                  {"2 Minutes", 2},
                  {"5 Minutes", 5},
                  {"1 Hour", 60},
                  {"1 Day", 1440},
                  {"3 Days", 4320}
                ]}
                value={1440}
                aria-describedby="turn-length-hint"
              />
              <p id="turn-length-hint" class="-mt-[var(--space-3)] text-xs text-text-muted">
                When the force turn becomes available. Please force turn sparingly.
              </p>
              <Input.input type="checkbox" id="is_fogged" name="is_fogged" label="Fog of War" />
              <Input.input
                type="select"
                id="minimum_armies"
                name="minimum_armies"
                label="Minimum Army Bonus"
                options={0..5}
                value={3}
                aria-describedby="minimum-armies-hint"
              />
              <p id="minimum-armies-hint" class="-mt-[var(--space-3)] text-xs text-text-muted">
                Minimum number of new armies given each turn.
              </p>
              <Input.input
                type="checkbox"
                id="reverse_attack_order"
                name="reverse_attack_order"
                label="Reverse Attack Order"
              />
              <Input.input
                type="checkbox"
                id="is_non_random"
                name="is_non_random"
                label="Non-Random Attacks"
              />
              <Input.input
                type="checkbox"
                id="is_private"
                name="is_private"
                label="Private Invite Only"
              />

              <Button.button
                type="submit"
                class="w-full min-h-[var(--size-touch-target)] touch-manipulation"
              >
                Create Game
              </Button.button>
            </form>
          </div>
        </Card.card>
      </div>
    </.site_chrome>
    """
  end
end
