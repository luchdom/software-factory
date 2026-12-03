defmodule SymphonyElixirWeb.FactorySettings do
  @moduledoc false

  use Phoenix.Component
  import SymphonyElixirWeb.FactoryComponents

  @workflow_tab {"workflow", "Workflow", "branch"}
  @telegram_tab {"telegram", "Telegram", "handoff"}
  @runtime_tab {"runtime", "Runtime", "server"}
  @tabs [{"general", "General", "settings"}, @workflow_tab, @telegram_tab, @runtime_tab]
  @managed_tabs [{"projects", "Projects", "layers"}, {"connections", "Connections", "log"}, @telegram_tab, @runtime_tab]

  attr(:base, :string, required: true)
  attr(:tab, :string, required: true)
  attr(:project, :map, required: true)
  attr(:project_name, :string, required: true)
  attr(:settings, :map, required: true)
  attr(:telegram, :map, default: nil)
  attr(:notice, :string, default: nil)
  attr(:token_error, :string, default: nil)
  attr(:test_notice, :string, default: nil)
  attr(:attention, :list, required: true)
  attr(:writable, :boolean, required: true)
  attr(:external_owner, :boolean, default: false)
  attr(:managed, :boolean, default: false)
  attr(:manager_origin, :string, default: nil)
  attr(:runtime_port, :integer, default: nil)
  attr(:intake, :string, default: nil)
  attr(:busy, :list, default: [])
  attr(:scope_token, :string, default: "")
  attr(:setup_required, :boolean, default: false)
  attr(:workflow_view, :map, default: nil)
  attr(:workflow_form, :map, default: nil)
  attr(:workflow_token, :string, default: "")
  attr(:workflow_feedback, :map, default: %{})

  @spec settings(map()) :: Phoenix.LiveView.Rendered.t()
  def settings(assigns) do
    assigns = assign(assigns, :tabs, tabs(assigns))

    ~H"""
    <section class="settings-workspace">
      <div class="settings-rail">
        <h2 id="factory-settings-sections">Sections</h2>
        <div id="factory-settings-tabs" role="tablist" aria-orientation="vertical" aria-labelledby="factory-settings-sections" phx-hook="FactoryTabs">
          <.link :for={{id, label, glyph} <- @tabs} patch={path(@base, "settings", %{tab: id})} id={"settings-tab-#{id}"}
            class="settings-tab" role="tab" aria-selected={to_string(@tab == id)} tabindex={if @tab == id, do: 0, else: -1}
            aria-controls={if @managed && id != "runtime", do: "manager-#{id}", else: "settings-panel-#{id}"}>
            <.icon name={glyph} size={17} />{label}
          </.link>
        </div>
      </div>
      <div class="settings-panels">
        <div :if={@managed} class="manager-panels" hidden={@tab == "runtime"}>
          <.managed_settings tab={@tab} origin={@manager_origin} />
          <section :if={@tab == "telegram" && !@external_owner && @telegram[:status] == "connected"}
            class="panel settings-sample" aria-label="Test the active chat">
            <.telegram_test telegram={@telegram} writable={@writable} busy={@busy} scope_token={@scope_token} test_notice={@test_notice} />
          </section>
        </div>
        <section :for={{id, label, _glyph} <- @tabs} :if={!@managed || id == "runtime"}
          id={"settings-panel-#{id}"} role="tabpanel" aria-labelledby={"settings-tab-#{id}"} hidden={@tab != id}>
          <div :if={@tab == id} class="panel settings-sample">
            <h2 id={if id == "workflow", do: "workflow-settings-heading"} tabindex={if id == "workflow", do: "-1"}>{label}</h2>
            <%= case id do %>
              <% "general" -> %>
                <dl class="issue-facts">
                  <dt>Project</dt><dd>{@project_name}</dd>
                  <dt>Profile</dt><dd>{@project["id"] || "Standalone workflow"}</dd>
                  <dt>Tracker</dt><dd>{String.capitalize(@settings.tracker.kind)}</dd>
                  <dt :if={is_binary(@settings.tracker.project_slug)}>Tracker project</dt><dd :if={is_binary(@settings.tracker.project_slug)}>{@settings.tracker.project_slug}</dd>
                  <dt>Operator access</dt><dd>{if @writable, do: "Local operator controls", else: "Read-only"}</dd>
                </dl>
              <% "workflow" -> %>
                <.workflow_form current={@workflow_view} form={@workflow_form} writable={@writable}
                  token={@workflow_token} feedback={@workflow_feedback} setup_required={@setup_required} />
              <% "telegram" -> %>
                <div :if={@external_owner} class="settings-readout">
                  <strong>{if @telegram[:shared] && @telegram[:status] == "connected", do: "Shared chat paired", else: "Shared pairing unconfirmed"}</strong>
                  <small>The external controller handles project status and intake commands in the paired private chat. Send /progress to see current work.</small>
                </div>
                <.telegram_form :if={!@external_owner} telegram={@telegram} writable={@writable} notice={@notice} token_error={@token_error}
                  test_notice={@test_notice} busy={@busy} scope_token={@scope_token} />
              <% "runtime" -> %>
                <dl class="issue-facts">
                  <dt :if={!@managed}>Intake</dt><dd :if={!@managed}>{@intake || "Unavailable"}</dd>
                  <dt :if={@external_owner && !@managed}>Intake owner</dt><dd :if={@external_owner && !@managed}>External controller</dd>
                  <dt :if={@managed}>Operator access</dt><dd :if={@managed}>{if @writable, do: "Local operator controls", else: "Read-only"}</dd>
                  <dt :if={!@external_owner}>Worker capacity</dt><dd :if={!@external_owner}>{@settings.agent.max_concurrent_agents}</dd>
                  <dt :if={!@external_owner}>Poll interval</dt><dd :if={!@external_owner}>{@settings.polling.interval_ms} ms</dd>
                  <dt :if={@runtime_port}>Dashboard port</dt><dd :if={@runtime_port}>{@runtime_port}</dd>
                </dl>
            <% end %>
          </div>
        </section>
      </div>
      <button :if={@writable && !@setup_required} id="factory-browser-alerts" class="button factory-browser-alerts" type="button" data-enable-factory-alerts>Enable browser alerts</button>
    </section>
    """
  end

  defp tabs(%{setup_required: true}), do: [@workflow_tab]
  defp tabs(%{managed: true}), do: @managed_tabs
  defp tabs(%{workflow_view: nil}), do: List.delete(@tabs, @workflow_tab)
  defp tabs(_assigns), do: @tabs

  attr(:workflow, :map, default: nil)
  attr(:href, :string, required: true)
  attr(:label, :string, default: "Open Workflow settings")

  @spec workflow_alert(map()) :: Phoenix.LiveView.Rendered.t()
  def workflow_alert(assigns) do
    ~H"""
    <div :if={@workflow && @workflow.status in [:missing, :invalid]} class="notice factory-alert-error factory-workflow-alert">
      <div role="alert">
        <strong>Workflow settings required</strong>
        <p>{@workflow.message || "Set up .ai/workflow.json to start issue pickup."}</p>
      </div>
      <a id="factory-workflow-settings-link" class="button button-dashboard button-primary" href={@href}>{@label}</a>
    </div>
    """
  end

  attr(:current, :map, required: true)
  attr(:form, :map, required: true)
  attr(:writable, :boolean, required: true)
  attr(:token, :string, required: true)
  attr(:feedback, :map, default: %{})
  attr(:setup_required, :boolean, default: false)

  @spec workflow_form(map()) :: Phoenix.LiveView.Rendered.t()
  def workflow_form(assigns) do
    assigns = assign(assigns, :editable, assigns.writable && assigns.current.editable)

    ~H"""
    <p class="meta">Settings are saved in <code>.ai/workflow.json</code> in the project's primary checkout.</p>
    <p :if={@current.status in [:missing, :invalid] && @current.message} class="notice factory-alert-error" role="alert">{@current.message}</p>
    <p :if={@setup_required && @current.status == :ready && @current.message} class="notice" role="status">{@current.message}</p>
    <form :if={@editable} id="factory-workflow-settings" class="factory-workflow-form"
      phx-submit="save_workflow_settings" phx-auto-recover="ignore">
      <input type="hidden" name="workflow_scope" value={@token} />
      <input type="hidden" name="revision" value={@form.revision} />
      <div class="factory-data-field">
        <label for="factory-workflow-board">Linear project slug ID</label>
        <input id="factory-workflow-board" name="linear_project" type="text"
          value={@form.pinned_board || @form.board} required maxlength="48" spellcheck="false"
          autocomplete="off" autocapitalize="off" readonly={is_binary(@form.pinned_board)} aria-describedby="factory-workflow-board-help" />
        <p id="factory-workflow-board-help" class="meta">
          {if @form.pinned_board, do: "This dashboard is bound to this Linear project.", else: "Use the ID at the end of the Linear project URL."}
        </p>
      </div>
      <div class="factory-workflow-option">
        <input type="hidden" name="promote_backlog" value="false" />
        <label for="factory-promote-backlog" class="factory-workflow-checkbox">
          <input id="factory-promote-backlog" name="promote_backlog" type="checkbox" value="true"
            checked={@form.promote_backlog} aria-describedby="factory-promote-backlog-help" />
          Promote Backlog issues
        </label>
        <p id="factory-promote-backlog-help" class="meta">
          When intake is free and no eligible Todo exists, Symphony can move one eligible Backlog issue to Todo.
        </p>
      </div>
      <button type="submit" class="button button-form button-primary" phx-disable-with="Saving…">Save workflow settings</button>
      <p :if={@feedback[:error]} class="notice factory-alert-error" role="alert">{@feedback.error}</p>
      <p class="factory-result" role="status">{@feedback[:success]}</p>
    </form>
    <dl :if={!@editable} class="issue-facts">
      <dt>Linear project slug ID</dt><dd>{@current.board || @current.pinned_board || "Unset"}</dd>
      <dt>Backlog promotion</dt><dd>{if @current.promote_backlog, do: "On", else: "Off"}</dd>
    </dl>
    <p :if={!@writable} class="meta">Open the local operator dashboard to edit workflow settings.</p>
    """
  end

  attr(:tab, :string, required: true)
  attr(:origin, :string, default: nil)
  attr(:example, :map, default: nil)

  @spec managed_settings(map()) :: Phoenix.LiveView.Rendered.t()
  def managed_settings(assigns) do
    ~H"""
    <div :if={@origin || @example} id="factory-managed-settings" phx-hook="FactoryManagedSettings" phx-update="ignore"
      data-tab={@tab} data-origin={@origin} data-example={@example && Jason.encode!(@example)}>
      <p role="status">Loading project settings…</p>
    </div>
    <p :if={!@origin && !@example} class="notice" role="status">Project settings are unavailable. Start the project manager to reconnect.</p>
    """
  end

  attr(:telegram, :map, default: nil)
  attr(:writable, :boolean, required: true)
  attr(:notice, :string, default: nil)
  attr(:token_error, :string, default: nil)
  attr(:test_notice, :string, default: nil)

  attr(:busy, :list, default: [])
  attr(:scope_token, :string, required: true)

  defp telegram_form(assigns) do
    assigns = assign(assigns, :status, (assigns.telegram || %{})[:status] || "unavailable")

    ~H"""
    <div class="settings-readout">
      <strong>{String.capitalize(@status)}</strong>
      <small :if={@status == "connected"}>Use /progress or /help in the paired private chat.</small>
      <small :if={@status == "unavailable"}>Telegram is unavailable in this runtime.</small>
    </div>
    <p :if={@telegram && @telegram.error} class="notice factory-alert-error" role="alert">{@telegram.error}</p>
    <form :if={@writable && @status == "not connected"} id="factory-telegram-setup" class="factory-data-field"
      phx-submit="telegram_setup" phx-auto-recover="ignore" phx-hook="FactoryToken">
      <p class="meta">Create a dedicated bot with @BotFather in Telegram.</p>
      <label for="factory-telegram-token">Bot token</label>
      <input id="factory-telegram-token" type="password" name="token" required autocomplete="off" aria-describedby="factory-telegram-token-error" />
      <input type="hidden" name="scope" value={@scope_token} />
      <p id="factory-telegram-token-error" class="factory-result" role="status">{@token_error}</p>
      <button type="submit" class="button button-form button-primary" disabled={:telegram_setup in @busy} phx-disable-with="Connecting…">
        {if :telegram_setup in @busy, do: "Connecting…", else: "Connect dedicated bot"}
      </button>
    </form>
    <p :if={@writable && @telegram && @telegram.pairing_url}>
      <a href={@telegram.pairing_url} target="_blank" rel="noopener noreferrer">Pair my private Telegram chat</a> and press Start.
    </p>
    <p :if={@telegram && @telegram[:shared]}>This chat is paired through the shared Telegram receiver.</p>
    <button :if={@writable && !@telegram[:shared] && @status in ["waiting for private pairing", "connected"]} type="button" class="button button-form" phx-click="telegram_renew"
      phx-value-scope={@scope_token} data-confirm={if @status == "connected", do: "Renew the pairing? The current chat and pending replies will expire."}
      disabled={:telegram_renew in @busy} phx-disable-with="Renewing…">
      {if :telegram_renew in @busy, do: "Renewing…", else: "Generate a new pairing link"}
    </button>
    <p class="factory-result" role="status">{@notice}</p>
    <.telegram_test telegram={@telegram} writable={@writable} busy={@busy} scope_token={@scope_token} test_notice={@test_notice} />
    """
  end

  attr(:telegram, :map, required: true)
  attr(:writable, :boolean, required: true)
  attr(:busy, :list, required: true)
  attr(:scope_token, :string, required: true)
  attr(:test_notice, :string, default: nil)

  defp telegram_test(assigns) do
    ~H"""
    <button :if={@writable && @telegram[:status] == "connected"} type="button" class="button button-form" phx-click="telegram_test"
      phx-value-scope={@scope_token} disabled={:telegram_test in @busy} phx-disable-with="Sending…">
      {if :telegram_test in @busy, do: "Sending…", else: "Send test question"}
    </button>
    <div class="factory-result" role="status">
      <p :if={@test_notice}>{@test_notice}</p>
      <p :if={@telegram && @telegram[:last_test]}>
        <strong>{test_label(@telegram.last_test.status)}</strong> · <time datetime={@telegram.last_test.at}>{@telegram.last_test.at}</time>
      </p>
    </div>
    """
  end

  defp test_label("option_1"), do: "Test answer · Option 1"
  defp test_label("option_2"), do: "Test answer · Option 2"
  defp test_label(value) when is_binary(value), do: "Test question · " <> String.capitalize(String.replace(value, "_", " "))
  defp test_label(_), do: "Test question"
end
