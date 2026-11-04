defmodule BanterWeb.ThemeTest do
  use BanterWeb.ConnCase, async: true

  defp rendered_theme(conn) do
    conn
    |> get(~p"/users/log-in")
    |> html_response(200)
    |> LazyHTML.from_document()
    |> LazyHTML.query("html")
    |> LazyHTML.attribute("data-theme")
  end

  test "renders the theme stored in the cookie", %{conn: conn} do
    conn = put_req_cookie(conn, "banter_theme", "gruvbox-dark")

    assert rendered_theme(conn) == ["gruvbox-dark"]
  end

  test "falls back to the default theme without a cookie", %{conn: conn} do
    assert rendered_theme(conn) == ["banter"]
  end

  test "ignores unknown themes in the cookie", %{conn: conn} do
    conn = put_req_cookie(conn, "banter_theme", ~s(x" onload="alert(1))

    assert rendered_theme(conn) == ["banter"]
  end
end
