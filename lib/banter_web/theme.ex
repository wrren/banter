defmodule BanterWeb.Theme do
  @moduledoc """
  Colour themes.

  Every theme id needs a matching `[data-theme="…"]` palette in
  `assets/css/app.css`. The chosen theme is stored per browser in the
  `banter_theme` cookie (written client-side by the `ThemePicker`
  hook). `fetch_theme/2` reads it so the root layout renders `<html
  data-theme>` server-side, avoiding a flash of the default theme.
  """

  import Plug.Conn

  @cookie "banter_theme"
  @default "banter"

  @themes [
    %{id: "banter", name: "banter", family: "banter"},
    %{id: "gruvbox-dark-hard", name: "gruvbox dark hard", family: "gruvbox"},
    %{id: "gruvbox-dark", name: "gruvbox dark", family: "gruvbox"},
    %{id: "gruvbox-dark-soft", name: "gruvbox dark soft", family: "gruvbox"},
    %{id: "gruvbox-light-hard", name: "gruvbox light hard", family: "gruvbox"},
    %{id: "gruvbox-light", name: "gruvbox light", family: "gruvbox"},
    %{id: "gruvbox-light-soft", name: "gruvbox light soft", family: "gruvbox"},
    %{id: "one-dark", name: "one dark", family: "one"},
    %{id: "one-light", name: "one light", family: "one"},
    %{id: "solarized-dark", name: "solarized dark", family: "solarized"},
    %{id: "solarized-light", name: "solarized light", family: "solarized"},
    %{id: "material", name: "material", family: "material"},
    %{id: "material-darker", name: "material darker", family: "material"},
    %{id: "material-ocean", name: "material ocean", family: "material"},
    %{id: "material-palenight", name: "material palenight", family: "material"},
    %{id: "material-lighter", name: "material lighter", family: "material"}
  ]

  @ids Enum.map(@themes, & &1.id)

  @doc "All themes, in display order."
  def themes, do: @themes

  @doc "The theme used when none (or an unknown one) is stored."
  def default, do: @default

  @doc "Name of the cookie holding the selected theme id."
  def cookie, do: @cookie

  @doc """
  Plug that assigns `:theme` from the theme cookie, falling back to the
  default for missing or unknown values.
  """
  def fetch_theme(conn, _opts) do
    conn = fetch_cookies(conn)

    theme =
      case conn.cookies[@cookie] do
        theme when theme in @ids -> theme
        _ -> @default
      end

    assign(conn, :theme, theme)
  end
end
