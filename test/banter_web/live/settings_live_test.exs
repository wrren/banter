defmodule BanterWeb.SettingsLiveTest do
  use BanterWeb.ConnCase, async: true

  import Phoenix.LiveViewTest
  import Banter.TestFixtures

  alias Banter.{Accounts, Providers}

  setup :register_and_log_in_user

  test "renders the password change form", %{conn: conn, user: user} do
    {:ok, view, _html} = live(conn, ~p"/users/settings")

    assert has_element?(view, "#password-form")
    assert has_element?(view, "#password-form input[name='user[current_password]']")
    assert has_element?(view, "#password-form input[name='user[password]']")
    assert has_element?(view, "#password-form input[name='user[password_confirmation]']")
    assert render(view) =~ user.username
  end

  test "validates the new password inline", %{conn: conn} do
    {:ok, view, _html} = live(conn, ~p"/users/settings")

    html =
      view
      |> element("#password-form")
      |> render_change(%{
        user: %{current_password: "x", password: "short", password_confirmation: "short"}
      })

    assert html =~ "should be at least"
  end

  test "changes the password and redirects to login", %{conn: conn, user: user} do
    {:ok, view, _html} = live(conn, ~p"/users/settings")

    view
    |> element("#password-form")
    |> render_submit(%{
      user: %{
        current_password: valid_password(),
        password: "a brand new password",
        password_confirmation: "a brand new password"
      }
    })

    assert_redirect(view, "/users/log-in")

    # old password no longer works, new one does
    assert is_nil(Accounts.get_user_by_username_and_password(user.username, valid_password()))

    assert Accounts.get_user_by_username_and_password(user.username, "a brand new password")
  end

  test "rejects a wrong current password", %{conn: conn, user: user} do
    {:ok, view, _html} = live(conn, ~p"/users/settings")

    html =
      view
      |> element("#password-form")
      |> render_submit(%{
        user: %{
          current_password: "wrong password",
          password: "a brand new password",
          password_confirmation: "a brand new password"
        }
      })

    assert html =~ "is not correct"
    assert Accounts.get_user_by_username_and_password(user.username, valid_password())
  end

  test "rejects mismatched confirmation", %{conn: conn, user: user} do
    {:ok, view, _html} = live(conn, ~p"/users/settings")

    html =
      view
      |> element("#password-form")
      |> render_submit(%{
        user: %{
          current_password: valid_password(),
          password: "a brand new password",
          password_confirmation: "does not match"
        }
      })

    assert html =~ "does not match password"
    assert Accounts.get_user_by_username_and_password(user.username, valid_password())
  end

  describe "model discovery" do
    @provider_params %{
      "name" => "Test",
      "type" => "openai_compatible",
      "base_url" => "https://provider.test/v1",
      "api_key" => "provider-key"
    }

    defp stub_models(models) do
      Req.Test.stub(Banter.LLM.OpenAI, fn conn ->
        assert conn.request_path == "/v1/models"
        assert Plug.Conn.get_req_header(conn, "authorization") == ["Bearer provider-key"]
        Req.Test.json(conn, %{"data" => models})
      end)
    end

    defp add_button(provider, name) do
      "#discovered-models-#{provider.id} button[phx-value-name='#{name}']"
    end

    test "adding a provider discovers models that can be picked", %{conn: conn, user: user} do
      stub_models([
        %{"id" => "known", "context_length" => 32_000, "supported_parameters" => []},
        %{"id" => "unknown"}
      ])

      {:ok, view, _html} = live(conn, ~p"/users/settings")
      assert has_element?(view, "#provider-form input[type=checkbox][checked]")

      view |> form("#provider-form", provider: @provider_params) |> render_submit()
      render_async(view)

      [provider] = Providers.list_providers(user.id)
      assert provider.models == []

      view |> element(add_button(provider, "known")) |> render_click()
      refute has_element?(view, add_button(provider, "known"))

      view
      |> form("#discovery-form-#{provider.id}", discovery: %{context_limit: "8192"})
      |> render_change()

      view |> element(add_button(provider, "unknown")) |> render_click()

      models = Map.new(Providers.list_models(provider.id), &{&1.name, &1})
      assert %{context_limit: 32_000, supports_tools: false} = models["known"]
      assert %{context_limit: 8192, supports_tools: true} = models["unknown"]
      assert Decimal.equal?(models["unknown"].compaction_threshold, "0.8")
    end

    test "opting out skips discovery", %{conn: conn, user: user} do
      {:ok, view, _html} = live(conn, ~p"/users/settings")

      view
      |> form("#provider-form", provider: Map.put(@provider_params, "discover_models", "false"))
      |> render_submit()

      [provider] = Providers.list_providers(user.id)
      refute has_element?(view, "#discovery-panel-#{provider.id}")
      assert has_element?(view, "#discover-models-#{provider.id}")
    end

    test "existing providers can discover, filter and close", %{conn: conn, user: user} do
      stub_models(for n <- 1..60, do: %{"id" => "model-#{n}", "context_length" => 1000})
      {:ok, provider} = Providers.create_provider(user.id, @provider_params)
      {:ok, view, _html} = live(conn, ~p"/users/settings")

      view |> element("#discover-models-#{provider.id}") |> render_click()
      render_async(view)
      assert render(view) =~ "showing 50 of 60"
      refute has_element?(view, add_button(provider, "model-9"))

      view
      |> form("#discovery-form-#{provider.id}", discovery: %{filter: "MODEL-9"})
      |> render_change()

      assert has_element?(view, add_button(provider, "model-9"))
      refute has_element?(view, add_button(provider, "model-1"))

      view |> element("#close-discovery-#{provider.id}") |> render_click()
      refute has_element?(view, "#discovery-panel-#{provider.id}")
    end

    test "shows discovery errors and keeps manual entry", %{conn: conn, user: user} do
      Req.Test.stub(Banter.LLM.OpenAI, &Plug.Conn.send_resp(&1, 404, "nope"))
      {:ok, provider} = Providers.create_provider(user.id, @provider_params)
      {:ok, view, _html} = live(conn, ~p"/users/settings")

      view |> element("#discover-models-#{provider.id}") |> render_click()
      render_async(view)

      assert has_element?(view, "#discovery-error-#{provider.id}", "HTTP 404")
      assert has_element?(view, "#model-form-#{provider.id}")
    end

    test "cannot discover through another user's provider", %{conn: conn} do
      {:ok, provider} = Providers.create_provider(user_fixture().id, @provider_params)
      {:ok, view, _html} = live(conn, ~p"/users/settings")

      render_click(view, "discover_models", %{"provider_id" => to_string(provider.id)})
      refute has_element?(view, "#discovery-panel-#{provider.id}")
    end
  end
end
