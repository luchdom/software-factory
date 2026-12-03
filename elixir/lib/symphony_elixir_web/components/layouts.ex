# Modified for Software Factory.

defmodule SymphonyElixirWeb.Layouts do
  @moduledoc """
  Shared layouts for the observability dashboard.
  """

  use Phoenix.Component

  alias SymphonyElixirWeb.StaticAssets

  @spec root(map()) :: Phoenix.LiveView.Rendered.t()
  def root(assigns), do: document(assign(assigns, :factory, false))

  @spec factory_root(map()) :: Phoenix.LiveView.Rendered.t()
  def factory_root(assigns), do: document(assign(assigns, :factory, true))

  defp document(assigns) do
    stylesheet = if assigns.factory, do: StaticAssets.factory_css_url(), else: StaticAssets.dashboard_css_url()

    assigns =
      assigns
      |> assign_new(:page_title, fn -> nil end)
      |> assign(:csrf_token, Plug.CSRFProtection.get_csrf_token())
      |> assign(:stylesheet, stylesheet)
      |> assign(:factory_script, StaticAssets.factory_js_url())
      |> assign(:favicon_url, StaticAssets.favicon_url())

    ~H"""
    <!DOCTYPE html>
    <html lang="en">
      <head>
        <meta charset="utf-8" />
        <meta name="viewport" content="width=device-width, initial-scale=1" />
        <meta name="csrf-token" content={@csrf_token} />
        <.live_title :if={@factory} suffix=" · Software Factory">{@page_title || "Software Factory"}</.live_title>
        <title :if={!@factory}>Symphony Observability</title>
        <link rel="icon" type="image/png" sizes="128x128" href={@favicon_url} />
        <script defer src="/vendor/phoenix_html/phoenix_html.js"></script>
        <script defer src="/vendor/phoenix/phoenix.js"></script>
        <script defer src="/vendor/phoenix_live_view/phoenix_live_view.js"></script>
        <script :if={@factory} defer src={@factory_script}></script>
        <script>
          window.addEventListener("DOMContentLoaded", function () {
            var csrfToken = document
              .querySelector("meta[name='csrf-token']")
              ?.getAttribute("content");

            if (!window.Phoenix || !window.LiveView) return;

            var liveSocket = new window.LiveView.LiveSocket("/live", window.Phoenix.Socket, {
              params: {_csrf_token: csrfToken},
              hooks: {...window.SymphonyFactoryHooks,
                IssueDrawer: {
                  mounted: function () {
                    this.opener = document.activeElement;
                    this.el.showModal();
                    this.el.addEventListener("cancel", event => {
                      event.preventDefault();
                      this.el.querySelector("[data-drawer-close]").click();
                    });
                    this.el.addEventListener("keydown", event => {
                      if (event.key !== "Tab") return;
                      var controls = this.el.querySelectorAll(
                        "a[href], button:not(:disabled), input:not(:disabled):not([type=hidden]), textarea:not(:disabled), select:not(:disabled), summary"
                      );
                      var visible = Array.from(controls).filter(control => {
                        var closed = control.closest("details:not([open])");
                        return control.getClientRects().length && (!closed || control === closed.querySelector("summary"));
                      });
                      var first = visible[0];
                      var last = visible[visible.length - 1];
                      if (event.shiftKey && document.activeElement === first) {
                        event.preventDefault();
                        last.focus();
                      } else if (!event.shiftKey && document.activeElement === last) {
                        event.preventDefault();
                        first.focus();
                      }
                    });
                  },
                  destroyed: function () {
                    if (this.el.open) this.el.close();
                    if (this.opener?.isConnected) this.opener.focus({preventScroll: true});
                  }
                },
                LocalTime: {
                  mounted: function () { this.format(); },
                  updated: function () { this.format(); },
                  format: function () {
                    var time = new Date(this.el.dateTime);
                    if (Number.isNaN(time.getTime())) return;
                    this.el.textContent = time.toLocaleString(undefined, {
                      month: "short", day: "numeric", hour: "numeric", minute: "2-digit"
                    });
                  }
                },
                OperatorNotifications: {
                  mounted: function () {
                    this.seen = new Set();
                    this.enabled = false;
                    this.record(false);
                    this.el.addEventListener("click", async () => {
                      if (!("Notification" in window)) {
                        this.el.textContent = "Browser alerts unavailable";
                        return;
                      }
                      this.enabled = (await Notification.requestPermission()) === "granted";
                      this.el.textContent = this.enabled ? "Browser alerts enabled" : "Browser alerts blocked";
                      if (this.enabled) {
                        this.seen.clear();
                        this.record(true);
                      }
                    });
                  },
                  updated: function () { this.record(true); },
                  record: function (notify) {
                    var items = JSON.parse(this.el.dataset.attention || "[]");
                    items.forEach(item => {
                      var key = item.id + ":" + item.revision;
                      if (notify && this.enabled && !this.seen.has(key) && Notification.permission === "granted") {
                        var alert = new Notification("Factory needs your input", {
                          body: item.identifier + " has a saved blocker. Open the dashboard to inspect it.",
                          tag: "symphony:" + item.id
                        });
                        alert.onclick = function () { window.focus(); };
                      }
                      this.seen.add(key);
                    });
                  }
                }
              }
            });

            liveSocket.connect();
            window.liveSocket = liveSocket;
          });
        </script>
        <link rel="stylesheet" href={@stylesheet} />
      </head>
      <body class={@factory && "factory-document"}>
        {@inner_content}
      </body>
    </html>
    """
  end

  @spec app(map()) :: Phoenix.LiveView.Rendered.t()
  def app(assigns) do
    ~H"""
    <main class="app-shell">
      {@inner_content}
    </main>
    """
  end
end
