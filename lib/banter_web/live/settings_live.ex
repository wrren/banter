defmodule BanterWeb.SettingsLive do
  @moduledoc """
  Account settings: change password, pick a theme, manage providers and
  models.

  Changing the password invalidates all sessions, so on success the user
  is redirected to the login page to sign back in with the new password.
  """
  use BanterWeb, :live_view

  alias Banter.{Accounts, Providers}
  alias BanterWeb.Theme

  # Endpoints like OpenRouter list hundreds of models; render only the
  # first matches and let the filter narrow the rest.
  @max_discovered_shown 50

  # Used for models whose endpoint doesn't report a context limit.
  @fallback_context_limit "128000"

  @impl true
  def mount(_params, _session, socket) do
    user = socket.assigns.current_scope.user

    providers = Providers.list_providers(user.id)

    {:ok,
     assign(socket,
       form: to_form(Accounts.change_user_password(user)),
       providers: providers,
       provider_form: new_provider_form(),
       model_forms: %{},
       discoveries: %{},
       themes: Theme.themes(),
       page_title: "settings · banter"
     )}
  end

  @impl true
  def handle_event("validate", %{"user" => params}, socket) do
    changeset =
      socket.assigns.current_scope.user
      |> Accounts.change_user_password(params)
      |> Map.put(:action, :validate)

    {:noreply, assign(socket, form: to_form(changeset))}
  end

  def handle_event("change_password", %{"user" => params}, socket) do
    user = socket.assigns.current_scope.user

    case Accounts.update_user_password(user, params["current_password"], params) do
      {:ok, _user} ->
        {:noreply,
         socket
         |> put_flash(:info, "Password updated. Please sign in with your new password.")
         |> push_navigate(to: ~p"/users/log-in")}

      {:error, changeset} ->
        {:noreply, assign(socket, form: to_form(changeset))}
    end
  end

  def handle_event("validate_provider", %{"provider" => params}, socket) do
    {:noreply, assign(socket, provider_form: to_form(params, as: :provider))}
  end

  def handle_event("add_provider", %{"provider" => params}, socket) do
    user = socket.assigns.current_scope.user

    case Providers.create_provider(user.id, params) do
      {:ok, provider} ->
        providers = Providers.list_providers(user.id)

        socket =
          socket
          |> assign(providers: providers, provider_form: new_provider_form())
          |> put_flash(:info, "Provider added.")

        if params["discover_models"] == "true" do
          {:noreply, start_discovery(socket, provider)}
        else
          {:noreply, socket}
        end

      {:error, changeset} ->
        {:noreply, assign(socket, provider_form: to_form(changeset, as: :provider))}
    end
  end

  def handle_event("delete_provider", %{"id" => id}, socket) do
    user = socket.assigns.current_scope.user

    case Integer.parse(id) do
      {provider_id, _} ->
        provider = Providers.get_provider(provider_id)

        if provider && provider.user_id == user.id do
          {:ok, _} = Providers.delete_provider(provider)
          providers = Providers.list_providers(user.id)
          {:noreply, assign(socket, providers: providers)}
        else
          {:noreply, socket}
        end

      :error ->
        {:noreply, socket}
    end
  end

  def handle_event("discover_models", %{"provider_id" => provider_id}, socket) do
    case find_provider(socket, provider_id) do
      nil -> {:noreply, socket}
      provider -> {:noreply, start_discovery(socket, provider)}
    end
  end

  def handle_event("close_discovery", %{"provider_id" => provider_id}, socket) do
    case find_provider(socket, provider_id) do
      nil ->
        {:noreply, socket}

      provider ->
        {:noreply,
         socket
         |> cancel_async({:discover_models, provider.id})
         |> update(:discoveries, &Map.delete(&1, provider.id))}
    end
  end

  def handle_event(
        "update_discovery",
        %{"provider_id" => provider_id, "discovery" => params},
        socket
      ) do
    with %{id: id} <- find_provider(socket, provider_id),
         %{} = discovery <- socket.assigns.discoveries[id] do
      {:noreply, put_discovery(socket, id, %{discovery | form: discovery_form(id, params)})}
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_event(
        "add_discovered_model",
        %{"provider_id" => provider_id, "name" => name},
        socket
      ) do
    with %{id: id} <- find_provider(socket, provider_id),
         %{} = discovery <- socket.assigns.discoveries[id],
         %{} = model <- Enum.find(discovery.models, &(&1.name == name)) do
      attrs = %{
        "name" => model.name,
        "context_limit" => model.context_limit || discovery.form[:context_limit].value,
        "supports_tools" => model.supports_tools != false
      }

      case Providers.create_model(id, attrs) do
        {:ok, _model} ->
          providers = Providers.list_providers(socket.assigns.current_scope.user.id)
          {:noreply, assign(socket, providers: providers)}

        {:error, changeset} ->
          {:noreply, put_flash(socket, :error, "Couldn't add #{name}: #{first_error(changeset)}")}
      end
    else
      _ -> {:noreply, socket}
    end
  end

  def handle_event("validate_model", %{"provider_id" => provider_id, "model" => params}, socket) do
    model_forms =
      Map.put(
        socket.assigns.model_forms,
        String.to_integer(provider_id),
        to_form(params, as: :model)
      )

    {:noreply, assign(socket, model_forms: model_forms)}
  end

  def handle_event("add_model", %{"provider_id" => provider_id, "model" => params}, socket) do
    user = socket.assigns.current_scope.user

    case Integer.parse(provider_id) do
      {provider_id_val, _} ->
        provider = Providers.get_provider(provider_id_val)

        if provider && provider.user_id == user.id do
          case Providers.create_model(provider.id, params) do
            {:ok, _model} ->
              providers = Providers.list_providers(user.id)
              model_forms = Map.delete(socket.assigns.model_forms, provider_id_val)
              {:noreply, assign(socket, providers: providers, model_forms: model_forms)}

            {:error, changeset} ->
              model_forms =
                Map.put(
                  socket.assigns.model_forms,
                  provider_id_val,
                  to_form(changeset, as: :model)
                )

              {:noreply, assign(socket, model_forms: model_forms)}
          end
        else
          {:noreply, socket}
        end

      :error ->
        {:noreply, socket}
    end
  end

  def handle_event(
        "delete_model",
        %{"provider_id" => provider_id, "model_id" => model_id},
        socket
      ) do
    user = socket.assigns.current_scope.user

    case {Integer.parse(provider_id), Integer.parse(model_id)} do
      {{provider_id_val, _}, {model_id_val, _}} ->
        provider = Providers.get_provider(provider_id_val)

        if provider && provider.user_id == user.id do
          model = Providers.get_model(model_id_val)

          if model && model.provider_id == provider_id_val do
            {:ok, _} = Providers.delete_model(model)
            providers = Providers.list_providers(user.id)
            {:noreply, assign(socket, providers: providers)}
          else
            {:noreply, socket}
          end
        else
          {:noreply, socket}
        end

      _ ->
        {:noreply, socket}
    end
  end

  @impl true
  def handle_async({:discover_models, provider_id}, result, socket) do
    case socket.assigns.discoveries[provider_id] do
      nil ->
        {:noreply, socket}

      discovery ->
        discovery =
          case result do
            {:ok, {:ok, models}} ->
              %{discovery | status: :ok, models: models}

            {:ok, {:error, reason}} ->
              %{discovery | status: :error, error: reason}

            {:exit, _reason} ->
              %{discovery | status: :error, error: "the request could not be completed"}
          end

        {:noreply, put_discovery(socket, provider_id, discovery)}
    end
  end

  defp start_discovery(socket, provider) do
    discovery = %{
      status: :loading,
      models: [],
      error: nil,
      form:
        discovery_form(provider.id, %{
          "filter" => "",
          "context_limit" => @fallback_context_limit
        })
    }

    socket
    |> put_discovery(provider.id, discovery)
    |> start_async({:discover_models, provider.id}, fn -> Providers.discover_models(provider) end)
  end

  defp put_discovery(socket, provider_id, discovery) do
    update(socket, :discoveries, &Map.put(&1, provider_id, discovery))
  end

  defp discovery_form(provider_id, params) do
    to_form(params, as: :discovery, id: "discovery-#{provider_id}")
  end

  defp new_provider_form, do: to_form(%{"discover_models" => "true"}, as: :provider)

  # `@providers` only ever holds the current user's providers.
  defp find_provider(socket, id) do
    Enum.find(socket.assigns.providers, &(to_string(&1.id) == id))
  end

  defp first_error(changeset) do
    [{field, error} | _] = changeset.errors
    "#{Phoenix.Naming.humanize(field)} #{translate_error(error)}"
  end

  attr :provider, :map, required: true
  attr :discovery, :map, required: true

  defp discovery_panel(assigns) do
    filter = String.downcase(String.trim(assigns.discovery.form[:filter].value || ""))

    matches =
      Enum.filter(assigns.discovery.models, &String.contains?(String.downcase(&1.name), filter))

    assigns =
      assign(assigns,
        shown: Enum.take(matches, @max_discovered_shown),
        match_count: length(matches),
        added: MapSet.new(assigns.provider.models, & &1.name),
        unknown_limits?: Enum.any?(assigns.discovery.models, &is_nil(&1.context_limit))
      )

    ~H"""
    <div
      id={"discovery-panel-#{@provider.id}"}
      class="space-y-2 rounded border border-term-border bg-term-bg p-3"
    >
      <div class="flex items-center justify-between">
        <p class="text-xs text-term-dim">available models</p>
        <button
          type="button"
          id={"close-discovery-#{@provider.id}"}
          phx-click="close_discovery"
          phx-value-provider_id={@provider.id}
          title="Close"
          class="text-term-faint transition-colors hover:text-term-fg cursor-pointer"
        >
          <.icon name="hero-x-mark" class="size-3.5" />
        </button>
      </div>

      <%= cond do %>
        <% @discovery.status == :loading -> %>
          <p class="flex items-center gap-1.5 text-xs text-term-faint">
            <.icon name="hero-arrow-path" class="size-3 animate-spin" /> asking {@provider.base_url}…
          </p>
        <% @discovery.status == :error -> %>
          <p id={"discovery-error-#{@provider.id}"} class="break-words text-xs text-term-red">
            model discovery failed: {@discovery.error}
          </p>
          <p class="text-xs text-term-faint">you can still add models by name below</p>
        <% @discovery.models == [] -> %>
          <p class="text-xs text-term-faint">the endpoint reported no models</p>
        <% true -> %>
          <.form
            for={@discovery.form}
            id={"discovery-form-#{@provider.id}"}
            phx-change="update_discovery"
            phx-submit="update_discovery"
          >
            <input type="hidden" name="provider_id" value={@provider.id} />
            <div class={["grid items-end gap-2", @unknown_limits? && "grid-cols-[1fr_10rem]"]}>
              <.input
                field={@discovery.form[:filter]}
                type="text"
                label="filter"
                placeholder="type to search"
                autocomplete="off"
                phx-debounce="150"
              />
              <.input
                :if={@unknown_limits?}
                field={@discovery.form[:context_limit]}
                type="number"
                label="context if unknown"
                min="1"
              />
            </div>
          </.form>

          <ul id={"discovered-models-#{@provider.id}"} class="max-h-72 space-y-1 overflow-y-auto">
            <li
              :for={model <- @shown}
              class="flex items-center gap-3 rounded px-2 py-1 transition-colors hover:bg-term-panel"
            >
              <span class="min-w-0 flex-1 truncate text-sm text-term-fg" title={model.name}>
                {model.name}
              </span>
              <span class="shrink-0 text-xs text-term-faint">
                {format_context_limit(model.context_limit)} ctx<span :if={
                  model.supports_tools == false
                }> · no tools</span>
              </span>
              <span
                :if={MapSet.member?(@added, model.name)}
                class="w-12 shrink-0 text-right text-xs text-term-faint"
              >
                added
              </span>
              <button
                :if={!MapSet.member?(@added, model.name)}
                type="button"
                phx-click="add_discovered_model"
                phx-value-provider_id={@provider.id}
                phx-value-name={model.name}
                aria-label={"Add #{model.name}"}
                class="w-12 shrink-0 text-right text-xs text-term-green transition-opacity hover:opacity-70 cursor-pointer"
              >
                + add
              </button>
            </li>
          </ul>
          <p :if={@match_count == 0} class="text-xs text-term-faint">no models match</p>
          <p :if={@match_count > length(@shown)} class="text-xs text-term-faint">
            showing {length(@shown)} of {@match_count} — filter to narrow the list
          </p>
      <% end %>
    </div>
    """
  end

  @impl true
  def render(assigns) do
    ~H"""
    <Layouts.app flash={@flash} current_scope={@current_scope}>
      <div class="flex h-full">
        <%!-- Sidebar --%>
        <aside class="flex w-64 shrink-0 flex-col border-r border-term-border bg-term-panel">
          <div class="border-b border-term-border px-3 py-3">
            <.link navigate={~p"/"} class="text-term-green font-bold tracking-tight">
              banter<span class="banter-cursor">▊</span>
            </.link>
          </div>

          <nav class="flex-1 overflow-y-auto py-2">
            <p class="px-3 pb-1 text-xs uppercase tracking-wider text-term-faint">settings</p>
            <a
              href="#account"
              class="block px-3 py-1.5 text-sm text-term-dim transition-colors hover:text-term-fg"
            >
              account
            </a>
            <a
              href="#appearance"
              class="block px-3 py-1.5 text-sm text-term-dim transition-colors hover:text-term-fg"
            >
              appearance
            </a>
            <a
              href="#providers"
              class="block px-3 py-1.5 text-sm text-term-dim transition-colors hover:text-term-fg"
            >
              providers
            </a>
          </nav>

          <div class="space-y-2 border-t border-term-border px-3 py-3">
            <.link
              id="back-to-chat"
              navigate={~p"/"}
              class="flex items-center gap-1.5 rounded border border-term-border px-2.5 py-1.5 text-sm text-term-cyan transition-colors hover:border-term-cyan/50 hover:bg-term-cyan/10"
            >
              <.icon name="hero-arrow-left" class="size-3.5" /> back to chat
            </.link>
            <div class="flex items-center justify-between">
              <span
                class="truncate text-sm text-term-dim"
                title={"signed in as #{@current_scope.user.username}"}
              >
                <span class="text-term-faint">@</span>{@current_scope.user.username}
              </span>
              <.link
                id="logout-link"
                href={~p"/users/log-out"}
                method="delete"
                title="Log out"
                class="text-term-faint transition-colors hover:text-term-red"
              >
                <.icon name="hero-arrow-right-on-rectangle" class="size-4" />
              </.link>
            </div>
          </div>
        </aside>

        <%!-- Main panel --%>
        <div class="flex min-w-0 flex-1 flex-col">
          <header class="flex items-center gap-3 border-b border-term-border px-6 py-3">
            <h1 class="min-w-0 flex-1 truncate text-sm text-term-fg font-medium">settings</h1>
          </header>

          <div class="flex-1 overflow-y-auto">
            <div class="mx-auto max-w-2xl space-y-8 px-6 py-6">
              <%!-- Account --%>
              <section id="account" class="scroll-mt-6 space-y-3">
                <div>
                  <h2 class="text-sm text-term-green font-medium">account</h2>
                  <p class="text-xs text-term-faint">
                    change your password — you will be signed out afterwards
                  </p>
                </div>

                <.form
                  for={@form}
                  id="password-form"
                  phx-change="validate"
                  phx-submit="change_password"
                  class="space-y-3 rounded border border-term-border bg-term-panel p-4"
                >
                  <.input
                    field={@form[:current_password]}
                    type="password"
                    label="current password"
                    autocomplete="current-password"
                    required
                  />
                  <.input
                    field={@form[:password]}
                    type="password"
                    label="new password (12+ characters)"
                    autocomplete="new-password"
                    required
                  />
                  <.input
                    field={@form[:password_confirmation]}
                    type="password"
                    label="confirm new password"
                    autocomplete="new-password"
                    required
                  />
                  <.button
                    id="change-password-button"
                    variant="primary"
                    class="inline-flex w-full items-center justify-center gap-1.5 rounded border px-3 py-1.5 text-sm transition-colors cursor-pointer border-term-green/50 text-term-green hover:bg-term-green/10"
                  >
                    change password
                  </.button>
                </.form>
              </section>

              <%!-- Appearance --%>
              <section id="appearance" class="scroll-mt-6 space-y-3">
                <div>
                  <h2 class="text-sm text-term-green font-medium">appearance</h2>
                  <p class="text-xs text-term-faint">
                    colour theme — saved in this browser
                  </p>
                </div>

                <div
                  id="theme-picker"
                  phx-hook="ThemePicker"
                  phx-update="ignore"
                  data-cookie={Theme.cookie()}
                  class="grid grid-cols-2 gap-2 sm:grid-cols-3"
                >
                  <button
                    :for={theme <- @themes}
                    type="button"
                    id={"theme-#{theme.id}"}
                    data-theme={theme.id}
                    data-theme-option={theme.id}
                    aria-pressed="false"
                    class="group/theme rounded-md border border-term-border bg-term-bg p-2 text-left transition-all duration-150 cursor-pointer hover:-translate-y-0.5 hover:border-term-dim aria-pressed:border-term-green aria-pressed:ring-1 aria-pressed:ring-term-green"
                  >
                    <div class="flex items-center justify-between gap-2">
                      <span class="truncate text-xs text-term-fg">{theme.name}</span>
                      <.icon
                        name="hero-check"
                        class="size-3.5 shrink-0 text-term-green opacity-0 transition-opacity group-aria-pressed/theme:opacity-100"
                      />
                    </div>
                    <div class="mt-2 space-y-0.5 rounded border border-term-border bg-term-panel px-2 py-1.5 text-[11px] leading-tight">
                      <div class="truncate">
                        <span class="text-term-green">❯</span>
                        <span class="text-term-fg">hello</span>
                      </div>
                      <div class="truncate">
                        <span class="text-term-amber">$</span>
                        <span class="text-term-cyan">web_search</span>
                        <span class="text-term-faint">"themes"</span>
                      </div>
                      <div class="truncate text-term-dim">⎿ 5 results</div>
                    </div>
                    <div class="mt-2 flex gap-1">
                      <span class="size-2 rounded-full bg-term-green" />
                      <span class="size-2 rounded-full bg-term-cyan" />
                      <span class="size-2 rounded-full bg-term-amber" />
                      <span class="size-2 rounded-full bg-term-red" />
                      <span class="size-2 rounded-full bg-term-violet" />
                    </div>
                  </button>
                </div>
              </section>

              <%!-- Providers --%>
              <section id="providers" class="scroll-mt-6 space-y-3">
                <div>
                  <h2 class="text-sm text-term-green font-medium">providers</h2>
                  <p class="text-xs text-term-faint">
                    LLM providers and their models — select them per conversation in the chat sidebar
                  </p>
                </div>

                <div
                  :if={@providers == []}
                  class="rounded border border-dashed border-term-border px-4 py-6 text-center"
                >
                  <p class="text-sm text-term-dim">no providers yet</p>
                  <p class="mt-1 text-xs text-term-faint">
                    add one below to manage models and per-model context limits
                  </p>
                </div>

                <div
                  :for={provider <- @providers}
                  id={"provider-#{provider.id}"}
                  class="overflow-hidden rounded border border-term-border bg-term-panel"
                >
                  <div class="flex items-center gap-3 border-b border-term-border px-4 py-2.5">
                    <div class="min-w-0 flex-1">
                      <p class="truncate text-sm text-term-fg font-medium">{provider.name}</p>
                      <p class="truncate text-xs text-term-faint">{provider.base_url}</p>
                    </div>
                    <span class="shrink-0 rounded border border-term-border px-1.5 py-0.5 text-[10px] uppercase tracking-wider text-term-faint">
                      {provider.type}
                    </span>
                    <button
                      id={"delete-provider-#{provider.id}"}
                      phx-click="delete_provider"
                      phx-value-id={provider.id}
                      data-confirm={"Delete provider #{provider.name} and all its models?"}
                      title="Delete provider"
                      class="shrink-0 text-term-faint transition-colors hover:text-term-red cursor-pointer"
                    >
                      <.icon name="hero-trash" class="size-4" />
                    </button>
                  </div>

                  <div class="space-y-2 px-4 py-3">
                    <div
                      :if={provider.models == []}
                      class="rounded border border-dashed border-term-border px-3 py-3 text-center text-xs text-term-faint"
                    >
                      no models yet — discover them or add one by name
                    </div>

                    <div
                      :for={model <- provider.models}
                      id={"model-#{model.id}"}
                      class="group flex items-center gap-3 rounded border border-term-border/50 bg-term-bg px-3 py-2"
                    >
                      <div class="min-w-0 flex-1">
                        <p class="truncate text-sm text-term-fg">{model.name}</p>
                        <p class="text-xs text-term-faint">
                          {format_context_limit(model.context_limit)} ctx
                          <span :if={model.compaction_threshold}>
                            · compacts at {format_threshold(model.compaction_threshold)}
                          </span>
                          <span :if={!model.supports_tools}>· no tools</span>
                        </p>
                      </div>
                      <button
                        id={"delete-model-#{model.id}"}
                        phx-click="delete_model"
                        phx-value-provider_id={provider.id}
                        phx-value-model_id={model.id}
                        data-confirm={"Delete model #{model.name}?"}
                        title="Delete model"
                        class="shrink-0 text-term-faint opacity-0 transition-opacity group-hover:opacity-100 hover:text-term-red cursor-pointer"
                      >
                        <.icon name="hero-x-mark" class="size-3.5" />
                      </button>
                    </div>

                    <button
                      :if={!Map.has_key?(@discoveries, provider.id)}
                      type="button"
                      id={"discover-models-#{provider.id}"}
                      phx-click="discover_models"
                      phx-value-provider_id={provider.id}
                      class="inline-flex items-center gap-1.5 rounded border border-term-border px-2.5 py-1 text-xs text-term-cyan transition-colors cursor-pointer hover:border-term-cyan/50 hover:bg-term-cyan/10"
                    >
                      <.icon name="hero-magnifying-glass" class="size-3" /> discover models
                    </button>
                    <.discovery_panel
                      :if={@discoveries[provider.id]}
                      provider={provider}
                      discovery={@discoveries[provider.id]}
                    />

                    <.form
                      :let={f}
                      as={:model}
                      for={Map.get(@model_forms, provider.id, to_form(%{}))}
                      id={"model-form-#{provider.id}"}
                      phx-change="validate_model"
                      phx-value-provider_id={provider.id}
                      phx-submit="add_model"
                      class="space-y-2 pt-1"
                    >
                      <div class="grid grid-cols-[1fr_7rem_6rem] items-end gap-2">
                        <.input
                          field={f[:name]}
                          type="text"
                          label="model name"
                          placeholder="e.g., openai/gpt-4o-mini"
                          required
                        />
                        <.input
                          field={f[:context_limit]}
                          type="number"
                          label="context limit"
                          placeholder="128000"
                          required
                        />
                        <.input
                          field={f[:compaction_threshold]}
                          type="number"
                          label="threshold"
                          placeholder="0.8"
                          step="0.05"
                          min="0.1"
                          max="1"
                        />
                      </div>
                      <.button
                        id={"add-model-#{provider.id}"}
                        variant="primary"
                        class="inline-flex items-center gap-1.5 rounded border px-2.5 py-1 text-xs transition-colors cursor-pointer border-term-green/50 text-term-green hover:bg-term-green/10"
                      >
                        <.icon name="hero-plus" class="size-3" /> add model
                      </.button>
                    </.form>
                  </div>
                </div>

                <%!-- Add provider --%>
                <div class="rounded border border-term-border bg-term-panel p-4">
                  <h3 class="mb-3 text-sm text-term-fg font-medium">add provider</h3>
                  <.form
                    for={@provider_form}
                    id="provider-form"
                    phx-change="validate_provider"
                    phx-submit="add_provider"
                    class="space-y-3"
                  >
                    <div class="grid grid-cols-2 gap-3">
                      <.input
                        field={@provider_form[:name]}
                        type="text"
                        label="name"
                        placeholder="e.g., OpenRouter"
                        required
                      />
                      <.input
                        field={@provider_form[:type]}
                        type="select"
                        label="type"
                        options={[{"OpenAI compatible", "openai_compatible"}]}
                        required
                      />
                    </div>
                    <.input
                      field={@provider_form[:base_url]}
                      type="text"
                      label="base URL"
                      placeholder="https://openrouter.ai/api/v1"
                      required
                    />
                    <.input
                      field={@provider_form[:api_key]}
                      type="password"
                      label="API key"
                      placeholder="sk-..."
                      autocomplete="off"
                      required
                    />
                    <.input
                      field={@provider_form[:discover_models]}
                      type="checkbox"
                      label="discover available models after adding"
                    />
                    <.button
                      id="add-provider-button"
                      variant="primary"
                      class="inline-flex items-center gap-1.5 rounded border px-3 py-1.5 text-sm transition-colors cursor-pointer border-term-green/50 text-term-green hover:bg-term-green/10"
                    >
                      <.icon name="hero-plus" class="size-3.5" /> add provider
                    </.button>
                  </.form>
                </div>
              </section>
            </div>
          </div>
        </div>
      </div>
    </Layouts.app>
    """
  end

  defp format_context_limit(limit) when is_integer(limit) do
    cond do
      limit >= 1_000_000 -> "#{Float.round(limit / 1_000_000, 1)}M"
      limit >= 1_000 -> "#{div(limit, 1_000)}k"
      true -> to_string(limit)
    end
  end

  defp format_context_limit(_), do: "?"

  defp format_threshold(%Decimal{} = threshold) do
    threshold
    |> Decimal.mult(100)
    |> Decimal.round(0)
    |> Decimal.to_string()
    |> Kernel.<>("%")
  end

  defp format_threshold(_), do: "80%"
end
