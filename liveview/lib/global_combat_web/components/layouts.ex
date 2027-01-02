defmodule GlobalCombatWeb.Layouts do
  @moduledoc """
  This module holds layouts and related functionality
  used by your application.
  """
  use GlobalCombatWeb, :html

  # Embed all files in layouts/* within this module.
  # The default root.html.heex file contains the HTML
  # skeleton of your application, namely HTML headers
  # and other static content.
  embed_templates "layouts/*"

  @doc """
  Renders your app layout.

  This function is typically invoked from every template,
  and it often contains your application menu, sidebar,
  or similar.

  ## Examples

      <Layouts.app flash={@flash}>
        <h1>Content</h1>
      </Layouts.app>

  """
  attr :flash, :map, required: true, doc: "the map of flash messages"

  attr :current_scope, :map,
    default: nil,
    doc: "the current [scope](https://phoenix.hexdocs.pm/scopes.html)"

  slot :inner_block, required: true

  def app(assigns) do
    ~H"""
    <header class="navbar px-4 sm:px-6 lg:px-8">
      <div class="flex-1">
        <a href="/" class="flex-1 flex w-fit items-center gap-2">
          <img src={~p"/images/logo.svg"} width="36" />
          <span class="text-sm font-semibold">v{Application.spec(:phoenix, :vsn)}</span>
        </a>
      </div>
      <div class="flex-none">
        <ul class="flex flex-column px-1 space-x-4 items-center">
          <li>
            <a href="https://phoenixframework.org/" class="btn btn-ghost">Website</a>
          </li>
          <li>
            <a href="https://github.com/phoenixframework/phoenix" class="btn btn-ghost">GitHub</a>
          </li>
          <li>
            <.theme_toggle />
          </li>
          <li>
            <a href="https://phoenix.hexdocs.pm/overview.html" class="btn btn-primary">
              Get Started <span aria-hidden="true">&rarr;</span>
            </a>
          </li>
        </ul>
      </div>
    </header>

    <main class="px-4 py-20 sm:px-6 lg:px-8">
      <div class="mx-auto max-w-2xl space-y-4">
        {render_slot(@inner_block)}
      </div>
    </main>

    <.flash_group flash={@flash} />
    """
  end

  @doc """
  Shows the flash group with standard titles and content.

  ## Examples

      <.flash_group flash={@flash} />
  """
  attr :flash, :map, required: true, doc: "the map of flash messages"
  attr :id, :string, default: "flash-group", doc: "the optional id of flash container"

  def flash_group(assigns) do
    ~H"""
    <div id={@id} aria-live="polite">
      <.flash kind={:info} flash={@flash} />
      <.flash kind={:error} flash={@flash} />

      <.flash
        id="client-error"
        kind={:error}
        title={gettext("We can't find the internet")}
        phx-disconnected={
          show(".phx-client-error #client-error")
          |> JS.remove_attribute("hidden", to: ".phx-client-error #client-error")
        }
        phx-connected={hide("#client-error") |> JS.set_attribute({"hidden", ""})}
        hidden
      >
        {gettext("Attempting to reconnect")}
        <.icon name="hero-arrow-path" class="ml-1 size-3 motion-safe:animate-spin" />
      </.flash>

      <.flash
        id="server-error"
        kind={:error}
        title={gettext("Something went wrong!")}
        phx-disconnected={
          show(".phx-server-error #server-error")
          |> JS.remove_attribute("hidden", to: ".phx-server-error #server-error")
        }
        phx-connected={hide("#server-error") |> JS.set_attribute({"hidden", ""})}
        hidden
      >
        {gettext("Attempting to reconnect")}
        <.icon name="hero-arrow-path" class="ml-1 size-3 motion-safe:animate-spin" />
      </.flash>
    </div>
    """
  end

  @doc """
  Serializes `assigns[:open_chat_windows]` (`["3|Bob", ...]`, see
  `GlobalCombatWeb.UserAuth.fetch_open_chat_windows/2`) to the JSON `assets/js/chat.js` reads
  from `root.html.heex`'s `<meta name="open-chat-windows">` to replay open chat windows on
  every page load — the fetch/Channel equivalent of legacy `_Layout.cshtml`'s
  `$.popupChat(...)` replay loop.
  """
  def open_chat_windows_json(nil), do: "[]"

  def open_chat_windows_json(windows) do
    windows
    |> Enum.map(fn window ->
      [id, name] = String.split(window, "|", parts: 2)
      %{id: String.to_integer(id), name: name}
    end)
    |> Jason.encode!()
  end

  # Browser-tab titles for controller pages, keyed by view and template so the root layout
  # needs no per-action `page_title` assign. LiveViews and pages with a dynamic title
  # (Player Info, a tournament) assign `:page_title` themselves, which wins.
  @page_titles %{
    {GlobalCombatWeb.HomeHTML, "index.html"} => "Home",
    {GlobalCombatWeb.HomeHTML, "game_manual.html"} => "Game Manual",
    {GlobalCombatWeb.HomeHTML, "messages.html"} => "Messages",
    {GlobalCombatWeb.HomeHTML, "stats.html"} => "Site Stats",
    {GlobalCombatWeb.HomeHTML, "ip_addresses.html"} => "IP Address Login History",
    {GlobalCombatWeb.HomeHTML, "opt_out.html"} => "Email Opt Out",
    {GlobalCombatWeb.AccountSessionHTML, "new.html"} => "Log On",
    {GlobalCombatWeb.AccountRegistrationHTML, "new.html"} => "Register",
    {GlobalCombatWeb.AccountResetPasswordHTML, "new.html"} => "Lost Password",
    {GlobalCombatWeb.AccountResetPasswordHTML, "edit.html"} => "Choose a New Password",
    {GlobalCombatWeb.AccountSettingsHTML, "edit.html"} => "Account Settings",
    {GlobalCombatWeb.AccountContactHTML, "new.html"} => "Contact Us",
    {GlobalCombatWeb.TourneyHTML, "new.html"} => "Create a Tournament",
    {GlobalCombatWeb.ErrorHTML, "404.html"} => "Page not found",
    {GlobalCombatWeb.ErrorHTML, "500.html"} => "Something went wrong"
  }

  @doc "The page's browser-tab title, or nil to fall back to the bare site name."
  def page_title(%{page_title: title}) when is_binary(title), do: title

  def page_title(%{conn: %Plug.Conn{} = conn}) do
    @page_titles[{Phoenix.Controller.view_module(conn), Phoenix.Controller.view_template(conn)}]
  rescue
    # Error pages can render before any view/template is set on the conn.
    _ -> nil
  end

  def page_title(_assigns), do: nil

  @doc """
  Provides dark vs light theme toggle based on themes defined in app.css.

  See <head> in root.html.heex which applies the theme before page load.
  """
  def theme_toggle(assigns) do
    ~H"""
    <%!-- Boutique tokens, not daisyUI's base-* colors: those have no dark value under the
         "industry-dark" theme, which left light icons on a light pill (~1.2:1). --%>
    <div class="relative flex flex-row items-center rounded-full border border-border bg-surface-muted text-text">
      <div class="absolute w-1/3 h-full rounded-full border border-text-muted bg-background left-0 [[data-theme$=light]_&]:left-1/3 [[data-theme$=dark]_&]:left-2/3 [[data-theme-source=system]_&]:!left-0 transition-[left]" />

      <button
        :for={
          {theme, icon, label} <- [
            {"system", "hero-computer-desktop-micro", "Use system theme"},
            {"light", "hero-sun-micro", "Use light theme"},
            {"dark", "hero-moon-micro", "Use dark theme"}
          ]
        }
        type="button"
        class="relative flex size-[var(--size-touch-target)] cursor-pointer items-center justify-center"
        phx-click={JS.dispatch("phx:set-theme")}
        data-phx-theme={theme}
        aria-label={label}
      >
        <.icon name={icon} class="size-4" />
      </button>
    </div>
    """
  end
end
