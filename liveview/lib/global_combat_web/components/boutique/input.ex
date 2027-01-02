defmodule GlobalCombatWeb.Components.Boutique.Input do
  @moduledoc """
  Thin restyle of `GlobalCombatWeb.CoreComponents.input/1` onto semantic
  tokens — LiveView mirror of `components/react/Input` (itself a bare
  Mantine `TextInput` pass-through; "contract point for future defaults").
  """
  use Phoenix.Component

  attr :id, :any, default: nil
  attr :name, :any, default: nil
  attr :label, :string, default: nil
  attr :value, :any, default: nil
  attr :type, :string, default: "text"
  attr :field, Phoenix.HTML.FormField, default: nil
  attr :errors, :list, default: []
  attr :class, :any, default: nil
  attr :options, :list, default: nil, doc: "for type=\"select\""
  attr :prompt, :string, default: nil, doc: "for type=\"select\""
  attr :checked, :any, default: nil, doc: "for type=\"checkbox\""

  attr :rest, :global,
    include:
      ~w(autocomplete autofocus disabled form max maxlength min minlength pattern placeholder readonly required rows step)

  def input(assigns) do
    # With a `field`, only forward the id/name/value that were actually given: passing them as
    # `nil` stops CoreComponents.input/1 filling them in from the field (its `assign_new`),
    # which left field-driven inputs with no `name`, so the browser dropped them from the
    # submit. Without a field, CoreComponents needs all three keys, nil or not.
    given = Map.take(assigns, [:id, :name, :value])
    given = if assigns.field, do: Map.reject(given, fn {_k, v} -> is_nil(v) end), else: given

    # select/checkbox-only attrs: forwarded only when set, since CoreComponents declares
    # them without defaults.
    extra =
      assigns
      |> Map.take([:options, :prompt, :checked])
      |> Map.reject(fn {_k, v} -> is_nil(v) end)

    assigns =
      assign(assigns, given: Map.merge(given, extra), control_class: control_class(assigns))

    ~H"""
    <GlobalCombatWeb.CoreComponents.input
      {@given}
      label={@label}
      type={@type}
      field={@field}
      errors={@errors}
      class={@control_class}
      error_class="border-danger"
      {@rest}
    />
    """
  end

  defp control_class(%{type: "checkbox", class: class}),
    do: ["size-5 shrink-0 accent-primary", class]

  # `border-text-muted`, not `border-border`: the field fill equals the Card fill, so the
  # border alone marks the control and needs 3:1 against it (WCAG 1.4.11); `--color-border`
  # is ~1.3:1. The min-height makes every control a 44px touch target.
  defp control_class(%{class: class}) do
    [
      "w-full min-h-[var(--size-touch-target)] rounded-[var(--radius-sm)] border border-text-muted bg-surface text-text",
      "px-[var(--space-3)] py-[var(--space-2)] text-sm placeholder:text-text-muted",
      "focus:outline focus:outline-2 focus:outline-offset-2 focus:outline-focus-ring",
      class
    ]
  end
end
