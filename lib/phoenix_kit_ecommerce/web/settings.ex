defmodule PhoenixKitEcommerce.Web.Settings do
  @moduledoc """
  E-Commerce module settings LiveView.

  Allows configuration of e-commerce settings.
  """

  use PhoenixKitEcommerce.Web, :live_view

  alias PhoenixKit.Integrations.Providers, as: IntegrationProviders
  alias PhoenixKit.Modules.Languages
  alias PhoenixKit.Settings
  alias PhoenixKit.Users.Auth
  alias PhoenixKit.Users.Auth.Scope
  alias PhoenixKit.Utils.Routes
  alias PhoenixKitBilling, as: Billing
  alias PhoenixKitEcommerce, as: Shop
  alias PhoenixKitEcommerce.Activity
  alias PhoenixKitEcommerce.API.CartSettings
  alias PhoenixKitEcommerce.API.Settings, as: ApiSettings
  alias PhoenixKitEcommerce.Errors
  alias PhoenixKitEcommerce.NamePrefix
  alias PhoenixKitEcommerce.Notifications, as: ShopNotifications
  alias PhoenixKitEcommerce.OrderEmails
  alias PhoenixKitEcommerce.Policy
  alias PhoenixKitEcommerce.RelatedProducts
  alias PhoenixKitEcommerce.StockTracking
  alias PhoenixKitEcommerce.Translations
  alias PhoenixKitEcommerce.TranslationSweepSettings
  alias PhoenixKitEcommerce.Vocabulary
  alias PhoenixKitEcommerce.Web.Authz
  alias PhoenixKitEcommerce.Web.Helpers

  # phoenix_kit_ai is an OPTIONAL dependency (see mix.exs) — this page must
  # compile and render fine without it. See `ai_translations_available?/0`.
  @compile {:no_warn_undefined, PhoenixKitAI.Translations}

  # Core's Integrations pages: the connection's own page when one exists,
  # the list otherwise. A fixed segment after `/integrations/` is read by
  # core as a connection uuid.
  defp shopify_integration_path do
    case PhoenixKit.Integrations.list_connections("shopify", owner: :system) do
      [%{uuid: uuid} | _rest] -> "/admin/settings/integrations/#{uuid}"
      [] -> "/admin/settings/integrations"
    end
  end

  # The most products a related-products block may show (a guard cannot call it).
  @related_max RelatedProducts.max_items()

  @impl true
  # The page needs `shop.manage_settings`, not just the base key: core's tab mapping
  # refuses it too where the page has a tab, but the check does not rely on it.
  def mount(params, session, socket) do
    Authz.authorize_mount(socket, :manage_settings, fn -> do_mount(params, session, socket) end)
  end

  defp do_mount(_params, _session, socket) do
    config = Shop.get_config()

    # Load storefront filter configuration; surface built-in filters
    # (e.g. search) missing from configs saved before they existed
    storefront_filters =
      Shop.get_storefront_filters()
      |> Shop.merge_missing_builtin_filters()

    discovered_options = Shop.discover_filterable_options()

    socket =
      socket
      |> assign_shop_trail(gettext("Settings"))
      |> assign(:enabled, config.enabled)
      |> assign(:billing_enabled, billing_enabled?())
      |> assign(:category_name_display, get_category_name_display())
      |> assign(:catalog_vocabulary, Vocabulary.current())
      |> assign(:name_prefixes, Enum.join(NamePrefix.prefixes(), ", "))
      |> assign(:hide_zero_decimals, Helpers.hide_zero_decimals?())
      |> assign(:require_phone, Shop.require_phone_at_checkout?())
      |> assign(:guest_account_mode, Shop.guest_account_mode())
      |> assign(:magic_link_login?, PhoenixKitWeb.Users.Auth.magic_link_login_enabled?())
      |> assign(:category_icon_mode, get_category_icon_mode())
      |> assign(:sidebar_show_categories, get_sidebar_show_categories())
      |> assign(:sidebar_enabled, Helpers.sidebar_enabled?())
      |> assign(:category_display_mode, Helpers.category_display())
      |> assign(:related_fallback, RelatedProducts.fallback() == :category)
      |> assign(:related_limit, RelatedProducts.limit())
      |> assign(:show_cart_bar, Helpers.cart_bar_enabled?())
      |> assign(:show_admin_edit_button, Helpers.admin_edit_button_enabled?())
      |> assign(:show_index_breadcrumbs, Helpers.index_breadcrumbs_enabled?())
      |> assign(:storefront_filters, storefront_filters)
      |> assign(:discovered_options, discovered_options)
      |> assign(
        :can_manage_integrations?,
        Scope.has_module_access?(
          socket.assigns[:phoenix_kit_current_scope],
          "integrations_system"
        )
      )
      |> assign(
        :notify_cart_first_item,
        Settings.get_setting_cached("shop_notify_cart_first_item", "false") == "true"
      )
      |> assign(
        :notify_cart_item,
        Settings.get_setting_cached("shop_notify_cart_item", "false") == "true"
      )
      |> assign(
        :notify_checkout_started,
        Settings.get_setting_cached("shop_notify_checkout_started", "false") == "true"
      )
      |> assign(:notification_recipients, notification_recipients())
      |> assign(:order_emails_to_buyer, OrderEmails.buyer_emails_enabled?())
      |> assign(:order_email_shipped, OrderEmails.shipped_emails_enabled?())
      |> assign(:order_email_recipients, Enum.join(OrderEmails.shop_recipients(), ", "))
      |> assign(:order_email_copy_recipients, Enum.join(OrderEmails.copy_recipients(), ", "))
      |> assign(:order_email_language, OrderEmails.chosen_shop_email_language() || "")
      |> assign(:order_email_language_options, order_email_language_options())
      |> assign(:default_language, Translations.default_language())
      |> assign(:recipient_candidates, load_recipient_candidates())
      |> assign(:shipping_skip_mode, to_string(Shop.shipping_skip_mode()))
      |> assign(:shipping_selection_position, to_string(Shop.shipping_selection_position()))
      |> assign(:shipping_label_format, to_string(Shop.shipping_label_format()))
      |> assign(:shipping_auto_create, Shop.shipping_auto_create?())
      |> assign_parcel_form(Shop.shipping_parcel_defaults())
      |> assign(:shop_translations_enabled, TranslationSweepSettings.translations_enabled?())
      |> assign(:ai_translations_available, ai_translations_available?())
      |> assign(:translations_supported, Shop.translations_supported?())
      |> assign(:shop_shopify_enabled, Shop.shopify_enabled?())
      |> assign_stock_tracking()
      |> assign_api_cart_form()
      |> assign_policy()
      |> assign_api()

    {:ok, socket}
  end

  # The site's enabled languages by name; with one or none there is nothing
  # to choose for the shop's email.
  defp order_email_language_options do
    if Translations.languages_enabled?() do
      Enum.map(
        Languages.get_enabled_languages(),
        &{Languages.display_name(&1) || &1.code, &1.code}
      )
    else
      []
    end
  rescue
    _ -> []
  end

  # Guarded the same way `Web.Translations` and `TranslationSweepWorker`
  # guard it — `phoenix_kit_ai` is an OPTIONAL dependency (mix.exs), so a
  # host without it installed must see this toggle rendered disabled with
  # an explanation, never crash the settings page.
  defp ai_translations_available? do
    Code.ensure_loaded?(PhoenixKitAI.Translations) and
      function_exported?(PhoenixKitAI.Translations, :available?, 0) and
      PhoenixKitAI.Translations.available?() and
      not is_nil(PhoenixKitAI.Translations.default_endpoint_uuid())
  end

  # Stored as `%{"uuids" => [...]}` — core's `value_json` column casts
  # through an Ecto `:map` field, which rejects a top-level list at the
  # changeset (see `PhoenixKitEcommerce.Notifications.shop_recipients/0`).
  defp notification_recipients do
    case Settings.get_json_setting_cached("shop_notification_recipients", %{}) do
      %{"uuids" => uuids} when is_list(uuids) -> uuids
      _ -> []
    end
  end

  defp load_recipient_candidates do
    ShopNotifications.admin_recipients("shop.manage_carts")
    |> Enum.map(&Auth.get_user/1)
    |> Enum.reject(&is_nil/1)
    |> Enum.sort_by(& &1.email)
  end

  # Read every policy toggle through PhoenixKitEcommerce.Policy so the admin
  # UI and the enforcement points can never disagree about a default.
  defp assign_policy(socket) do
    socket
    |> assign(:order_lookup_strict, Policy.order_lookup_policy() == :strict)
    |> assign(:allow_raw_html, Policy.allow_raw_html_descriptions?())
    |> assign(:allow_svg, Policy.allow_svg_uploads?())
    |> assign(:allow_private_networks, Policy.image_import_allow_private_networks?())
    |> assign(:cleanup_auto_created_only, Policy.import_cleanup_scope() == :auto_created)
    |> assign(:default_tax_country, Policy.default_tax_country() || "")
  end

  defp assign_parcel_form(socket, defaults) do
    {length, width, height} = parcel_box(defaults)

    values =
      Map.new(
        [length_mm: length, width_mm: width, height_mm: height, weight_g: defaults.weight_g],
        fn {field, value} -> {Atom.to_string(field), value && to_string(value)} end
      )

    assign(socket, :parcel_form, to_form(values, as: :parcel))
  end

  defp parcel_box(%{box_mm: [length, width, height]}), do: {length, width, height}
  defp parcel_box(_defaults), do: {nil, nil, nil}

  defp assign_api(socket) do
    socket
    |> assign(:api_admin_enabled, ApiSettings.admin_enabled?())
    |> assign(:api_confirm_pct, ApiSettings.price_change_pct())
    |> assign(:api_manager, Authz.can_manage_api?(socket))
  end

  defp get_category_name_display do
    Settings.get_setting_cached("shop_category_name_display", "truncate")
  end

  defp get_category_icon_mode do
    Settings.get_setting_cached("shop_category_icon_mode", "none")
  end

  defp get_sidebar_show_categories do
    Settings.get_setting_cached("shop_sidebar_show_categories", "true") == "true"
  end

  @impl true
  def handle_event("toggle_order_lookup_policy", params, socket) do
    Authz.authorize(socket, :manage_settings, fn ->
      gated_event("toggle_order_lookup_policy", params, socket)
    end)
  end

  @impl true
  def handle_event("toggle_allow_raw_html", params, socket) do
    Authz.authorize(socket, :manage_settings, fn ->
      gated_event("toggle_allow_raw_html", params, socket)
    end)
  end

  @impl true
  def handle_event("toggle_allow_svg", params, socket) do
    Authz.authorize(socket, :manage_settings, fn ->
      gated_event("toggle_allow_svg", params, socket)
    end)
  end

  @impl true
  def handle_event("toggle_allow_private_networks", params, socket) do
    Authz.authorize(socket, :manage_settings, fn ->
      gated_event("toggle_allow_private_networks", params, socket)
    end)
  end

  @impl true
  def handle_event("toggle_import_cleanup_scope", params, socket) do
    Authz.authorize(socket, :manage_settings, fn ->
      gated_event("toggle_import_cleanup_scope", params, socket)
    end)
  end

  @impl true
  def handle_event("save_default_tax_country", params, socket) do
    Authz.authorize(socket, :manage_settings, fn ->
      gated_event("save_default_tax_country", params, socket)
    end)
  end

  @impl true
  def handle_event("save_name_prefixes", params, socket) do
    Authz.authorize(socket, :manage_settings, fn ->
      gated_event("save_name_prefixes", params, socket)
    end)
  end

  @impl true
  def handle_event("save_api_cart_settings", params, socket) do
    Authz.authorize(socket, :manage_settings, fn ->
      gated_event("save_api_cart_settings", params, socket)
    end)
  end

  @impl true
  def handle_event("save_api_confirm_price_change_pct", params, socket) do
    Authz.authorize(socket, :manage_settings, fn ->
      # shop.manage_settings is not enough: the threshold decides what a key may do
      # without confirmation, so changing it also takes core's `api` permission
      if Authz.can_manage_api?(socket),
        do: gated_event("save_api_confirm_price_change_pct", params, socket),
        else: {:noreply, Authz.deny(socket)}
    end)
  end

  @impl true
  def handle_event("toggle_notify_cart_first_item", params, socket) do
    Authz.authorize(socket, :manage_settings, fn ->
      gated_event("toggle_notify_cart_first_item", params, socket)
    end)
  end

  @impl true
  def handle_event("toggle_notify_cart_item", params, socket) do
    Authz.authorize(socket, :manage_settings, fn ->
      gated_event("toggle_notify_cart_item", params, socket)
    end)
  end

  @impl true
  def handle_event("toggle_notify_checkout_started", params, socket) do
    Authz.authorize(socket, :manage_settings, fn ->
      gated_event("toggle_notify_checkout_started", params, socket)
    end)
  end

  @impl true
  def handle_event("save_notification_recipients", params, socket) do
    Authz.authorize(socket, :manage_settings, fn ->
      gated_event("save_notification_recipients", params, socket)
    end)
  end

  @impl true
  def handle_event("toggle_order_emails_to_buyer", params, socket) do
    Authz.authorize(socket, :manage_settings, fn ->
      gated_event("toggle_order_emails_to_buyer", params, socket)
    end)
  end

  @impl true
  def handle_event("toggle_order_email_shipped", params, socket) do
    Authz.authorize(socket, :manage_settings, fn ->
      gated_event("toggle_order_email_shipped", params, socket)
    end)
  end

  @impl true
  def handle_event("save_order_email_recipients", params, socket) do
    Authz.authorize(socket, :manage_settings, fn ->
      gated_event("save_order_email_recipients", params, socket)
    end)
  end

  @impl true
  def handle_event("save_order_email_copy_recipients", params, socket) do
    Authz.authorize(socket, :manage_settings, fn ->
      gated_event("save_order_email_copy_recipients", params, socket)
    end)
  end

  @impl true
  def handle_event("save_order_email_language", params, socket) do
    Authz.authorize(socket, :manage_settings, fn ->
      gated_event("save_order_email_language", params, socket)
    end)
  end

  @impl true
  def handle_event("update_shipping_skip_mode", params, socket) do
    Authz.authorize(socket, :manage_settings, fn ->
      gated_event("update_shipping_skip_mode", params, socket)
    end)
  end

  @impl true
  def handle_event("update_shipping_selection_position", params, socket) do
    Authz.authorize(socket, :manage_settings, fn ->
      gated_event("update_shipping_selection_position", params, socket)
    end)
  end

  @impl true
  def handle_event("update_shipping_label_format", params, socket) do
    Authz.authorize(socket, :manage_settings, fn ->
      gated_event("update_shipping_label_format", params, socket)
    end)
  end

  @impl true
  def handle_event("toggle_shipping_auto_create", params, socket) do
    Authz.authorize(socket, :manage_settings, fn ->
      gated_event("toggle_shipping_auto_create", params, socket)
    end)
  end

  @impl true
  def handle_event("save_shipping_parcel_defaults", params, socket) do
    Authz.authorize(socket, :manage_settings, fn ->
      gated_event("save_shipping_parcel_defaults", params, socket)
    end)
  end

  @impl true
  def handle_event("toggle_hide_zero_decimals", params, socket) do
    Authz.authorize(socket, :manage_settings, fn ->
      gated_event("toggle_hide_zero_decimals", params, socket)
    end)
  end

  @impl true
  def handle_event("toggle_require_phone", params, socket) do
    Authz.authorize(socket, :manage_settings, fn ->
      gated_event("toggle_require_phone", params, socket)
    end)
  end

  @impl true
  def handle_event("toggle_guest_account_mode", params, socket) do
    Authz.authorize(socket, :manage_settings, fn ->
      gated_event("toggle_guest_account_mode", params, socket)
    end)
  end

  @impl true
  def handle_event("update_catalog_vocabulary", params, socket) do
    Authz.authorize(socket, :manage_settings, fn ->
      gated_event("update_catalog_vocabulary", params, socket)
    end)
  end

  @impl true
  def handle_event("update_category_display", params, socket) do
    Authz.authorize(socket, :manage_settings, fn ->
      gated_event("update_category_display", params, socket)
    end)
  end

  @impl true
  def handle_event("toggle_sidebar_enabled", params, socket) do
    Authz.authorize(socket, :manage_settings, fn ->
      gated_event("toggle_sidebar_enabled", params, socket)
    end)
  end

  @impl true
  def handle_event("toggle_related_fallback", params, socket) do
    Authz.authorize(socket, :manage_settings, fn ->
      gated_event("toggle_related_fallback", params, socket)
    end)
  end

  @impl true
  def handle_event("update_related_limit", params, socket) do
    Authz.authorize(socket, :manage_settings, fn ->
      gated_event("update_related_limit", params, socket)
    end)
  end

  @impl true
  def handle_event("update_category_display_mode", params, socket) do
    Authz.authorize(socket, :manage_settings, fn ->
      gated_event("update_category_display_mode", params, socket)
    end)
  end

  @impl true
  def handle_event("toggle_sidebar_categories", params, socket) do
    Authz.authorize(socket, :manage_settings, fn ->
      gated_event("toggle_sidebar_categories", params, socket)
    end)
  end

  @impl true
  def handle_event("toggle_cart_bar", params, socket) do
    Authz.authorize(socket, :manage_settings, fn ->
      gated_event("toggle_cart_bar", params, socket)
    end)
  end

  @impl true
  def handle_event("toggle_admin_edit_button", params, socket) do
    Authz.authorize(socket, :manage_settings, fn ->
      gated_event("toggle_admin_edit_button", params, socket)
    end)
  end

  @impl true
  def handle_event("toggle_index_breadcrumbs", params, socket) do
    Authz.authorize(socket, :manage_settings, fn ->
      gated_event("toggle_index_breadcrumbs", params, socket)
    end)
  end

  @impl true
  def handle_event("toggle_shop_translations_enabled", params, socket) do
    Authz.authorize(socket, :manage_settings, fn ->
      gated_event("toggle_shop_translations_enabled", params, socket)
    end)
  end

  @impl true
  def handle_event("toggle_shop_shopify_enabled", params, socket) do
    Authz.authorize(socket, :manage_settings, fn ->
      gated_event("toggle_shop_shopify_enabled", params, socket)
    end)
  end

  @impl true
  def handle_event("toggle_shop_stock_tracking", params, socket) do
    Authz.authorize(socket, :manage_settings, fn ->
      gated_event("toggle_shop_stock_tracking", params, socket)
    end)
  end

  @impl true
  def handle_event("save_stock_low_threshold", params, socket) do
    Authz.authorize(socket, :manage_settings, fn ->
      gated_event("save_stock_low_threshold", params, socket)
    end)
  end

  @impl true
  def handle_event("save_stock_refund_action", params, socket) do
    Authz.authorize(socket, :manage_settings, fn ->
      gated_event("save_stock_refund_action", params, socket)
    end)
  end

  @impl true
  def handle_event("toggle_shop_warehouse_lines_by_options", params, socket) do
    Authz.authorize(socket, :manage_settings, fn ->
      gated_event("toggle_shop_warehouse_lines_by_options", params, socket)
    end)
  end

  @impl true
  def handle_event("update_category_icon", params, socket) do
    Authz.authorize(socket, :manage_settings, fn ->
      gated_event("update_category_icon", params, socket)
    end)
  end

  @impl true
  def handle_event("toggle_storefront_filter", params, socket) do
    Authz.authorize(socket, :manage_settings, fn ->
      gated_event("toggle_storefront_filter", params, socket)
    end)
  end

  @impl true
  def handle_event("update_filter_label", params, socket) do
    Authz.authorize(socket, :manage_settings, fn ->
      gated_event("update_filter_label", params, socket)
    end)
  end

  @impl true
  def handle_event("add_metadata_filter", params, socket) do
    Authz.authorize(socket, :manage_settings, fn ->
      gated_event("add_metadata_filter", params, socket)
    end)
  end

  @impl true
  def handle_event("add_attribute_set_filter", params, socket) do
    Authz.authorize(socket, :manage_settings, fn ->
      gated_event("add_attribute_set_filter", params, socket)
    end)
  end

  @impl true
  def handle_event("remove_filter", params, socket) do
    Authz.authorize(socket, :manage_settings, fn ->
      gated_event("remove_filter", params, socket)
    end)
  end

  @impl true
  def handle_event("reset_default_filters", params, socket) do
    Authz.authorize(socket, :manage_settings, fn ->
      gated_event("reset_default_filters", params, socket)
    end)
  end

  defp flip(true), do: "false"
  defp flip(false), do: "true"

  # Every policy change is audited.
  #
  # These six toggles flip SSRF protection, raw-HTML rendering, SVG
  # uploads, order-lookup authorization, import cleanup scope and the tax
  # fallback — precisely the settings an audit trail exists for. "Who
  # turned off description sanitizing, and when" is the first question
  # anyone asks after an incident, and without this the answer was
  # nowhere. All six funnel through here, so one call covers them.
  #
  # The value is safe to record: these are policy names and a country
  # code, never user data.
  defp save_policy(socket, key, value, message) do
    case Settings.update_setting(key, value) do
      {:ok, _} ->
        Activity.log("shop.policy_updated",
          actor_uuid: Activity.actor_uuid(socket),
          actor_role: Activity.actor_role(socket),
          resource_type: "setting",
          metadata: %{"setting" => key, "value" => value}
        )

        {:noreply, socket |> assign_policy() |> put_flash(:info, message)}

      {:error, _} ->
        Activity.log("shop.policy_update_failed",
          actor_uuid: Activity.actor_uuid(socket),
          actor_role: Activity.actor_role(socket),
          resource_type: "setting",
          metadata: %{"setting" => key, "value" => value}
        )

        {:noreply, put_flash(socket, :error, gettext("Failed to update setting"))}
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
      <div class="container flex-col mx-auto px-4 py-6 max-w-5xl">
        <.admin_page_header
          back={Routes.path("/admin/shop")}
          title={gettext("E-Commerce Settings")}
          subtitle={gettext("Configure your e-commerce store")}
        />

        <%!-- Shipping requirement & where it is picked. Both settings were
             read by the storefront and the conversion from the day they
             landed, but had no UI at all — the only way to change them was
             to write the setting row by hand. --%>
        <div class="card bg-base-100 shadow-xl mb-6" id="shop-shipping-modes-card">
          <div class="card-body">
            <h2 class="card-title">{gettext("Shipping requirement")}</h2>

            <div>
              <p class="text-sm text-base-content/70 mb-3">
                {gettext(
                  "What happens when no active shipping method covers the buyer's country."
                )}
              </p>
              <div class="flex flex-col gap-2">
                <label
                  :for={
                    {value, label} <- [
                      {"off", gettext("Require a shipping method (default)")},
                      {"fallback",
                       gettext(
                         "Allow the order through when nothing covers the country - contact the buyer afterwards"
                       )},
                      {"always", gettext("Never ask for a shipping method")}
                    ]
                  }
                  class="flex items-center gap-3 cursor-pointer"
                >
                  <input
                    type="radio"
                    name="shipping_skip_mode"
                    class="radio radio-primary"
                    id={"shipping-skip-mode-#{value}"}
                    value={value}
                    checked={@shipping_skip_mode == value}
                    phx-click="update_shipping_skip_mode"
                    phx-value-mode={value}
                  />
                  <span>{label}</span>
                </label>
              </div>
            </div>

            <div class="divider"></div>

            <div>
              <h3 class="font-medium mb-1">{gettext("Where the buyer picks a shipping method")}</h3>
              <p class="text-sm text-base-content/70 mb-3">
                {gettext(
                  "On the cart page the destination country is not known yet, so every method is listed. As a checkout step after billing, methods are filtered by the real country."
                )}
              </p>
              <div class="flex flex-col gap-2">
                <label
                  :for={
                    {value, label} <- [
                      {"cart", gettext("Cart page (default)")},
                      {"checkout", gettext("Checkout step, after billing")}
                    ]
                  }
                  class="flex items-center gap-3 cursor-pointer"
                >
                  <input
                    type="radio"
                    name="shipping_selection_position"
                    class="radio radio-primary"
                    id={"shipping-position-#{value}"}
                    value={value}
                    checked={@shipping_selection_position == value}
                    phx-click="update_shipping_selection_position"
                    phx-value-position={value}
                  />
                  <span>{label}</span>
                </label>
              </div>
            </div>

            <div class="divider"></div>

            <div>
              <h3 class="font-medium mb-1">{gettext("Shipment label size")}</h3>
              <p class="text-sm text-base-content/70 mb-3">
                {gettext(
                  "The paper size the carrier is asked to print shipment labels in. A carrier that cannot print a size answers with an error."
                )}
              </p>
              <div class="flex flex-wrap gap-4">
                <label
                  :for={{value, label} <- [{"a4", "A4"}, {"a5", "A5"}, {"a6", "A6"}]}
                  class="flex items-center gap-2 cursor-pointer"
                >
                  <input
                    type="radio"
                    name="shipping_label_format"
                    class="radio radio-primary"
                    id={"shipping-label-format-#{value}"}
                    value={value}
                    checked={@shipping_label_format == value}
                    phx-click="update_shipping_label_format"
                    phx-value-format={value}
                  />
                  <span>{label}</span>
                </label>
              </div>
            </div>

            <div class="divider"></div>

            <.setting_toggle
              id="toggle-shipping-auto-create"
              title={gettext("Register shipments when an order is paid")}
              description={
                gettext(
                  "The carrier is asked as soon as the payment lands, for methods whose carrier can register shipments. A shipment it refuses waits on the Shipments page."
                )
              }
              checked={@shipping_auto_create}
              event="toggle_shipping_auto_create"
              toggle_class="toggle-secondary"
              class="py-2"
            />
          </div>
        </div>

        <%!-- The parcel assumed for a cart line that has no size or weight of
             its own, after the category's defaults. --%>
        <div class="card bg-base-100 shadow-xl mb-6" id="shop-shipping-parcel-card">
          <div class="card-body">
            <h2 class="card-title">{gettext("Default parcel")}</h2>
            <p class="text-sm text-base-content/70">
              {gettext(
                "The size every parcel is at least as big as, and the weight assumed for a product that has none. Carriers price the parcel by them. A product's own values and its category's defaults come first. Leave empty to set nothing."
              )}
            </p>

            <.form
              for={@parcel_form}
              id="shipping-parcel-defaults-form"
              phx-submit="save_shipping_parcel_defaults"
              class="mt-2"
            >
              <div class="grid grid-cols-1 md:grid-cols-4 gap-4">
                <.input
                  field={@parcel_form[:length_mm]}
                  id="shipping-parcel-length-mm"
                  type="number"
                  min="0"
                  label={gettext("Length (mm)")}
                />
                <.input
                  field={@parcel_form[:width_mm]}
                  id="shipping-parcel-width-mm"
                  type="number"
                  min="0"
                  label={gettext("Width (mm)")}
                />
                <.input
                  field={@parcel_form[:height_mm]}
                  id="shipping-parcel-height-mm"
                  type="number"
                  min="0"
                  label={gettext("Height (mm)")}
                />
                <.input
                  field={@parcel_form[:weight_g]}
                  id="shipping-parcel-weight-g"
                  type="number"
                  min="0"
                  label={gettext("Weight (g)")}
                />
              </div>

              <div class="flex justify-end mt-4">
                <button type="submit" phx-disable-with={gettext("Saving…")} id="shipping-parcel-defaults-save" class="btn btn-primary btn-sm">
                  {gettext("Save")}
                </button>
              </div>
            </.form>
          </div>
        </div>

        <%!-- Order emails --%>
        <div class="card bg-base-100 shadow-xl mb-6" id="shop-order-emails-card">
          <div class="card-body">
            <h2 class="card-title">{gettext("Order emails")}</h2>
            <p class="text-sm text-base-content/60">
              {gettext(
                "Sent automatically, whatever each user's notification preferences say. The templates can be previewed and overridden like the other emails."
              )}
            </p>

            <.setting_toggle
              id="toggle-order-emails-to-buyer"
              title={gettext("Email the buyer when an order is placed and when it is paid")}
              checked={@order_emails_to_buyer}
              event="toggle_order_emails_to_buyer"
              toggle_class="toggle-secondary"
              class="py-2"
            />

            <.setting_toggle
              id="toggle-order-email-shipped"
              title={gettext("Email the buyer when a shipment is on its way")}
              description={gettext("With the carrier, the tracking number and the tracking link.")}
              checked={@order_email_shipped}
              event="toggle_order_email_shipped"
              toggle_class="toggle-secondary"
              class="py-2"
            />

            <form
              phx-submit="save_order_email_recipients"
              id="shop-order-email-recipients-form"
              class="mt-4"
            >
              <h3 class="font-medium mb-1">{gettext("Shop's addresses")}</h3>
              <p class="text-xs text-base-content/60 mb-2">
                {gettext(
                  "Each new order is sent here with the buyer's contacts. Separate addresses with commas; leave empty to send nothing."
                )}
              </p>
              <input
                type="text"
                name="addresses"
                id="shop-order-email-recipients"
                value={@order_email_recipients}
                class="input input-bordered w-full"
              />
              <button type="submit" phx-disable-with={gettext("Saving…")} class="btn btn-primary btn-sm mt-3">
                {gettext("Save addresses")}
              </button>
            </form>

            <form
              :if={length(@order_email_language_options) > 1}
              phx-change="save_order_email_language"
              id="shop-order-email-language-form"
              class="mt-4"
            >
              <h3 class="font-medium mb-1">{gettext("Language of the shop's email")}</h3>
              <p class="text-xs text-base-content/60 mb-2">
                {gettext(
                  "The buyer's emails are in the language they checked out in. The shop's email is in this one."
                )}
              </p>
              <select
                name="language"
                id="shop-order-email-language"
                class="select select-bordered w-full max-w-xs"
              >
                <option value="" selected={@order_email_language == ""}>
                  {gettext("Site's primary language (%{language})", language: @default_language)}
                </option>
                <option
                  :for={{name, code} <- @order_email_language_options}
                  value={code}
                  selected={@order_email_language == code}
                >
                  {name}
                </option>
              </select>
            </form>

            <form
              phx-submit="save_order_email_copy_recipients"
              id="shop-order-email-copy-recipients-form"
              class="mt-4"
            >
              <h3 class="font-medium mb-1">{gettext("Copies of the buyer's emails")}</h3>
              <p class="text-xs text-base-content/60 mb-2">
                {gettext(
                  "Each email sent to a buyer is also sent here, exactly as the buyer got it. Separate addresses with commas; leave empty to send no copies."
                )}
              </p>
              <input
                type="text"
                name="addresses"
                id="shop-order-email-copy-recipients"
                value={@order_email_copy_recipients}
                class="input input-bordered w-full"
              />
              <button type="submit" phx-disable-with={gettext("Saving…")} class="btn btn-primary btn-sm mt-3">
                {gettext("Save addresses")}
              </button>
            </form>
          </div>
        </div>

        <%!-- Storefront notifications --%>
        <div class="card bg-base-100 shadow-xl mb-6" id="shop-notifications-card">
          <div class="card-body">
            <h2 class="card-title">{gettext("Storefront notifications")}</h2>
            <p class="text-sm text-base-content/60">
              {gettext(
                "Notify shop operators about cart activity. Delivery uses each recipient's own notification channels (email, Telegram, in-app)."
              )}
            </p>

            <.setting_toggle
              id="toggle-notify-cart-first-item"
              title={gettext("First item added to a cart")}
              checked={@notify_cart_first_item}
              event="toggle_notify_cart_first_item"
              toggle_class="toggle-secondary"
              class="py-2"
            />
            <.setting_toggle
              id="toggle-notify-cart-item"
              title={gettext("Every item added to a cart")}
              checked={@notify_cart_item}
              event="toggle_notify_cart_item"
              toggle_class="toggle-secondary"
              class="py-2"
            />
            <.setting_toggle
              id="toggle-notify-checkout-started"
              title={gettext("Buyer proceeded to checkout")}
              checked={@notify_checkout_started}
              event="toggle_notify_checkout_started"
              toggle_class="toggle-secondary"
              class="py-2"
            />

            <form
              phx-submit="save_notification_recipients"
              id="shop-notification-recipients-form"
              class="mt-4"
            >
              <h3 class="font-medium mb-1">{gettext("Recipients")}</h3>
              <p class="text-xs text-base-content/60 mb-2">
                {gettext(
                  "Applies to the cart-activity notifications above. Leave all unchecked to notify every shop administrator."
                )}
              </p>
              <%= for user <- @recipient_candidates do %>
                <label class="flex items-center gap-3 cursor-pointer">
                  <input
                    type="checkbox"
                    class="checkbox checkbox-sm"
                    name={"recipients[#{user.uuid}]"}
                    value="true"
                    checked={user.uuid in @notification_recipients}
                  />
                  <span>{user.email}</span>
                </label>
              <% end %>
              <button type="submit" phx-disable-with={gettext("Saving…")} class="btn btn-primary btn-sm mt-2">
                {gettext("Save recipients")}
              </button>
            </form>
          </div>
        </div>

        <%!-- Security & Privacy --%>
        <div class="card bg-base-100 shadow-xl mb-6">
          <div class="card-body">
            <h2 class="card-title text-xl mb-2">
              <.icon name="hero-shield-check" class="w-6 h-6" />
              {gettext("Security & Privacy")}
            </h2>
            <p class="text-sm text-base-content/70 mb-6">
              {gettext(
                "These default to the safe option. Change one only if you understand what it opens up — each is explained below."
              )}
            </p>

            <.setting_toggle
              title={gettext("Order pages need the buyer's session")}
              description={
                gettext(
                "On: an order confirmation page opens only for the person who placed the order. Off: anyone with the order link can read its name, address, phone and email — turn this off only if you deliberately mail shareable order links."
                )
              }
              checked={@order_lookup_strict}
              event="toggle_order_lookup_policy"
              toggle_class="toggle-secondary"
            />

            <.setting_toggle
              title={gettext("Allow raw HTML in product descriptions")}
              description={
                gettext(
                "Off (recommended): descriptions are sanitized before display. On: descriptions render as-is, which trusts everyone who can edit a product — or supply a CSV import — with running scripts in every shopper's browser."
                )
              }
              checked={@allow_raw_html}
              event="toggle_allow_raw_html"
              toggle_class="toggle-warning"
            />

            <.setting_toggle
              title={gettext("Allow SVG images from import")}
              description={
                gettext(
                "Off (recommended): SVG files are rejected by the image importer. SVG can carry scripts and stored images are served inline."
                )
              }
              checked={@allow_svg}
              event="toggle_allow_svg"
              toggle_class="toggle-warning"
            />

            <.setting_toggle
              title={gettext("Let image import reach internal addresses")}
              description={
                gettext(
                "Off (recommended): the importer refuses private and loopback addresses. Turn on only when importing from an image host inside your own network."
                )
              }
              checked={@allow_private_networks}
              event="toggle_allow_private_networks"
              toggle_class="toggle-warning"
            />
          </div>
        </div>

        <%!-- Import behaviour --%>
        <div class="card bg-base-100 shadow-xl mb-6">
          <div class="card-body">
            <h2 class="card-title text-xl mb-6">
              <.icon name="hero-arrow-down-tray" class="w-6 h-6" />
              {gettext("Import Behaviour")}
            </h2>

            <.setting_toggle
              title={gettext("Cleanup removes only categories the import created")}
              description={
                gettext(
                "On (recommended): the post-import cleanup only deletes empty categories that the import itself created. Off: it deletes every empty category in your catalog, including ones you left empty on purpose."
                )
              }
              checked={@cleanup_auto_created_only}
              event="toggle_import_cleanup_scope"
              toggle_class="toggle-secondary"
            />
          </div>
        </div>

        <%!-- AI Translations existence toggle (design §4.6). The operational
             knobs (sweep on/off, interval, batch, ceiling, languages,
             statuses) live on the translations page itself, not here — the
             operator changes the sweep's pace where they see its effect
             (design §4.5). This card owns only whether the feature EXISTS
             at all: the page, the sidebar entry, the manual actions. --%>
        <div class="card bg-base-100 shadow-xl mb-6" id="shop-translations-card">
          <div class="card-body">
            <h2 class="card-title text-xl mb-2">
              <.icon name="hero-language" class="w-6 h-6" />
              {gettext("AI Translations")}
            </h2>
            <p class="text-sm text-base-content/70 mb-4">
              {gettext(
                "Turns on AI-powered translation of products and categories: the management page, its sidebar entry, and manual translate/stamp/reset actions. Requires a configured AI endpoint."
              )}
            </p>

            <div class="fieldset">
              <label class="label cursor-pointer justify-between">
                <span class="fieldset-legend text-lg">
                  <span class="font-semibold">{gettext("Enable shop translations")}</span>
                  <div :if={not @translations_supported} class="text-sm text-warning mt-1">
                    {gettext(
                      "Not available while the shop reads products from the Catalogues module — the translation adapters only cover the shop's own product and category tables."
                    )}
                  </div>
                  <div
                    :if={@translations_supported and not @ai_translations_available}
                    class="text-sm text-warning mt-1"
                  >
                    {gettext(
                      "Configure an enabled AI endpoint in the AI section first — this stays off until one exists."
                    )}
                  </div>
                </span>
                <input
                  id="toggle-shop-translations-enabled"
                  type="checkbox"
                  class="toggle toggle-secondary"
                  checked={@shop_translations_enabled}
                  disabled={
                    not (@translations_supported and @ai_translations_available) and
                      not @shop_translations_enabled
                  }
                  phx-click="toggle_shop_translations_enabled"
                />
              </label>
            </div>

            <.link
              :if={@shop_translations_enabled}
              navigate={Routes.path("/admin/shop/translations")}
              class="link link-primary text-sm"
            >
              {gettext("Open the translations page →")}
            </.link>
          </div>
        </div>

        <%!-- Shopify sync existence toggle (design §4.7). Single key —
             unlike translations above, the sync has no background actor to
             pair an "autonomy" setting against (design §12.4): it only ever
             runs from an operator on the sync page. Defaults to `true`, so
             a host that never touches this setting keeps behaving exactly
             as it did before the toggle existed. Turning it off does NOT
             touch a saved Shopify connection or its access token — it only
             hides the sidebar entry, redirects the sync page, and drops
             Shopify from the integrations list; re-enabling restores all
             three immediately. --%>
        <div class="card bg-base-100 shadow-xl mb-6" id="shop-shopify-card">
          <div class="card-body">
            <h2 class="card-title text-xl mb-2">
              <.icon name="hero-arrow-path" class="w-6 h-6" />
              {gettext("Shopify Sync")}
            </h2>
            <p class="text-sm text-base-content/70 mb-4">
              {gettext(
                "Turns off the Shopify sync page, its sidebar entry, and the Shopify option on the integrations page. A saved connection and its access token are kept — turning this back on restores them exactly as they were."
              )}
            </p>

            <div class="fieldset">
              <label class="label cursor-pointer justify-between">
                <span class="fieldset-legend text-lg">
                  <span class="font-semibold">{gettext("Enable Shopify sync")}</span>
                </span>
                <input
                  id="toggle-shop-shopify-enabled"
                  type="checkbox"
                  class="toggle toggle-secondary"
                  checked={@shop_shopify_enabled}
                  phx-click="toggle_shop_shopify_enabled"
                />
              </label>
            </div>

            <.link
              :if={@shop_shopify_enabled}
              navigate={Routes.path("/admin/shop/shopify-sync")}
              class="link link-primary text-sm"
            >
              {gettext("Open the Shopify sync page →")}
            </.link>
          </div>
        </div>

        <%!-- Stock tracking switch (spec 8.1). Stock itself lives in the optional
             Warehouse module; the hint tells the operator what is missing and
             the button below it leads to where to fix it. The server refuses
             turning it on while Warehouse is missing or off (see
             `StockTracking.set_enabled/1`). --%>
        <div class="card bg-base-100 shadow-xl mb-6" id="shop-stock-tracking-card">
          <div class="card-body">
            <h2 class="card-title text-xl mb-2">
              <.icon name="hero-cube" class="w-6 h-6" />
              {gettext("Stock")}
            </h2>

            <div class="fieldset">
              <label class="label cursor-pointer justify-between">
                <span class="fieldset-legend text-lg">
                  <span class="font-semibold">{gettext("Stock tracking")}</span>
                </span>
                <input
                  id="toggle-shop-stock-tracking"
                  type="checkbox"
                  class="toggle toggle-secondary"
                  checked={@stock_tracking_enabled}
                  disabled={@warehouse_status in [:not_installed, :disabled]}
                  aria-describedby="shop-stock-tracking-hint"
                  phx-click="toggle_shop_stock_tracking"
                />
              </label>
            </div>

            <p id="shop-stock-tracking-hint" class="text-sm text-base-content/70">
              {@stock_tracking_hint.text}
            </p>

            <div class="mt-2">
              <.link
                id="stock-tracking-action"
                navigate={@stock_tracking_hint.href}
                class={["btn btn-sm", @stock_tracking_hint.button_class]}
              >
                {@stock_tracking_hint.label}
              </.link>
            </div>

            <%!-- What lines an order gives Warehouse. Apart from the tracking
                 switch: an internal order is built from a shop order without
                 it. --%>
            <div :if={@warehouse_status != :not_installed or @lines_by_options} class="mt-4">
              <div class="fieldset">
                <label class="label cursor-pointer justify-between">
                  <span class="font-semibold whitespace-normal">
                    {gettext("Separate warehouse lines by product options")}
                  </span>
                  <input
                    id="toggle-shop-warehouse-lines-by-options"
                    type="checkbox"
                    class="toggle toggle-secondary"
                    checked={@lines_by_options}
                    disabled={not @lines_by_options and not @line_options_supported}
                    aria-describedby="shop-warehouse-lines-by-options-hint"
                    phx-click="toggle_shop_warehouse_lines_by_options"
                    phx-value-enabled={to_string(not @lines_by_options)}
                  />
                </label>
              </div>
              <p id="shop-warehouse-lines-by-options-hint" class="text-xs text-base-content/60">
                <span :if={@line_options_supported}>
                  {gettext(
                    "When on, a shop order gives the warehouse one line per item and chosen options, so the keeper sees which size or colour to pick. Stock is still counted per item. When off, the quantities of an item are added into one line."
                  )}
                </span>
                <span :if={not @line_options_supported}>
                  {gettext(
                    "This needs a newer version of the Warehouse module. Until then the quantities of an item are added into one line."
                  )}
                </span>
              </p>
            </div>

            <div :if={@stock_tracking_enabled} class="mt-4 space-y-4">
              <form
                id="shop-stock-low-threshold-form"
                phx-submit="save_stock_low_threshold"
                class="flex flex-wrap gap-2 items-end"
              >
                <label class="flex flex-col gap-1">
                  <span class="text-sm font-medium">
                    {gettext("Show how many are left at or below")}
                  </span>
                  <input
                    id="shop-stock-low-threshold"
                    type="number"
                    name="threshold"
                    min="0"
                    max={StockTracking.max_low_stock_threshold()}
                    step="1"
                    value={@stock_low_threshold}
                    class="input input-bordered w-32"
                  />
                </label>
                <button type="submit" class="btn btn-primary btn-sm">{gettext("Save")}</button>
                <p class="text-xs text-base-content/60 w-full">
                  {gettext(
                    "The product page reads \"Only 3 left\" when this many or fewer are in stock. 0 never shows it."
                  )}
                </p>
              </form>

              <form
                id="shop-stock-refund-action-form"
                phx-change="save_stock_refund_action"
              >
                <h3 class="font-medium mb-1">{gettext("When a paid order is refunded")}</h3>
                <p class="text-xs text-base-content/60 mb-2">
                  {gettext(
                    "A refund does not say whether the goods came back. Telling the keeper leaves the stock as it is; putting the goods back posts a goods receipt for what the order took out."
                  )}
                </p>
                <select
                  name="action"
                  id="shop-stock-refund-action"
                  class="select select-bordered w-full max-w-xs"
                >
                  <option value="notify" selected={@stock_refund_action == "notify"}>
                    {gettext("Tell the warehouse keeper")}
                  </option>
                  <option value="receipt" selected={@stock_refund_action == "receipt"}>
                    {gettext("Put the goods back in stock")}
                  </option>
                </select>
              </form>
            </div>
          </div>
        </div>

        <%!-- Tax fallback --%>
        <div class="card bg-base-100 shadow-xl mb-6">
          <div class="card-body">
            <h2 class="card-title text-xl mb-2">
              <.icon name="hero-receipt-percent" class="w-6 h-6" />
              {gettext("Tax Fallback Country")}
            </h2>
            <p class="text-sm text-base-content/70 mb-4">
              {gettext(
                "Optional. Tax is normally calculated from the address collected at checkout. Set a two-letter country code here if your shop is single-jurisdiction and should charge tax even before an address is supplied. Leave blank to charge tax only against a real address."
              )}
            </p>
            <form phx-submit="save_default_tax_country" class="flex gap-2 items-center">
              <input
                type="text"
                name="country"
                value={@default_tax_country}
                maxlength="2"
                placeholder={gettext("e.g. EE")}
                class="input w-32 uppercase"
              />
              <button type="submit" phx-disable-with={gettext("Saving…")} class="btn btn-primary btn-sm">{gettext("Save")}</button>
            </form>
          </div>
        </div>

        <%!-- Info about Billing --%>
        <div class="alert alert-info mb-6">
          <.icon name="hero-information-circle" class="w-6 h-6" />
          <div>
            <h3 class="font-bold">{gettext("Currency & Tax Settings")}</h3>
            <p class="text-sm">
              {gettext("Currency and tax configuration is managed in the")}
              <.link navigate={Routes.path("/admin/settings/billing")} class="link font-medium">
                {gettext("Billing module settings")}
              </.link>
            </p>
          </div>
        </div>

        <%!-- Product Options --%>
        <div class="card bg-base-100 shadow-xl mb-6">
          <div class="card-body">
            <h2 class="card-title text-xl mb-6">
              <.icon name="hero-tag" class="w-6 h-6" /> {gettext("Product Options")}
            </h2>

            <.setting_row
              title={gettext("Global Product Options")}
              description={
                gettext("Define options that apply to all products (size, color, material, etc.)")
              }
              note={gettext("Price override is configured per-option in the options settings.")}
            >
              <.link navigate={Routes.path("/admin/shop/settings/options")} class="btn btn-primary">
                <.icon name="hero-cog-6-tooth" class="w-4 h-4 mr-2" /> {gettext("Configure")}
              </.link>
            </.setting_row>
          </div>
        </div>

        <%!-- Import Configurations --%>
        <div class="card bg-base-100 shadow-xl mb-6">
          <div class="card-body">
            <h2 class="card-title text-xl mb-6">
              <.icon name="hero-funnel" class="w-6 h-6" /> {gettext("Import Configurations")}
            </h2>

            <.setting_row
              title={gettext("CSV Import Filters")}
              description={
                gettext("Configure keyword filters and category rules for CSV product imports")
              }
            >
              <.link
                navigate={Routes.path("/admin/shop/settings/import-configs")}
                class="btn btn-primary"
              >
                <.icon name="hero-cog-6-tooth" class="w-4 h-4 mr-2" /> {gettext("Configure")}
              </.link>
            </.setting_row>
          </div>
        </div>

        <%!-- Admin API. The card exists only on a core that ships the
             API. It says where the API's keys and its on/off switch live, whether it is
             on, what it means for a shop with and without Shopify, and holds the one
             e-commerce setting of the API: the confirmation threshold for price moves. --%>
        <div class="card bg-base-100 shadow-xl mb-6" id="shop-api-card">
          <div class="card-body">
            <h2 class="card-title text-xl mb-2">
              <.icon name="hero-key" class="w-6 h-6" />
              {gettext("Admin API")}
            </h2>
            <p class="text-sm text-base-content/70 mb-4">
              {gettext(
                "Outside systems, scripts and AI agents can read and change prices, availability and images through the admin API. The on/off switch and the keys are on the API settings page."
              )}
            </p>

            <p
              id="shop-api-status"
              class="text-sm font-medium mb-2"
              data-enabled={to_string(@api_admin_enabled)}
            >
              <%= if @api_admin_enabled do %>
                {gettext("The admin API is switched on.")}
              <% else %>
                {gettext("The admin API is switched off.")}
              <% end %>
            </p>

            <p
              :if={not @shop_shopify_enabled}
              id="shop-api-shopify-off"
              class="text-sm text-base-content/70 mb-4"
            >
              {gettext(
                "Shopify sync is off. The admin API is how an outside system feeds products into this shop."
              )}
            </p>
            <p
              :if={@shop_shopify_enabled}
              id="shop-api-shopify-on"
              class="text-sm text-base-content/70 mb-4"
            >
              {gettext(
                "Shopify sync is on. A price written through the API can be overwritten by the next sync; the change log shows who wrote each value."
              )}
            </p>

            <form
              :if={@api_manager}
              id="shop-api-confirm-pct-form"
              phx-submit="save_api_confirm_price_change_pct"
              class="flex flex-wrap gap-2 items-end"
            >
              <label class="flex flex-col gap-1">
                <span class="text-sm font-medium">
                  {gettext("Confirmation threshold for price changes (%)")}
                </span>
                <input
                  id="shop-api-confirm-pct-input"
                  type="number"
                  name="pct"
                  min="0"
                  max={ApiSettings.max_price_change_pct()}
                  step="1"
                  value={@api_confirm_pct}
                  class="input input-bordered w-32"
                />
              </label>
              <button type="submit" class="btn btn-primary btn-sm">{gettext("Save")}</button>
            </form>
            <p :if={not @api_manager} id="shop-api-confirm-pct-readonly" class="text-sm">
              {gettext("Confirmation threshold for price changes (%)")}:
              <strong>{@api_confirm_pct}</strong>
            </p>
            <p class="text-sm text-base-content/70 mt-2">
              {gettext(
                "A price change larger than this percentage of the current price is held until it is confirmed. A price set to zero is always held; any other first price is not. From 100 percent on, only increases are held, as a cut cannot exceed 100 percent."
              )}
            </p>

            <.link
              id="shop-api-settings-link"
              navigate={Routes.path("/admin/settings/api")}
              class="link link-primary text-sm mt-3"
            >
              {gettext("Open API settings →")}
            </.link>
          </div>
        </div>

        <%!-- Shopify Sync connection status. Design §4.7: hidden along with
             the existence card above once `shop_shopify_enabled` is off —
             "Connect" and "Open Sync" would otherwise dangle: Shopify has
             already dropped out of the integrations list, and the sync
             page itself redirects straight back here. --%>
        <div :if={@shop_shopify_enabled} class="card bg-base-100 shadow-xl mb-6">
          <div class="card-body">
            <h2 class="card-title text-xl mb-6">
              <.icon name="hero-arrow-path" class="w-6 h-6" /> {gettext("Shopify Sync")}
            </h2>

            <.setting_row
              title={gettext("One-way sync from Shopify")}
              description={
                gettext(
                  "Connect a Shopify Admin API token in Integrations settings, then review and apply catalog changes from the Shopify Sync page."
                )
              }
            >
              <.link
                :if={@can_manage_integrations?}
                id="shop-shopify-connect"
                navigate={Routes.path(shopify_integration_path())}
                class="btn btn-ghost"
              >
                {gettext("Connect")}
              </.link>
              <.link navigate={Routes.path("/admin/shop/shopify-sync")} class="btn btn-primary">
                <.icon name="hero-arrow-path" class="w-4 h-4 mr-2" /> {gettext("Open Sync")}
              </.link>
            </.setting_row>
          </div>
        </div>

        <%!-- Storefront Filters --%>
        <div class="card bg-base-100 shadow-xl mb-6">
          <div class="card-body">
            <div class="flex items-center justify-between mb-6">
              <h2 class="card-title text-xl">
                <.icon name="hero-funnel" class="w-6 h-6" /> {gettext("Storefront Filters")}
              </h2>
              <button phx-click="reset_default_filters" phx-disable-with={gettext("Working…")} class="btn btn-ghost btn-xs">
                {gettext("Reset to defaults")}
              </button>
            </div>

            <p class="text-sm text-base-content/70 mb-4">
              {gettext(
                "Configure product filters shown on the storefront sidebar. Customers can search by name, SKU, or tags, and filter by price, vendor, and product options."
              )}
            </p>

            <%!-- Current Filters Table --%>
            <div class="overflow-x-auto">
              <table class="table table-sm">
                <thead>
                  <tr>
                    <th>{gettext("Filter")}</th>
                    <th>{gettext("Type")}</th>
                    <th>{gettext("Label")}</th>
                    <th>{gettext("Enabled")}</th>
                    <th></th>
                  </tr>
                </thead>
                <tbody>
                  <%= for filter <- @storefront_filters do %>
                    <tr>
                      <td class="font-mono text-sm">{filter["key"]}</td>
                      <td>
                        <span class="badge badge-ghost badge-sm">{filter["type"]}</span>
                      </td>
                      <td>
                        <form phx-change="update_filter_label" phx-auto-recover="ignore" phx-debounce="500">
                          <input type="hidden" name="key" value={filter["key"]} />
                          <input
                            type="text"
                            name="label"
                            value={filter["label"]}
                            class="input input-xs w-32"
                          />
                        </form>
                      </td>
                      <td>
                        <input
                          type="checkbox"
                          class="toggle toggle-primary toggle-sm"
                          checked={filter["enabled"]}
                          phx-click="toggle_storefront_filter"
                          phx-value-key={filter["key"]}
                        />
                      </td>
                      <td>
                        <%= if filter["type"] in ["metadata_option", "attribute_set"] do %>
                          <button
                            phx-click="remove_filter"
                            phx-disable-with="…"
                            phx-value-key={filter["key"]}
                            class="btn btn-outline btn-error btn-xs tooltip tooltip-bottom"
                            data-tip={gettext("Remove")}
                            data-confirm={gettext("Remove this filter?")}
                          >
                            <.icon name="hero-trash" class="w-4 h-4 hidden sm:inline" />
                            <span class="sm:hidden whitespace-nowrap">{gettext("Remove")}</span>
                          </button>
                        <% end %>
                      </td>
                    </tr>
                  <% end %>
                </tbody>
              </table>
            </div>

            <%!-- Auto-discovered option keys --%>
            <%= if @discovered_options != [] do %>
              <div class="divider">{gettext("Available Product Options")}</div>
              <p class="text-sm text-base-content/70 mb-3">
                {gettext("These option keys were found in product metadata. Click to add as a filter.")}
              </p>
              <div class="flex flex-wrap gap-2">
                <% existing_keys = Enum.map(@storefront_filters, & &1["key"]) %>
                <%= for opt <- @discovered_options do %>
                  <%= if opt.key not in existing_keys do %>
                    <button
                      phx-click="add_metadata_filter"
                      phx-value-key={opt.key}
                      class="btn btn-outline btn-sm gap-1"
                    >
                      <.icon name="hero-plus" class="w-3 h-3" />
                      {opt.key}
                      <span class="badge badge-ghost badge-xs">{opt.count} products</span>
                    </button>
                  <% end %>
                <% end %>
              </div>
            <% end %>

            <%!-- Attribute-set filter (catalogue source: characteristics
                 defined in Attributes, e.g. "size", "color") --%>
            <div class="divider">{gettext("Attribute Set Filter")}</div>
            <p class="text-sm text-base-content/70 mb-3">
              {gettext(
                "Add a storefront filter backed by a catalogue attribute set, by its slug."
              )}
            </p>
            <form phx-submit="add_attribute_set_filter" class="flex flex-wrap items-end gap-2">
              <input
                type="text"
                id="attribute-set-slug-input"
                name="set_slug"
                placeholder={gettext("Set slug, e.g. size")}
                class="input input-sm w-48"
                required
              />
              <button type="submit" phx-disable-with={gettext("Adding...")} class="btn btn-outline btn-sm gap-1">
                <.icon name="hero-plus" class="w-3 h-3" /> {gettext("Add")}
              </button>
            </form>
          </div>
        </div>

        <%!-- Related products --%>
        <div class="card bg-base-100 shadow-xl mb-6" id="related-products-settings">
          <div class="card-body">
            <h2 class="card-title text-xl mb-6">
              <.icon name="hero-squares-plus" class="w-6 h-6" /> {gettext("Related products")}
            </h2>

            <.setting_toggle
              id="toggle-related-fallback"
              title={gettext("Fill an empty block from the product's category")}
              description={
                gettext(
                  "When a product has no related products to show, the \"You may also like\" block lists other products of its category."
                )
              }
              checked={@related_fallback}
              event="toggle_related_fallback"
            />

            <div class="divider"></div>

            <form phx-change="update_related_limit" id="related-limit-form" class="mb-2">
              <label class="font-medium" for="related-limit">
                {gettext("Products in the block")}
              </label>
              <p class="text-sm text-base-content/70 mb-3">
                {gettext(
                  "How many products each block shows at most: related products on the product page, cross-sells in the cart."
                )}
              </p>
              <select id="related-limit" name="limit" class="select w-32">
                <option :for={n <- 1..RelatedProducts.max_items()} value={n} selected={n == @related_limit}>
                  {n}
                </option>
              </select>
            </form>
          </div>
        </div>

        <%!-- Sidebar Display Settings --%>
        <div class="card bg-base-100 shadow-xl mb-6">
          <div class="card-body">
            <h2 class="card-title text-xl mb-6">
              <.icon name="hero-bars-3" class="w-6 h-6" /> {gettext("Sidebar Display")}
            </h2>

            <%!-- Desktop sidebar --%>
            <.setting_toggle
              id="toggle-shop-sidebar-enabled"
              title={gettext("Show the catalog sidebar")}
              description={
                gettext(
                  "The filter and category sidebar beside the products. Turn it off for a full-width product grid; filters and categories stay reachable above the products."
                )
              }
              checked={@sidebar_enabled}
              event="toggle_sidebar_enabled"
            />

            <div class="divider"></div>

            <%!-- Show Categories in Shop --%>
            <.setting_toggle
              title={gettext("Show Categories in Shop")}
              description={gettext(
                "Show the categories on the main shop page, as cards or as a row of buttons (see Category block style)"
              )}
              checked={@sidebar_show_categories}
              event="toggle_sidebar_categories"
            />

            <div class="divider"></div>

            <%!-- Category block style --%>
            <div class="mb-6">
              <h3 class="font-medium mb-1">{gettext("Category block style")}</h3>
              <p class="text-sm text-base-content/70 mb-3">
                {gettext(
                  "Cards are large pictures; buttons are one compact row (All plus each category) that wraps on narrow screens."
                )}
              </p>
              <div class="flex gap-4">
                <label class="flex items-center gap-2 cursor-pointer">
                  <input
                    type="radio"
                    name="category_display_mode"
                    class="radio radio-primary"
                    value="cards"
                    checked={@category_display_mode == "cards"}
                    phx-click="update_category_display_mode"
                    phx-value-mode="cards"
                  />
                  <span>{gettext("Cards")}</span>
                </label>
                <label class="flex items-center gap-2 cursor-pointer">
                  <input
                    type="radio"
                    name="category_display_mode"
                    class="radio radio-primary"
                    value="buttons"
                    checked={@category_display_mode == "buttons"}
                    phx-click="update_category_display_mode"
                    phx-value-mode="buttons"
                  />
                  <span>{gettext("Buttons")}</span>
                </label>
              </div>
            </div>

            <div class="divider"></div>

            <%!-- Storefront cart bar --%>
            <.setting_toggle
              id="toggle-shop-show-cart-bar"
              title={gettext("Show the storefront cart bar")}
              description={
                gettext(
                "A compact Shop / Cart bar on catalog pages. Turn it off if your own site header already links to the cart."
                )
              }
              checked={@show_cart_bar}
              event="toggle_cart_bar"
            />

            <%!-- The Edit target always goes to the host layout; this is the
                  in-page button, for a layout that does not show it. --%>
            <.setting_toggle
              id="toggle-shop-show-admin-edit-button"
              title={gettext("Show the admin Edit button on storefront pages")}
              description={
                gettext(
                "An Edit button next to the cart bar for admins on shop, category and product pages. Turn it on if your site's header does not show an Edit entry of its own; a layout that hands the page's Edit link to core's account menu already does."
                )
              }
              checked={@show_admin_edit_button}
              event="toggle_admin_edit_button"
            />

            <%!-- The shop index's one-crumb row. Category and product pages
                  keep their breadcrumbs either way. --%>
            <.setting_toggle
              id="toggle-shop-show-index-breadcrumbs"
              title={gettext("Show the breadcrumb row on the shop index")}
              description={
                gettext(
                "The shop's front page is the first crumb itself, so its breadcrumb row holds one label that links nowhere. Turn it off to drop that row and leave the cart bar and Edit button alone at the right; category and product pages keep their breadcrumbs."
                )
              }
              checked={@show_index_breadcrumbs}
              event="toggle_index_breadcrumbs"
            />

            <div class="divider"></div>

            <%!-- Category Name Display --%>
            <div class="mb-6">
              <h3 class="font-medium mb-1">{gettext("Category Name Display")}</h3>
              <p class="text-sm text-base-content/70 mb-3">
                {gettext("How category names should be displayed in the sidebar")}
              </p>
              <div class="flex gap-4">
                <label class="flex items-center gap-2 cursor-pointer">
                  <input
                    type="radio"
                    name="category_display"
                    class="radio radio-primary"
                    value="truncate"
                    checked={@category_name_display == "truncate"}
                    phx-click="update_category_display"
                    phx-value-display="truncate"
                  />
                  <span>{gettext("Truncate (single line)")}</span>
                </label>
                <label class="flex items-center gap-2 cursor-pointer">
                  <input
                    type="radio"
                    name="category_display"
                    class="radio radio-primary"
                    value="wrap"
                    checked={@category_name_display == "wrap"}
                    phx-click="update_category_display"
                    phx-value-display="wrap"
                  />
                  <span>{gettext("Wrap (multi-line)")}</span>
                </label>
              </div>
            </div>

            <div class="divider"></div>

            <div id="shop-api-carts-card" class="mb-6">
              <h3 class="font-medium mb-1">{gettext("Assistant carts")}</h3>
              <p class="text-sm text-base-content/70 mb-3">
                {gettext(
                  "Carts built by an AI assistant through the shop API. The caps limit the notifications about them (0 turns them off). How many new assistant carts one client may open is set on the API settings page."
                )}
              </p>
              <%!-- `novalidate`: the browser must not stop an out-of-range number before
                   the server can say which ranges apply (min/max still steer the spinner).
                   daisyUI's `label` does not wrap, so these long labels ran into the next
                   column: let them wrap, and line the fields up at the bottom of a row
                   whose labels take a different number of lines. --%>
              <.form
                for={@api_cart_form}
                id="shop-api-carts-form"
                phx-submit="save_api_cart_settings"
                novalidate
                class="grid gap-3 sm:grid-cols-2 max-w-2xl items-end [&_.label]:whitespace-normal"
              >
                <.input
                  field={@api_cart_form[:idle_days]}
                  id="api-cart-idle-days"
                  type="number"
                  min="1"
                  max="365"
                  step="1"
                  label={gettext("Days before an idle assistant cart is abandoned")}
                />
                <.input
                  field={@api_cart_form[:claim_ttl_minutes]}
                  id="api-cart-claim-ttl-minutes"
                  type="number"
                  min="1"
                  max="1440"
                  step="1"
                  label={gettext("Minutes a checkout link works")}
                />
                <.input
                  field={@api_cart_form[:signal_per_cart_per_hour]}
                  id="api-cart-signal-per-cart"
                  type="number"
                  min="0"
                  max="1000"
                  step="1"
                  label={gettext("Assistant notifications per cart per hour")}
                />
                <.input
                  field={@api_cart_form[:signal_global_per_hour]}
                  id="api-cart-signal-global"
                  type="number"
                  min="0"
                  max="100000"
                  step="1"
                  label={gettext("Assistant notifications per hour, all carts")}
                />
                <div class="sm:col-span-2">
                  <button type="submit" class="btn btn-primary btn-sm">{gettext("Save")}</button>
                </div>
              </.form>
            </div>

            <div class="divider"></div>

            <div id="shop-name-prefixes-card" class="mb-6">
              <h3 class="font-medium mb-1">{gettext("Hide name prefixes on the storefront")}</h3>
              <p class="text-sm text-base-content/70 mb-3">
                {gettext(
                  "Comma-separated prefixes to strip from product and category names on public pages only — e.g. \"3D Printed\" turns \"3D Printed Costume Masks\" into \"Costume Masks\". Stored names, admin pages and Shopify sync are never affected. Leave blank to keep every name exactly as stored (default)."
                )}
              </p>
              <form
                id="shop-name-prefixes-form"
                phx-submit="save_name_prefixes"
                class="flex gap-2 items-center"
              >
                <input
                  type="text"
                  name="prefixes"
                  value={@name_prefixes}
                  placeholder={gettext("e.g. Handmade")}
                  class="input input-bordered flex-1 max-w-md"
                />
                <button type="submit" phx-disable-with={gettext("Saving…")} class="btn btn-primary btn-sm">{gettext("Save")}</button>
              </form>
            </div>

            <div class="divider"></div>

            <div>
              <h3 class="font-medium mb-1">{gettext("Price format")}</h3>
              <p class="text-sm text-base-content/60 mb-3">
                {gettext(
                  "Storefront only. Invoices and receipts always keep two decimals."
                )}
              </p>
              <label class="flex items-center gap-2 cursor-pointer">
                <input
                  type="checkbox"
                  class="checkbox checkbox-primary"
                  checked={@hide_zero_decimals}
                  phx-click="toggle_hide_zero_decimals"
                />
                <span>{gettext("Hide .00 on whole prices (40 instead of 40.00)")}</span>
              </label>
            </div>

            <div class="divider"></div>

            <div>
              <h3 class="font-medium mb-1">{gettext("Checkout phone number")}</h3>
              <p class="text-sm text-base-content/60 mb-3">
                {gettext(
                  "Carriers often need a recipient phone number to deliver a parcel."
                )}
              </p>
              <label class="flex items-center gap-2 cursor-pointer">
                <input
                  type="checkbox"
                  class="checkbox checkbox-primary"
                  id="toggle-shop-require-phone"
                  checked={@require_phone}
                  phx-click="toggle_require_phone"
                />
                <span>{gettext("Require a phone number at checkout")}</span>
              </label>
            </div>

            <div class="divider"></div>

            <div>
              <h3 class="font-medium mb-1">{gettext("Guest accounts")}</h3>
              <p class="text-sm text-base-content/60 mb-3">
                {gettext(
                  "Off: every guest order creates an account and sends a confirmation email. On: a guest gets an account only by ticking \"Create an account\", and then one sign-in link that confirms the address. Needs sign-in links (magic link) to be on in the authentication settings; while they are off, guests order without an account."
                )}
              </p>
              <label class="flex items-center gap-2 cursor-pointer">
                <input
                  type="checkbox"
                  class="checkbox checkbox-primary"
                  id="toggle-shop-guest-account-opt-in"
                  checked={@guest_account_mode == :opt_in}
                  phx-click="toggle_guest_account_mode"
                />
                <span>{gettext("Create a guest's account only when they ask")}</span>
              </label>
              <p
                :if={@guest_account_mode == :opt_in and not @magic_link_login?}
                id="shop-guest-account-magic-link-off"
                class="text-sm text-warning mt-2"
              >
                {gettext(
                  "Sign-in links are off in the authentication settings, so no guest gets an account: every guest order is placed without one."
                )}
              </p>
            </div>

            <div class="divider"></div>

            <div>
              <h3 class="font-medium mb-1">{gettext("Catalogue vocabulary")}</h3>
              <p class="text-sm text-base-content/60 mb-3">
                {gettext(
                  "What the storefront calls what you sell. Each option is separately translated, not a swapped word, so it reads correctly in every language."
                )}
              </p>
              <div class="flex gap-4">
                <%!-- Driven by Vocabulary.options/0, the same list the handler
                     validates against, so a new value cannot validate and then
                     be missing from the UI. --%>
                <%= for value <- Vocabulary.options() do %>
                  <% label = vocabulary_label(value) %>
                  <label class="flex items-center gap-2 cursor-pointer">
                    <input
                      type="radio"
                      name="catalog_vocabulary"
                      class="radio radio-primary"
                      value={value}
                      checked={@catalog_vocabulary == value}
                      phx-click="update_catalog_vocabulary"
                      phx-value-vocabulary={value}
                    />
                    <span>{label}</span>
                  </label>
                <% end %>
              </div>
            </div>

            <div class="divider"></div>

            <%!-- Category Icon Mode --%>
            <div>
              <h3 class="font-medium mb-1">{gettext("Category Icons")}</h3>
              <p class="text-sm text-base-content/70 mb-3">
                {gettext("Show icons next to category names in sidebar")}
              </p>
              <div class="flex gap-4">
                <label class="flex items-center gap-2 cursor-pointer">
                  <input
                    type="radio"
                    name="category_icon"
                    class="radio radio-primary"
                    value="none"
                    checked={@category_icon_mode == "none"}
                    phx-click="update_category_icon"
                    phx-value-mode="none"
                  />
                  <span>{gettext("No icons")}</span>
                </label>
                <label class="flex items-center gap-2 cursor-pointer">
                  <input
                    type="radio"
                    name="category_icon"
                    class="radio radio-primary"
                    value="folder"
                    checked={@category_icon_mode == "folder"}
                    phx-click="update_category_icon"
                    phx-value-mode="folder"
                  />
                  <span>{gettext("Folder icon")}</span>
                </label>
                <label class="flex items-center gap-2 cursor-pointer">
                  <input
                    type="radio"
                    name="category_icon"
                    class="radio radio-primary"
                    value="category"
                    checked={@category_icon_mode == "category"}
                    phx-click="update_category_icon"
                    phx-value-mode="category"
                  />
                  <span>{gettext("Category image")}</span>
                </label>
              </div>
            </div>
          </div>
        </div>
      </div>
    """
  end

  defp billing_enabled? do
    Code.ensure_loaded?(Billing) and
      function_exported?(Billing, :enabled?, 0) and
      Billing.enabled?()
  rescue
    _ -> false
  end

  defp gated_event("toggle_order_lookup_policy", _params, socket) do
    # Checkbox ON means the SAFE value, so the stored value is inverted
    # relative to the toggle: checked -> "strict".
    next = if socket.assigns.order_lookup_strict, do: "link", else: "strict"

    save_policy(
      socket,
      "shop_order_lookup_policy",
      next,
      gettext("Order access policy updated")
    )
  end

  defp gated_event("toggle_allow_raw_html", _params, socket) do
    save_policy(
      socket,
      "shop_allow_raw_html_descriptions",
      flip(socket.assigns.allow_raw_html),
      gettext("Product description rendering updated")
    )
  end

  defp gated_event("toggle_allow_svg", _params, socket) do
    save_policy(
      socket,
      "shop_allow_svg_uploads",
      flip(socket.assigns.allow_svg),
      gettext("SVG import policy updated")
    )
  end

  defp gated_event("toggle_allow_private_networks", _params, socket) do
    save_policy(
      socket,
      "shop_image_import_allow_private_networks",
      flip(socket.assigns.allow_private_networks),
      gettext("Image import network policy updated")
    )
  end

  defp gated_event("toggle_import_cleanup_scope", _params, socket) do
    next = if socket.assigns.cleanup_auto_created_only, do: "all_empty", else: "auto_created"

    save_policy(
      socket,
      "shop_import_cleanup_scope",
      next,
      gettext("Import cleanup scope updated")
    )
  end

  defp gated_event("save_default_tax_country", %{"country" => country}, socket) do
    normalized = country |> to_string() |> String.trim() |> String.upcase()

    # Only a blank value or a two-letter code; anything else is a typo, and a
    # bad country code silently means "no tax" rather than a visible error.
    if normalized == "" or normalized =~ ~r/^[A-Z]{2}$/ do
      save_policy(
        socket,
        "shop_default_tax_country",
        normalized,
        gettext("Tax fallback country updated")
      )
    else
      {:noreply,
       put_flash(socket, :error, gettext("Enter a two-letter country code, or leave it blank."))}
    end
  end

  defp gated_event("save_name_prefixes", %{"prefixes" => raw}, socket) when is_binary(raw) do
    # Normalize (trim, drop blanks, re-join) before saving, so the stored
    # value and what's displayed back to the admin agree rather than
    # echoing stray commas/whitespace the admin typed.
    normalized =
      raw
      |> String.split(",")
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))
      |> Enum.join(", ")

    case Settings.update_setting(NamePrefix.setting_key(), normalized) do
      {:ok, _} ->
        Activity.log("shop.name_prefixes_updated",
          actor_uuid: Activity.actor_uuid(socket),
          actor_role: Activity.actor_role(socket),
          resource_type: "setting",
          metadata: %{"setting" => NamePrefix.setting_key(), "value" => normalized}
        )

        {:noreply,
         socket
         |> assign(:name_prefixes, normalized)
         |> put_flash(:info, gettext("Storefront name prefixes updated"))}

      {:error, _} ->
        {:noreply, put_flash(socket, :error, gettext("Failed to update setting"))}
    end
  end

  # `?prefixes[]=x` / a missing field: the value must be a plain string.
  defp gated_event("save_name_prefixes", _params, socket) do
    {:noreply, put_flash(socket, :error, gettext("Invalid value"))}
  end

  defp gated_event("save_api_cart_settings", %{"settings" => %{} = raw}, socket) do
    case parse_api_cart_settings(raw) do
      {:ok, values} ->
        write_api_cart_settings(socket, values)

      :error ->
        {:noreply,
         put_flash(socket, :error, gettext("Enter whole numbers within the shown ranges."))}
    end
  end

  defp gated_event("save_api_cart_settings", _params, socket) do
    {:noreply, put_flash(socket, :error, gettext("Invalid value"))}
  end

  defp gated_event("save_api_confirm_price_change_pct", %{"pct" => raw}, socket)
       when is_binary(raw) do
    previous = ApiSettings.price_change_pct()

    with {pct, ""} <- Integer.parse(String.trim(raw)),
         {:ok, _setting} <- ApiSettings.put_price_change_pct(pct) do
      Activity.log("shop.api_confirm_price_change_pct_changed",
        actor_uuid: Activity.actor_uuid(socket),
        actor_role: Activity.actor_role(socket),
        resource_type: "setting",
        metadata: %{
          "setting" => ApiSettings.price_change_pct_key(),
          "value" => pct,
          "previous" => previous
        }
      )

      {:noreply,
       socket
       |> assign(:api_confirm_pct, pct)
       |> put_flash(:info, gettext("Price change threshold updated"))}
    else
      _invalid ->
        {:noreply, put_flash(socket, :error, gettext("Enter a whole number from 0 to 1000."))}
    end
  end

  # `?pct[]=x` / a missing field: the value must be a plain string.
  defp gated_event("save_api_confirm_price_change_pct", _params, socket) do
    {:noreply, put_flash(socket, :error, gettext("Enter a whole number from 0 to 1000."))}
  end

  defp gated_event("toggle_notify_cart_first_item", _params, socket) do
    new_value = !socket.assigns.notify_cart_first_item
    value_str = if(new_value, do: "true", else: "false")

    case Settings.update_setting_with_module("shop_notify_cart_first_item", value_str, "shop") do
      {:ok, _} ->
        {:noreply,
         socket
         |> assign(:notify_cart_first_item, new_value)
         |> put_flash(:info, gettext("Notification setting updated"))}

      {:error, _} ->
        {:noreply, put_flash(socket, :error, gettext("Failed to update notification setting"))}
    end
  end

  defp gated_event("toggle_notify_cart_item", _params, socket) do
    new_value = !socket.assigns.notify_cart_item
    value_str = if(new_value, do: "true", else: "false")

    case Settings.update_setting_with_module("shop_notify_cart_item", value_str, "shop") do
      {:ok, _} ->
        {:noreply,
         socket
         |> assign(:notify_cart_item, new_value)
         |> put_flash(:info, gettext("Notification setting updated"))}

      {:error, _} ->
        {:noreply, put_flash(socket, :error, gettext("Failed to update notification setting"))}
    end
  end

  defp gated_event("toggle_notify_checkout_started", _params, socket) do
    new_value = !socket.assigns.notify_checkout_started
    value_str = if(new_value, do: "true", else: "false")

    case Settings.update_setting_with_module("shop_notify_checkout_started", value_str, "shop") do
      {:ok, _} ->
        {:noreply,
         socket
         |> assign(:notify_checkout_started, new_value)
         |> put_flash(:info, gettext("Notification setting updated"))}

      {:error, _} ->
        {:noreply, put_flash(socket, :error, gettext("Failed to update notification setting"))}
    end
  end

  defp gated_event("save_notification_recipients", params, socket) do
    candidate_uuids = MapSet.new(socket.assigns.recipient_candidates, & &1.uuid)

    selected =
      params
      |> Map.get("recipients", %{})
      |> Enum.filter(fn {_uuid, v} -> v == "true" end)
      |> Enum.map(&elem(&1, 0))
      |> Enum.filter(&MapSet.member?(candidate_uuids, &1))

    case Settings.update_json_setting_with_module(
           "shop_notification_recipients",
           %{"uuids" => selected},
           "shop"
         ) do
      {:ok, _} ->
        {:noreply,
         socket
         |> assign(:notification_recipients, selected)
         |> put_flash(:info, gettext("Notification recipients updated"))}

      {:error, _} ->
        {:noreply, put_flash(socket, :error, gettext("Failed to update recipients"))}
    end
  end

  defp gated_event("toggle_order_emails_to_buyer", _params, socket) do
    case OrderEmails.set_buyer_emails_enabled(!socket.assigns.order_emails_to_buyer) do
      {:ok, enabled} ->
        {:noreply,
         socket
         |> assign(:order_emails_to_buyer, enabled)
         |> put_flash(:info, gettext("Notification setting updated"))}

      {:error, _} ->
        {:noreply, put_flash(socket, :error, gettext("Failed to update notification setting"))}
    end
  end

  defp gated_event("toggle_order_email_shipped", _params, socket) do
    case OrderEmails.set_shipped_emails_enabled(!socket.assigns.order_email_shipped) do
      {:ok, enabled} ->
        {:noreply,
         socket
         |> assign(:order_email_shipped, enabled)
         |> put_flash(:info, gettext("Notification setting updated"))}

      {:error, _} ->
        {:noreply, put_flash(socket, :error, gettext("Failed to update notification setting"))}
    end
  end

  defp gated_event("save_order_email_copy_recipients", params, socket) do
    case OrderEmails.set_copy_recipients(Map.get(params, "addresses", "")) do
      {:ok, addresses} ->
        {:noreply,
         socket
         |> assign(:order_email_copy_recipients, Enum.join(addresses, ", "))
         |> put_flash(:info, gettext("Notification recipients updated"))}

      {:error, :update_failed} ->
        {:noreply, put_flash(socket, :error, gettext("Failed to update recipients"))}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, Errors.message(reason))}
    end
  end

  defp gated_event("save_order_email_language", params, socket) do
    case OrderEmails.set_shop_email_language(to_string(Map.get(params, "language", ""))) do
      {:ok, language} ->
        {:noreply,
         socket
         |> assign(:order_email_language, language || "")
         |> put_flash(:info, gettext("Notification setting updated"))}

      {:error, :update_failed} ->
        {:noreply, put_flash(socket, :error, gettext("Failed to update notification setting"))}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, Errors.message(reason))}
    end
  end

  defp gated_event("save_order_email_recipients", params, socket) do
    case OrderEmails.set_shop_recipients(Map.get(params, "addresses", "")) do
      {:ok, addresses} ->
        {:noreply,
         socket
         |> assign(:order_email_recipients, Enum.join(addresses, ", "))
         |> put_flash(:info, gettext("Notification recipients updated"))}

      {:error, :update_failed} ->
        {:noreply, put_flash(socket, :error, gettext("Failed to update recipients"))}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, Errors.message(reason))}
    end
  end

  # Closed enums, validated here for the same reason the vocabulary setting
  # is: `PhoenixKitEcommerce.shipping_skip_mode/0` and
  # `shipping_selection_position/0` fall back to the safe legacy value on
  # anything they do not recognise, so an unknown value would read as the
  # setting being silently ignored.
  @shipping_skip_modes ~w(off fallback always)
  @shipping_positions ~w(cart checkout)
  @shipping_label_formats ~w(a4 a5 a6)

  defp gated_event("update_shipping_skip_mode", %{"mode" => mode}, socket)
       when mode in @shipping_skip_modes do
    case Settings.update_setting_with_module("shop_shipping_skip_mode", mode, "shop") do
      {:ok, _} ->
        # A manage_settings-gated write that decides whether an order can be
        # placed with no shipping method at all — exactly the setting an
        # operator asks "who changed this" about after a pending order shows up.
        Activity.log("shop.shipping_skip_mode_changed",
          actor_uuid: Activity.actor_uuid(socket),
          actor_role: Activity.actor_role(socket),
          resource_type: "setting",
          metadata: %{"mode" => mode}
        )

        {:noreply,
         socket
         |> assign(:shipping_skip_mode, mode)
         |> put_flash(:info, gettext("Shipping requirement updated"))}

      {:error, _} ->
        {:noreply, put_flash(socket, :error, gettext("Failed to update shipping requirement"))}
    end
  end

  defp gated_event("update_shipping_skip_mode", _params, socket) do
    {:noreply, put_flash(socket, :error, gettext("Failed to update shipping requirement"))}
  end

  defp gated_event("update_shipping_selection_position", %{"position" => position}, socket)
       when position in @shipping_positions do
    case Settings.update_setting_with_module(
           "shop_shipping_selection_position",
           position,
           "shop"
         ) do
      {:ok, _} ->
        {:noreply,
         socket
         |> assign(:shipping_selection_position, position)
         |> put_flash(:info, gettext("Shipping selection step updated"))}

      {:error, _} ->
        {:noreply, put_flash(socket, :error, gettext("Failed to update shipping selection step"))}
    end
  end

  defp gated_event("update_shipping_selection_position", _params, socket) do
    {:noreply, put_flash(socket, :error, gettext("Failed to update shipping selection step"))}
  end

  defp gated_event("update_shipping_label_format", %{"format" => format}, socket)
       when format in @shipping_label_formats do
    case Settings.update_setting_with_module("shop_shipping_label_format", format, "shop") do
      {:ok, _} ->
        {:noreply,
         socket
         |> assign(:shipping_label_format, format)
         |> put_flash(:info, gettext("Label size updated"))}

      {:error, _} ->
        {:noreply, put_flash(socket, :error, gettext("Failed to update the label size"))}
    end
  end

  defp gated_event("update_shipping_label_format", _params, socket) do
    {:noreply, put_flash(socket, :error, gettext("Failed to update the label size"))}
  end

  # Logged: on, every paid order's shipment is registered with its carrier
  # without anyone pressing a button.
  defp gated_event("toggle_shipping_auto_create", _params, socket) do
    case Shop.set_shipping_auto_create(!socket.assigns.shipping_auto_create) do
      {:ok, enabled} ->
        Activity.log("shop.shipping_auto_create_changed",
          actor_uuid: Activity.actor_uuid(socket),
          actor_role: Activity.actor_role(socket),
          resource_type: "setting",
          metadata: %{"enabled" => enabled}
        )

        {:noreply,
         socket
         |> assign(:shipping_auto_create, enabled)
         |> put_flash(:info, gettext("Shipment registration updated"))}

      {:error, _} ->
        {:noreply,
         put_flash(socket, :error, gettext("Failed to update the shipment registration"))}
    end
  end

  defp gated_event("save_shipping_parcel_defaults", %{"parcel" => %{} = params}, socket) do
    case Shop.update_shipping_parcel_defaults(params) do
      {:ok, defaults} ->
        {length, width, height} = parcel_box(defaults)

        Activity.log("shop.shipping_parcel_defaults_changed",
          actor_uuid: Activity.actor_uuid(socket),
          actor_role: Activity.actor_role(socket),
          resource_type: "setting",
          metadata: %{
            "length_mm" => length,
            "width_mm" => width,
            "height_mm" => height,
            "weight_g" => defaults.weight_g
          }
        )

        {:noreply,
         socket
         |> assign_parcel_form(defaults)
         |> put_flash(:info, gettext("Default parcel updated"))}

      {:error, [{field, _message} | _] = errors} when is_atom(field) ->
        {:noreply,
         socket
         |> assign(:parcel_form, to_form(params, as: :parcel, errors: errors))
         |> put_flash(:error, gettext("Check the default parcel values"))}

      {:error, _reason} ->
        {:noreply, put_flash(socket, :error, gettext("Failed to update the default parcel"))}
    end
  end

  defp gated_event("save_shipping_parcel_defaults", _params, socket) do
    {:noreply, put_flash(socket, :error, gettext("Failed to update the default parcel"))}
  end

  defp gated_event("toggle_hide_zero_decimals", _params, socket) do
    value = to_string(!socket.assigns.hide_zero_decimals)

    case Settings.update_setting("shop_hide_zero_decimals", value) do
      {:ok, _} ->
        Activity.log("shop.price_format_changed",
          actor_uuid: Activity.actor_uuid(socket),
          actor_role: Activity.actor_role(socket),
          resource_type: "setting",
          metadata: %{"hide_zero_decimals" => value}
        )

        {:noreply,
         socket
         |> assign(:hide_zero_decimals, value == "true")
         |> put_flash(:info, gettext("Price format updated"))}

      {:error, _} ->
        {:noreply, put_flash(socket, :error, gettext("Failed to update price format"))}
    end
  end

  defp gated_event("toggle_guest_account_mode", _params, socket) do
    {mode, value} =
      if socket.assigns.guest_account_mode == :opt_in,
        do: {:always, "always"},
        else: {:opt_in, "opt_in"}

    case Settings.update_setting("shop_guest_account_mode", value) do
      {:ok, _} ->
        Activity.log("shop.guest_account_mode_changed",
          actor_uuid: Activity.actor_uuid(socket),
          actor_role: Activity.actor_role(socket),
          resource_type: "setting",
          metadata: %{"guest_account_mode" => value}
        )

        {:noreply,
         socket
         |> assign(:guest_account_mode, mode)
         |> put_flash(:info, gettext("Guest account setting updated"))}

      {:error, _} ->
        {:noreply,
         put_flash(socket, :error, gettext("Failed to update the guest account setting"))}
    end
  end

  defp gated_event("toggle_require_phone", _params, socket) do
    value = to_string(!socket.assigns.require_phone)

    case Settings.update_setting("shop_require_phone_at_checkout", value) do
      {:ok, _} ->
        Activity.log("shop.checkout_phone_requirement_changed",
          actor_uuid: Activity.actor_uuid(socket),
          actor_role: Activity.actor_role(socket),
          resource_type: "setting",
          metadata: %{"require_phone" => value}
        )

        {:noreply,
         socket
         |> assign(:require_phone, value == "true")
         |> put_flash(:info, gettext("Checkout phone requirement updated"))}

      {:error, _} ->
        {:noreply,
         put_flash(socket, :error, gettext("Failed to update the checkout phone requirement"))}
    end
  end

  # Design §4.6: `shop_translations_enabled` gates the feature's mere
  # EXISTENCE (page, sidebar entry, manual actions) — a toggle that only
  # ever turns ON when AI is actually usable (never lifted server-side just
  # because a stale client sent the click; the `disabled` attribute in the
  # template is a UX hint, not the enforcement). Turning it OFF also turns
  # `shop_translation_sweep_enabled` off (design §12.4's one-directional
  # link: the sweep can never run without the section, the section can
  # exist with the sweep off) — a background actor must never keep working
  # after the operator switched the whole feature off. Both writes land in
  # `Activity.log`, same as the existence flag itself.
  defp gated_event("toggle_shop_translations_enabled", _params, socket) do
    new_value = !socket.assigns.shop_translations_enabled

    cond do
      new_value and not Shop.translations_supported?() ->
        {:noreply,
         put_flash(
           socket,
           :error,
           gettext(
             "Not available while the shop reads products from the Catalogues module — the translation adapters only cover the shop's own product and category tables."
           )
         )}

      new_value and not ai_translations_available?() ->
        {:noreply,
         put_flash(
           socket,
           :error,
           gettext("Configure an enabled AI endpoint in the AI section before enabling this.")
         )}

      true ->
        do_toggle_shop_translations_enabled(new_value, socket)
    end
  end

  # Design §4.7/§12.4: `shop_shopify_enabled` is a single key, unlike the
  # translations pair above — the sync has no background actor to gate
  # (no worker in `workers/` runs it; it only ever starts from an operator
  # clicking the page), so there is no paired "autonomy" setting to also
  # flip off here.
  defp gated_event("toggle_shop_shopify_enabled", _params, socket) do
    do_toggle_shop_shopify_enabled(!socket.assigns.shop_shopify_enabled, socket)
  end

  defp gated_event("toggle_shop_stock_tracking", _params, socket) do
    new_value = !socket.assigns.stock_tracking_enabled

    case StockTracking.set_enabled(new_value) do
      {:ok, _} ->
        Activity.log("shop.stock_tracking_changed",
          actor_uuid: Activity.actor_uuid(socket),
          actor_role: Activity.actor_role(socket),
          resource_type: "setting",
          metadata: %{"enabled" => new_value}
        )

        {:noreply,
         socket
         |> assign_stock_tracking()
         |> put_flash(
           :info,
           if(new_value,
             do: gettext("Stock tracking enabled"),
             else: gettext("Stock tracking disabled")
           )
         )}

      {:error, reason} ->
        {:noreply,
         socket
         |> assign_stock_tracking()
         |> put_flash(:error, stock_tracking_error(reason))}
    end
  end

  defp gated_event("save_stock_low_threshold", params, socket) do
    case StockTracking.set_low_stock_threshold(to_string(Map.get(params, "threshold", ""))) do
      {:ok, threshold} ->
        Activity.log("shop.stock_low_threshold_changed",
          actor_uuid: Activity.actor_uuid(socket),
          actor_role: Activity.actor_role(socket),
          resource_type: "setting",
          metadata: %{"threshold" => threshold}
        )

        {:noreply,
         socket
         |> assign(:stock_low_threshold, threshold)
         |> put_flash(:info, gettext("Stock setting updated"))}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, Errors.message(reason))}
    end
  end

  defp gated_event("save_stock_refund_action", params, socket) do
    case StockTracking.set_refund_action(to_string(Map.get(params, "action", ""))) do
      {:ok, action} ->
        Activity.log("shop.stock_refund_action_changed",
          actor_uuid: Activity.actor_uuid(socket),
          actor_role: Activity.actor_role(socket),
          resource_type: "setting",
          metadata: %{"action" => action}
        )

        {:noreply,
         socket
         |> assign(:stock_refund_action, action)
         |> put_flash(:info, gettext("Stock setting updated"))}

      {:error, reason} ->
        {:noreply, put_flash(socket, :error, Errors.message(reason))}
    end
  end

  defp gated_event("toggle_shop_warehouse_lines_by_options", %{"enabled" => enabled}, socket)
       when enabled in ["true", "false"] do
    new_value = enabled == "true"

    case StockTracking.set_lines_by_options(new_value) do
      {:ok, _} ->
        Activity.log("shop.warehouse_lines_by_options_changed",
          actor_uuid: Activity.actor_uuid(socket),
          actor_role: Activity.actor_role(socket),
          resource_type: "setting",
          metadata: %{"enabled" => new_value}
        )

        {:noreply,
         socket
         |> assign_stock_tracking()
         |> put_flash(
           :info,
           if(new_value,
             do: gettext("Separate warehouse lines turned on"),
             else: gettext("Separate warehouse lines turned off")
           )
         )}

      {:error, reason} ->
        {:noreply,
         socket
         |> assign_stock_tracking()
         |> put_flash(:error, Errors.message(reason))}
    end
  end

  defp gated_event("toggle_shop_warehouse_lines_by_options", _params, socket),
    do: {:noreply, socket}

  defp gated_event("update_catalog_vocabulary", %{"vocabulary" => vocabulary}, socket) do
    if vocabulary in Vocabulary.options() do
      case Settings.update_setting(Vocabulary.setting_key(), vocabulary) do
        {:ok, _} ->
          # A manage_settings-gated global write that changes every heading and
          # empty state on the public storefront. "Who changed this, and when" is
          # the first question after someone notices — the value is a closed
          # enum, so recording it carries no user data.
          Activity.log("shop.catalog_vocabulary_changed",
            actor_uuid: Activity.actor_uuid(socket),
            actor_role: Activity.actor_role(socket),
            resource_type: "setting",
            metadata: %{"vocabulary" => vocabulary}
          )

          {:noreply,
           socket
           |> assign(:catalog_vocabulary, vocabulary)
           |> put_flash(:info, gettext("Catalogue vocabulary updated"))}

        {:error, _} ->
          {:noreply, put_flash(socket, :error, gettext("Failed to update catalogue vocabulary"))}
      end
    else
      # Closed list: an unknown value would silently fall back to "products"
      # on every read, which reads as the setting being ignored.
      {:noreply, put_flash(socket, :error, gettext("Failed to update catalogue vocabulary"))}
    end
  end

  # Only the two values the sidebar reads (`CatalogSidebar`'s
  # `category_name_wrap`); anything else the client sends is refused
  # rather than stored, so the setting can never hold a value no reader
  # understands.
  defp gated_event("update_category_display", %{"display" => display}, socket)
       when display in ~w(truncate wrap) do
    case Settings.update_setting("shop_category_name_display", display) do
      {:ok, _} ->
        {:noreply,
         socket
         |> assign(:category_name_display, display)
         |> put_flash(:info, gettext("Category display setting updated"))}

      {:error, _} ->
        {:noreply,
         put_flash(socket, :error, gettext("Failed to update category display setting"))}
    end
  end

  defp gated_event("update_category_display", _params, socket) do
    {:noreply, put_flash(socket, :error, gettext("Invalid value"))}
  end

  defp gated_event("toggle_related_fallback", _params, socket) do
    new_value = !socket.assigns.related_fallback
    stored = if new_value, do: "category", else: "off"

    case Settings.update_setting("shop_related_fallback", stored) do
      {:ok, _} ->
        Activity.log("shop.related_products_changed",
          actor_uuid: Activity.actor_uuid(socket),
          actor_role: Activity.actor_role(socket),
          resource_type: "setting",
          metadata: %{"related_fallback" => stored}
        )

        {:noreply,
         socket
         |> assign(:related_fallback, new_value)
         |> put_flash(:info, gettext("Related products updated"))}

      {:error, _} ->
        {:noreply, put_flash(socket, :error, gettext("Failed to update setting"))}
    end
  end

  # Only 1..max (`RelatedProducts.limit/0` reads it back); anything else the
  # client sends is refused rather than stored.
  defp gated_event("update_related_limit", %{"limit" => value}, socket) when is_binary(value) do
    case Integer.parse(value) do
      {n, ""} when n >= 1 and n <= @related_max and n == socket.assigns.related_limit ->
        {:noreply, socket}

      {n, ""} when n >= 1 and n <= @related_max ->
        case Settings.update_setting("shop_related_limit", Integer.to_string(n)) do
          {:ok, _} ->
            Activity.log("shop.related_products_changed",
              actor_uuid: Activity.actor_uuid(socket),
              actor_role: Activity.actor_role(socket),
              resource_type: "setting",
              metadata: %{"related_limit" => n}
            )

            {:noreply,
             socket
             |> assign(:related_limit, n)
             |> put_flash(:info, gettext("Related products updated"))}

          {:error, _} ->
            {:noreply, put_flash(socket, :error, gettext("Failed to update setting"))}
        end

      _ ->
        {:noreply, put_flash(socket, :error, gettext("Invalid value"))}
    end
  end

  defp gated_event("update_related_limit", _params, socket) do
    {:noreply, put_flash(socket, :error, gettext("Invalid value"))}
  end

  defp gated_event("toggle_sidebar_enabled", _params, socket) do
    new_value = !socket.assigns.sidebar_enabled
    value_str = to_string(new_value)

    case Settings.update_setting("shop_sidebar_enabled", value_str) do
      {:ok, _} ->
        Activity.log("shop.sidebar_layout_changed",
          actor_uuid: Activity.actor_uuid(socket),
          actor_role: Activity.actor_role(socket),
          resource_type: "setting",
          metadata: %{"sidebar_enabled" => new_value}
        )

        {:noreply,
         socket
         |> assign(:sidebar_enabled, new_value)
         |> put_flash(
           :info,
           if(new_value,
             do: gettext("Catalog sidebar enabled"),
             else: gettext("Catalog sidebar disabled")
           )
         )}

      {:error, _} ->
        {:noreply, put_flash(socket, :error, gettext("Failed to update setting"))}
    end
  end

  # Only the two values the storefront reads (`Helpers.category_display/0`);
  # anything else the client sends is refused rather than stored.
  defp gated_event("update_category_display_mode", %{"mode" => mode}, socket)
       when mode in ~w(cards buttons) and mode == socket.assigns.category_display_mode do
    {:noreply, socket}
  end

  defp gated_event("update_category_display_mode", %{"mode" => mode}, socket)
       when mode in ~w(cards buttons) do
    case Settings.update_setting("shop_category_display", mode) do
      {:ok, _} ->
        Activity.log("shop.category_display_changed",
          actor_uuid: Activity.actor_uuid(socket),
          actor_role: Activity.actor_role(socket),
          resource_type: "setting",
          metadata: %{"category_display" => mode}
        )

        {:noreply,
         socket
         |> assign(:category_display_mode, mode)
         |> put_flash(:info, gettext("Category display updated"))}

      {:error, _} ->
        {:noreply, put_flash(socket, :error, gettext("Failed to update setting"))}
    end
  end

  defp gated_event("update_category_display_mode", _params, socket) do
    {:noreply, put_flash(socket, :error, gettext("Invalid value"))}
  end

  defp gated_event("toggle_sidebar_categories", _params, socket) do
    new_value = !socket.assigns.sidebar_show_categories
    value_str = if(new_value, do: "true", else: "false")

    case Settings.update_setting("shop_sidebar_show_categories", value_str) do
      {:ok, _} ->
        {:noreply,
         socket
         |> assign(:sidebar_show_categories, new_value)
         |> put_flash(
           :info,
           if(new_value,
             do: gettext("Categories in shop enabled"),
             else: gettext("Categories in shop disabled")
           )
         )}

      {:error, _} ->
        {:noreply, put_flash(socket, :error, gettext("Failed to update setting"))}
    end
  end

  defp gated_event("toggle_cart_bar", _params, socket) do
    new_value = !socket.assigns.show_cart_bar
    value_str = if(new_value, do: "true", else: "false")

    case Settings.update_setting("shop_show_cart_bar", value_str) do
      {:ok, _} ->
        Activity.log("shop.cart_bar_changed",
          actor_uuid: Activity.actor_uuid(socket),
          actor_role: Activity.actor_role(socket),
          resource_type: "setting",
          metadata: %{"show_cart_bar" => new_value}
        )

        {:noreply,
         socket
         |> assign(:show_cart_bar, new_value)
         |> put_flash(
           :info,
           if(new_value,
             do: gettext("Storefront cart bar enabled"),
             else: gettext("Storefront cart bar disabled")
           )
         )}

      {:error, _} ->
        {:noreply, put_flash(socket, :error, gettext("Failed to update setting"))}
    end
  end

  defp gated_event("toggle_admin_edit_button", _params, socket) do
    new_value = !socket.assigns.show_admin_edit_button
    value_str = if(new_value, do: "true", else: "false")

    case Settings.update_setting("shop_show_admin_edit_button", value_str) do
      {:ok, _} ->
        Activity.log("shop.admin_edit_button_changed",
          actor_uuid: Activity.actor_uuid(socket),
          actor_role: Activity.actor_role(socket),
          resource_type: "setting",
          metadata: %{"show_admin_edit_button" => new_value}
        )

        {:noreply,
         socket
         |> assign(:show_admin_edit_button, new_value)
         |> put_flash(
           :info,
           if(new_value,
             do: gettext("Storefront admin Edit button enabled"),
             else: gettext("Storefront admin Edit button disabled")
           )
         )}

      {:error, _} ->
        {:noreply, put_flash(socket, :error, gettext("Failed to update setting"))}
    end
  end

  defp gated_event("toggle_index_breadcrumbs", _params, socket) do
    new_value = !socket.assigns.show_index_breadcrumbs
    value_str = if(new_value, do: "true", else: "false")

    case Settings.update_setting("shop_show_index_breadcrumbs", value_str) do
      {:ok, _} ->
        Activity.log("shop.index_breadcrumbs_changed",
          actor_uuid: Activity.actor_uuid(socket),
          actor_role: Activity.actor_role(socket),
          resource_type: "setting",
          metadata: %{"show_index_breadcrumbs" => new_value}
        )

        {:noreply,
         socket
         |> assign(:show_index_breadcrumbs, new_value)
         |> put_flash(
           :info,
           if(new_value,
             do: gettext("Shop index breadcrumbs enabled"),
             else: gettext("Shop index breadcrumbs disabled")
           )
         )}

      {:error, _} ->
        {:noreply, put_flash(socket, :error, gettext("Failed to update setting"))}
    end
  end

  # The modes `CatalogSidebar.sidebar_cat_icon/1` renders (`none`,
  # `folder`, `category`) — the same whitelist the radio group offers.
  defp gated_event("update_category_icon", %{"mode" => mode}, socket)
       when mode in ~w(none folder category) do
    case Settings.update_setting("shop_category_icon_mode", mode) do
      {:ok, _} ->
        {:noreply,
         socket
         |> assign(:category_icon_mode, mode)
         |> put_flash(:info, gettext("Category icon setting updated"))}

      {:error, _} ->
        {:noreply, put_flash(socket, :error, gettext("Failed to update category icon setting"))}
    end
  end

  defp gated_event("update_category_icon", _params, socket) do
    {:noreply, put_flash(socket, :error, gettext("Invalid value"))}
  end

  defp gated_event("toggle_storefront_filter", %{"key" => key}, socket) do
    filters =
      Enum.map(socket.assigns.storefront_filters, fn f ->
        if f["key"] == key, do: Map.put(f, "enabled", !f["enabled"]), else: f
      end)

    case Shop.update_storefront_filters(filters) do
      {:ok, _} ->
        {:noreply,
         socket
         |> assign(:storefront_filters, filters)
         |> put_flash(:info, gettext("Storefront filter updated"))}

      {:error, _} ->
        {:noreply, put_flash(socket, :error, gettext("Failed to update filter"))}
    end
  end

  defp gated_event("update_filter_label", %{"key" => key, "label" => label}, socket) do
    filters =
      Enum.map(socket.assigns.storefront_filters, fn f ->
        if f["key"] == key, do: Map.put(f, "label", label), else: f
      end)

    case Shop.update_storefront_filters(filters) do
      {:ok, _} ->
        {:noreply, assign(socket, :storefront_filters, filters)}

      {:error, _} ->
        {:noreply, put_flash(socket, :error, gettext("Failed to update filter label"))}
    end
  end

  defp gated_event("add_metadata_filter", %{"key" => option_key}, socket) do
    existing_keys = Enum.map(socket.assigns.storefront_filters, & &1["key"])

    if option_key in existing_keys do
      {:noreply,
       put_flash(socket, :error, gettext("Filter for '%{key}' already exists", key: option_key))}
    else
      new_filter = %{
        "key" => option_key,
        "type" => "metadata_option",
        "option_key" => option_key,
        "label" => String.capitalize(option_key),
        "enabled" => true,
        "position" => next_filter_position(socket.assigns.storefront_filters)
      }

      filters = socket.assigns.storefront_filters ++ [new_filter]

      case Shop.update_storefront_filters(filters) do
        {:ok, _} ->
          {:noreply,
           socket
           |> assign(:storefront_filters, filters)
           |> put_flash(:info, gettext("Filter '%{key}' added", key: option_key))}

        {:error, _} ->
          {:noreply, put_flash(socket, :error, gettext("Failed to add filter"))}
      end
    end
  end

  defp gated_event("add_attribute_set_filter", %{"set_slug" => raw_slug}, socket) do
    set_slug = String.trim(raw_slug)
    existing_keys = Enum.map(socket.assigns.storefront_filters, & &1["key"])

    cond do
      set_slug == "" ->
        {:noreply, put_flash(socket, :error, gettext("Set slug can't be blank"))}

      set_slug in existing_keys ->
        {:noreply,
         put_flash(socket, :error, gettext("Filter for '%{key}' already exists", key: set_slug))}

      true ->
        new_filter = %{
          "key" => set_slug,
          "type" => "attribute_set",
          "set_slug" => set_slug,
          "label" => String.capitalize(set_slug),
          "enabled" => true,
          "position" => next_filter_position(socket.assigns.storefront_filters)
        }

        filters = socket.assigns.storefront_filters ++ [new_filter]

        case Shop.update_storefront_filters(filters) do
          {:ok, _} ->
            {:noreply,
             socket
             |> assign(:storefront_filters, filters)
             |> put_flash(:info, gettext("Filter '%{key}' added", key: set_slug))}

          {:error, _} ->
            {:noreply, put_flash(socket, :error, gettext("Failed to add filter"))}
        end
    end
  end

  defp gated_event("remove_filter", %{"key" => key}, socket) do
    filters = Enum.reject(socket.assigns.storefront_filters, &(&1["key"] == key))

    case Shop.update_storefront_filters(filters) do
      {:ok, _} ->
        {:noreply,
         socket
         |> assign(:storefront_filters, filters)
         |> put_flash(:info, gettext("Filter removed"))}

      {:error, _} ->
        {:noreply, put_flash(socket, :error, gettext("Failed to remove filter"))}
    end
  end

  defp gated_event("reset_default_filters", _params, socket) do
    filters = Shop.default_storefront_filters()

    case Shop.update_storefront_filters(filters) do
      {:ok, _} ->
        {:noreply,
         socket
         |> assign(:storefront_filters, filters)
         |> put_flash(:info, gettext("Filters reset to defaults"))}

      {:error, _} ->
        {:noreply, put_flash(socket, :error, gettext("Failed to reset filters"))}
    end
  end

  defp do_toggle_shop_translations_enabled(new_value, socket) do
    case Settings.update_boolean_setting_with_module(
           "shop_translations_enabled",
           new_value,
           "shop"
         ) do
      {:ok, _} ->
        Activity.log("shop.translations_enabled_changed",
          actor_uuid: Activity.actor_uuid(socket),
          actor_role: Activity.actor_role(socket),
          resource_type: "setting",
          metadata: %{"enabled" => new_value}
        )

        socket = maybe_disable_sweep(new_value, socket)

        {:noreply,
         socket
         |> assign(:shop_translations_enabled, new_value)
         |> put_flash(
           :info,
           if(new_value,
             do: gettext("Shop translations enabled"),
             else: gettext("Shop translations disabled")
           )
         )}

      {:error, _} ->
        {:noreply, put_flash(socket, :error, gettext("Failed to update shop translations"))}
    end
  end

  defp maybe_disable_sweep(true, socket), do: socket

  defp maybe_disable_sweep(false, socket) do
    if TranslationSweepSettings.sweep_enabled?() do
      Settings.update_boolean_setting_with_module("shop_translation_sweep_enabled", false, "shop")

      Activity.log("shop.translation_sweep_settings_changed",
        actor_uuid: Activity.actor_uuid(socket),
        actor_role: Activity.actor_role(socket),
        resource_type: "setting",
        metadata: %{"sweep_enabled" => false, "reason" => "shop_translations_disabled"}
      )
    end

    socket
  end

  defp assign_stock_tracking(socket) do
    status = StockTracking.warehouse_status()

    socket
    |> assign(:warehouse_status, status)
    |> assign(:stock_tracking_enabled, StockTracking.enabled?(status))
    |> assign(:stock_tracking_hint, stock_tracking_hint(status))
    |> assign(:stock_low_threshold, StockTracking.low_stock_threshold())
    |> assign(:stock_refund_action, StockTracking.refund_action())
    |> assign(:lines_by_options, StockTracking.lines_by_options?())
    |> assign(:line_options_supported, StockTracking.line_options_supported?())
  end

  defp stock_tracking_error(:warehouse_not_installed),
    do: gettext("Stock tracking was not turned on: the Warehouse module is not installed.")

  defp stock_tracking_error(:warehouse_disabled),
    do: gettext("Stock tracking was not turned on: the Warehouse module is disabled.")

  defp stock_tracking_error(:update_failed),
    do: gettext("Failed to update stock tracking")

  # Hint text and action button under the Stock tracking switch, one row per
  # Warehouse state (spec 8.1). The hrefs go through `Routes.path/1`, so they
  # follow the configured URL prefix. The button is primary while the operator
  # has something to do, outline when it is only a pointer to the stock page.
  defp stock_tracking_hint(:not_installed) do
    %{
      text:
        gettext(
          "Stock tracking needs the Warehouse module. Install it from Modules → Not installed."
        ),
      label: gettext("Open Modules"),
      href: Routes.path("/admin/modules?tab=not_installed"),
      button_class: "btn-primary"
    }
  end

  defp stock_tracking_hint(:disabled) do
    %{
      text:
        gettext("Stock tracking needs the Warehouse module. Enable it in Modules → Disabled."),
      label: gettext("Enable Warehouse"),
      href: Routes.path("/admin/modules?tab=disabled"),
      button_class: "btn-primary"
    }
  end

  defp stock_tracking_hint(:no_default_location) do
    %{
      text:
        gettext(
          "Stock is kept by the Warehouse module. Choose a default warehouse in Warehouse settings first."
        ),
      label: gettext("Set up Warehouse"),
      href: Routes.path("/admin/settings/warehouse"),
      button_class: "btn-primary"
    }
  end

  defp stock_tracking_hint(:ready) do
    %{
      text:
        gettext(
          "Stock is kept by the Warehouse module. Sales are limited to the stock of the default warehouse, and an item with no stock there is out of stock. A paid order is written off automatically."
        ),
      label: gettext("Open stock"),
      href: Routes.path("/admin/warehouse"),
      button_class: "btn-outline"
    }
  end

  defp do_toggle_shop_shopify_enabled(new_value, socket) do
    case Settings.update_boolean_setting_with_module("shop_shopify_enabled", new_value, "shop") do
      {:ok, _} ->
        Activity.log("shop.shopify_enabled_changed",
          actor_uuid: Activity.actor_uuid(socket),
          actor_role: Activity.actor_role(socket),
          resource_type: "setting",
          metadata: %{"enabled" => new_value}
        )

        # Design §4.7: the provider list is cached in `:persistent_term` —
        # without clearing it here, the integrations page and
        # `integration_providers/0`/`required_integrations/0` would keep
        # serving the pre-toggle answer until the node restarts.
        IntegrationProviders.clear_cache()

        {:noreply,
         socket
         |> assign(:shop_shopify_enabled, new_value)
         |> put_flash(
           :info,
           if(new_value,
             do: gettext("Shopify sync enabled"),
             else: gettext("Shopify sync disabled")
           )
         )}

      {:error, _} ->
        {:noreply, put_flash(socket, :error, gettext("Failed to update Shopify sync"))}
    end
  end

  # `Enum.max/2`'s fallback only fires on an EMPTY list — a filter saved
  # with no `"position"` at all (nil) sitting alongside numbered ones
  # would otherwise win `Enum.max` outright (Erlang term order ranks
  # atoms, `nil` included, above every number) and then crash `+ 1` on
  # `nil`. Defaulting each missing position to `0` before taking the max
  # avoids both.
  defp next_filter_position(filters) do
    filters
    |> Enum.map(&(&1["position"] || 0))
    |> Enum.max(fn -> 0 end)
    |> Kernel.+(1)
  end

  defp vocabulary_label("services"), do: gettext("Services")
  defp vocabulary_label("mixed"), do: gettext("Both (neutral wording)")
  defp vocabulary_label(_), do: gettext("Products")

  # The four settings of the public cart API as the form shows them (the
  # effective values, defaults included).
  defp api_cart_settings do
    Map.new(CartSettings.keys(), fn {name, _key} -> {name, CartSettings.get(name)} end)
  end

  defp assign_api_cart_form(socket) do
    values =
      Map.new(api_cart_settings(), fn {name, number} ->
        {Atom.to_string(name), Integer.to_string(number)}
      end)

    assign(socket, :api_cart_form, to_form(values, as: :settings))
  end

  # All four whole numbers, each inside its range, or nothing: a form with one
  # bad field must not store the other three.
  defp parse_api_cart_settings(raw) do
    Enum.reduce_while(CartSettings.bounds(), {:ok, %{}}, fn {name, range}, {:ok, acc} ->
      with value when is_binary(value) <- Map.get(raw, Atom.to_string(name)),
           {number, ""} <- Integer.parse(String.trim(value)),
           true <- number in range do
        {:cont, {:ok, Map.put(acc, name, number)}}
      else
        _invalid -> {:halt, :error}
      end
    end)
  end

  defp write_api_cart_settings(socket, values) do
    keys = CartSettings.keys()
    changed = Enum.reject(values, fn {name, number} -> CartSettings.get(name) == number end)

    written =
      Enum.map(changed, fn {name, number} ->
        {Map.fetch!(keys, name), number,
         Settings.update_setting(Map.fetch!(keys, name), Integer.to_string(number))}
      end)

    # Each stored value is audited, also when a later write failed: the
    # earlier ones are already in effect.
    for {key, number, {:ok, _}} <- written do
      Activity.log("shop.api_cart_setting_updated",
        actor_uuid: Activity.actor_uuid(socket),
        actor_role: Activity.actor_role(socket),
        resource_type: "setting",
        metadata: %{"setting" => key, "value" => number}
      )
    end

    socket = assign_api_cart_form(socket)

    if Enum.all?(written, &match?({_key, _number, {:ok, _}}, &1)) do
      {:noreply, put_flash(socket, :info, gettext("Assistant cart settings updated"))}
    else
      {:noreply, put_flash(socket, :error, gettext("Failed to update setting"))}
    end
  end
end
