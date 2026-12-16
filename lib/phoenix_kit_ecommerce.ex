defmodule PhoenixKitEcommerce do
  @moduledoc """
  E-commerce Shop Module for PhoenixKit.

  Provides comprehensive e-commerce functionality including products, categories,
  options-based pricing, and cart management.

  ## Features

  - **Products**: Physical and digital products with JSONB flexibility
  - **Categories**: Hierarchical product categories
  - **Options**: Product options with dynamic pricing (fixed or percent modifiers)
  - **Inventory**: Stock tracking with reservation system
  - **Cart**: Persistent shopping cart (DB-backed for cross-device support)

  ## System Enable/Disable

      # Check if shop is enabled
      PhoenixKitEcommerce.enabled?()

      # Enable/disable shop system
      PhoenixKitEcommerce.enable_system()
      PhoenixKitEcommerce.disable_system()

  ## Integration with Billing

  Shop integrates with the Billing module for orders and payments.
  Order line_items include shop metadata for product tracking.
  """

  use PhoenixKit.Module

  # `ProductSource.current/0` can return `ProductSource.Catalogue`, which
  # only exists once the optional `phoenix_kit_catalogue` dependency ships
  # the adapter (a later block). Quietened the same way `ai_translatable.ex`
  # quietens the optional `phoenix_kit_ai` calls — real production dispatch
  # never reaches the module when it's absent, only the compiler's static
  # xref check would otherwise complain about it.
  @compile {:no_warn_undefined, PhoenixKitEcommerce.ProductSource.Catalogue}
  # `reprice_for_base_change/3`'s catalogue leg calls into the catalogue
  # context and its schemas directly. Every call site is guarded by
  # `catalogue_loaded?/0`; the directives only quiet the xref check for hosts
  # without the optional dependency (as in `product_source/catalogue/view.ex`).
  @compile {:no_warn_undefined, PhoenixKitCatalogue.Catalogue}
  @compile {:no_warn_undefined, PhoenixKitCatalogue.Schemas.Catalogue}
  @compile {:no_warn_undefined, PhoenixKitCatalogue.Schemas.Item}
  @compile {:no_warn_undefined, PhoenixKitCatalogue.Schemas.Category}

  use Gettext, backend: PhoenixKitEcommerce.Gettext

  import Ecto.Query, warn: false
  require Logger

  @version Mix.Project.config()[:version]
  @shipping_lookup_timeout 2_000
  @blocking_shipping_statuses [:needs_destination, :missing, :stale, :unavailable]

  alias PhoenixKit.Dashboard.Tab
  alias PhoenixKit.Integrations.Providers, as: IntegrationProviders
  alias PhoenixKit.Migrations.Postgres, as: PostgresMigrations
  alias PhoenixKit.Modules.Languages
  alias PhoenixKit.Modules.Languages.DialectMapper
  alias PhoenixKit.Settings
  alias PhoenixKit.Users.Auth
  alias PhoenixKit.Users.MagicLink
  alias PhoenixKit.Utils.CountryData
  alias PhoenixKit.Utils.Date, as: UtilsDate
  alias PhoenixKit.Utils.RecipientLocale
  alias PhoenixKit.Utils.Routes
  alias PhoenixKit.Utils.UUID, as: UUIDUtils
  alias PhoenixKitBilling, as: Billing
  alias PhoenixKitBilling.Currency
  alias PhoenixKitCatalogue.Catalogue
  alias PhoenixKitCatalogue.Schemas.Catalogue, as: CatCatalogue
  alias PhoenixKitCatalogue.Schemas.Category, as: CatCategory
  alias PhoenixKitCatalogue.Schemas.Item, as: CatItem
  alias PhoenixKitEcommerce.API.CartTools
  alias PhoenixKitEcommerce.API.CatalogueWrites
  alias PhoenixKitEcommerce.API.OrderTools
  alias PhoenixKitEcommerce.API.PublicTools
  alias PhoenixKitEcommerce.Cart
  alias PhoenixKitEcommerce.CartItem
  alias PhoenixKitEcommerce.Catalogue.ShopifyAttribution
  alias PhoenixKitEcommerce.Category
  alias PhoenixKitEcommerce.Events
  alias PhoenixKitEcommerce.ImportConfig
  alias PhoenixKitEcommerce.Options
  alias PhoenixKitEcommerce.Options.MetadataValidator
  alias PhoenixKitEcommerce.OrderEmails
  alias PhoenixKitEcommerce.Policy
  alias PhoenixKitEcommerce.PriceDisplay
  alias PhoenixKitEcommerce.Product
  alias PhoenixKitEcommerce.ProductSource
  alias PhoenixKitEcommerce.ProductSource.Catalogue.View, as: CatalogueView
  alias PhoenixKitEcommerce.Search.Jobs, as: SearchJobs
  alias PhoenixKitEcommerce.SelectedSpecs
  alias PhoenixKitEcommerce.Shipping
  alias PhoenixKitEcommerce.Shipping.CartPacking
  alias PhoenixKitEcommerce.Shipping.CartQuote
  alias PhoenixKitEcommerce.Shipping.Codec, as: ShippingCodec
  alias PhoenixKitEcommerce.Shipping.Destination
  alias PhoenixKitEcommerce.Shipping.Packer
  alias PhoenixKitEcommerce.Shipping.Packer.Defaults, as: ParcelDefaults
  alias PhoenixKitEcommerce.Shipping.Parcel
  alias PhoenixKitEcommerce.Shipping.Pricing
  alias PhoenixKitEcommerce.Shipping.Quote
  alias PhoenixKitEcommerce.Shipping.RateRequest
  alias PhoenixKitEcommerce.Shipping.Service, as: ShippingService
  alias PhoenixKitEcommerce.ShippingMethod
  alias PhoenixKitEcommerce.ShopConfig
  alias PhoenixKitEcommerce.Shopify.Provider, as: ShopifyProvider
  alias PhoenixKitEcommerce.SlugResolver
  alias PhoenixKitEcommerce.StockTracking
  alias PhoenixKitEcommerce.StorefrontCache
  alias PhoenixKitEcommerce.Translations
  alias PhoenixKitEcommerce.TranslationSweepSettings
  alias PhoenixKitEcommerce.Web.Helpers
  alias PhoenixKitEcommerce.Workers.TranslationSweepWorker

  # ============================================
  # SYSTEM ENABLE/DISABLE
  # ============================================

  @impl PhoenixKit.Module
  @doc """
  Checks if the shop system is enabled.
  """
  def enabled? do
    Settings.get_boolean_setting("shop_enabled", false)
  rescue
    _ -> false
  end

  @impl PhoenixKit.Module
  def required_modules, do: ["billing"]

  @impl PhoenixKit.Module
  # Design §4.7: with the toggle off, this callback returning `[]` is safe
  # — verified against core, this list is purely informational
  # (`integrations/providers.ex:1393-1414`'s "which modules use this
  # integration" map), nothing forces the integration on because of it.
  def required_integrations, do: if(shopify_enabled?(), do: ["shopify"], else: [])

  @impl PhoenixKit.Module
  # Shopify (while its toggle is on) followed by the Integrations definition of
  # every registered shipping provider that has one, so a carrier's API key
  # is entered where every other credential is. The carriers are offered only
  # while the shop is on: a site without the shop has no use for them
  # (`enable_system/0` and `disable_system/0` clear the provider cache, so the
  # integrations page follows the toggle). Connections already saved are kept.
  def integration_providers do
    shopify = if shopify_enabled?(), do: [ShopifyProvider.definition()], else: []

    Enum.uniq_by(shopify ++ shipping_integrations(), &integration_key/1)
  end

  defp shipping_integrations do
    if shop_switched_off?() do
      []
    else
      for provider <- Shipping.providers(),
          function_exported?(provider, :integration, 0),
          %{} = definition <- [safe_integration(provider)],
          do: definition
    end
  end

  # Only an explicit "off" hides the carriers. The provider list is cached, so
  # a setting that cannot be read right now must not hide them until a restart.
  defp shop_switched_off? do
    Settings.get_setting_cached("shop_enabled", nil) == "false"
  rescue
    _ -> false
  catch
    :exit, _ -> false
  end

  defp safe_integration(provider) do
    provider.integration()
  rescue
    error ->
      Logger.warning(
        "[PhoenixKitEcommerce] shipping provider #{inspect(provider)} integration/0 failed: " <>
          Exception.message(error)
      )

      nil
  catch
    kind, reason ->
      Logger.warning(
        "[PhoenixKitEcommerce] shipping provider #{inspect(provider)} integration/0 #{kind}: " <>
          inspect(reason, limit: 5)
      )

      nil
  end

  defp integration_key(%{key: key}), do: to_string(key)
  defp integration_key(%{"key" => key}), do: to_string(key)
  defp integration_key(other), do: other

  @doc """
  Whether the Shopify sync integration exists at all (design §4.7): the
  sidebar entry, the sync page, and the Shopify option offered on the
  integrations page.

  Defaults to `false`, and a failing settings read also answers `false`
  (fail closed): Shopify is one optional product source, not part of every
  shop, so a fresh install shows no Shopify UI until an admin turns it on.
  Installs that already used Shopify under the old default of `true` keep it:
  the `PhoenixKitEcommerce.Migrations` V3 step writes
  `shop_shopify_enabled = "true"` for them when no row exists yet.

  Turning it off does **not** touch the stored integration record or its
  access token; re-enabling restores everything (design §4.7). Read via
  `get_setting_cached/2` deliberately — `admin_tabs/0`'s `visible:`
  closure for the sync tab calls this on every sidebar render.
  """
  @spec shopify_enabled?() :: boolean()
  def shopify_enabled? do
    read_shopify_setting() == "true"
  rescue
    _ -> false
  catch
    :exit, _ -> false
  end

  # Test seam: `:shopify_setting_reader` is an `{module, function}` called
  # as `module.function(key, default)`, so a test can make the read raise or
  # exit and reach the fail-closed clauses above.
  defp read_shopify_setting do
    case Application.get_env(:phoenix_kit_ecommerce, :shopify_setting_reader) do
      {mod, fun} -> apply(mod, fun, ["shop_shopify_enabled", "false"])
      _ -> Settings.get_setting_cached("shop_shopify_enabled", "false")
    end
  end

  @impl PhoenixKit.Module
  @doc """
  Enables the shop system.
  """
  def enable_system do
    result = Settings.update_boolean_setting_with_module("shop_enabled", true, "shop")
    refresh_dashboard_tabs()
    refresh_integration_providers()
    recover_translation_sweep()
    # The search index drops every product event while the shop is off, so what
    # changed in the meantime (or a fresh install's empty table) is rebuilt now,
    # not at the nightly rebuild. A refused insert is logged by `Search.Jobs`.
    SearchJobs.enqueue_rebuild(nil)
    result
  end

  # Design §4.3: recovers the sweep's self-rescheduling Oban chain if it
  # was ever broken (a restart, Oban pruning) — cheap (deduplicated by the
  # worker's own uniqueness) and safe to call even when translations were
  # never turned on. It is a side concern of enabling the shop, though: an
  # Oban instance that isn't running yet, or an insert it refuses, must not
  # turn "enable the shop" into a crash after the setting already flipped.
  # The translations page and a sweep-settings save retry the same recovery.
  defp recover_translation_sweep do
    case TranslationSweepWorker.ensure_scheduled() do
      {:ok, _job} -> :ok
      # No engine to schedule on: not a failure of the shop, and the
      # translations page says so itself.
      {:error, :ai_unavailable} -> :ok
      {:error, reason} -> log_sweep_recovery_failure(reason)
    end
  rescue
    error -> log_sweep_recovery_failure(error)
  catch
    :exit, reason -> log_sweep_recovery_failure(reason)
  end

  defp log_sweep_recovery_failure(reason) do
    require Logger

    Logger.warning(
      "[PhoenixKitEcommerce] could not schedule the translation sweep: #{inspect(reason)}"
    )

    :ok
  end

  @impl PhoenixKit.Module
  @doc """
  Disables the shop system.
  """
  def disable_system do
    result = Settings.update_boolean_setting_with_module("shop_enabled", false, "shop")
    refresh_dashboard_tabs()
    refresh_integration_providers()
    result
  end

  # The list of integration providers is cached in `:persistent_term`; what
  # `integration_providers/0` answers depends on `shop_enabled`.
  defp refresh_integration_providers, do: IntegrationProviders.clear_cache()

  defp refresh_dashboard_tabs do
    if PhoenixKit.Dashboard.Registry.initialized?() do
      PhoenixKit.Dashboard.Registry.load_defaults()
    end
  end

  @impl PhoenixKit.Module
  @doc """
  Returns the current shop configuration.
  """
  def get_config do
    %{
      enabled: enabled?(),
      currency: get_default_currency_code(),
      tax_enabled: billing_tax_enabled?(),
      tax_rate: billing_tax_rate_percent(),
      inventory_tracking:
        Settings.get_setting_cached("shop_inventory_tracking", "true") == "true",
      allow_price_override:
        Settings.get_setting_cached("shop_allow_price_override", "false") == "true",
      products_count: count_products(),
      categories_count: count_categories()
    }
  end

  @doc """
  Gets a raw config value stored by key in `phoenix_kit_shop_config`.

  Returns `nil` when the key has never been set, except for the few keys
  `default_config_value/1` gives a typed default instead — currently
  used by `PhoenixKitEcommerce.ProductSource.current/0` to read
  `"shop_product_source"` and by
  `PhoenixKitEcommerce.Shopify.CollectionSync.run/1` to read
  `"shopify_collections_filter"`. Distinct from `get_config/0` (the
  fixed dashboard-stats map above).
  """
  def get_config(key) when is_binary(key) do
    case repo().get(ShopConfig, key) do
      %ShopConfig{value: %{"value" => value}} -> value
      _ -> default_config_value(key)
    end
  end

  # `"shopify_collections_filter"` (`CollectionSync.run/1`'s allowlist)
  # is the one key here whose absence must NOT read as "not configured"
  # — every place that consults it (`Map.get(filter, "prefix")`,
  # `Map.get(filter, "exclude", [])`) treats `%{}` as "everything
  # passes", so an operator who never set a filter gets the unfiltered
  # behaviour rather than a `nil` the caller must special-case.
  defp default_config_value("shopify_collections_filter"), do: %{}

  # `"shopify_sync_scope"` (`PhoenixKitEcommerce.Shopify.SyncScope.get/0`'s
  # own default) — an operator who never configured this gets the
  # "everything" scope, same fail-open posture as the collections
  # filter above; `SyncScope.get/0` normalizes this shape itself.
  defp default_config_value("shopify_sync_scope"), do: %{"mode" => "all"}
  defp default_config_value(_key), do: nil

  @doc """
  Effective shipping-skip mode for checkout.

    * `:off`      — shipping method required (legacy behavior)
    * `:fallback` — required when available; orders proceed without one when
      no method covers the buyer's country
    * `:always`   — shipping step disabled entirely
  """
  def shipping_skip_mode do
    case Settings.get_setting_cached("shop_shipping_skip_mode", "off") do
      "fallback" -> :fallback
      "always" -> :always
      _ -> :off
    end
  end

  @doc """
  The paper size shipment labels are printed in (setting
  `shop_shipping_label_format`): `:a4` (the default), `:a5` or `:a6`. An
  unknown stored value or settings-layer error falls back to `:a4`.
  """
  @spec shipping_label_format() :: Shipping.LabelOptions.format()
  def shipping_label_format do
    case Settings.get_setting_cached("shop_shipping_label_format", "a4") do
      "a5" -> :a5
      "a6" -> :a6
      _ -> :a4
    end
  rescue
    _ -> :a4
  catch
    :exit, _ -> :a4
  end

  @doc """
  Whether a paid order's shipment is registered with the carrier on its own
  (setting `shop_shipping_auto_create`, see
  `PhoenixKitEcommerce.ShipmentAutoCreateHandler`). Off by default; a
  settings-layer error counts as off.
  """
  @spec shipping_auto_create?() :: boolean()
  def shipping_auto_create? do
    Settings.get_boolean_setting("shop_shipping_auto_create", false)
  rescue
    _ -> false
  catch
    :exit, _ -> false
  end

  @doc "Turns the automatic registration of paid orders' shipments on or off."
  @spec set_shipping_auto_create(boolean()) :: {:ok, boolean()} | {:error, :update_failed}
  def set_shipping_auto_create(enabled) when is_boolean(enabled) do
    case Settings.update_boolean_setting_with_module("shop_shipping_auto_create", enabled, "shop") do
      {:ok, _} -> {:ok, enabled}
      _error -> {:error, :update_failed}
    end
  end

  @parcel_defaults_key "shop_shipping_parcel_defaults"
  @parcel_default_fields [:length_mm, :width_mm, :height_mm, :weight_g]
  @max_parcel_value 10_000_000

  @doc """
  The shop-wide packing defaults (setting `shop_shipping_parcel_defaults`, a
  JSON map with `length_mm`, `width_mm`, `height_mm` and `weight_g`): the box
  every parcel is at least as big as, and the weight assumed for a cart line
  without one. A missing, partial or malformed setting leaves the
  corresponding part `nil`.
  """
  @spec shipping_parcel_defaults() :: ParcelDefaults.t()
  def shipping_parcel_defaults do
    stored = Settings.get_json_setting_cached(@parcel_defaults_key, %{})
    parcel_defaults_from(stored)
  rescue
    error ->
      Logger.warning("[Shop] shipping parcel defaults unavailable: #{Exception.message(error)}")
      %ParcelDefaults{}
  catch
    :exit, reason ->
      Logger.warning("[Shop] shipping parcel defaults unavailable: #{inspect(reason)}")
      %ParcelDefaults{}
  end

  defp parcel_defaults_from(%{} = stored) do
    [length, width, height, weight] =
      Enum.map(@parcel_default_fields, &stored_positive(stored, &1))

    box = [length, width, height]

    %ParcelDefaults{
      weight_g: weight,
      box_mm: if(Enum.all?(box, & &1), do: box)
    }
  end

  defp parcel_defaults_from(_other), do: %ParcelDefaults{}

  defp stored_positive(stored, key) do
    case ShippingCodec.integer(ShippingCodec.get(stored, key)) do
      value when is_integer(value) and value > 0 -> value
      _ -> nil
    end
  end

  @doc """
  Saves the shop-wide packing defaults. `attrs` has `length_mm`, `width_mm`,
  `height_mm` and `weight_g` (string or atom keys; numbers or numeric strings;
  blank, whitespace or 0 means "not set"; at most #{@max_parcel_value}). The
  three sides are all set or all blank.

  Returns `{:ok, defaults}` (see `shipping_parcel_defaults/0`), `{:error,
  [{field, message}]}` for invalid input, or the settings layer's error.
  Audit logging is the caller's job (the settings LiveView).
  """
  @spec update_shipping_parcel_defaults(map()) ::
          {:ok, ParcelDefaults.t()} | {:error, [{atom(), String.t()}] | term()}
  def update_shipping_parcel_defaults(attrs) when is_map(attrs) do
    with {:ok, values} <- parse_parcel_defaults(attrs),
         {:ok, _setting} <-
           Settings.update_json_setting_with_module(@parcel_defaults_key, values, "shop") do
      {:ok, parcel_defaults_from(values)}
    end
  end

  defp parse_parcel_defaults(attrs) do
    parsed =
      for field <- @parcel_default_fields do
        {field, parse_parcel_value(ShippingCodec.get(attrs, field))}
      end

    case parcel_default_errors(parsed) do
      [] ->
        {:ok, for({field, value} <- parsed, value, into: %{}, do: {Atom.to_string(field), value})}

      errors ->
        {:error, errors}
    end
  end

  defp parcel_default_errors(parsed) do
    invalid =
      for {field, :error} <- parsed,
          do: {field, gettext("must be a whole number from 0 to %{max}", max: @max_parcel_value)}

    sides = for {field, value} <- Keyword.delete(parsed, :weight_g), do: {field, value}

    if invalid == [] and Enum.any?(sides, &elem(&1, 1)) do
      for {field, nil} <- sides, do: {field, gettext("is required when the other sides are set")}
    else
      invalid
    end
  end

  # nil = not set (blank, nil or 0); :error = not a non-negative whole number.
  defp parse_parcel_value(nil), do: nil

  defp parse_parcel_value(value) when is_binary(value) do
    if String.trim(value) == "", do: nil, else: parse_parcel_number(value)
  end

  defp parse_parcel_value(value), do: parse_parcel_number(value)

  defp parse_parcel_number(value) do
    case ShippingCodec.decimal(value) do
      %Decimal{} = decimal ->
        if Decimal.compare(decimal, 0) != :lt and Decimal.integer?(decimal) and
             Decimal.compare(decimal, @max_parcel_value) != :gt,
           do: decimal |> Decimal.to_integer() |> zero_to_nil(),
           else: :error

      nil ->
        :error
    end
  end

  defp zero_to_nil(0), do: nil
  defp zero_to_nil(value), do: value

  @doc """
  The parcels the cart ships in: its shipping lines (see
  `PhoenixKitEcommerce.Shipping.CartPacking.pack_items/1`) packed by the
  configured `PhoenixKitEcommerce.Shipping.Packer` with
  `shipping_parcel_defaults/0`. A cart with nothing to ship has no parcels.
  """
  @spec cart_parcels(Cart.t()) :: [Parcel.t()]
  def cart_parcels(%Cart{} = cart) do
    cart |> cart_items_loaded() |> pack_parcels()
  end

  @doc """
  The value a carrier insures and collects for the cart, in the BASE currency:
  the exact base amounts of its lines. It is the `declared_value` of
  `build_cart_rate_request/1`, which needs a complete destination to answer.
  """
  @spec cart_declared_value(Cart.t()) :: Decimal.t()
  def cart_declared_value(%Cart{} = cart) do
    items_base_subtotal(cart, cart_items_loaded(cart))
  end

  defp pack_parcels(items) do
    items |> CartPacking.pack_items() |> Packer.pack(shipping_parcel_defaults())
  end

  @doc """
  Where the buyer picks a shipping method: on the cart page (legacy) or as
  a checkout step after billing, when the destination country is known.
  """
  def shipping_selection_position do
    case Settings.get_setting_cached("shop_shipping_selection_position", "cart") do
      "checkout" -> :checkout
      _ -> :cart
    end
  end

  @fallback_checkout_country "EE"

  @doc """
  The country a checkout starts with while the cart has none of its own.

  Taken from the shop's own settings, never guessed: the company country
  (Settings → Organization), then `shop_default_tax_country`, then the one
  country the active shipping methods serve (`checkout_countries/0` comes
  down to a single country: a method's own list, narrowed by the countries
  of its shipping provider, less the excluded ones; with only that country
  served, any other default would leave the buyer with no method to pick),
  then the first of `country_select_priority`. When none of them says
  anything, `"EE"` — the default checkout has always started on.

  The company country and the tax country come first, so a shop whose
  methods serve a single country but whose company or tax country is another
  one still starts there.
  """
  @spec default_checkout_country() :: String.t()
  def default_checkout_country do
    Enum.find_value(
      [
        &company_country/0,
        &tax_country/0,
        &shipping_methods_country/0,
        &priority_country/0
      ],
      @fallback_checkout_country,
      fn source -> source.() |> country_code() end
    )
  end

  defp company_country do
    case CountryData.get_company_info() do
      %{"country" => country} -> country
      _ -> nil
    end
  rescue
    error -> checkout_country_source_failed(:company_country, error)
  end

  defp tax_country do
    Policy.default_tax_country()
  rescue
    error -> checkout_country_source_failed(:default_tax_country, error)
  end

  defp shipping_methods_country do
    case checkout_countries() do
      [country] -> country
      _ -> nil
    end
  rescue
    error -> checkout_country_source_failed(:shipping_methods, error)
  end

  @doc """
  The countries the shop delivers to: `:all` while any active shipping method
  is not limited to certain countries, else the countries of the active
  methods put together.

  A method serves the countries it lists (`countries`, empty = every one)
  that its shipping provider also serves (`Shipping.provider_countries/1`,
  empty = every one), less `excluded_countries`. When it comes down to a
  single country, that is the one a checkout starts with
  (`default_checkout_country/0`).
  """
  @spec checkout_countries() :: :all | [String.t()]
  def checkout_countries do
    [active: true]
    |> list_shipping_methods()
    |> Enum.map(&method_served_countries/1)
    |> union_served_countries()
  end

  defp union_served_countries([]), do: :all

  defp union_served_countries(served) do
    if :all in served, do: :all, else: served |> List.flatten() |> Enum.uniq() |> Enum.sort()
  end

  defp method_served_countries(method) do
    allowed = if List.wrap(method.countries) == [], do: :all, else: method_country_codes(method)

    served =
      case {allowed, method_provider_countries(method)} do
        {:all, []} -> :all
        {:all, provider} -> provider
        {allowed, []} -> allowed
        {allowed, provider} -> Enum.filter(allowed, &(&1 in provider))
      end

    case served do
      :all -> :all
      codes -> codes -- ShippingCodec.countries(method.excluded_countries)
    end
  end

  # What the method's shipping provider delivers to; [] says "no limit" (a
  # method with a fixed price, a provider that does not say, one not installed).
  defp method_provider_countries(method) do
    with %{provider: key} when is_binary(key) <- ShippingMethod.shipping_config(method),
         {:ok, module} <- Shipping.provider(key) do
      Shipping.provider_countries(module)
    else
      _ -> []
    end
  end

  defp priority_country do
    "country_select_priority"
    |> Settings.get_setting_cached("")
    |> CountryData.parse_priority()
    |> List.first()
  rescue
    error -> checkout_country_source_failed(:country_select_priority, error)
  end

  defp method_country_codes(method) do
    method.countries
    |> List.wrap()
    |> Enum.map(&country_code/1)
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
    |> Enum.sort()
  end

  # A failing source must not break checkout, but it must not pass silently
  # either: the fallback it leads to is the bug the sources exist to avoid.
  defp checkout_country_source_failed(source, error) do
    Logger.warning(
      "[PhoenixKitEcommerce] default checkout country: #{source} failed: " <>
        Exception.message(error)
    )

    nil
  end

  # A known ISO 3166-1 alpha-2 code, upcased; anything else says nothing.
  defp country_code(value) when is_binary(value) do
    code = value |> String.trim() |> String.upcase()
    if String.match?(code, ~r/\A[A-Z]{2}\z/) and CountryData.get_country(code), do: code
  end

  defp country_code(_), do: nil

  @notify_setting_keys %{
    cart_first_item: "shop_notify_cart_first_item",
    cart_item: "shop_notify_cart_item",
    checkout_started: "shop_notify_checkout_started"
  }

  @doc """
  Whether operators asked to be notified about the given storefront event.
  """
  def notify_event?(event) when is_map_key(@notify_setting_keys, event) do
    Settings.get_setting_cached(@notify_setting_keys[event], "false") == "true"
  end

  @doc """
  Whether adding a product whose currency is a known, foreign code (not
  the shop's base) is refused rather than logged-and-continued.

  Defaults to `false` — refusing by default would brick every catalog
  that still carries a stale default from before currency hygiene. A
  settings-layer error degrades to `false` so a cache miss cannot abort
  the add-to-cart transaction.
  """
  @spec enforce_product_currency?() :: boolean()
  def enforce_product_currency? do
    Settings.get_boolean_setting("shop_enforce_product_currency", false)
  rescue
    _ -> false
  catch
    :exit, _ -> false
  end

  @doc """
  Whether the checkout requires a phone number (`shop_require_phone_at_checkout`).

  Defaults to `false`, so a shop that never touches the setting is unchanged.
  A settings-layer error degrades to `false` so a cache miss cannot block
  checkout.
  """
  @spec require_phone_at_checkout?() :: boolean()
  def require_phone_at_checkout? do
    Settings.get_boolean_setting("shop_require_phone_at_checkout", false)
  rescue
    _ -> false
  catch
    :exit, _ -> false
  end

  @doc """
  Whether a guest checkout gives the buyer an account (`shop_guest_account_mode`).

  `:always` (the default, and what an unknown value or a settings-layer error
  reads as) creates an unconfirmed account for every guest order and sends the
  account confirmation email. `:opt_in` creates one only when the buyer asks
  (`convert_cart_to_order/2`'s `create_account: true`), and sends one sign-in
  link instead (`guest_account_choice?/0`); otherwise the order is placed with
  no account.
  """
  @spec guest_account_mode() :: :always | :opt_in
  def guest_account_mode do
    case Settings.get_setting_cached("shop_guest_account_mode", "always") do
      "opt_in" -> :opt_in
      _ -> :always
    end
  rescue
    _ -> :always
  catch
    :exit, _ -> :always
  end

  @doc """
  Whether a guest is offered an account at checkout: `guest_account_mode/0` is
  `:opt_in` and core's sign-in links (`magic_link_login_enabled`) are on. The
  account is reached through that link, so without it the offer is not made
  and every guest order is placed without an account.
  """
  @spec guest_account_choice?() :: boolean()
  def guest_account_choice? do
    guest_account_mode() == :opt_in and PhoenixKitWeb.Users.Auth.magic_link_login_enabled?()
  rescue
    _ -> false
  catch
    :exit, _ -> false
  end

  @doc """
  Whether stock tracking is effectively on: the `shop_stock_tracking_enabled`
  setting AND the Warehouse module installed AND enabled. See
  `PhoenixKitEcommerce.StockTracking`.
  """
  @spec stock_tracking_enabled?() :: boolean()
  defdelegate stock_tracking_enabled?, to: PhoenixKitEcommerce.StockTracking, as: :enabled?

  @doc """
  The Warehouse module's state as the shop sees it (`:not_installed`,
  `:disabled`, `:no_default_location` or `:ready`).
  """
  @spec warehouse_status() :: PhoenixKitEcommerce.StockTracking.warehouse_status()
  defdelegate warehouse_status, to: PhoenixKitEcommerce.StockTracking

  @doc """
  Returns dashboard statistics for the shop.
  """
  def get_dashboard_stats do
    %{
      total_products: count_products(),
      active_products: count_products_by_status("active"),
      draft_products: count_products_by_status("draft"),
      archived_products: count_products_by_status("archived"),
      total_categories: count_categories(),
      physical_products: count_products_by_type("physical"),
      digital_products: count_products_by_type("digital"),
      default_currency: get_default_currency_code()
    }
  end

  @doc """
  The base currency code from Billing, or `nil` when no default currency
  is configured. `create_cart/1` then fails loudly on its own changeset
  (`Cart.changeset/2` requires `:currency`) instead of a silent literal
  masking an empty currency table (§4.2, §7.3).
  """
  def get_default_currency_code do
    case Billing.get_default_currency() do
      %{code: code} -> code
      nil -> nil
    end
  end

  @doc """
  The CODE of the currency to show and charge the current shopper (§4.2,
  §12.4) — the request-scoped display currency resolved through Billing's
  own fail-safe (§6.3: disabled/unknown/non-positive-rate falls back to
  base), or `nil` when no currency is configured at all.

  Storefront LiveViews assign this (not `get_default_currency/0`, which is
  always the BASE currency) so `PriceDisplay`/`format_price` convert live
  base amounts to what the visitor's domain is mapped to.
  """
  def get_display_currency_code do
    case Billing.get_display_currency() do
      %{code: code} -> code
      nil -> nil
    end
  end

  @doc """
  Gets the default currency struct from Billing module.
  """
  def get_default_currency do
    Billing.get_default_currency()
  end

  @doc """
  The BASE currency struct (Э1-E6, §4.5) - the same value
  `get_default_currency/0` returns, through Billing's CACHED
  `get_base_currency/0` (§13) rather than a fresh query every call.

  Admin authoring screens (a product's own price, a shipping method's
  price/thresholds) are always denominated in base, never the visitor's
  display currency - this is the name to reach for there, so the call
  site says what it means instead of relying on `get_default_currency/0`
  happening to be the same value today.
  """
  def get_base_currency do
    Billing.get_base_currency()
  end

  @doc """
  Resolves the currency a PERSISTED record was denominated in.

  Order and cart pages used to load today's default currency, so changing
  the shop currency silently relabeled every historical order's amounts.
  Given the code stored on the record, this returns its `Currency` struct;
  an unresolvable code returns nil — callers then show the bare code rather
  than borrowing today's default symbol for an amount it does not describe.
  """
  def currency_for_code(nil), do: get_default_currency()

  def currency_for_code(code) when is_binary(code) do
    Billing.get_currency_by_code(code) || code
  rescue
    _ -> code
  end

  @fx_drift_setting "shop_fx_rate_drift_alert_pct"
  @legacy_fx_drift_setting "fx_rate_drift_alert_pct"

  @doc """
  The percentage drift above which checkout flags a cart's frozen
  exchange rate as stale (§4.4) — the shop-configurable threshold behind
  `cart_rate_drift/1`. Read from `shop_fx_rate_drift_alert_pct`, falling
  back to the pre-prefix `fx_rate_drift_alert_pct` key only while the
  prefixed one is unset. Defaults to 5 (five percent) when neither is set
  or the value fails to parse as a number.
  """
  @spec fx_rate_drift_alert_pct() :: Decimal.t()
  def fx_rate_drift_alert_pct do
    # Every other shop setting is `shop_`-prefixed; this one shipped bare.
    # The prefixed key is canonical. The legacy bare key is consulted ONLY
    # while the prefixed one is unset, so an install that configured the
    # old key keeps its threshold until an operator saves the new one —
    # after which the new key wins and the old one is ignored.
    raw =
      case Settings.get_setting_cached(@fx_drift_setting) do
        value when is_binary(value) and value != "" -> value
        _ -> Settings.get_setting_cached(@legacy_fx_drift_setting, "5")
      end

    case is_binary(raw) && Decimal.parse(raw) do
      {pct, ""} -> pct
      _ -> Decimal.new("5")
    end
  end

  @doc """
  Whether a cart's frozen exchange rate (§4.4, §12.2) has drifted past
  `fx_rate_drift_alert_pct/0` away from the currency table's CURRENT
  rate — and by how much, for the checkout notice. A cart's own prices
  are NEVER silently recalculated within its currency (§4.4); this only
  reports the drift so checkout can offer `refresh_cart_rate/1` as an
  explicit choice. (A cart opened on a domain with another display
  currency is moved into that currency first: `redenominate_cart/2`.)

  Returns `nil` — nothing to report — for:
  - a cart already in its base currency (nothing was ever converted);
  - a cart with no frozen rate at all (`exchange_rate: nil` — nothing
    to compare against);
  - a cart currency the table no longer knows, that has since been
    disabled, or whose current rate is not positive. Read DIRECTLY via
    `Billing.get_currency_by_code/1` — never through
    `resolve_display_currency/1` — because that function's §6.3
    fail-safe silently substitutes the BASE currency for exactly these
    cases, which would make an unrelated currency's outage look like a
    rate drift on every open cart in it;
  - a missing base currency (nothing configured to compare against);
  - a cart still frozen against a PREVIOUS base currency: its rate is
    "target per OLD base", so a drift figure against the new base is
    meaningless. `rebase_cart/1` — run by add-to-cart, refresh and
    conversion — brings the cart onto the current base first;
  - drift at or under the threshold.

  Otherwise returns `%{frozen:, current:, pct:}`: the cart's frozen
  rate, the currency table's live effective rate, and the absolute
  percentage drift between them (rounded to 2 decimal places).
  """
  @spec cart_rate_drift(Cart.t()) ::
          %{frozen: Decimal.t(), current: Decimal.t(), pct: Decimal.t()} | nil
  def cart_rate_drift(%Cart{currency: same, base_currency: same}), do: nil
  def cart_rate_drift(%Cart{exchange_rate: nil}), do: nil

  def cart_rate_drift(%Cart{} = cart) do
    with %Currency{enabled: true, exchange_rate: rate} = target <-
           Billing.get_currency_by_code(cart.currency),
         true <- Decimal.compare(rate, 0) == :gt,
         %Currency{} = base <- Billing.get_base_currency(),
         false <- cart_base_stale?(cart, base),
         # The frozen rate is the divisor below and the column carries no
         # positivity check: a hand-migrated zero means "no drift known".
         true <- Decimal.compare(cart.exchange_rate, 0) == :gt do
      frozen = cart.exchange_rate
      current = Currency.effective_rate(target, base)

      pct =
        current
        |> Decimal.sub(frozen)
        |> Decimal.abs()
        |> Decimal.div(frozen)
        |> Decimal.mult(100)
        |> Decimal.round(2)

      if Decimal.compare(pct, fx_rate_drift_alert_pct()) == :gt do
        %{frozen: frozen, current: current, pct: pct}
      end
    else
      _ -> nil
    end
  end

  # ============================================
  # MODULE BEHAVIOUR CALLBACKS
  # ============================================

  @impl PhoenixKit.Module
  def module_key, do: "shop"

  @impl PhoenixKit.Module
  def module_name, do: "E-Commerce"

  @doc """
  Tailwind source roots contributed to the host's CSS build.

  Both `README.md` and `AGENTS.md` claimed this was implemented; it was
  not, and the `use PhoenixKit.Module` default returns `[]`. The
  consequence was invisible rather than loud: core's
  `:phoenix_kit_css_sources` compiler collects this from every discovered
  module and writes `assets/css/_phoenix_kit_sources.css`, so with shop
  contributing nothing, Tailwind purged every class used only by this
  module's storefront and admin templates from the host build.

  It stayed hidden because the compiler only warns when the TOTAL source
  list is empty — any other installed module masked the absence.
  """
  @impl PhoenixKit.Module
  def css_sources, do: [:phoenix_kit_ecommerce]

  @doc """
  The storefront's JavaScript, folded into the host's `phoenix_kit_modules.js`
  by core's `:phoenix_kit_js_sources` compiler.

  It holds no LiveView hook, only two delegated listeners that do what inline
  event handlers used to (`data-pkec-img-fallback`, `data-pkec-no-toggle`): a
  Content-Security-Policy with a nonce blocks every inline handler. The
  global is an empty hook map, there because an entry has to name one.
  """
  @impl PhoenixKit.Module
  def js_sources do
    [
      %{
        app: :phoenix_kit_ecommerce,
        file: "static/assets/phoenix_kit_ecommerce.js",
        global: "PhoenixKitEcommerceHooks"
      }
    ]
  end

  @impl PhoenixKit.Module
  def version, do: @version

  # The storefront cache (`PhoenixKitEcommerce.StorefrontCache`). Picked up
  # by core's `PhoenixKit.Supervisor` through
  # `PhoenixKit.ModuleRegistry.static_children/0` - no host wiring - and
  # started after `PhoenixKit.Cache.Registry`, a fixed earlier child of the
  # same supervisor.
  # The shipping lookup cache (`Shipping.Cache`), the search-index subscriber
  # (`Search.Subscriber`) and the supervisor of the shipment attempts
  # (`Shipments.TaskSupervisor`) go in the same list.
  @impl PhoenixKit.Module
  def children,
    do:
      StorefrontCache.children() ++
        [
          Shipping.Cache,
          PhoenixKitEcommerce.Search.Subscriber,
          {Task.Supervisor, name: PhoenixKitEcommerce.Shipments.TaskSupervisor}
        ]

  @impl PhoenixKit.Module
  def permission_metadata do
    %{
      key: "shop",
      label: "E-Commerce",
      icon: "hero-shopping-cart",
      description: "Product catalog, orders, and e-commerce management",
      # Base "shop" is admin-area READ access. Each sub-permission is a
      # capability (core enforces sub-implies-base): this module checks most
      # of them itself, while "manage_orders" is checked by core through the
      # `permission` of each order tool of the API.
      #
      # ⚠️ Upgrade note: core auto-grants newly discovered sub-permissions to
      # the Admin system role only, so a CUSTOM role that holds base "shop"
      # keeps its admin-area read access but loses every mutation until an
      # operator re-grants the subs (reading orders through the API is not
      # a kept read: it needs "manage_orders"). That is deliberate - secure
      # by default, and the operator decides who gets what rather than
      # inheriting a blanket grant - but it IS a breaking authorization
      # change on upgrade and is called out in the PR body and AGENTS.md.
      sub_permissions: [
        %{
          key: "manage_catalog",
          label: "Manage catalog",
          description: "Create, edit and delete products and categories"
        },
        %{
          key: "manage_orders",
          label: "Manage orders",
          description:
            "Read orders, mark them as taken by an external system and read their buyers' contact details through the API"
        },
        %{
          key: "manage_carts",
          label: "Manage carts",
          description: "View and act on customer carts (includes their contact details)"
        },
        %{
          key: "manage_settings",
          label: "Manage shop settings",
          description: "Shop settings, security policy, product options and shipping methods"
        },
        %{
          key: "run_imports",
          label: "Run imports",
          description: "Start CSV imports and manage import configurations"
        },
        %{
          key: "manage_shipments",
          label: "Manage shipments",
          description:
            "Register paid orders with the carrier, resolve and cancel shipments and print their labels (includes the recipients' contact details)"
        }
      ]
    }
  end

  @doc """
  Notification types this module contributes (discovered by core's
  `Notifications.Types`).

  Two audiences, deliberately separate sub-types so a shop operator can
  mute the order firehose without silencing their own receipts — and so a
  customer's confirmation is never governed by an admin-facing preference.

  ⚠️ The actions registered here are the NOTIFY actions. The audit trail
  uses different action strings on purpose: core's `Activity.log` auto-derives
  notifications from registered actions, so an audit row written with a
  notify action would deliver a second, duplicate notification.
  """
  @impl PhoenixKit.Module
  def notification_types do
    [
      %{
        key: "shop",
        label: "Shop",
        description: "Orders and catalog imports",
        actions: [],
        default: true,
        sub_types: [
          %{
            key: "orders",
            label: "New orders",
            description: "An order was placed in the shop",
            actions: ["shop.order_placed"],
            default: true
          },
          %{
            key: "order_confirmations",
            label: "Your order confirmations",
            description: "Confirmation that an order you placed went through",
            actions: ["shop.order_confirmed"],
            default: true
          },
          %{
            key: "stock",
            label: "Stock problems",
            description:
              "A paid order could not be written off the warehouse stock, a refunded order's goods were not put back, or a sale took an item to its minimum",
            actions: ["shop.order_stock_short", "shop.order_refunded_stock", "shop.stock_low"],
            default: true
          },
          %{
            key: "imports",
            label: "Catalog imports",
            description: "A CSV import finished or failed",
            actions: ["shop.import_completed", "shop.import_failed"],
            default: true
          },
          %{
            key: "cart_activity",
            label: "Cart activity",
            description: "A visitor added to a cart or started checkout",
            actions: [
              "shop.cart_first_item_added",
              "shop.cart_item_added",
              "shop.checkout_started"
            ],
            default: true
          }
        ]
      }
    ]
  end

  # Every tab gated on a sub-permission names its `live_view:`, so core maps
  # the page to that key and refuses a base-only scope at mount (without it
  # core resolves the view through the namespace, to the base `"shop"` key).
  # Core also generates these pages' routes from the tabs, which is why
  # `Web.Routes.admin_routes/0` no longer declares them. Each page checks its
  # key again itself (`Web.Authz.authorize_mount/3`), as do the pages with no
  # tab.
  @impl PhoenixKit.Module
  def admin_tabs do
    [
      Tab.new!(
        id: :admin_shop,
        label: "E-Commerce",
        icon: "hero-shopping-bag",
        path: "shop",
        priority: 530,
        level: :admin,
        permission: "shop",
        match: :exact,
        group: :admin_modules,
        subtab_display: :when_active,
        highlight_with_subtabs: false,
        gettext_backend: PhoenixKitEcommerce.Gettext
      ),
      Tab.new!(
        id: :admin_shop_dashboard,
        label: "Dashboard",
        icon: "hero-home",
        path: "shop",
        priority: 531,
        level: :admin,
        permission: "shop",
        parent: :admin_shop,
        match: :exact,
        gettext_backend: PhoenixKitEcommerce.Gettext
      ),
      Tab.new!(
        id: :admin_shop_products,
        label: "Products",
        icon: "hero-cube",
        path: "shop/products",
        priority: 532,
        level: :admin,
        permission: "shop.manage_catalog",
        live_view: {PhoenixKitEcommerce.Web.Products, :index},
        parent: :admin_shop,
        gettext_backend: PhoenixKitEcommerce.Gettext
      ),
      Tab.new!(
        id: :admin_shop_categories,
        label: "Categories",
        icon: "hero-folder",
        path: "shop/categories",
        priority: 533,
        level: :admin,
        permission: "shop.manage_catalog",
        live_view: {PhoenixKitEcommerce.Web.Categories, :index},
        parent: :admin_shop,
        gettext_backend: PhoenixKitEcommerce.Gettext
      ),
      Tab.new!(
        id: :admin_shop_shipping,
        label: "Shipping",
        icon: "hero-truck",
        path: "shop/shipping",
        priority: 534,
        level: :admin,
        permission: "shop.manage_settings",
        live_view: {PhoenixKitEcommerce.Web.ShippingMethods, :index},
        parent: :admin_shop,
        gettext_backend: PhoenixKitEcommerce.Gettext
      ),
      Tab.new!(
        id: :admin_shop_carts,
        label: "Carts",
        icon: "hero-shopping-cart",
        path: "shop/carts",
        priority: 535,
        level: :admin,
        permission: "shop.manage_carts",
        live_view: {PhoenixKitEcommerce.Web.Carts, :index},
        parent: :admin_shop,
        gettext_backend: PhoenixKitEcommerce.Gettext
      ),
      Tab.new!(
        id: :admin_shop_imports,
        label: "CSV Import",
        icon: "hero-cloud-arrow-up",
        path: "shop/imports",
        priority: 536,
        level: :admin,
        permission: "shop.run_imports",
        live_view: {PhoenixKitEcommerce.Web.Imports, :index},
        parent: :admin_shop,
        gettext_backend: PhoenixKitEcommerce.Gettext
      ),
      Tab.new!(
        id: :admin_shop_shopify_sync,
        label: "Shopify Sync",
        icon: "hero-arrow-path",
        path: "shop/shopify-sync",
        priority: 537,
        level: :admin,
        permission: "shop.run_imports",
        live_view: {PhoenixKitEcommerce.Web.ShopifySync, :index},
        parent: :admin_shop,
        # Design §4.7: `shop_shopify_enabled` gates the entry's mere
        # existence, the same shape as `admin_shop_translations` below —
        # `visible:` is evaluated live on every sidebar render (per
        # `Tab.visible?/2`'s own doc), so `shopify_enabled?/0`'s
        # `get_setting_cached/2` read matters here — this is a hot path.
        visible: fn _scope -> shopify_enabled?() end,
        gettext_backend: PhoenixKitEcommerce.Gettext
      ),
      Tab.new!(
        id: :admin_shop_translations,
        label: "Translations",
        icon: "hero-language",
        path: "shop/translations",
        priority: 538,
        level: :admin,
        permission: "shop.manage_catalog",
        live_view: {PhoenixKitEcommerce.Web.Translations, :index},
        parent: :admin_shop,
        # Design §4.6: `shop_translations_enabled` gates the page's mere
        # existence, not just its content — a hidden menu entry rather
        # than a reachable-but-immediately-redirecting one. Evaluated
        # live on every sidebar render (per `Tab.visible?/2`'s own doc),
        # so `get_setting_cached/2` is required here — this is a hot path.
        visible: fn _scope -> TranslationSweepSettings.translations_enabled?() end,
        gettext_backend: PhoenixKitEcommerce.Gettext
      ),
      Tab.new!(
        id: :admin_shop_shipments,
        label: "Shipments",
        icon: "hero-archive-box",
        path: "shop/shipments",
        priority: 539,
        level: :admin,
        permission: "shop.manage_shipments",
        live_view: {PhoenixKitEcommerce.Web.Shipments, :index},
        parent: :admin_shop,
        gettext_backend: PhoenixKitEcommerce.Gettext
      )
    ]
  end

  @impl PhoenixKit.Module
  def settings_tabs do
    [
      Tab.new!(
        id: :admin_settings_shop,
        label: "E-Commerce",
        icon: "hero-shopping-bag",
        path: "/admin/shop/settings",
        priority: 927,
        level: :admin,
        parent: :admin_settings,
        permission: "shop.manage_settings",
        live_view: {PhoenixKitEcommerce.Web.Settings, :index},
        gettext_backend: PhoenixKitEcommerce.Gettext
      )
    ]
  end

  @impl PhoenixKit.Module
  def user_dashboard_tabs do
    [
      Tab.new!(
        id: :dashboard_shop,
        label: "Shop",
        icon: "hero-building-storefront",
        path: "/shop",
        priority: 300,
        match: :prefix,
        group: :shop,
        gettext_backend: PhoenixKitEcommerce.Gettext
      ),
      Tab.new!(
        id: :dashboard_cart,
        label: "My Cart",
        icon: "hero-shopping-cart",
        path: "/cart",
        priority: 310,
        match: :prefix,
        group: :shop,
        # Also in the avatar dropdown, beside billing's "My Orders": with the
        # user dashboard deprecated that menu is how a shopper gets back to
        # the cart from any page.
        user_menu: true,
        gettext_backend: PhoenixKitEcommerce.Gettext
      )
    ]
  end

  @impl PhoenixKit.Module
  def route_module, do: PhoenixKitEcommerce.Web.Routes

  # All ten shop tables are core-created (V135+); this chain's V1 only
  # ADOPTS them (stamps the `pke_schema:` marker, changes no shape) and
  # owns their future evolution — see the moduledoc in
  # PhoenixKitEcommerce.Migrations.
  @impl PhoenixKit.Module
  def migration_module, do: PhoenixKitEcommerce.Migrations

  @doc """
  The manifest of this module's tables, for `mix phoenix_kit.repair` and
  `mix phoenix_kit.doctor`; see `PhoenixKitEcommerce.ExpectedSchema`.
  """
  @impl PhoenixKit.Module
  def expected_schema, do: PhoenixKitEcommerce.ExpectedSchema

  @doc """
  The places in this module's tables that point at a stored file; see
  `PhoenixKitEcommerce.FileReferences`.
  """
  @impl PhoenixKit.Module
  def file_references, do: PhoenixKitEcommerce.FileReferences.pairs()

  # The public search index: reindex and rebuild jobs run on their own small
  # queue, so a nightly rebuild cannot hold up imports or images.
  # `mix phoenix_kit.update` adds the queue to a host's Oban config; it never
  # changes a limit the host already has.
  @impl PhoenixKit.Module
  def oban_queues, do: [shop_search: [limit: 2, kind: :batch]]

  # One entry per worker module, no args (core's contract for module crons).
  # `mix phoenix_kit.update` writes it into the host's Oban crontab.
  @impl PhoenixKit.Module
  def oban_crons do
    [
      {"40 3 * * *", PhoenixKitEcommerce.Workers.SearchRebuildWorker},
      # The hourly sweep of idle `api:` carts, the daily deletion of
      # abandoned `api:` carts and the daily claim prune. The workers run on the
      # `default` queue and do nothing while the shop is off.
      {"17 * * * *", PhoenixKitEcommerce.Workers.ApiCartSweepWorker},
      {"40 4 * * *", PhoenixKitEcommerce.Workers.ApiCartPruneWorker},
      {"50 4 * * *", PhoenixKitEcommerce.Workers.ApiClaimPruneWorker},
      # The shipments' run every 30 minutes, off the hour: the stuck sweep and
      # the carriers' tracking. On `default`, a no-op while the shop is off.
      {"7,37 * * * *", PhoenixKitEcommerce.Workers.ShipmentTrackingWorker}
    ]
  end

  @doc """
  The tools of the shop API this module offers, for core's tool registry: the
  e-commerce tools of the admin API (`PhoenixKitEcommerce.API`), the public read
  tools and the cart tools. Core collects them while the module is enabled.
  """
  @impl PhoenixKit.Module
  def api_tools do
    PhoenixKitEcommerce.API.tools() ++
      OrderTools.tools() ++ PublicTools.tools() ++ CartTools.tools()
  end

  @doc """
  The error codes the cart tools answer with, for core's `Problem` and the MCP
  advice an agent reads after an error. The wire values (`code`, `status`,
  `title`) are a contract with clients. Core answered with these four before a
  module could declare codes (`PhoenixKit.API.Legacy`); from the neutral API on,
  they are this module's.
  """
  @impl PhoenixKit.Module
  def api_problems do
    %{
      cart_not_found: %{
        status: 404,
        title: "Cart not found",
        advice: "Create a new cart and try again."
      },
      cart_locked: %{
        status: 409,
        title: "Cart locked",
        advice: "The cart is already in checkout; start a new cart."
      },
      unsupported_source: %{
        status: 422,
        title: "Unsupported source",
        advice: "This product source cannot be changed through the API."
      },
      insufficient_stock: %{
        status: 422,
        title: "Insufficient stock",
        advice: "Reduce the quantities listed in context.lines; nothing was posted."
      }
    }
  end

  @doc """
  PhoenixKitAI translation adapters (duck-typed discovery — see
  `PhoenixKitAI.Translatables`).

  Empty under the catalogue product source: `PhoenixKitEcommerce.AITranslatable`
  translates `phoenix_kit_shop_products` rows, which the catalogue source
  never writes to — translation moves to catalogue's own item/category AI
  adapters there (design spec §5 Блок 3 / Блок 6), so this package must stop
  advertising a translatable resource nothing reads through it anymore.
  """
  def ai_translatables do
    if translations_supported?() do
      [
        {PhoenixKitEcommerce.AITranslatable.resource_type(), PhoenixKitEcommerce.AITranslatable},
        {PhoenixKitEcommerce.CategoryAITranslatable.resource_type(),
         PhoenixKitEcommerce.CategoryAITranslatable}
      ]
    else
      []
    end
  end

  @doc """
  Whether shop AI translation can operate against the current product
  source. Both adapters read and write the shop's own product/category
  tables, and `ai_translatables/0` stops registering them once
  `shop_product_source` is `"catalogue"` — so under that source every
  `TranslateWorker` job for a `shop_*` resource is discarded as an unknown
  resource type, and the translations page would act on catalogue items the
  adapters cannot find. The translations page, the sweep tick and the
  settings toggle all refuse on `false`.
  """
  @spec translations_supported?() :: boolean()
  def translations_supported?, do: ProductSource.current() != ProductSource.Catalogue

  @doc """
  Catalogue item/category form "extension slot" modules this package
  contributes (duck-typed discovery — see
  `PhoenixKitEcommerce.Catalogue.Extension` and its moduledoc). Unconditional,
  like `ai_translatables/0`: catalogue's own discovery is responsible for
  checking the module is actually usable (loaded, `enabled?/0`) before
  calling it — `phoenix_kit_catalogue` is an optional dependency and this
  function must not fail to compile without it.
  """
  def catalogue_extensions do
    [PhoenixKitEcommerce.Catalogue.Extension]
  end

  @doc """
  Invoice-event handlers this package contributes (duck-typed discovery by
  `PhoenixKitBilling.InvoiceEvents`). The one handler tells the buyer of an
  online order that it is confirmed once billing has recorded the payment.
  """
  def billing_invoice_event_handlers do
    [PhoenixKitEcommerce.InvoicePaymentHandler]
  end

  @doc """
  Order-event handlers this package contributes (duck-typed discovery by
  `PhoenixKitBilling.OrderEvents`): one writes a paid order's goods off the
  warehouse stock, one sends its emails, one registers its shipment when
  `shipping_auto_create?/0` is on. They are separate so that a failure of one
  retries alone.
  """
  def billing_order_event_handlers do
    [
      PhoenixKitEcommerce.OrderStockHandler,
      PhoenixKitEcommerce.OrderEmailHandler,
      PhoenixKitEcommerce.ShipmentAutoCreateHandler
    ]
  end

  @doc "The order emails, for core's email preview (`PhoenixKit.Email.Catalog`)."
  @impl PhoenixKit.Module
  def email_templates, do: PhoenixKitEcommerce.OrderEmailDefaults.catalog_entries()

  @doc """
  Warehouse source kinds this package contributes (duck-typed discovery by
  `PhoenixKitWarehouse.SourceKinds`, which merges them with the host's own
  list): the `shop_order` kind. A literal list, because Warehouse calls it for
  every reference it renders. See `PhoenixKitEcommerce.WarehouseSourceKind`.
  """
  def warehouse_source_kinds, do: PhoenixKitEcommerce.WarehouseSourceKind.kinds()

  # ============================================
  # PRODUCTS
  # ============================================

  @doc """
  Lists all products with optional filters.

  ## Options
  - `:status` - Filter by status (draft, active, archived)
  - `:product_type` - Filter by type (physical, digital)
  - `:category_uuid` - Filter by category
  - `:search` - Search in title and description
  - `:page` - Page number
  - `:per_page` - Items per page
  - `:preload` - Associations to preload

  The default order depends on the active product source: newest first
  (`inserted_at` descending) for the shop's own tables, `position` then
  `name` for catalogue items.
  """
  def list_products(opts \\ []) do
    ProductSource.current().list_products(opts)
  end

  @doc """
  Lists products with count for pagination.
  """
  def list_products_with_count(opts \\ []) do
    ProductSource.current().list_products_with_count(opts)
  end

  @doc """
  Lists products by their IDs.

  Returns products in the order of the provided IDs.
  """
  def list_products_by_ids(ids) do
    ProductSource.current().list_products_by_ids(ids)
  end

  # ============================================
  # STOREFRONT FILTERS
  # ============================================

  @storefront_filters_key "storefront_filters"

  @doc """
  Gets storefront filter configuration from shop_config.

  Returns a list of filter definition maps with keys:
  key, type, label, enabled, position.

  Default: price filter only.
  """
  def get_storefront_filters do
    case repo().get(ShopConfig, @storefront_filters_key) do
      %ShopConfig{value: %{"filters" => filters}} when is_list(filters) ->
        filters

      _ ->
        default_storefront_filters()
    end
  end

  @doc """
  Returns only enabled storefront filters, sorted by position.

  `category` (a `%Category{}`, or `nil` for the global list unmodified)
  applies its `storefront_filters` overrides on top of the global config
  first — see `merge_storefront_filters/2`. `language` (default `nil`)
  additionally translates each `attribute_set`/`metadata_option`
  filter's `"label"` to that language's attribute-set display name —
  see `maybe_translate_filter_labels/2`.
  """
  def get_enabled_storefront_filters(category \\ nil, language \\ nil) do
    get_storefront_filters()
    |> merge_storefront_filters(category_filter_overrides(category))
    |> Enum.filter(& &1["enabled"])
    |> Enum.sort_by(& &1["position"])
    |> maybe_translate_filter_labels(language)
  end

  # `attribute_set`/`metadata_option` filter labels are otherwise a
  # single flat string an admin typed once (`update_storefront_filters/1`)
  # — the underlying attribute set has its OWN per-language name, which
  # only `ProductSource.Catalogue` (via `phoenix_kit_catalogue`) can
  # resolve. `translate_filter_label/2` isn't a `ProductSource`
  # `@behaviour` callback (this facade must stay adapter-agnostic, and
  # `Legacy` has no attribute sets to translate) — duck-typed via
  # `function_exported?/3`, same pattern `View.base_currency_code/0`
  # uses for the reverse direction.
  defp maybe_translate_filter_labels(filters, nil), do: filters

  defp maybe_translate_filter_labels(filters, language) do
    current = ProductSource.current()

    if Code.ensure_loaded?(current) and function_exported?(current, :translate_filter_label, 2) do
      # `apply/3`, not a direct `current.translate_filter_label(...)` call:
      # the latter trips the compiler's cross-reference check the moment
      # `current` is provably `Legacy` in some branch, which has no
      # matching function by design (see the moduledoc above) — same
      # workaround `View.base_currency_code/0` uses for the reverse
      # direction.
      # credo:disable-for-next-line Credo.Check.Refactor.Apply
      Enum.map(filters, &apply(current, :translate_filter_label, [&1, language]))
    else
      filters
    end
  end

  defp category_filter_overrides(%Category{storefront_filters: overrides})
       when is_map(overrides),
       do: overrides

  defp category_filter_overrides(_category), do: %{}

  @doc """
  Merges a category's `storefront_filters` overrides onto the global
  filter list.

  `category_filters` is a map of `filter key => override attrs` — the
  shape stored at `Category.storefront_filters` (and, for the catalogue
  source, `data["ecommerce"]["storefront_filters"]`). For a key that
  matches a global filter, only `"enabled"`, `"position"`, `"label"` and
  `"set_slug"` are taken from the override; every other attribute
  (notably `"type"`) keeps the global filter's value. A key absent from
  the global list is appended as a brand-new filter, taken from the
  override attrs as they are (with `"key"` set to the map key, in case
  the override itself omits it). Such a category-only entry must carry
  `"enabled" => true` itself: nothing defaults a missing `"enabled"`, so
  `get_enabled_storefront_filters/2` ignores an entry that omits the key.
  """
  @spec merge_storefront_filters([map()], map()) :: [map()]
  def merge_storefront_filters(global_filters, category_filters)
      when is_list(global_filters) and is_map(category_filters) do
    existing_keys = MapSet.new(global_filters, & &1["key"])

    merged =
      Enum.map(global_filters, fn filter ->
        case Map.get(category_filters, filter["key"]) do
          nil -> filter
          override -> apply_category_filter_override(filter, override)
        end
      end)

    # Sorted explicitly by `{position, key}` rather than left in
    # `category_filters`' own (map, so unspecified) enumeration order —
    # two category-only filters sharing a position, or both omitting
    # it, must not have the sidebar's order depend on that. A missing
    # `"position"` defaults to `0` (this codebase's floor elsewhere,
    # `Settings.gated_event/3`'s `Enum.max(fn -> 0 end) + 1`), not
    # whatever `nil`'s accidental placement in term ordering gives it.
    category_only =
      category_filters
      |> Enum.reject(fn {key, _override} -> MapSet.member?(existing_keys, key) end)
      |> Enum.map(fn {key, override} -> Map.put(override, "key", key) end)
      |> Enum.sort_by(&{&1["position"] || 0, &1["key"]})

    merged ++ category_only
  end

  @category_override_attrs ~w(enabled position label set_slug)

  defp apply_category_filter_override(filter, override) do
    Enum.reduce(@category_override_attrs, filter, fn attr, acc ->
      case Map.fetch(override, attr) do
        {:ok, value} -> Map.put(acc, attr, value)
        :error -> acc
      end
    end)
  end

  @doc """
  Saves storefront filter configuration.
  """
  def update_storefront_filters(filters) when is_list(filters) do
    value = %{"filters" => filters}

    result =
      case repo().get(ShopConfig, @storefront_filters_key) do
        nil ->
          %ShopConfig{}
          |> ShopConfig.changeset(%{key: @storefront_filters_key, value: value})
          |> repo().insert()

        config ->
          config
          |> ShopConfig.changeset(%{value: value})
          |> repo().update()
      end

    # The enabled filters and their facets are cached on the storefront for
    # about a minute (`StorefrontCache`); a saved change must show on the next
    # page view, not after the TTL.
    if match?({:ok, _}, result), do: StorefrontCache.clear()

    result
  end

  @doc """
  Aggregates filter values for sidebar display.

  Returns a map of filter_key => aggregated data.
  For price_range: %{min: Decimal, max: Decimal}
  For vendor: [%{value: "Vendor", count: 5}, ...]
  For metadata_option: [%{value: "8 inches", count: 3}, ...]

  Options:
  - `:category_uuid` - Scope aggregation to a specific category by UUID
  """
  def aggregate_filter_values(opts \\ []) do
    ProductSource.current().aggregate_filter_values(opts)
  end

  @doc """
  Returns the `{min, max}` price across active products, optionally
  scoped to a category.

  ## Options

    - `:category_uuid` - Scope to a specific category by UUID
  """
  def get_price_range_for(opts \\ []) do
    ProductSource.current().get_price_range_for(opts)
  end

  @doc """
  Discovers filterable option keys from product metadata.

  Returns a list of {key, product_count} tuples sorted by count descending.
  Used by admin UI to auto-suggest available filters.
  """
  def discover_filterable_options do
    ProductSource.current().discover_filterable_options()
  rescue
    error ->
      Logger.error("[Shop] discovering filterable options failed: #{Exception.message(error)}")
      []
  end

  @doc """
  Returns the default storefront filter configuration.
  """
  def default_storefront_filters do
    [
      %{
        "key" => "search",
        "type" => "search",
        "label" => "Search",
        "enabled" => true,
        "position" => 0
      },
      %{
        "key" => "price",
        "type" => "price_range",
        "label" => "Price",
        "enabled" => true,
        "position" => 1
      },
      %{
        "key" => "vendor",
        "type" => "vendor",
        "label" => "Vendor",
        "enabled" => false,
        "position" => 2
      }
    ]
  end

  @doc """
  Merges built-in default filters missing from a saved filter config.

  Configs saved before a built-in filter existed (e.g. `search`) never
  gain it on their own; this merges the absent built-ins in as disabled
  so admins can discover and enable them from the settings page without
  changing storefront behavior until they do.

  Missing filters are positioned below every saved filter's `"position"`
  (preserving their relative order from `default_storefront_filters/0`)
  rather than reusing their default position outright — a saved config
  predating the new filter can already hold that same position number, and
  a tie would fall back to list order once enabled, silently overriding
  the intended placement (e.g. `search` no longer sorting first).
  """
  def merge_missing_builtin_filters(filters) do
    # NOTE: the below-minimum positioning preserves default relative order
    # only within a single merge pass. If a future release adds a built-in
    # defined AFTER an already-merged one in default_storefront_filters/0,
    # a later pass will stack it above the earlier merge (more-negative
    # position), inverting their intended order. If a second sidebar-leading
    # built-in is ever added, renormalize positions on save instead of
    # extending this scheme.
    existing_keys = MapSet.new(filters, & &1["key"])
    min_position = filters |> Enum.map(&(&1["position"] || 0)) |> Enum.min(fn -> 0 end)

    missing =
      default_storefront_filters()
      |> Enum.reject(&MapSet.member?(existing_keys, &1["key"]))
      |> Enum.map(&Map.put(&1, "enabled", false))

    missing_count = length(missing)

    missing =
      missing
      |> Enum.with_index()
      |> Enum.map(fn {filter, index} ->
        Map.put(filter, "position", min_position - missing_count + index)
      end)

    missing ++ filters
  end

  @doc """
  Gets a product by ID or UUID.
  """
  def get_product(id, opts \\ []) do
    ProductSource.current().get_product(id, opts)
  end

  @doc """
  Gets a product by ID or UUID, raises if not found.
  """
  def get_product!(id, opts \\ []) do
    case get_product(id, opts) do
      nil -> raise Ecto.NoResultsError, queryable: Product
      product -> product
    end
  end

  @doc """
  Gets a product by slug.

  Supports localized slugs stored as JSONB maps.

  ## Options

    - `:language` - Language code for slug lookup (default: system default)
    - `:preload` - Associations to preload

  ## Examples

      iex> get_product_by_slug("planter")
      %Product{}

      iex> get_product_by_slug("kashpo", language: "ru")
      %Product{}
  """
  def get_product_by_slug(slug, opts \\ []) do
    language = Keyword.get(opts, :language, Translations.default_language())
    preload = Keyword.get(opts, :preload, [])

    case SlugResolver.find_product_by_slug(slug, language, preload: preload) do
      {:ok, product} -> product
      {:error, :not_found} -> nil
    end
  end

  @doc """
  Creates a new product.

  Automatically normalizes metadata (price modifiers, option values)
  before saving to ensure consistent storage format.

  Refuses while the catalogue source is active — a legacy row created
  here would never be surfaced by a catalogue-backed storefront read.
  """
  def create_product(attrs) do
    if catalogue_source_active?() do
      {:error, :read_only_view}
    else
      do_create_product(attrs)
    end
  end

  defp do_create_product(attrs) do
    attrs =
      attrs
      |> MetadataValidator.normalize_product_attrs()
      |> maybe_set_default_currency()

    result =
      %Product{}
      |> Product.changeset(attrs)
      |> repo().insert()

    case result do
      {:ok, product} ->
        Events.broadcast_product_created(product)
        {:ok, product}

      error ->
        error
    end
  end

  # §7.3/N3: `product.ex`/`shipping_method.ex`'s `:currency` lost its
  # `default: "USD"` literal (both columns allow NULL, so nothing forced
  # a real value at the DB level either). Every creation path funnels
  # through here — the admin forms, the CSV/Shopify importer
  # (`import/shopify_csv.ex`, direct and via `upsert_product/1`) — so
  # this is the one place a caller that omits `:currency` gets the
  # shop's base currency instead of a silent `nil` reaching the insert.
  # A caller that DOES pass `:currency` is never overridden.
  #
  # Matches the incoming map's key style (atom vs string) before adding
  # the fallback: `Ecto.Changeset.cast/3` raises on a mixed-key map, and
  # callers disagree — LiveView form params are string-keyed, the CSV
  # importer's `ProductTransformer.transform/5` output is atom-keyed.
  defp maybe_set_default_currency(attrs) do
    if Map.has_key?(attrs, :currency) || Map.has_key?(attrs, "currency") do
      attrs
    else
      Map.put(attrs, currency_key(attrs), get_default_currency_code())
    end
  end

  defp currency_key(attrs) do
    if Enum.any?(attrs, fn {k, _} -> is_binary(k) end), do: "currency", else: :currency
  end

  @doc """
  Updates a product.

  Automatically normalizes metadata (price modifiers, option values)
  before saving to ensure consistent storage format.

  Refuses a view-struct (`__meta__.state == :built`, never `:loaded`) —
  the catalogue adapter hands those out for display only; nothing may
  write through them into `phoenix_kit_shop_products`.
  """
  def update_product(%Product{__meta__: %Ecto.Schema.Metadata{state: :built}}, _attrs) do
    {:error, :read_only_view}
  end

  def update_product(%Product{} = product, attrs) do
    attrs = MetadataValidator.normalize_product_attrs(attrs)

    result =
      product
      |> Product.changeset(attrs)
      |> repo().update()

    case result do
      {:ok, updated_product} ->
        Events.broadcast_product_updated(updated_product)
        {:ok, updated_product}

      error ->
        error
    end
  end

  @doc """
  Deletes a product.

  Refuses a view-struct (`__meta__.state == :built`) for the same
  reason `update_product/2` does.
  """
  def delete_product(%Product{__meta__: %Ecto.Schema.Metadata{state: :built}}) do
    {:error, :read_only_view}
  end

  def delete_product(%Product{} = product) do
    product_uuid = product.uuid

    case repo().delete(product) do
      {:ok, _} = result ->
        Events.broadcast_product_deleted(product_uuid)
        result

      error ->
        error
    end
  end

  @doc """
  Returns a changeset for product form.
  """
  def change_product(%Product{} = product, attrs \\ %{}) do
    Product.changeset(product, attrs)
  end

  @doc """
  Bulk update product status.
  Returns count of updated products. `0` while the catalogue source is
  active — these ids are catalogue item uuids, not
  `phoenix_kit_shop_products` rows, so this would silently update
  nothing anyway; returning `0` up front makes that explicit rather
  than reporting a phantom no-op success.
  """
  def bulk_update_product_status(ids, status) when is_list(ids) and is_binary(status) do
    if catalogue_source_active?() do
      0
    else
      query = Product |> where([p], p.uuid in ^ids)

      {count, _} =
        query
        |> repo().update_all(set: [status: status, updated_at: UtilsDate.utc_now()])

      if count > 0 do
        Events.broadcast_products_bulk_status_changed(ids, status)
      end

      count
    end
  end

  @doc """
  Bulk update product category.
  Returns count of updated products. `0` while the catalogue source is
  active — see `bulk_update_product_status/2`.
  """
  def bulk_update_product_category(uuids, category_uuid) when is_list(uuids) do
    if catalogue_source_active?() do
      0
    else
      do_bulk_update_product_category(uuids, category_uuid)
    end
  end

  defp do_bulk_update_product_category(uuids, category_uuid) do
    cat_uuid =
      if category_uuid do
        case repo().get_by(Category, uuid: category_uuid) do
          nil -> nil
          cat -> cat.uuid
        end
      else
        nil
      end

    # Don't unassign category if a specific category was requested but not found
    if category_uuid && is_nil(cat_uuid) do
      0
    else
      query = Product |> where([p], p.uuid in ^uuids)

      {count, _} =
        query
        |> repo().update_all(
          set: [
            category_uuid: cat_uuid,
            updated_at: UtilsDate.utc_now()
          ]
        )

      # Does not broadcast, so the storefront cache (`StorefrontCache`) is
      # cleared and the search index told here.
      if count > 0 do
        StorefrontCache.clear()
        SearchJobs.enqueue_items(uuids)
      end

      count
    end
  end

  @doc """
  Bulk delete products.
  Returns count of deleted products. `0` while the catalogue source is
  active — see `bulk_update_product_status/2`.
  """
  def bulk_delete_products(ids) when is_list(ids) do
    if catalogue_source_active?() do
      0
    else
      query = Product |> where([p], p.uuid in ^ids)
      {count, _} = repo().delete_all(query)

      # Does not broadcast, so the storefront cache (`StorefrontCache`) is
      # cleared and the search index told here.
      if count > 0 do
        StorefrontCache.clear()
        SearchJobs.enqueue_items(ids)
      end

      count
    end
  end

  @doc """
  Collects all storage file UUIDs associated with a single product.
  """
  def collect_product_file_uuids(%Product{} = product) do
    [product.featured_image_uuid, product.file_uuid | product.image_uuids || []]
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
  end

  @doc """
  Collects all storage file UUIDs for a list of product UUIDs.
  """
  def collect_products_file_uuids(product_uuids) when is_list(product_uuids) do
    from(p in Product,
      where: p.uuid in ^product_uuids,
      select: %{
        featured_image_uuid: p.featured_image_uuid,
        file_uuid: p.file_uuid,
        image_uuids: p.image_uuids
      }
    )
    |> repo().all()
    |> Enum.flat_map(fn p ->
      [p.featured_image_uuid, p.file_uuid | p.image_uuids || []]
    end)
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
  end

  # ============================================
  # OPTIONS-BASED PRICING
  # ============================================

  @doc """
  Calculates the final price for a product based on selected specifications.

  Applies option price modifiers (fixed and percent) to the base price.
  Fixed modifiers are applied first, then percent modifiers.

  ## Example

      product = %Product{price: Decimal.new("20.00")}
      selected_specs = %{"material" => "PETG", "finish" => "Premium"}

      # If PETG has +$10 fixed and Premium has +20% percent:
      calculate_product_price(product, selected_specs)
      # => Decimal.new("36.00")  # ($20 + $10) * 1.20
  """
  def calculate_product_price(%Product{} = product, selected_specs) when is_map(selected_specs) do
    base_price = product.price || Decimal.new("0")
    metadata = product.metadata || %{}

    # Get price-affecting options for this product
    price_affecting_specs = Options.get_price_affecting_specs_for_product(product)

    # Calculate final price with fixed and percent modifiers
    # Pass metadata to apply custom per-product price overrides
    Options.calculate_final_price(price_affecting_specs, selected_specs, base_price, metadata)
  end

  def calculate_product_price(%Product{} = product, _) do
    product.price || Decimal.new("0")
  end

  @doc """
  Gets the price range for a product based on option modifiers.

  Returns `{min_price, max_price}` where:
  - min_price = minimum possible price (base + min modifiers)
  - max_price = maximum possible price (base + max modifiers)

  ## Example

      # Product with base $20, material options (0, +5, +10), finish options (0%, +20%)
      get_price_range(product)
      # => {Decimal.new("20.00"), Decimal.new("36.00")}

  A caller pricing many products passes the option `schema` it already built
  (`Options.get_option_schema_for_product/1`), so that it is read once.
  """
  def get_price_range(%Product{} = product, schema \\ nil) do
    base_price = product.price || Decimal.new("0")
    metadata = product.metadata || %{}

    # Get price-affecting options
    price_affecting_specs =
      if schema,
        do: Options.get_price_affecting_specs_for_product(product, schema),
        else: Options.get_price_affecting_specs_for_product(product)

    if Enum.empty?(price_affecting_specs) do
      {base_price, base_price}
    else
      # Pass metadata to apply custom per-product price overrides
      Options.get_price_range(price_affecting_specs, base_price, metadata)
    end
  end

  @doc """
  Formats the product price for catalog display.

  Returns:
  - "$19.99" for products without price-affecting options
  - "From $19.99" if options have different price modifiers
  - "$19.99 - $38.00" for range display
  """
  def format_product_price(%Product{} = product, currency, style \\ :from) do
    {min_price, max_price} = get_price_range(product)

    if Decimal.compare(min_price, max_price) == :eq do
      Helpers.format_price(min_price, currency)
    else
      case style do
        :from ->
          "From #{Helpers.format_price(min_price, currency)}"

        :range ->
          "#{Helpers.format_price(min_price, currency)} - #{Helpers.format_price(max_price, currency)}"
      end
    end
  end

  @doc """
  Gets price-affecting options for a product.

  Convenience wrapper around `Options.get_price_affecting_specs_for_product/1`.
  """
  def get_price_affecting_specs(%Product{} = product) do
    Options.get_price_affecting_specs_for_product(product)
  end

  @doc """
  Gets all selectable options for a product (for UI display).

  Returns all select/multiselect options regardless of whether they affect price.
  This includes options like Color that may not have price modifiers but should
  still be selectable in the UI.

  Convenience wrapper around `Options.get_selectable_specs_for_product/1`.
  """
  def get_selectable_specs(%Product{} = product) do
    Options.get_selectable_specs_for_product(product)
  end

  # ============================================
  # CATEGORIES
  # ============================================

  @doc """
  Lists all categories.

  ## Options
  - `:parent_uuid` - Filter by parent UUID (nil for root categories)
  - `:status` - Filter by status: "active", "hidden", "archived", or list of statuses
  - `:search` - Search in name
  - `:preload` - Associations to preload
  """
  def list_categories(opts \\ []) do
    ProductSource.current().list_categories(opts)
  end

  @doc """
  Returns a map of category_uuid => product_count for all categories.
  """
  def product_counts_by_category do
    ProductSource.current().product_counts_by_category()
  end

  @doc """
  Lists root categories (no parent).
  """
  def list_root_categories(opts \\ []) do
    list_categories(Keyword.put(opts, :parent_uuid, nil))
  end

  @doc """
  Lists active categories only (for storefront display).
  """
  def list_active_categories(opts \\ []) do
    list_categories(Keyword.put(opts, :status, "active"))
  end

  @doc """
  Lists categories visible in storefront navigation/menu.
  Only active categories appear in menus.
  Semantic alias for list_active_categories/1.
  """
  def list_menu_categories(opts \\ []) do
    list_active_categories(opts)
  end

  @doc """
  Lists categories whose products are visible in storefront.
  Includes both active and unlisted categories.
  Use for product filtering, not for navigation menus.
  """
  def list_visible_categories(opts \\ []) do
    list_categories(Keyword.put(opts, :status, ["active", "unlisted"]))
  end

  @doc """
  Lists categories with count for pagination.

  Reads through `list_categories/1` (the same `ProductSource.current/0`
  dispatch every other category read goes through) rather than querying
  `Category` directly — under the catalogue source, listing here and
  row resolution (`get_category!/2`) must come from the same adapter, or
  a listed row's uuid resolves to nothing on the next click.
  """
  def list_categories_with_count(opts \\ []) do
    page = Keyword.get(opts, :page, 1)
    per_page = Keyword.get(opts, :per_page, 25)

    categories = list_categories(opts)
    total = length(categories)

    paged =
      categories
      |> Enum.drop((page - 1) * per_page)
      |> Enum.take(per_page)

    {paged, total}
  end

  @doc """
  Gets a category by ID or UUID.
  """
  def get_category(id, opts \\ []) do
    ProductSource.current().get_category(id, opts)
  end

  @doc """
  Gets a category by ID or UUID, raises if not found.
  """
  def get_category!(id, opts \\ []) do
    case get_category(id, opts) do
      nil -> raise Ecto.NoResultsError, queryable: Category
      category -> category
    end
  end

  @doc """
  Gets a category by slug.

  Supports localized slugs stored as JSONB maps.

  ## Options

    - `:language` - Language code for slug lookup (default: system default)
    - `:preload` - Associations to preload

  ## Examples

      iex> get_category_by_slug("planters")
      %Category{}

      iex> get_category_by_slug("kashpo", language: "ru")
      %Category{}
  """
  def get_category_by_slug(slug, opts \\ []) do
    language = Keyword.get(opts, :language, Translations.default_language())
    preload = Keyword.get(opts, :preload, [])

    case SlugResolver.find_category_by_slug(slug, language, preload: preload) do
      {:ok, category} -> category
      {:error, :not_found} -> nil
    end
  end

  @doc """
  Creates a new category.

  Refuses while the catalogue source is active — same reason
  `create_product/1` does.
  """
  def create_category(attrs) do
    if catalogue_source_active?() do
      {:error, :read_only_view}
    else
      do_create_category(attrs)
    end
  end

  defp do_create_category(attrs) do
    result =
      %Category{}
      |> Category.changeset(attrs)
      |> repo().insert()

    case result do
      {:ok, category} ->
        Events.broadcast_category_created(category)
        {:ok, category}

      error ->
        error
    end
  end

  @doc """
  Updates a category.

  Refuses a view-struct (`__meta__.state == :built`, never `:loaded`) —
  same reason `update_product/2` does.
  """
  def update_category(%Category{__meta__: %Ecto.Schema.Metadata{state: :built}}, _attrs) do
    {:error, :read_only_view}
  end

  def update_category(%Category{} = category, attrs) do
    result =
      in_category_tree(reparenting?(category, attrs), fn ->
        category
        |> Category.changeset(attrs)
        |> repo().update()
      end)

    case result do
      {:ok, updated_category} ->
        Events.broadcast_category_updated(updated_category)
        {:ok, updated_category}

      error ->
        error
    end
  end

  @doc """
  Lists categories that have no products assigned.
  """
  def list_empty_categories do
    subquery = from(p in Product, select: p.category_uuid, where: not is_nil(p.category_uuid))

    from(c in Category, where: c.uuid not in subquery(subquery))
    |> repo().all()
  end

  @doc """
  Deletes a category.

  Refuses a view-struct (`__meta__.state == :built`) for the same
  reason `update_category/2` does.
  """
  def delete_category(%Category{__meta__: %Ecto.Schema.Metadata{state: :built}}) do
    {:error, :read_only_view}
  end

  def delete_category(%Category{} = category) do
    category_uuid = category.uuid

    # Under the tree lock: the FK's ON DELETE SET NULL re-parents the
    # children, which must not happen under a re-parent deciding a cycle.
    case in_category_tree(true, fn -> repo().delete(category) end) do
      {:ok, _} = result ->
        Events.broadcast_category_deleted(category_uuid)
        result

      error ->
        error
    end
  end

  @doc """
  Returns a changeset for category form.
  """
  def change_category(%Category{} = category, attrs \\ %{}) do
    Category.changeset(category, attrs)
  end

  @doc """
  Bulk update category status.
  Returns count of updated categories. `0` while the catalogue source is
  active — see `bulk_update_product_status/2`.
  """
  def bulk_update_category_status(ids, status) when is_list(ids) and is_binary(status) do
    if catalogue_source_active?() do
      0
    else
      query = Category |> where([c], c.uuid in ^ids)

      {count, _} =
        query
        |> repo().update_all(set: [status: status, updated_at: UtilsDate.utc_now()])

      if count > 0 do
        Events.broadcast_categories_bulk_status_changed(ids, status)
      end

      count
    end
  end

  @doc """
  Bulk update category parent.
  Returns count of updated categories. Excludes the target parent from the update set
  to prevent self-reference. Uses a single UPDATE with subquery to resolve parent_uuid.
  `0` while the catalogue source is active — see `bulk_update_product_status/2`.
  """
  def bulk_update_category_parent(ids, parent_uuid) when is_list(ids) do
    if catalogue_source_active?() do
      0
    else
      do_bulk_update_category_parent(ids, parent_uuid)
    end
  end

  defp do_bulk_update_category_parent(ids, parent_uuid) do
    # To the top level too: no cycle can come of it, but the paths that
    # decide a subtree under the lock must not see the tree change under them.
    {:ok, {count, moved}} =
      in_category_tree(true, fn -> {:ok, set_category_parents(ids, parent_uuid)} end)

    # After the commit: nobody hears of a move that could still roll back.
    if count > 0, do: Events.broadcast_categories_bulk_parent_changed(moved, parent_uuid)
    count
  end

  # A new parent is checked for a cycle against the tree as committed: under
  # one lock on the shop's category tree, two opposite re-parents (or a
  # bulk move beside a single one) no longer both pass the check.
  defp in_category_tree(false, fun), do: fun.()

  defp in_category_tree(true, fun) do
    repo().transaction(fn ->
      repo().query!(
        "SELECT pg_advisory_xact_lock(hashtext('phoenix_kit_ecommerce:category_tree'))"
      )

      case fun.() do
        {:ok, value} -> value
        {:error, reason} -> repo().rollback(reason)
      end
    end)
  end

  # Any change of parent counts, a move to the top level included: it closes
  # no cycle, but it must not slip past the lock the other tree writers hold.
  defp reparenting?(%Category{parent_uuid: current}, attrs) do
    parent = Map.get(attrs, :parent_uuid, Map.get(attrs, "parent_uuid", current))
    normalize_parent(parent) != normalize_parent(current)
  end

  defp normalize_parent(parent) when parent in [nil, ""], do: nil
  defp normalize_parent(parent), do: to_string(parent)

  defp set_category_parents(ids, parent_uuid) do
    # Exclude the target parent and its ancestors from update set to prevent cycles
    ids_to_update =
      if parent_uuid do
        ancestors = collect_ancestor_uuids(parent_uuid, %{})

        Enum.reject(ids, &(&1 == parent_uuid or Map.has_key?(ancestors, &1)))
      else
        ids
      end

    if ids_to_update == [] do
      {0, []}
    else
      now = UtilsDate.utc_now()

      {count, _} =
        if is_nil(parent_uuid) do
          # Make root — set parent to nil
          Category
          |> where([c], c.uuid in ^ids_to_update)
          |> repo().update_all(set: [parent_uuid: nil, updated_at: now])
        else
          # Set parent_uuid directly
          Category
          |> where([c], c.uuid in ^ids_to_update)
          |> repo().update_all(set: [parent_uuid: parent_uuid, updated_at: now])
        end

      {count, ids_to_update}
    end
  end

  defp collect_ancestor_uuids(nil, acc), do: acc

  defp collect_ancestor_uuids(uuid, acc) do
    if Map.has_key?(acc, uuid) do
      acc
    else
      case repo().get_by(Category, uuid: uuid) do
        nil -> acc
        %{parent_uuid: parent} -> collect_ancestor_uuids(parent, Map.put(acc, uuid, true))
      end
    end
  end

  @doc """
  Bulk delete categories.
  Returns count of deleted categories. Nullifies category references on orphaned products.
  `0` while the catalogue source is active — see `bulk_update_product_status/2`.
  """
  def bulk_delete_categories(ids) when is_list(ids) do
    if catalogue_source_active?() do
      0
    else
      do_bulk_delete_categories(ids)
    end
  end

  defp do_bulk_delete_categories(ids) do
    # Under the tree lock, like a single delete: the FK re-parents children.
    {:ok, count} =
      in_category_tree(true, fn ->
        # Nullify category references on products to prevent orphans
        orphan_query = Product |> where([p], p.category_uuid in ^ids)

        repo().update_all(orphan_query,
          set: [category_uuid: nil, updated_at: UtilsDate.utc_now()]
        )

        category_query = Category |> where([c], c.uuid in ^ids)
        {count, _} = repo().delete_all(category_query)
        {:ok, count}
      end)

    # After the commit: nobody hears of a delete that could still roll back.
    if count > 0 do
      Events.broadcast_categories_bulk_deleted(ids)
    end

    count
  end

  @doc """
  Returns categories as options for select input.
  Returns list of {localized_name, id} tuples.
  """
  def category_options do
    default_lang = Translations.default_language()

    Category
    |> order_by([c], [c.position, c.name])
    |> repo().all()
    |> Enum.map(fn cat ->
      {Translations.get(cat, :name, default_lang), cat.uuid}
    end)
  end

  @doc """
  Ensures a category has a featured_product_uuid set.

  If the category has no image_uuid and no featured_product_uuid, auto-detects the
  first active product with an image and saves it. Returns the (possibly updated)
  category with :featured_product preloaded.

  A view-struct (`__meta__.state == :built`) is returned unchanged — this
  function computes a value to write, and a view-struct has nowhere to
  write it (`update_category/2` refuses it); read-only here means
  read-only, not "raise".
  """
  def ensure_featured_product(%Category{__meta__: %Ecto.Schema.Metadata{state: :built}} = cat) do
    cat
  end

  def ensure_featured_product(
        %Category{featured_product_uuid: nil, image_uuid: nil, uuid: cat_uuid} = cat
      ) do
    case find_default_featured_product(cat_uuid) do
      nil ->
        cat

      product_uuid ->
        {:ok, updated} =
          update_category(cat, %{
            featured_product_uuid: product_uuid
          })

        repo().preload(updated, :featured_product)
    end
  end

  def ensure_featured_product(cat), do: cat

  defp find_default_featured_product(category_uuid) do
    from(p in Product,
      where: p.category_uuid == ^category_uuid,
      where: p.status == "active",
      where:
        not is_nil(p.featured_image_uuid) or
          (not is_nil(p.featured_image) and p.featured_image != ""),
      order_by: [asc: p.inserted_at],
      limit: 1,
      select: p.uuid
    )
    |> repo().one()
  end

  @doc """
  Returns a list of {name, id} tuples for products in a category that have images.
  Used for the featured product dropdown in the admin category form.
  """
  def list_category_product_options(category_uuid) do
    default_lang = Translations.default_language()

    query = category_product_options_query(category_uuid)

    if query do
      query
      |> repo().all()
      |> Enum.map(fn {title_map, uuid} ->
        {extract_product_name(title_map, uuid, default_lang), uuid}
      end)
    else
      []
    end
  end

  defp extract_product_name(%{} = map, _uuid, default_lang) do
    map[default_lang] || map |> Map.values() |> List.first()
  end

  defp extract_product_name(_, uuid, _default_lang), do: "Product #{uuid}"

  defp category_product_options_query(category_uuid) when is_binary(category_uuid) do
    if match?({:ok, _}, Ecto.UUID.cast(category_uuid)) do
      from(p in Product,
        where: p.category_uuid == ^category_uuid,
        where: p.status == "active",
        where:
          not is_nil(p.featured_image_uuid) or
            (not is_nil(p.featured_image) and p.featured_image != ""),
        order_by: [asc: p.uuid],
        select: {p.title, p.uuid}
      )
    end
  end

  defp category_product_options_query(_), do: nil

  # ============================================
  # SHIPPING METHODS
  # ============================================

  @doc """
  Lists all shipping methods.

  ## Options
  - `:active` - Filter by active status
  - `:country` - Filter by country availability
  """
  def list_shipping_methods(opts \\ []) do
    ShippingMethod
    |> filter_shipping_by_active(Keyword.get(opts, :active))
    |> order_by([s], [s.position, s.name])
    |> repo().all()
  end

  @doc """
  Whether any line in the cart needs physical shipping.

  Reads the `"requires_shipping"` flag snapshotted onto each cart item at
  add time. Rows created before the snapshot existed fall back to the live
  product's flag (batched, one query); a line whose product is GONE counts
  as requiring shipping — the conservative default, since charging shipping
  on a digital line is a smaller failure than shipping-free physical goods.

  Digital-only carts skip the shipping-method requirement, the shipping
  charge, and the shipping line on the resulting order.
  """
  def cart_requires_shipping?(%Cart{} = cart) do
    cart |> cart_items_loaded() |> items_require_shipping?()
  end

  @doc """
  Whether checkout must collect the buyer's address for the cart: a line
  needs shipping (`cart_requires_shipping?/1`) and the selected shipping
  method is not a pickup (`ShippingMethod.pickup?/1`).

  No method selected, or one that is not flagged, needs the address. The name,
  the country and the phone setting are not affected.
  """
  def cart_requires_billing_address?(%Cart{} = cart) do
    cart_requires_shipping?(cart) and not pickup_shipping?(cart)
  end

  defp pickup_shipping?(%Cart{shipping_method_uuid: nil}), do: false

  defp pickup_shipping?(%Cart{
         shipping_method_uuid: uuid,
         shipping_method: %ShippingMethod{uuid: uuid} = method
       }),
       do: ShippingMethod.pickup?(method)

  defp pickup_shipping?(%Cart{shipping_method_uuid: uuid}),
    do: uuid |> get_shipping_method() |> ShippingMethod.pickup?()

  defp cart_items_loaded(%Cart{items: items}) when is_list(items), do: items

  defp cart_items_loaded(%Cart{uuid: uuid}) do
    CartItem |> where([i], i.cart_uuid == ^uuid) |> repo().all()
  end

  defp items_require_shipping?(items) do
    {known, unknown} =
      Enum.split_with(items, fn item ->
        is_boolean((item.metadata || %{})["requires_shipping"])
      end)

    Enum.any?(known, & &1.metadata["requires_shipping"]) or
      legacy_items_require_shipping?(unknown)
  end

  defp legacy_items_require_shipping?([]), do: false

  defp legacy_items_require_shipping?(items) do
    product_uuids = items |> Enum.map(& &1.product_uuid) |> Enum.reject(&is_nil/1)

    flags =
      Product
      |> where([p], p.uuid in ^product_uuids)
      |> select([p], {p.uuid, p.requires_shipping})
      |> repo().all()
      |> Map.new()

    Enum.any?(items, fn item ->
      # A line without a snapshot AND without a live product requires
      # shipping by default.
      Map.get(flags, item.product_uuid, true)
    end)
  end

  # Weight that participates in shipping eligibility and pricing - lines
  # that don't ship contribute none, so a heavy digital bundle can't push
  # a mixed cart over a method's weight cap.
  defp shippable_weight_grams(items) do
    {known, unknown} =
      Enum.split_with(items, fn item ->
        is_boolean((item.metadata || %{})["requires_shipping"])
      end)

    known_weight =
      known
      |> Enum.filter(& &1.metadata["requires_shipping"])
      |> Enum.reduce(0, fn i, acc -> acc + (i.weight_grams || 0) * i.quantity end)

    # Legacy rows (no snapshot) keep their weight in the shippable total -
    # matching the conservative "requires shipping" default above.
    known_weight +
      Enum.reduce(unknown, 0, fn i, acc -> acc + (i.weight_grams || 0) * i.quantity end)
  end

  @doc """
  Gets available shipping methods for a cart.
  Filters by weight, subtotal, and country.
  """
  def get_available_shipping_methods(%Cart{} = cart) do
    shippable_weight = cart |> cart_items_loaded() |> shippable_weight_grams()

    # `min_order_amount`/`max_order_amount`/`free_above_amount` are all
    # base-currency thresholds (§4.7, §2.11); comparing them against the
    # cart's DISPLAY subtotal denied or offered methods by the wrong
    # number on a non-base cart.
    base_subtotal = to_base(cart, cart.subtotal || Decimal.new("0"))

    ShippingMethod
    |> where([s], s.active == true)
    |> order_by([s], [s.position, s.name])
    |> repo().all()
    |> Enum.filter(fn method ->
      ShippingMethod.available_for?(method, %{
        weight_grams: shippable_weight,
        subtotal: base_subtotal,
        country: cart.shipping_country
      })
    end)
  end

  @doc """
  Whether this cart may convert without a shipping method, and why.

  The country checked is the effective checkout country - `cart.shipping_country`
  as of `apply_checkout_shipping_country/2`, which must have already run.
  Returns `false` (never skippable) when the mode is `:off`, or when the
  mode is `:fallback` but a method still covers the cart's country - that
  case stays a hard requirement, not a fallback.
  """
  @spec shipping_skippable?(Cart.t()) ::
          false | {:skip, :always} | {:skip, :no_method_for_country}
  def shipping_skippable?(%Cart{} = cart) do
    case shipping_skip_mode() do
      :always ->
        {:skip, :always}

      :fallback ->
        if get_available_shipping_methods(cart) == [] do
          {:skip, :no_method_for_country}
        else
          false
        end

      :off ->
        false
    end
  end

  @doc """
  Gets a shipping method by ID or UUID.
  """
  def get_shipping_method(id) when is_binary(id) do
    if UUIDUtils.valid?(id) do
      repo().get_by(ShippingMethod, uuid: id)
    else
      nil
    end
  end

  def get_shipping_method(_), do: nil

  @doc """
  Gets a shipping method by ID or UUID, raises if not found.
  """
  def get_shipping_method!(id) do
    case get_shipping_method(id) do
      nil -> raise Ecto.NoResultsError, queryable: ShippingMethod
      method -> method
    end
  end

  @doc """
  Gets a shipping method by slug.
  """
  def get_shipping_method_by_slug(slug) do
    ShippingMethod
    |> where([s], s.slug == ^slug)
    |> repo().one()
  end

  @doc """
  Creates a new shipping method.
  """
  def create_shipping_method(attrs) do
    attrs = maybe_set_default_currency(attrs)

    %ShippingMethod{}
    |> ShippingMethod.changeset(attrs)
    |> repo().insert()
  end

  @doc """
  Updates a shipping method.
  """
  def update_shipping_method(%ShippingMethod{} = method, attrs) do
    method
    |> ShippingMethod.changeset(attrs)
    |> repo().update()
  end

  @doc """
  Deletes a shipping method.
  """
  def delete_shipping_method(%ShippingMethod{} = method) do
    repo().delete(method)
  end

  @doc """
  Returns a changeset for shipping method form.
  """
  def change_shipping_method(%ShippingMethod{} = method, attrs \\ %{}) do
    ShippingMethod.changeset(method, attrs)
  end

  # ============================================
  # CARTS
  # ============================================

  @doc """
  Gets or creates a cart for the current user/session.

  ## Options
  - `:user_uuid` - User UUID (for authenticated users)
  - `:session_id` - Session ID (for guests)
  """
  def get_or_create_cart(opts) do
    user_uuid = Keyword.get(opts, :user_uuid)
    session_id = Keyword.get(opts, :session_id)

    case find_active_cart(user_uuid: user_uuid, session_id: session_id) do
      nil -> create_cart_serialized(user_uuid, session_id)
      cart -> {:ok, cart}
    end
  end

  # The create path of `get_or_create_cart/1` was find-then-insert with
  # nothing in between, so two tabs of one browser (or a tab and the checkout
  # hand-off of an API cart) could each find nothing and each insert an
  # active cart for the same identity. It now takes the identity lock and
  # looks again inside it. Only the create path pays for the transaction: a
  # visitor who already has a cart goes through the plain read above.
  # Result shapes are unchanged: `{:ok, cart}` or `{:error, reason}` (the
  # changeset `create_cart/1` returned before). A failed insert rolls the
  # transaction back, so do not call this inside another transaction that has
  # to go on after an `{:error, _}`.
  defp create_cart_serialized(user_uuid, session_id) do
    repo().transaction(fn ->
      lock_cart_identity!(user_uuid, session_id)

      case find_active_cart(user_uuid: user_uuid, session_id: session_id) do
        nil -> create_cart_or_rollback(user_uuid, session_id)
        cart -> cart
      end
    end)
  end

  defp create_cart_or_rollback(user_uuid, session_id) do
    case create_cart(user_uuid: user_uuid, session_id: session_id) do
      {:ok, cart} -> cart
      {:error, reason} -> repo().rollback(reason)
    end
  end

  @doc false
  # Serializes everything that creates or claims "the active cart of this
  # identity": a transaction-scoped advisory lock (released at commit or
  # rollback, so it is safe behind a transaction-pooling PgBouncer) on the
  # user key and then the session key, always in that order so two callers
  # can never lock them crosswise. Must be called inside a transaction (it
  # raises otherwise: outside one the lock would be released at the end of its
  # own statement and protect nothing); the lock is re-entrant for the same
  # transaction.
  @spec lock_cart_identity!(String.t() | nil, String.t() | nil) :: :ok
  def lock_cart_identity!(user_uuid, session_id) do
    if not repo().in_transaction?() do
      raise ArgumentError, "lock_cart_identity!/2 must be called inside a transaction"
    end

    for key <- cart_identity_keys(user_uuid, session_id) do
      repo().query!("SELECT pg_advisory_xact_lock(hashtext($1))", [key])
    end

    :ok
  end

  defp cart_identity_keys(user_uuid, session_id) do
    [
      user_uuid && "shop_cart_user:" <> user_uuid,
      session_id && "shop_cart_session:" <> session_id
    ]
    |> Enum.reject(&is_nil/1)
  end

  @doc """
  Finds active cart by user_uuid or session_id.

  Search priority:
  1. If user_uuid is provided, search by user_uuid first
  2. If not found and session_id is provided, search by session_id (handles guest->login transition)
  3. If only session_id is provided, search by session_id with no user_uuid
  """
  def find_active_cart(opts) do
    user_uuid = Keyword.get(opts, :user_uuid)
    session_id = Keyword.get(opts, :session_id)

    base_query =
      Cart
      |> where([c], c.status == "active")
      |> preload([:items, :shipping_method])

    cond do
      not is_nil(user_uuid) ->
        # First try to find by user_uuid
        case base_query |> where([c], c.user_uuid == ^user_uuid) |> repo().one() do
          nil when not is_nil(session_id) ->
            # Fallback: a cart this session started before logging in.
            #
            # `is_nil(c.user_uuid)` is load-bearing and was missing. A
            # logged-in user's cart carries BOTH user_uuid and session_id,
            # and the shop_session_id cookie outlives logout by 30 days —
            # so on a shared browser, the next user to log in without a cart
            # of their own matched the PREVIOUS user's cart here and could
            # edit it and check out against it. Only claim carts that are
            # still unowned.
            base_query
            |> where([c], c.session_id == ^session_id and is_nil(c.user_uuid))
            |> repo().one()

          result ->
            result
        end

      not is_nil(session_id) ->
        # Guest user - search by session_id only
        base_query
        |> where([c], c.session_id == ^session_id and is_nil(c.user_uuid))
        |> repo().one()

      true ->
        # No identity provided
        nil
    end
  end

  @doc """
  Creates a new cart.

  The cart's currency is the request's display currency (§4.1, §4.4 of
  the per-domain-currency spec) — the host app maps the request's domain
  to it via `PhoenixKitBilling.Currency.put_request_currency/1`, resolved
  fail-safe by `get_display_currency/0` (§6.3). With no mapping in play
  this is the base currency, same as before this feature existed
  (§2.12). `base_currency`/`exchange_rate` freeze the base and the rate
  at THIS moment (§12.2) — no code may re-read them from the currency
  table for this cart while it holds items and stays in its currency;
  only emptying the cart refreshes them (`recalculate_cart_totals!/1`)
  and only the shopper's explicit `refresh_cart_rate/1` re-freezes the
  rate. The CURRENCY, unlike the rate, follows the request: the cart and
  checkout pages bring the cart into the domain's currency when they
  open it (`redenominate_cart/2`), because a cart is paid in the
  currency of the site it is paid on.
  """
  def create_cart(opts) do
    base = Billing.get_base_currency()
    display = Billing.get_display_currency()

    attrs = %{
      user_uuid: Keyword.get(opts, :user_uuid),
      session_id: Keyword.get(opts, :session_id),
      currency: display && display.code,
      base_currency: base && base.code,
      exchange_rate: display && base && Currency.effective_rate(display, base)
    }

    case %Cart{} |> Cart.changeset(attrs) |> repo().insert() do
      {:ok, cart} -> {:ok, repo().preload(cart, [:items, :shipping_method])}
      error -> error
    end
  end

  @doc """
  Atomically claims a one-shot boolean flag on the cart's metadata.

  Returns `true` exactly once per (cart, flag) — the caller that wins the
  claim; `false` for everyone after (or on any error). Used to deduplicate
  per-cart notifications under concurrent tabs.
  """
  def claim_cart_flag(%Cart{uuid: uuid}, flag) when is_binary(flag) do
    {count, _} =
      from(c in Cart,
        where: c.uuid == ^uuid,
        where: fragment("NOT (COALESCE(metadata, '{}'::jsonb) \\? ?)", ^flag),
        update: [
          set: [
            metadata:
              fragment(
                "COALESCE(metadata, '{}'::jsonb) || jsonb_build_object(?::text, true)",
                ^flag
              )
          ]
        ]
      )
      |> repo().update_all([])

    count == 1
  rescue
    error ->
      Logger.warning("[Shop] claim_cart_flag failed: #{inspect(error)}")
      false
  end

  @doc """
  Gets a cart by ID or UUID with items preloaded.
  """
  def get_cart(uuid) when is_binary(uuid) do
    if UUIDUtils.valid?(uuid) do
      Cart
      |> where([c], c.uuid == ^uuid)
      |> preload([:items, :shipping_method])
      |> repo().one()
    else
      nil
    end
  end

  def get_cart(_), do: nil

  @doc """
  Whether any cart exists for this shop session id.

  Used by `PhoenixKitEcommerce.Web.Plugs.ShopSession` to decide whether an
  unsigned, pre-migration cookie names a real session worth adopting.
  Existence only — no cart is loaded and nothing is authorized by this.
  """
  @spec session_has_cart?(String.t() | any()) :: boolean()
  def session_has_cart?(session_id) when is_binary(session_id) and session_id != "" do
    # Deliberately narrow. The adopted id is a CART identity, so it may only
    # be adopted for a cart that is still a live GUEST cart:
    #
    #   * `status == "active"` — a converted or abandoned cart is finished
    #     business, and matching one would keep the migration window open
    #     forever (only abandoned `api:` carts are deleted, after 30 days;
    #     browser carts stay, and `mark_abandoned_carts/1` only flips a
    #     status and is wired to no cron).
    #   * `is_nil(user_uuid)` — a cart already claimed by an account must
    #     never be reachable by presenting an unsigned cookie.
    Cart
    |> where([c], c.session_id == ^session_id)
    |> where([c], c.status == "active" and is_nil(c.user_uuid))
    |> limit(1)
    |> select([c], 1)
    |> repo().one()
    |> is_nil()
    |> Kernel.not()
  rescue
    _ -> false
  catch
    :exit, _ -> false
  end

  def session_has_cart?(_), do: false

  @doc """
  Moves a live guest cart from one shop-session id to another.

  Used by the pre-signing cookie migration. The plug mints a FRESH id and
  re-keys the cart onto it, rather than re-signing whatever the client
  presented — re-signing a replayed value would have turned it into a
  fully trusted session on the very next request, which is the capability
  the signing exists to prevent.

  Scoped to active, unclaimed carts for the same reason `session_has_cart?/1`
  is: a converted or account-owned cart must never be re-keyed by an
  unsigned cookie. Returns `:ok` when exactly one cart moved.
  """
  @spec rekey_cart_session(String.t(), String.t()) :: :ok | :error
  def rekey_cart_session(from_id, to_id)
      when is_binary(from_id) and is_binary(to_id) and from_id != "" and to_id != "" do
    {count, _} =
      Cart
      |> where([c], c.session_id == ^from_id)
      |> where([c], c.status == "active" and is_nil(c.user_uuid))
      |> repo().update_all(set: [session_id: to_id])

    if count > 0, do: :ok, else: :error
  rescue
    _ -> :error
  catch
    :exit, _ -> :error
  end

  def rekey_cart_session(_from, _to), do: :error

  @doc """
  Returns just the `session_id` of a cart, without loading items.

  Used to authorize order confirmation pages for orders placed BEFORE
  `metadata["session_id"]` was recorded on the order itself. Those orders
  still carry `metadata["cart_uuid"]`, and the cart row survives
  conversion (`mark_cart_converted/2` flips its status, it is never
  deleted) with its `session_id` intact — so the placing session is still
  recoverable for them.

  Deliberately a narrow `select` rather than `get_cart/1`: this runs on a
  page load purely to compare one string, and `get_cart/1` preloads items
  and the shipping method.
  """
  @spec cart_session_id(String.t() | any()) :: String.t() | nil
  def cart_session_id(uuid) when is_binary(uuid) do
    if UUIDUtils.valid?(uuid) do
      Cart
      |> where([c], c.uuid == ^uuid)
      |> select([c], c.session_id)
      |> repo().one()
    end
  end

  def cart_session_id(_), do: nil

  @doc """
  Gets a cart by ID or UUID, raises if not found.
  """
  def get_cart!(id) do
    case get_cart(id) do
      nil -> raise Ecto.NoResultsError, queryable: Cart
      cart -> cart
    end
  end

  @doc """
  Adds item to cart.

  ## Options
  - `:selected_specs` - Map of selected specifications (for dynamic pricing).
    Checked by `validate_selected_specs/2` against the freshly read product,
    inside the pricing transaction — empty or not — so a product with
    a required option is refused with `{:error, :missing_required_option, key}`
    until every one is chosen.
    A quantity stock tracking does not cover, this line and the cart's other
    lines of the item together, is refused with
    `{:error, {:insufficient_stock, [line]}}` (`:requested`, `:available`).
  - `:skip_spec_validation` - `true` skips that check (default `false`): the
    line is carted with whatever `:selected_specs` holds, even nothing for a
    product with required options, and priced from it. Trusted callers only.
  - `:language` - the language the shopper's page used. The product is re-read
    in it, so the line's product title and the labels of its selection
    (`PhoenixKitEcommerce.SelectedSpecs`) are snapshotted in it. The
    `:selected_specs` values themselves do not depend on it: on the catalogue
    source they are option value KEYS, validated and priced as keys, and a
    value that is not one of the product's own is refused.
  - `:via` - `:assistant` marks a write made through the public cart API
    (`PhoenixKitEcommerce.API.CartWriter`): the per-line "item added"
    notification is not sent, the API sends one coalesced signal per call
    (`PhoenixKitEcommerce.API.Signals`). Default `nil`: the storefront
    behaviour, unchanged.
  - `:broadcast` - `false` keeps the `{:item_added, cart, item}` PubSub event
    from being sent (default `true`). For a caller that adds several lines in a
    transaction of its own and announces the result once it has committed
    (`move_cart_lines/3`): an event sent before the commit tells other tabs of
    lines a rollback then removes.

  ## Examples

      # Add simple product
      add_to_cart(cart, product, 2)

      # Add product with specification-based pricing
      add_to_cart(cart, product, 1, selected_specs: %{"material" => "PETG", "color" => "Gold"})
  """
  def add_to_cart(cart, product, quantity \\ 1, opts \\ [])

  def add_to_cart(%Cart{} = cart, %Product{} = product, quantity, opts) when is_list(opts) do
    selected_specs = Keyword.get(opts, :selected_specs, %{})
    skip_validation = Keyword.get(opts, :skip_spec_validation, false)
    effects = [via: Keyword.get(opts, :via), broadcast: Keyword.get(opts, :broadcast, true)]
    language = Keyword.get(opts, :language)

    # The disabled check lives in the CONTEXT, not only the LiveView mounts:
    # a LiveView connected before an admin flipped the switch can still send
    # events, and the mount gate cannot reach it.
    # `rebase_cart/1` BEFORE the line is snapshotted: a cart frozen against
    # a previous base would otherwise store a new-base `base_unit_price`
    # next to old-base ones (see that function's doc). A no-op when the
    # cart's base is current.
    with :ok <- validate_shop_enabled(),
         :ok <- validate_quantity(quantity),
         :ok <- validate_cart_currency(cart, product),
         :ok <- validate_stock_for_add(cart, product, quantity),
         {:ok, cart} <- rebase_cart(cart) do
      if map_size(selected_specs) > 0 do
        add_product_with_specs_to_cart(
          cart,
          product,
          quantity,
          selected_specs,
          language,
          skip_validation,
          effects
        )
      else
        add_simple_product_to_cart(cart, product, quantity, language, skip_validation, effects)
      end
    end
  end

  def add_to_cart(%Cart{} = cart, %Product{} = product, quantity, _opts)
      when is_integer(quantity) do
    with :ok <- validate_shop_enabled(),
         :ok <- validate_quantity(quantity),
         :ok <- validate_cart_currency(cart, product),
         :ok <- validate_stock_for_add(cart, product, quantity),
         {:ok, cart} <- rebase_cart(cart) do
      add_simple_product_to_cart(cart, product, quantity, nil, false, via: nil, broadcast: true)
    end
  end

  defp validate_quantity(quantity) when is_integer(quantity) and quantity > 0 do
    if quantity <= CartItem.max_quantity(), do: :ok, else: {:error, :invalid_quantity}
  end

  defp validate_quantity(_quantity), do: {:error, :invalid_quantity}

  # Decided here, before `add_to_cart`'s own transaction opens: `API.CartWriter`
  # and the claim's merge call it inside a transaction of theirs, which a rollback
  # in the nested one would doom. No lock is taken, so two tabs can both pass;
  # `validate_line_stock/1` has the last word at checkout.
  defp validate_stock_for_add(%Cart{uuid: cart_uuid}, %Product{} = product, quantity) do
    case StockTracking.item_uuid(product) do
      nil -> :ok
      item_uuid -> validate_stock(item_uuid, cart_uuid, quantity, nil)
    end
  end

  # Lowering a quantity is always allowed, or a line left above the stock could
  # only be removed.
  defp validate_stock_for_update(%CartItem{quantity: current}, quantity)
       when quantity <= current,
       do: :ok

  defp validate_stock_for_update(%CartItem{} = item, quantity) do
    case StockTracking.item_uuid(item) do
      nil -> :ok
      item_uuid -> validate_stock(item_uuid, item.cart_uuid, quantity, item.uuid)
    end
  end

  # Every line of the item counts, not only this one: two selections of one
  # catalogue item draw on the same stock. `line_uuid` is the line being replaced.
  defp validate_stock(item_uuid, cart_uuid, quantity, line_uuid) do
    case StockTracking.on_hand([item_uuid]) do
      :off ->
        :ok

      %{^item_uuid => available} ->
        requested = quantity + quantity_on_other_lines(cart_uuid, item_uuid, line_uuid)

        if requested > available do
          short = %{item_uuid: item_uuid, requested: requested, available: available}
          {:error, {:insufficient_stock, [short]}}
        else
          :ok
        end
    end
  end

  defp quantity_on_other_lines(cart_uuid, item_uuid, line_uuid) do
    from(i in CartItem,
      where: i.cart_uuid == ^cart_uuid,
      where: fragment("?->>'catalogue_item_uuid'", i.metadata) == ^item_uuid,
      select: {i.uuid, i.quantity}
    )
    |> repo().all()
    |> Enum.reject(fn {uuid, _quantity} -> uuid == line_uuid end)
    |> Enum.map(fn {_uuid, quantity} -> quantity end)
    |> Enum.sum()
  end

  # Adding to a line that already exists stops at the ceiling rather than
  # failing: the shopper asked for more of something already in the cart.
  defp add_quantity(current, added), do: min(current + added, CartItem.max_quantity())

  defp validate_shop_enabled do
    if enabled?(), do: :ok, else: {:error, :shop_disabled}
  end

  # §4.6/§7.2 of the per-domain-currency spec: `product.currency` means
  # "the currency `price` is stored in", which is always meant to be the
  # BASE — never the cart's (display) currency, which is a per-request
  # thing a product has no opinion on. Comparing against the cart here
  # (as this used to) would warn on every EUR-cart line for an ordinary
  # USD-based catalog, which is not a currency problem at all.
  #
  # A `nil` or unknown code is treated as "assume base" rather than
  # flagged — a legacy row with no currency recorded, or one naming a
  # currency this shop's table has never heard of, gives no actionable
  # signal either way. Only a KNOWN, foreign code is a real mismatch, and
  # even then the default is to log and continue: prices are entered
  # thinking in the shop currency, and refusing by default would brick
  # every existing catalog that carries a stale default. An operator who
  # wants a hard stop opts in via `shop_enforce_product_currency`.
  defp validate_cart_currency(%Cart{}, %Product{currency: product_currency}) do
    base = Billing.get_base_currency()
    base_code = base && base.code

    known? =
      is_binary(product_currency) and not is_nil(Billing.get_currency_by_code(product_currency))

    cond do
      is_nil(base_code) or not known? or product_currency == base_code ->
        :ok

      enforce_product_currency?() ->
        {:error, :currency_mismatch}

      true ->
        Logger.warning(
          "[Shop] product carries currency #{product_currency} but the base is " <>
            "#{base_code}; the amount is treated as base " <>
            "(set shop_enforce_product_currency to refuse)"
        )

        :ok
    end
  end

  # A product must still be purchasable AT THE LOCKED READ - the page the
  # shopper is holding may predate an archive/bulk-archive (those broadcast
  # on a topic the product page does not subscribe to), and mount-time
  # checks cannot see that.
  defp validate_locked_product_purchasable!(repo, %Product{status: status} = product) do
    if status != "active" do
      repo.rollback({:product_not_available, product.uuid})
    end

    :ok
  end

  # Row-locks the product before pricing/inserting the cart line, so a
  # concurrent price/status edit cannot race the add.
  #
  # A catalogue-backed product is a view-struct (`__meta__.state == :built`)
  # with no row in `phoenix_kit_shop_products` — the plain
  # `Product |> where(uuid: ...) |> lock(...) |> repo().one!()` below would
  # raise `Ecto.NoResultsError` for every one of them, and there is no
  # FOR-UPDATE-capable read of a catalogue item exposed to this module to
  # lock instead. This is therefore a fresh READ, not a lock — a
  # concurrent write can still race it — but it does re-fetch through
  # `ProductSource.current/0` rather than trusting the struct the product
  # page mounted with, so an archive/reprice since mount is seen;
  # `validate_locked_product_purchasable!/2` right after this then refuses
  # one that is no longer active. A product deleted/archived since is
  # treated as unavailable rather than falling back to the stale struct.
  #
  # `language` is threaded into the catalogue reload because the SAME
  # attribute-set value renders under a different label per language
  # (`View.product_view/2`'s `:language` opt): the line snapshots the
  # label the shopper saw (`SelectedSpecs.snapshot/2`). Validation and
  # pricing do not depend on it — they go by the value's key.
  defp lock_or_reload_product(
         %Product{__meta__: %Ecto.Schema.Metadata{state: :built}} = product,
         language
       ) do
    # `:category` is required so `Options.get_option_schema_for_product/1`
    # sees a `%Category{}` view-struct (with `option_schema` from
    # `CategoryCommerce`) rather than falling through to the uuid clause,
    # which queries the legacy `phoenix_kit_shop_categories` table and
    # silently drops category-level price modifiers at add-to-cart.
    case ProductSource.current().get_product(product.uuid,
           language: language,
           preload: [:category]
         ) do
      %Product{} = fresh -> fresh
      nil -> %{product | status: "archived"}
    end
  end

  defp lock_or_reload_product(%Product{} = product, _language) do
    Product
    |> where([p], p.uuid == ^product.uuid)
    |> lock("FOR UPDATE")
    |> repo().one!()
  end

  # The identity a cart line is matched/deduplicated on: the real
  # `product_uuid` for a legacy product, or the catalogue item's uuid
  # (carried in `metadata["catalogue_item_uuid"]`, never in the nil
  # `product_uuid` column) for a view-struct one.
  defp product_lookup_key(%Product{__meta__: %Ecto.Schema.Metadata{state: :built}, uuid: uuid}) do
    {:catalogue_item_uuid, uuid}
  end

  defp product_lookup_key(%Product{uuid: uuid}), do: {:product_uuid, uuid}

  # Same identity, read off an EXISTING cart row (guest-cart merge on
  # login) instead of a live `%Product{}` — a catalogue-backed row has no
  # `product_uuid` to fall back to, only the metadata snapshot.
  defp cart_item_lookup_key(%CartItem{product_uuid: uuid}) when is_binary(uuid) do
    {:product_uuid, uuid}
  end

  defp cart_item_lookup_key(%CartItem{metadata: metadata}) do
    case metadata do
      %{"catalogue_item_uuid" => uuid} when is_binary(uuid) -> {:catalogue_item_uuid, uuid}
      _ -> {:product_uuid, nil}
    end
  end

  defp add_simple_product_to_cart(cart, product, quantity, language, skip_validation, effects) do
    result =
      repo().transaction(fn ->
        # Lock product row to prevent price changes during cart update
        # This ensures price snapshot is consistent with current product state
        locked_product = lock_or_reload_product(product, language)

        validate_locked_product_purchasable!(repo(), locked_product)
        validate_locked_specs!(locked_product, %{}, skip_validation)

        # The caller's active-cart lookup may predate checkout. Serialize
        # the line mutation with conversion, after the product lock.
        cart = lock_active_cart!(cart.uuid)

        # Use unified price calculation path (same as add_product_with_specs_to_cart)
        # With empty specs this returns base_price, but allows future extensibility
        calculated_price = calculate_product_price(locked_product, %{})

        # Check if product already in cart (without specs)
        existing =
          find_cart_item_by_specs(cart.uuid, product_lookup_key(locked_product), %{}, false)

        item =
          case existing do
            nil ->
              # Create new item with calculated price
              attrs =
                CartItem.from_product(locked_product, quantity,
                  language: language,
                  currency: cart.currency
                )
                |> Map.put(:cart_uuid, cart.uuid)
                |> Map.put(:unit_price, snapshot_unit_price(cart, calculated_price))
                |> Map.put(:base_unit_price, calculated_price)
                |> Map.update!(:compare_at_price, &(&1 && snapshot_unit_price(cart, &1)))
                |> put_shipping_profile(locked_product)

              %CartItem{} |> CartItem.changeset(attrs) |> repo().insert!()

            item ->
              # Update quantity — unit_price/base_unit_price are NOT
              # recomputed here: the line is already frozen from its
              # first add (§4.4), and a re-add must never change what a
              # returning line already agreed to.
              new_qty = add_quantity(item.quantity, quantity)
              item |> CartItem.changeset(%{quantity: new_qty}) |> repo().update!()
          end

        # Recalculate totals
        updated_cart = recalculate_cart_totals!(cart)
        {updated_cart, item}
      end)

    case result do
      {:ok, {updated_cart, item}} ->
        announce_item_added(updated_cart, item, product, effects)
        {:ok, updated_cart}

      {:error, {:invalid_specs, error}} ->
        error

      error ->
        error
    end
  end

  defp announce_item_added(cart, item, product, effects) do
    if Keyword.fetch!(effects, :broadcast), do: Events.broadcast_item_added(cart, item)

    PhoenixKitEcommerce.Notifications.cart_item_added(cart, item, product,
      via: Keyword.fetch!(effects, :via)
    )
  end

  # What the packer needs to know about one unit of the line, frozen with the
  # line (see `Shipping.CartPacking`). Never blocks an add: whatever cannot be
  # read leaves that part of the profile `nil`.
  defp put_shipping_profile(attrs, %Product{} = product) do
    Map.update!(
      attrs,
      :metadata,
      &Map.put(&1, CartPacking.profile_key(), shipping_profile(product))
    )
  end

  defp shipping_profile(product) do
    CartPacking.profile(product, product_category(product))
  rescue
    error ->
      Logger.warning(
        "[Shop] shipping profile of #{product.uuid} unavailable: #{Exception.message(error)}"
      )

      %{"dims_mm" => nil, "default_weight_g" => nil}
  end

  # The category already on the product when it has one (a catalogue view-struct
  # is reloaded with its category), else one primary-key read of the legacy
  # table; a catalogue product never touches that table. The read runs in a
  # savepoint: it happens inside the add-to-cart transaction, and a failing
  # statement would otherwise poison that transaction (every later statement
  # fails) however carefully the error is rescued here.
  defp product_category(%Product{category: %Category{} = category}), do: category
  defp product_category(%Product{__meta__: %Ecto.Schema.Metadata{state: :built}}), do: nil

  defp product_category(%Product{category_uuid: uuid}) when is_binary(uuid) do
    Category
    |> where([c], c.uuid == ^uuid)
    |> select([c], struct(c, [:uuid, :metadata]))
    |> repo().one(mode: :savepoint)
  rescue
    _ -> nil
  end

  defp product_category(_product), do: nil

  # §12.2: the ONLY rate a line snapshot may use is the cart's OWN frozen
  # rate — never a fresh table lookup, and never `Currency.effective_rate/2`
  # recomputed here (that would silently un-freeze the cart on every add).
  # A cart already in its own base currency needs no conversion at all.
  # A cart with an unknown rate (NULL — the V185 backfill's honest
  # "unknown" for a foreign currency, or a currency the table no longer
  # knows) snapshots the base amount unchanged and says so once, rather
  # than inventing a number.
  defp snapshot_unit_price(%Cart{currency: same, base_currency: same}, amount), do: amount

  defp snapshot_unit_price(%Cart{exchange_rate: nil} = cart, amount) do
    require Logger

    Logger.warning(
      "[Shop] cart #{cart.uuid} in #{cart.currency} has no frozen rate; line snapshotted in base"
    )

    amount
  end

  # `rate: cart.exchange_rate` makes this the ONE call in the codebase
  # that freezes a rate rather than resolving one live (§12.2). A review
  # initially found that `present/3` still re-resolved its TARGET
  # currency via `resolve_display_currency/1` even with `:rate` given —
  # if `cart.currency` had since been disabled (no rate change, no
  # deletion, just disabled) while the cart sat open, that resolution
  # fell back to the base, `present/3` then saw `target.code ==
  # base.code`, and the frozen rate was silently discarded. Fixed
  # upstream, in `present/3` itself (`phoenix_kit_billing`
  # `feature/currency-e1`), not by a second conversion implementation
  # here — §12.1 requires `present/3` to remain the ONE place a base
  # amount becomes a display amount. See
  # `cart_fx_freeze_test.exs`'s "disabled currency" scenario for the
  # regression this call is now proven against.
  defp snapshot_unit_price(%Cart{} = cart, amount) do
    Currency.present(amount, cart.currency, rate: cart.exchange_rate)
  end

  defp put_selection_snapshot(attrs, nil), do: attrs

  defp put_selection_snapshot(attrs, selection),
    do: Map.update!(attrs, :metadata, &Map.put(&1, SelectedSpecs.metadata_key(), selection))

  defp add_product_with_specs_to_cart(
         cart,
         product,
         quantity,
         selected_specs,
         language,
         skip_validation,
         effects
       ) do
    result =
      repo().transaction(fn ->
        # Lock product row to prevent price/metadata changes during cart update
        locked_product = lock_or_reload_product(product, language)

        validate_locked_product_purchasable!(repo(), locked_product)
        validate_locked_specs!(locked_product, selected_specs, skip_validation)

        cart = lock_active_cart!(cart.uuid)

        # Calculate price with spec modifiers using locked product state
        calculated_price = calculate_product_price(locked_product, selected_specs)

        selection = SelectedSpecs.snapshot(locked_product, selected_specs)

        # Check if same product with same specs already in cart
        existing =
          find_cart_item_by_specs(
            cart.uuid,
            product_lookup_key(locked_product),
            selected_specs,
            not is_nil(selection)
          )

        item =
          case existing do
            nil ->
              # Create new item with specs and calculated price
              attrs =
                CartItem.from_product(locked_product, quantity,
                  language: language,
                  currency: cart.currency
                )
                |> Map.put(:cart_uuid, cart.uuid)
                |> Map.put(:unit_price, snapshot_unit_price(cart, calculated_price))
                |> Map.put(:base_unit_price, calculated_price)
                |> Map.update!(:compare_at_price, &(&1 && snapshot_unit_price(cart, &1)))
                |> put_shipping_profile(locked_product)
                |> Map.put(:selected_specs, selected_specs)
                |> put_selection_snapshot(selection)

              %CartItem{} |> CartItem.changeset(attrs) |> repo().insert!()

            item ->
              # Update quantity (price already frozen from first add)
              new_qty = add_quantity(item.quantity, quantity)
              item |> CartItem.changeset(%{quantity: new_qty}) |> repo().update!()
          end

        # Recalculate totals
        updated_cart = recalculate_cart_totals!(cart)
        {updated_cart, item}
      end)

    case result do
      {:ok, {updated_cart, item}} ->
        announce_item_added(updated_cart, item, product, effects)
        {:ok, updated_cart}

      {:error, {:invalid_specs, error}} ->
        error

      error ->
        error
    end
  end

  @doc """
  Re-freezes a cart's exchange rate at the currency table's CURRENT rate
  and re-snapshots every line at that new rate (§4.4) — the ONLY path
  that refreshes a non-empty cart's rate WITHIN its currency
  (`redenominate_cart/2` writes a rate too, but only together with a
  change of currency). A plain add/update never touches it (§12.2,
  `snapshot_unit_price/2`); this is the shopper's own EXPLICIT choice,
  offered by the checkout drift notice (`cart_rate_drift/1`) and never
  triggered automatically.

  Each line's `unit_price` is re-derived from its `base_unit_price`
  through the same `snapshot_unit_price/2` an add-to-cart uses
  (§12.1/§12.2), so a refreshed line is indistinguishable from one added
  fresh at the new rate. `compare_at_price` is NOT a base amount like
  `base_unit_price` — add-to-cart freezes it forward into the cart's
  currency at the SAME time as `unit_price` (§4.3.1) — so repricing it
  must first invert it back to base with `to_base/2` against the OLD
  (pre-reprice) cart, then reconvert with `snapshot_unit_price/2` at the
  new rate — the same to-base-and-back shape `calculate_shipping/3` uses
  for a base-currency threshold, just without the `from_base/2` half
  (that inverse belongs to `snapshot_unit_price/2` here, since a line's
  target IS the cart's own currency). Skipping the inversion and
  reconverting the already-converted figure directly would
  double-convert it.

  Runs in one transaction with the cart row locked, on the cart's FRESH
  state rather than the caller's struct (a LiveView's `@cart` can be many
  events old, and the `compare_at_price` inversion below depends on the
  rate the struct carries): `{:error, :no_base_price}` (rolled back, no
  partial reprice) if any line predates `base_unit_price` and has
  nothing to re-derive from; `{:error, :cart_not_active}` if the cart
  has since been converted or abandoned. `{:error, :currency_unavailable}`
  — same fail-safe boundary as `cart_rate_drift/1` — if the cart's
  currency is no longer usable (unknown, disabled, or a non-positive
  rate). The currency, and so the rate frozen, are those of the locked
  row: the caller's struct only names the cart. A cart still frozen against a previous base is
  first brought onto the current one through `rebase_cart/1`, whose
  errors pass through.
  """
  @spec refresh_cart_rate(Cart.t()) ::
          {:ok, Cart.t()}
          | {:error,
             :currency_unavailable
             | :no_base_price
             | :cart_base_unavailable
             | :cart_not_active
             | :cart_not_found}
  def refresh_cart_rate(%Cart{} = cart) do
    with {:ok, cart} <- rebase_cart(cart) do
      do_refresh_cart_rate(cart.uuid)
    end
  end

  # The cart's currency and the rate to freeze are taken from the LOCKED row:
  # the caller's struct only names the cart (a page opened on one currency can
  # ask for a refresh after the cart has been brought into another).
  defp do_refresh_cart_rate(cart_uuid) do
    result =
      repo().transaction(fn ->
        # Lock and reload: `to_base/2` below inverts every
        # `compare_at_price` with the rate on THIS struct, so it has to be
        # the row's current one, and the lock keeps a concurrent add from
        # snapshotting a line at the old rate while this reprices.
        cart = lock_active_cart!(cart_uuid)

        new_rate =
          case refreshed_rate(cart.currency) do
            {:ok, rate} -> rate
            {:error, reason} -> repo().rollback(reason)
          end

        items = CartItem |> where([i], i.cart_uuid == ^cart.uuid) |> repo().all()

        if Enum.any?(items, &is_nil(&1.base_unit_price)) do
          repo().rollback(:no_base_price)
        end

        # A struct copy only, never persisted itself — it exists so
        # `snapshot_unit_price/2` sees the NEW rate while every line is
        # re-derived, before the cart row itself is written below.
        repriced = %{cart | exchange_rate: new_rate}

        Enum.each(items, fn item ->
          # Unlike `unit_price`, `compare_at_price` is NOT re-derived from a
          # base column — add-to-cart freezes it forward into the cart's
          # currency at the same time as `unit_price` (§4.3.1), so what is
          # stored here is a DISPLAY-frame amount at the OLD rate. Invert it
          # back to base against the OLD `cart` first, then reconvert at
          # the new rate through the same `snapshot_unit_price/2` every
          # other frozen amount uses — reconverting it directly would
          # double-convert an already-converted figure.
          #
          # There is no `base_compare_at_price` column to re-derive from
          # exactly (that would need a migration, deliberately deferred —
          # the owner's call, not worth it for a crossed-out price), so
          # `to_base/2`'s 2-decimal rounding makes this round trip lossy:
          # a reprice CAN drift the displayed "was" price by a cent or
          # two against a fresh conversion from the product's own base
          # compare-at — pinned, with exact numbers, by `CartFxDriftTest`'s
          # "a single reprice on a lossy pair of rates" test (0.615 ->
          # 1.13 loses a cent); the drift-free common case is pinned
          # separately by its "two consecutive reprices on a drift-free
          # pair of rates" test. `unit_price` above has no such error —
          # it always re-derives from the exact `base_unit_price` — so
          # this never touches what is actually charged or totalled.
          attrs = %{
            unit_price: snapshot_unit_price(repriced, item.base_unit_price),
            compare_at_price:
              item.compare_at_price &&
                snapshot_unit_price(repriced, to_base(cart, item.compare_at_price))
          }

          item |> CartItem.changeset(attrs) |> repo().update!()
        end)

        cart
        |> Cart.totals_changeset(%{exchange_rate: new_rate})
        |> repo().update!()
        |> recalculate_cart_totals!()
      end)

    case result do
      {:ok, updated_cart} ->
        Events.broadcast_cart_updated(updated_cart)
        {:ok, updated_cart}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # The fail-safe boundary of a refresh, same as `cart_rate_drift/1`: a currency
  # the shop no longer prices in is refused rather than priced at a rate that is
  # not there.
  defp refreshed_rate(code) do
    with %Currency{enabled: true, exchange_rate: %Decimal{} = rate} = target <-
           Billing.get_currency_by_code(code),
         true <- Decimal.compare(rate, 0) == :gt,
         %Currency{} = base <- Billing.get_base_currency() do
      {:ok, Currency.effective_rate(target, base)}
    else
      _ -> {:error, :currency_unavailable}
    end
  end

  @doc """
  Brings an ACTIVE cart into another display currency, because a cart is paid
  in the currency of the site it is paid on: a signed-in shopper's cart is
  found by user on every domain, and nothing else moves its prices when the
  domain (and so the display currency) changes.

  The currency is replaced. The RATE is frozen while the cart stays in one
  currency, and every CHANGE of currency re-freezes it at the CURRENT rate: a
  EUR cart frozen at an old rate, opened on the USD domain and then on the EUR
  domain, comes back at today's rate and shows no drift notice. Following the
  request to another currency is what takes the rate; only the same currency
  keeps it. In one transaction with the cart row locked and reloaded (the
  caller's struct may be many events old):

    * the cart is first brought onto the current base through `rebase_cart/1`
      (its errors pass through);
    * `currency`, `base_currency` and the frozen `exchange_rate` are rewritten
      for `currency_code` at the CURRENT rate, the way `create_cart/1` would
      freeze them;
    * every line's `unit_price` is re-derived from its exact
      `base_unit_price` through the same `snapshot_unit_price/2` an
      add-to-cart uses, and its `currency` is rewritten. `compare_at_price`
      has no base column, so it is inverted to base with the OLD cart first
      and then re-snapshotted, exactly as `refresh_cart_rate/1` does it, and
      a stored `discount_amount` is carried through base the same way;
    * a stored carrier quote is dropped (it is an amount in the old currency;
      the shopper's destination and service choice stay, and the quote is
      asked for again);
    * totals and the shipping charge are recalculated.

  Charged amounts survive any number of round trips exactly (they come from
  `base_unit_price`). `compare_at_price` does not: it passes through the old
  currency's rounded amount and is rounded again in the new one. Into a plain
  2-decimal currency it can move by up to a cent per round trip (9.99 -> 6.14
  -> 9.98 at a rate of 0.615); into a currency with a rounding rule it moves by
  up to the rule's step (`charm_99`: 180.00 -> 162.99 -> 179.29 at 0.909091).
  A line whose `compare_at_price` does not end up above its `unit_price` loses
  it (`nil`): a struck-through price that is not higher is wrong to show.

  A cart already in `currency_code` is `{:ok, cart}`, the struct handed in,
  with no write; a stale struct whose row has meanwhile moved to
  `currency_code` is answered with the row, also without a write. An empty
  cart is brought over too.

  Errors leave the cart exactly as it was: `{:error, :currency_unavailable}`
  (unknown, disabled or non-positive rate; checked before anything is locked),
  `{:error, :no_base_price}` (a line has nothing to re-derive from),
  `{:error, :cart_not_active}` (the cart is converting, converted, merged or
  abandoned, judged on the locked row: a cart being paid is never touched),
  and the `rebase_cart/1` errors.
  """
  @spec redenominate_cart(Cart.t(), String.t() | nil) ::
          {:ok, Cart.t()}
          | {:error,
             :currency_unavailable
             | :no_base_price
             | :cart_not_active
             | :cart_base_unavailable
             | :cart_not_found}
  def redenominate_cart(%Cart{currency: code} = cart, code) when is_binary(code), do: {:ok, cart}

  def redenominate_cart(%Cart{status: status}, _currency_code) when status != "active",
    do: {:error, :cart_not_active}

  def redenominate_cart(%Cart{} = cart, currency_code) do
    with {:ok, target, base} <- redenomination_target(currency_code),
         {:ok, {change, updated}} <-
           repo().transaction(fn -> redenominate_under_lock!(cart.uuid, target, base) end) do
      if change == :changed, do: Events.broadcast_cart_updated(updated)
      {:ok, updated}
    end
  end

  defp redenominate_under_lock!(cart_uuid, %Currency{} = target, %Currency{} = base) do
    locked = lock_active_cart!(cart_uuid)

    if locked.currency == target.code do
      {:unchanged, repo().preload(locked, [:items, :shipping_method])}
    else
      {:changed, redenominate_locked!(locked, target, base)}
    end
  end

  # The same fail-safe boundary as `refresh_cart_rate/1`: a currency the shop
  # no longer prices in is refused rather than priced at a rate that is not
  # there.
  defp redenomination_target(code) when is_binary(code) do
    with %Currency{enabled: true, exchange_rate: %Decimal{} = rate} = target <-
           Billing.get_currency_by_code(code),
         true <- Decimal.compare(rate, 0) == :gt,
         %Currency{} = base <- Billing.get_base_currency() do
      {:ok, target, base}
    else
      _ -> {:error, :currency_unavailable}
    end
  end

  defp redenomination_target(_code), do: {:error, :currency_unavailable}

  defp redenominate_locked!(%Cart{} = locked, %Currency{} = target, %Currency{} = base) do
    # Onto the current base first, inside this transaction (the row is locked
    # already): the lines are re-derived from `base_unit_price`, which is only
    # meaningful in the shop's current base. The rebased cart is the OLD
    # frame the `compare_at_price` inversion below reads.
    old =
      case rebase_locked_cart(locked, base) do
        {:ok, _change, rebased} -> rebased
        {:error, reason} -> repo().rollback(reason)
      end

    items = old.items

    if Enum.any?(items, &is_nil(&1.base_unit_price)) do
      repo().rollback(:no_base_price)
    end

    new_rate = Currency.effective_rate(target, base)

    # A struct copy only, never persisted itself: `snapshot_unit_price/2`
    # must see the NEW currency and rate while each line is re-derived.
    renominated = %{
      old
      | currency: target.code,
        base_currency: base.code,
        exchange_rate: new_rate
    }

    Enum.each(items, fn item ->
      unit_price = snapshot_unit_price(renominated, item.base_unit_price)

      attrs = %{
        currency: target.code,
        unit_price: unit_price,
        compare_at_price:
          redenominated_compare_at(item.compare_at_price, old, renominated, unit_price)
      }

      item |> CartItem.changeset(attrs) |> repo().update!()
    end)

    # A stored carrier quote is an amount in the OLD currency: left in place it
    # keeps its request hash, so it would stay `:ok` while the charge falls
    # back to the method's static price. The destination stays.
    old = write_cart_metadata!(old, CartQuote.drop_quote(old.metadata || %{}))

    old
    |> Cart.totals_changeset(%{
      currency: target.code,
      base_currency: base.code,
      exchange_rate: new_rate,
      discount_amount: redenominate_discount(old, new_rate, target)
    })
    |> repo().update!()
    |> recalculate_cart_totals!(fx_refresh: false)
  end

  # `compare_at_price` has no base column: it goes to base through the old
  # cart's rounded amount and back through the new one's rounding. A result
  # that is not above the line's own price is not a markdown, so it is not
  # kept.
  defp redenominated_compare_at(nil, _old, _renominated, _unit_price), do: nil

  defp redenominated_compare_at(compare_at, old, renominated, unit_price) do
    converted = snapshot_unit_price(renominated, to_base(old, compare_at))
    if Decimal.compare(converted, unit_price) == :gt, do: converted
  end

  # A stored discount is a cart-currency amount like any other. Nothing in
  # this module writes one, but a host may: carry it through base so it is
  # not relabelled in the new currency.
  defp redenominate_discount(%Cart{discount_amount: %Decimal{} = amount} = old, rate, target) do
    if Decimal.compare(amount, 0) == :gt do
      amount
      |> then(&to_base(old, &1))
      |> Decimal.mult(rate)
      |> Decimal.round(target.decimal_places || 2)
    else
      amount
    end
  end

  defp redenominate_discount(%Cart{discount_amount: amount}, _rate, _target), do: amount

  @doc """
  The cart a page is about to show, in the REQUEST's display currency
  (`Billing.get_display_currency/0`, which the host sets per domain): a
  signed-in shopper's cart is found by user on every domain, and a cart is
  paid in the currency of the site it is paid on.

  A cart in another currency, empty or not, goes through `redenominate_cart/2`
  and its answer is returned as it is. A cart already in the request's
  currency keeps its frozen rate and is not written (§4.4), and neither is a
  cart that is not active (converting, converted, merged, abandoned), nor one
  asked for while no display currency resolves: all `{:ok, cart}`, the struct
  handed in.

  A request that names a currency the shop cannot price in (disabled, unknown,
  no usable rate) is shown in the base, but that is the fail-safe of the
  DISPLAY, not a request to move a cart: the cart is left as it is, in
  whatever currency it holds, and follows the request again when the currency
  comes back (a request that names no currency still means the base).

  The cart page and the checkout page call this on mount, through
  `Web.Helpers.cart_in_request_currency/2`. It is not called on every read.
  """
  @spec cart_in_request_currency(Cart.t()) :: {:ok, Cart.t()} | {:error, atom()}
  def cart_in_request_currency(%Cart{status: "active", currency: current} = cart) do
    case Billing.get_display_currency() do
      %Currency{code: code} when code != current ->
        if display_currency_fell_back?(code),
          do: {:ok, cart},
          else: redenominate_cart(cart, code)

      _same_or_unresolved ->
        {:ok, cart}
    end
  end

  def cart_in_request_currency(%Cart{} = cart), do: {:ok, cart}

  @doc false
  # Whether `redenominate_cart/2` could move a cart into `code`: a currency the
  # shop knows, has enabled and gives a positive rate. Checked before anything
  # is written.
  @spec pricing_currency?(term()) :: boolean()
  def pricing_currency?(code), do: match?({:ok, _target, _base}, redenomination_target(code))

  # The request named a currency and the display resolved to another one.
  defp display_currency_fell_back?(resolved_code) do
    case Currency.get_request_currency() do
      requested when is_binary(requested) -> String.upcase(requested) != resolved_code
      _no_request_currency -> false
    end
  end

  @doc """
  Brings a cart frozen against a PREVIOUS base currency onto the current
  one. `reprice_for_base_change/3` deliberately leaves carts alone (§4.9
  step 6), but a cart that outlives a base change is then frozen against
  a base the shop no longer prices in: a later add-to-cart would store a
  NEW-base `base_unit_price` next to OLD-base ones, and everything derived
  from that column — `refresh_cart_rate/1`, `cart_rate_drift/1`, the
  order's `base_total` — would silently mix bases. For a cart whose
  currency WAS the old base the unconverted new-base amount would simply
  be stored as the line price; for a cart in any other currency it would
  be converted at the OLD rate on top, a double conversion.

  A no-op (`{:ok, cart}`, the struct handed in) when the cart's
  `base_currency` is nil, already the current base, no base is configured,
  or the cart is no longer active (a converted or abandoned cart is a
  historical record). Otherwise, in one transaction with the cart row
  locked and reloaded:

    - every line's `base_unit_price` is multiplied into the new base and
      rounded to its `decimal_places`. The multiplier is read back from
      the currency table: after billing's renormalization the OLD base's
      row carries the RECIPROCAL of the multiplier it handed
      `reprice_for_base_change/3` (see `PhoenixKitBilling.change_base_currency/2`),
      so `1 / old_base.exchange_rate` is that multiplier again;
    - `compare_at_price` — a display-frame amount, not a base one (§4.3.1)
      — is inverted to the old base with the cart's OLD frozen rate first
      (`to_base/2`), then multiplied the same way;
    - both are re-snapshotted through `snapshot_unit_price/2` at the cart
      currency's CURRENT effective rate against the new base (`1` when the
      cart is in the new base itself, which makes the pass-through clauses
      apply);
    - the cart's `base_currency` and `exchange_rate` are rewritten and the
      totals recomputed.

  Run by `add_to_cart/4`, `refresh_cart_rate/1`, `merge_guest_cart/2` and
  `convert_cart_to_order/2` before they touch a cart, so nothing writes a
  mixed-base line; `cart_rate_drift/1` reports nothing for a stale cart
  rather than a figure against the wrong base.

  Returns `{:error, :cart_base_unavailable}` when the old base's row is
  gone or its rate unusable (nothing to derive the multiplier from),
  `{:error, :currency_unavailable}` when the cart's own currency no longer
  resolves to a usable rate, `{:error, :no_base_price}` (rolled back) when
  a line has no `base_unit_price` to rebase, and `{:error, :cart_not_active}`
  when the row was converted or abandoned between the read and the lock.
  """
  @spec rebase_cart(Cart.t()) ::
          {:ok, Cart.t()}
          | {:error,
             :cart_base_unavailable
             | :currency_unavailable
             | :no_base_price
             | :cart_not_active
             | :cart_not_found}
  def rebase_cart(%Cart{status: status} = cart) when status != "active", do: {:ok, cart}

  def rebase_cart(%Cart{} = cart) do
    case Billing.get_base_currency() do
      %Currency{} = new_base ->
        if cart_base_stale?(cart, new_base),
          do: do_rebase_cart(cart, new_base),
          else: {:ok, cart}

      _ ->
        {:ok, cart}
    end
  end

  # True when the cart froze a base currency and the shop's CURRENT base
  # is a different one. A nil frozen base (a cart from before the column
  # existed) or no configured base is "not stale": there is nothing to
  # rebase from, or to.
  defp cart_base_stale?(%Cart{base_currency: nil}, _base), do: false
  defp cart_base_stale?(%Cart{base_currency: frozen}, %Currency{code: code}), do: code != frozen
  defp cart_base_stale?(_cart, _base), do: false

  defp do_rebase_cart(%Cart{} = cart, %Currency{} = new_base) do
    result =
      repo().transaction(fn -> rebase_locked_cart(lock_active_cart!(cart.uuid), new_base) end)

    case result do
      {:ok, {:ok, :changed, rebased}} ->
        Events.broadcast_cart_updated(rebased)
        {:ok, rebased}

      {:ok, {:ok, :unchanged, current}} ->
        {:ok, current}

      {:ok, {:error, reason}} ->
        {:error, reason}

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp rebase_locked_cart(locked, new_base) do
    if cart_base_stale?(locked, new_base) do
      with {:ok, multiplier} <- rebase_multiplier(locked.base_currency),
           {:ok, new_rate} <- rebase_target_rate(locked.currency, new_base) do
        {:ok, :changed, rebase_lines!(locked, new_base, multiplier, new_rate)}
      end
    else
      {:ok, :unchanged, repo().preload(locked, [:items, :shipping_method])}
    end
  end

  # A direct row read rather than the cached `get_currency_by_code/1`: the
  # old base may since have been DISABLED, and its rate is still the only
  # record of the multiplier the reprice used.
  defp rebase_multiplier(old_base_code) do
    case repo().get_by(Currency, code: old_base_code) do
      %Currency{exchange_rate: %Decimal{} = rate} ->
        if Decimal.compare(rate, 0) == :gt,
          do: {:ok, Decimal.div(1, rate)},
          else: {:error, :cart_base_unavailable}

      _ ->
        {:error, :cart_base_unavailable}
    end
  end

  # The cart's currency IS the new base: rate 1, and `snapshot_unit_price/2`'s
  # same-currency pass-through applies once `base_currency` is rewritten.
  defp rebase_target_rate(code, %Currency{code: code}), do: {:ok, Decimal.new(1)}

  # A cart with no currency at all keeps its no-rate pass-through.
  defp rebase_target_rate(code, _new_base) when not is_binary(code), do: {:ok, nil}

  defp rebase_target_rate(code, %Currency{} = new_base) do
    with %Currency{enabled: true, exchange_rate: %Decimal{} = rate} = target <-
           Billing.get_currency_by_code(code),
         true <- Decimal.compare(rate, 0) == :gt do
      {:ok, Currency.effective_rate(target, new_base)}
    else
      _ -> {:error, :currency_unavailable}
    end
  end

  defp rebase_lines!(locked, new_base, multiplier, new_rate) do
    places = new_base.decimal_places || 2
    items = CartItem |> where([i], i.cart_uuid == ^locked.uuid) |> repo().all()

    if Enum.any?(items, &is_nil(&1.base_unit_price)) do
      repo().rollback(:no_base_price)
    end

    # A struct copy only, never persisted itself: `snapshot_unit_price/2`
    # must see the NEW base and rate while each line is re-derived —
    # its same-currency clause matches on `base_currency`, so a cart in
    # the new base has to read as such before the first line is
    # snapshotted.
    rebased = %{locked | base_currency: new_base.code, exchange_rate: new_rate}

    Enum.each(items, fn item ->
      new_base_unit = reprice_amount(item.base_unit_price, multiplier, places)

      # Same inversion `do_refresh_cart_rate/1` does, for the same
      # reason: there is no base compare-at column to re-derive from.
      new_base_compare =
        item.compare_at_price &&
          reprice_amount(to_base(locked, item.compare_at_price), multiplier, places)

      attrs = %{
        base_unit_price: new_base_unit,
        unit_price: snapshot_unit_price(rebased, new_base_unit),
        compare_at_price: new_base_compare && snapshot_unit_price(rebased, new_base_compare)
      }

      item |> CartItem.changeset(attrs) |> repo().update!()
    end)

    locked
    |> Cart.totals_changeset(%{base_currency: new_base.code, exchange_rate: new_rate})
    |> repo().update!()
    |> recalculate_cart_totals!()
  end

  # ============================================
  # SELECTED SPECS VALIDATION
  # ============================================

  defp maybe_validate_specs(_product, _specs, true), do: :ok

  # An EMPTY selection is validated too: it is exactly the one that
  # leaves every required option unchosen, and skipping it put a
  # 35.52 line with no colour into the cart for a product whose every
  # combination costs 67.52.
  defp maybe_validate_specs(product, selected_specs, _skip) do
    validate_selected_specs(product, selected_specs)
  end

  # Validate the same fresh product that supplies the price snapshot: a
  # mounted page may predate a required option or the removal of a value.
  defp validate_locked_specs!(product, selected_specs, skip_validation) do
    case maybe_validate_specs(product, selected_specs, skip_validation) do
      :ok -> :ok
      error -> repo().rollback({:invalid_specs, error})
    end
  end

  @doc """
  Validates selected_specs against product's option schema.

  Checks:
  - All spec keys exist in the option schema
  - All spec values are in allowed values list (if defined)
  - All required options have values

  ## Returns

  - `:ok` - All specs are valid
  - `{:error, :unknown_option_key, key}` - Key not in schema
  - `{:error, :invalid_option_value, %{key: key, value: value, allowed: list}}` - Value not allowed
  - `{:error, :missing_required_option, key}` - Required option not provided

  ## Examples

      iex> validate_selected_specs(product, %{"material" => "PETG"})
      :ok

      iex> validate_selected_specs(product, %{"material" => "Unobtainium"})
      {:error, :invalid_option_value, %{key: "material", value: "Unobtainium", allowed: ["PLA", "PETG"]}}
  """
  def validate_selected_specs(%Product{} = product, selected_specs) when is_map(selected_specs) do
    # Use full selectable specs (includes discovered options from metadata)
    # to match what the UI actually shows to users
    schema = Options.get_selectable_specs_for_product(product)

    # Build lookup map: key => option definition
    schema_map = Map.new(schema, fn opt -> {opt["key"], opt} end)

    # Check all provided keys exist and values are valid
    with :ok <- validate_spec_keys(selected_specs, schema_map),
         :ok <- validate_spec_values(selected_specs, schema_map) do
      validate_required_options(selected_specs, schema)
    end
  end

  def validate_selected_specs(_product, _specs), do: :ok

  # Validate that all provided keys exist in schema
  defp validate_spec_keys(selected_specs, schema_map) do
    invalid_key =
      Enum.find(Map.keys(selected_specs), fn key ->
        not Map.has_key?(schema_map, key)
      end)

    if invalid_key do
      {:error, :unknown_option_key, invalid_key}
    else
      :ok
    end
  end

  # Validate that all values are in allowed list (if options defined)
  defp validate_spec_values(selected_specs, schema_map) do
    invalid =
      Enum.find(selected_specs, fn {key, value} ->
        opt = Map.get(schema_map, key)
        allowed_values = opt["options"]

        # Only validate if options list is defined and non-empty
        if is_list(allowed_values) and allowed_values != [] do
          value not in allowed_values
        else
          false
        end
      end)

    case invalid do
      nil ->
        :ok

      {key, value} ->
        opt = Map.get(schema_map, key)
        {:error, :invalid_option_value, %{key: key, value: value, allowed: opt["options"]}}
    end
  end

  # Validate that all required options have values
  defp validate_required_options(selected_specs, schema) do
    missing =
      Enum.find(schema, fn opt ->
        required = opt["required"] == true
        key = opt["key"]

        required and not Map.has_key?(selected_specs, key)
      end)

    if missing do
      {:error, :missing_required_option, missing["key"]}
    else
      :ok
    end
  end

  @doc """
  Updates item quantity in cart. Raising it is refused as in `add_to_cart/4`.
  """
  def update_cart_item(%CartItem{} = item, 0), do: remove_from_cart(item)

  def update_cart_item(%CartItem{} = item, quantity) do
    with :ok <- validate_quantity(quantity) do
      do_update_cart_item(item, quantity)
    end
  end

  defp do_update_cart_item(item, quantity) do
    result =
      repo().transaction(fn ->
        cart = lock_active_cart!(item.cart_uuid)
        item = repo().get!(CartItem, item.uuid)

        # Re-read under the cart lock: an older, larger quantity must not make
        # an increase look like a decrease. Return a refusal without rolling
        # back, so API callers can continue their enclosing transaction.
        with :ok <- validate_stock_for_update(item, quantity) do
          updated_item =
            item
            |> CartItem.changeset(%{quantity: quantity})
            |> repo().update!()

          updated_cart = recalculate_cart_totals!(cart)
          {updated_cart, updated_item}
        end
      end)

    case result do
      {:ok, {:error, reason}} ->
        {:error, reason}

      {:ok, {updated_cart, updated_item}} ->
        Events.broadcast_quantity_updated(updated_cart, updated_item)
        {:ok, updated_cart}

      error ->
        error
    end
  end

  @doc """
  Removes item from cart.
  """
  def remove_from_cart(%CartItem{} = item) do
    item_uuid = item.uuid

    result =
      repo().transaction(fn ->
        cart = lock_active_cart!(item.cart_uuid)
        repo().delete!(item)

        recalculate_cart_totals!(cart)
      end)

    case result do
      {:ok, updated_cart} ->
        Events.broadcast_item_removed(updated_cart, item_uuid)
        {:ok, updated_cart}

      error ->
        error
    end
  end

  @doc """
  Clears all items from cart.
  """
  def clear_cart(%Cart{} = cart) do
    result =
      repo().transaction(fn ->
        cart = lock_active_cart!(cart.uuid)

        CartItem
        |> where([i], i.cart_uuid == ^cart.uuid)
        |> repo().delete_all()

        recalculate_cart_totals!(cart)
      end)

    case result do
      {:ok, updated_cart} ->
        Events.broadcast_cart_cleared(updated_cart)
        {:ok, updated_cart}

      error ->
        error
    end
  end

  @doc """
  Sets the shipping country for the cart.
  """
  def set_cart_shipping_country(%Cart{} = cart, country) do
    cart
    |> Cart.shipping_changeset(%{shipping_country: country})
    |> repo().update()
  end

  @doc """
  Clears the cart's shipping selection and recalculates totals.

  Used when the selected method stops being eligible for the cart as it is
  NOW (weight change, last physical line removed) — leaving it selected
  showed a zero-cost method the cart had outgrown and let checkout proceed
  to an inevitable conversion failure.

  The shipping destination and quote of a calculated method go with it.
  """
  def clear_cart_shipping(%Cart{} = cart) do
    result =
      repo().transaction(fn ->
        {_previous_uuid, stored} = lock_cart_shipping_state(cart.uuid)

        updated_cart =
          cart
          |> Cart.shipping_changeset(%{shipping_method_uuid: nil, shipping_amount: nil})
          |> repo().update!()
          |> reset_shipping_metadata(stored, CartQuote.drop_all(stored))

        recalculate_cart_totals!(updated_cart)
      end)

    case result do
      {:ok, updated_cart} ->
        Events.broadcast_shipping_selected(updated_cart)
        {:ok, updated_cart}

      error ->
        error
    end
  end

  @doc """
  Sets shipping method for cart.

  The quote of a calculated method never carries over to another method. The
  destination and the service the shopper chose do only when the new method
  has the same provider, default and allowed services (a destination picked
  for one carrier or service means nothing to another).
  """
  def set_cart_shipping(%Cart{} = cart, %ShippingMethod{} = method, country) do
    # This initial value is immediately overwritten by `recalculate_cart_totals!/1`
    # below (which does the real, from_base-converted calculation via
    # `calculate_shipping/3`) — converting the subtotal here is for
    # consistency with every other threshold comparison, not because this
    # particular number survives.
    shipping_cost =
      ShippingMethod.calculate_cost(method, to_base(cart, cart.subtotal || Decimal.new("0")))

    result =
      repo().transaction(fn ->
        {previous_uuid, stored} = lock_cart_shipping_state(cart.uuid)

        updated_cart =
          cart
          |> Cart.shipping_changeset(%{
            shipping_method_uuid: method.uuid,
            shipping_country: country,
            shipping_amount: shipping_cost
          })
          |> repo().update!()
          |> reset_shipping_metadata(
            stored,
            method_switch_metadata(stored, previous_uuid, method)
          )

        recalculate_cart_totals!(updated_cart)
      end)

    case result do
      {:ok, updated_cart} ->
        Events.broadcast_shipping_selected(updated_cart)
        {:ok, updated_cart}

      error ->
        error
    end
  end

  @doc """
  Re-prices a cart whose selected shipping method was switched to
  pay-on-delivery after the cart picked it.

  The cart keeps the `shipping_amount` it was charged when the method was
  selected, and nothing recalculates it until the cart changes, so the
  storefront would show "Paid on delivery" beside a total that still
  includes the old fee. The cart and checkout pages call this on mount: a
  cart whose method is pay-on-delivery but whose stored amount is not 0 is
  recalculated under the cart row lock (refused once the cart is no longer
  active, e.g. mid-conversion). Any other cart comes back unchanged, with no
  write.
  """
  @spec refresh_pay_on_delivery_shipping(Cart.t()) :: {:ok, Cart.t()} | {:error, term()}
  def refresh_pay_on_delivery_shipping(%Cart{} = cart) do
    if stale_pay_on_delivery_shipping?(cart) do
      result =
        repo().transaction(fn ->
          cart.uuid
          |> lock_active_cart!()
          |> recalculate_cart_totals!()
        end)

      case result do
        {:ok, updated_cart} ->
          Events.broadcast_cart_updated(updated_cart)
          {:ok, updated_cart}

        error ->
          error
      end
    else
      {:ok, cart}
    end
  end

  defp stale_pay_on_delivery_shipping?(%Cart{
         shipping_method_uuid: uuid,
         shipping_method: %ShippingMethod{uuid: uuid} = method,
         shipping_amount: amount
       })
       when not is_nil(uuid) and not is_nil(amount) do
    # The method's own price must be 0 too: a row flagged around the
    # changeset (SQL, an import) still charges its price, so recalculating
    # would store the same amount again on every page view.
    ShippingMethod.pay_on_delivery?(method) and Decimal.eq?(method.price || 0, 0) and
      not Decimal.eq?(amount, 0)
  end

  defp stale_pay_on_delivery_shipping?(_cart), do: false

  @doc """
  Sets payment option for cart.
  """
  def set_cart_payment_option(%Cart{} = cart, option) when is_map(option) do
    result =
      cart
      |> Cart.payment_changeset(%{
        payment_option_uuid: option.uuid
      })
      |> repo().update()

    case result do
      {:ok, updated_cart} ->
        Events.broadcast_payment_selected(updated_cart)
        {:ok, updated_cart}

      error ->
        error
    end
  end

  def set_cart_payment_option(%Cart{} = cart, payment_option_uuid)
      when is_binary(payment_option_uuid) do
    case Billing.get_payment_option(payment_option_uuid) do
      nil ->
        {:error, :payment_option_not_found}

      option ->
        set_cart_payment_option(cart, option)
    end
  end

  def set_cart_payment_option(%Cart{} = cart, nil) do
    result =
      cart
      |> Cart.payment_changeset(%{payment_option_uuid: nil})
      |> repo().update()

    case result do
      {:ok, updated_cart} ->
        Events.broadcast_payment_selected(updated_cart)
        {:ok, updated_cart}

      error ->
        error
    end
  end

  @doc """
  Auto-selects payment option if only one is available.

  If cart already has a payment option selected, does nothing.
  If only one option is available, selects it.
  """
  def auto_select_payment_option(%Cart{} = cart, payment_options) do
    cond do
      # Already has payment option selected
      not is_nil(cart.payment_option_uuid) ->
        {:ok, cart}

      # No options available
      payment_options == [] ->
        {:ok, cart}

      # Only one option available - auto-select it
      length(payment_options) == 1 ->
        option = hd(payment_options)
        set_cart_payment_option(cart, option)

      # Multiple options - user must choose
      true ->
        {:ok, cart}
    end
  end

  @doc """
  Auto-selects the cheapest available shipping method for a cart.

  If cart already has a shipping method selected, does nothing.
  If only one method is available, selects it.
  If multiple methods are available, selects the cheapest one. A
  pay-on-delivery method (`ShippingMethod.pay_on_delivery?/1`) is ranked
  with the unpriced methods - its 0 is what the shop charges, not what the
  buyer pays the carrier - so it is picked only when no priced or free
  method is available.
  """
  def auto_select_shipping_method(%Cart{} = cart, shipping_methods) do
    cond do
      # Already has shipping method selected
      not is_nil(cart.shipping_method_uuid) ->
        {:ok, cart}

      # No items in cart
      cart.items == [] or is_nil(cart.items) ->
        {:ok, cart}

      # Digital-only carts don't get a method auto-selected
      not cart_requires_shipping?(cart) ->
        {:ok, cart}

      # No shipping methods available
      shipping_methods == [] ->
        {:ok, cart}

      # One or more methods available - select cheapest
      true ->
        # `find_cheapest_shipping_method/2` ranks by `free_above_amount`/
        # `price`, both base-currency (§4.7) — rank on the cart's subtotal
        # converted to base, same as every other threshold comparison.
        base_subtotal = to_base(cart, cart.subtotal || Decimal.new("0"))
        cheapest = find_cheapest_shipping_method(shipping_methods, base_subtotal)
        set_cart_shipping(cart, cheapest, nil)
    end
  end

  defp find_cheapest_shipping_method(methods, subtotal) do
    subtotal = subtotal || Decimal.new("0")

    # Enum.min_by on %Decimal{} structs compares by ERLANG TERM ORDER, not
    # value: `9.99` (coef 999, exp -2) sorts above `10` (coef 10, exp 0),
    # so the auto-selection could pick the more expensive method and charge
    # the customer for it. Same class as the price-range bug fixed in
    # Options - compare with Decimal.compare/2.
    methods
    |> Enum.min_by(
      fn method ->
        cond do
          # Its 0 is what the SHOP charges; the buyer still pays the carrier
          # an amount nobody here knows, so it is no cheaper than a priced
          # method - rank it with the unpriced ones.
          ShippingMethod.pay_on_delivery?(method) -> Decimal.new("999999")
          ShippingMethod.free_for?(method, subtotal) -> Decimal.new("0")
          # A carrier-priced method's `price` is only the fallback; what the
          # carrier asks for this cart is unknown until it is quoted, so it
          # ranks with the unpriced ones. (Auto-selection only runs while no
          # method is selected, so no quote can exist yet.)
          ShippingMethod.calculated?(method) -> Decimal.new("999999")
          true -> method.price || Decimal.new("999999")
        end
      end,
      &(Decimal.compare(&1, &2) != :gt)
    )
  end

  # ============================================
  # CALCULATED SHIPPING: DESTINATION AND QUOTE
  # ============================================

  @doc """
  Where the cart's calculated shipping goes (`cart.metadata["shipping_destination"]`),
  or `nil` when none was set.
  """
  @spec cart_shipping_destination(Cart.t()) :: Destination.t() | nil
  def cart_shipping_destination(%Cart{metadata: metadata}), do: CartQuote.destination(metadata)

  @doc """
  Sets (or, with `nil`, removes) the destination of the cart's calculated
  shipping, drops the stored quote - it was for another destination - and
  recalculates the totals. A nonempty destination also records the service
  in effect, so changing the method's default cannot reinterpret that place
  as belonging to another service.

  Takes a `PhoenixKitEcommerce.Shipping.Destination` or its map form. The
  carrier is not asked here; see `quote_cart_shipping/2`.

  A destination with text over 255 characters, or an `extra` of more than 20
  keys or with nested values, is refused (see
  `PhoenixKitEcommerce.Shipping.CartQuote.sanitize_destination/1`).

  Returns `{:ok, cart}` (reloaded, with items), or `{:error, reason}`
  (`:invalid_destination`, `:cart_not_active`, `:cart_not_found`).
  """
  @spec set_cart_shipping_destination(Cart.t(), Destination.t() | map() | nil) ::
          {:ok, Cart.t()} | {:error, term()}
  def set_cart_shipping_destination(%Cart{} = cart, destination) do
    case cast_shipping_destination(destination) do
      {:ok, destination} -> store_shipping_destination(cart, destination, :manual)
      :error -> {:error, :invalid_destination}
    end
  end

  @doc false
  def update_suggested_shipping_city(%Cart{} = cart, locality) do
    destination = if locality, do: %Destination{locality: locality}

    case cast_shipping_destination(destination) do
      {:ok, destination} -> store_shipping_destination(cart, destination, :suggestion)
      :error -> {:error, :invalid_destination}
    end
  end

  defp store_shipping_destination(cart, destination, origin) do
    result =
      repo().transaction(fn ->
        locked = lock_active_cart!(cart.uuid)

        if origin == :suggestion and not suggestion_current?(cart, locked, destination),
          do: repo().rollback(:invalid_destination)

        metadata =
          (locked.metadata || %{})
          |> CartQuote.put_destination(destination)
          |> CartQuote.drop_quote()
          |> remember_destination_service(locked)

        metadata =
          if origin == :suggestion and not is_nil(destination),
            do: CartQuote.mark_suggested(metadata),
            else: metadata

        locked
        |> write_cart_metadata!(metadata)
        |> recalculate_cart_totals!()
      end)

    broadcast_shipping_change(result)
  end

  defp suggestion_current?(cart, locked, destination) do
    previous = cart_shipping_destination(locked)

    replaceable? =
      if is_nil(destination),
        do: CartQuote.suggested?(locked.metadata) and previous == cart_shipping_destination(cart),
        else: CartQuote.empty_destination?(previous)

    replaceable? and locked.shipping_country == cart.shipping_country and
      locked.shipping_method_uuid == cart.shipping_method_uuid and
      CartQuote.service(locked.metadata) == CartQuote.service(cart.metadata)
  end

  # A place belongs to the service in effect when it was picked, including
  # the default. This also replaces a choice the method no longer allows.
  defp remember_destination_service(metadata, %Cart{} = cart) do
    with %Destination{} <- CartQuote.destination(metadata),
         %ShippingMethod{} = method <- cart_selected_method(cart),
         true <- ShippingMethod.calculated?(method) do
      CartQuote.put_service(metadata, effective_service_key(cart, method))
    else
      _ -> metadata
    end
  end

  @doc """
  The key of the service that prices and delivers the cart's calculated
  shipping: the one the shopper chose when the method still allows it, else
  the default service of the method. `nil` for a cart without a calculated
  method.
  """
  @spec cart_shipping_service_key(Cart.t()) :: String.t() | nil
  def cart_shipping_service_key(%Cart{} = cart) do
    case cart_selected_method(cart) do
      nil -> nil
      method -> if ShippingMethod.calculated?(method), do: effective_service_key(cart, method)
    end
  end

  defp effective_service_key(%Cart{metadata: metadata}, method) do
    config = ShippingMethod.shipping_config(method)
    chosen = CartQuote.service(metadata)

    if chosen in config.services, do: chosen, else: config.service
  end

  # A removed service falls back to the default. A legacy destination without
  # a recorded service also needs confirmation: its historical default cannot
  # be inferred from the method as it is now.
  defp stale_service_choice?(%Cart{metadata: metadata}, method) do
    case CartQuote.service(metadata) do
      nil -> not CartQuote.empty_destination?(CartQuote.destination(metadata))
      chosen -> chosen not in ShippingMethod.shipping_config(method).services
    end
  end

  @doc """
  The shopper chooses the service of the cart's calculated method among those
  the method allows (and the provider offers for the country of the cart).

  The stored quote is dropped (it was for another service) and the totals are
  recalculated. The destination stays where it means the same to the new
  service, otherwise only its locality does (see
  `PhoenixKitEcommerce.Shipping.CartQuote.carry_destination/3`). Choosing the
  service that is already in effect changes nothing and tells nobody, unless
  the cart stores no choice yet and the service is the method's default: then
  the choice is stored and the change is announced. The
  carrier is not asked here (see `quote_cart_shipping/2`), but the provider's
  service list is read inside the transaction, under the cart lock, like the
  checks of the destination (it is cached and bounded by a short timeout).

  Returns `{:ok, cart}` (reloaded, with items), or `{:error, reason}`:
  `:no_method`, `:not_calculated`, `:unknown_service` (not allowed, or not
  offered by the provider), `:cart_not_active`, `:cart_not_found`, or the
  reason the provider's services could not be listed (`:unsupported_destination`
  for a country it does not serve, a timeout...).
  """
  @spec set_cart_shipping_service(Cart.t(), String.t()) :: {:ok, Cart.t()} | {:error, term()}
  def set_cart_shipping_service(%Cart{} = cart, key) when is_binary(key) do
    case repo().transaction(fn -> store_shipping_service(cart.uuid, key) end) do
      {:ok, {true, updated_cart}} -> broadcast_shipping_change({:ok, updated_cart})
      {:ok, {false, unchanged_cart}} -> {:ok, unchanged_cart}
      error -> error
    end
  end

  # `{changed?, cart}`, inside the transaction.
  defp store_shipping_service(cart_uuid, key) do
    locked =
      cart_uuid
      |> lock_active_cart!()
      |> repo().preload([:items, :shipping_method], force: true)

    case choose_shipping_service(locked, key) do
      {:ok, metadata} ->
        if metadata == (locked.metadata || %{}),
          do: {false, locked},
          else: {true, locked |> write_cart_metadata!(metadata) |> recalculate_cart_totals!()}

      {:error, reason} ->
        repo().rollback(reason)
    end
  end

  # `{:ok, metadata}` of the locked cart with the service chosen.
  defp choose_shipping_service(cart, key) do
    method = cart_selected_method(cart)

    with :ok <- check_calculated_method(method),
         {:ok, offered} <- allowed_shipping_services(method, cart.shipping_country),
         %ShippingService{} = service <-
           Enum.find(offered, &(&1.key == key)) || {:error, :unknown_service} do
      {:ok, service_chosen_metadata(cart, method, offered, service)}
    end
  end

  defp check_calculated_method(nil), do: {:error, :no_method}

  defp check_calculated_method(method),
    do: if(ShippingMethod.calculated?(method), do: :ok, else: {:error, :not_calculated})

  defp service_chosen_metadata(cart, method, offered, %ShippingService{key: key} = service) do
    metadata = cart.metadata || %{}
    current_key = effective_service_key(cart, method)
    stale? = stale_service_choice?(cart, method)

    cond do
      CartQuote.service(metadata) == key ->
        metadata

      key == current_key and not stale? ->
        CartQuote.put_service(metadata, key)

      true ->
        # A choice the method no longer allows is a service the destination was
        # not picked for either.
        current = if stale?, do: nil, else: Enum.find(offered, &(&1.key == current_key))

        destination =
          metadata |> CartQuote.destination() |> CartQuote.carry_destination(current, service)

        metadata
        |> CartQuote.put_service(key)
        |> CartQuote.put_destination(destination)
        |> CartQuote.drop_quote()
    end
  end

  # The services of the method the provider offers for the country, in the
  # provider's order. A provider that lists some of them only with credentials
  # is asked again with them.
  defp allowed_shipping_services(method, country) do
    allowed = ShippingMethod.shipping_config(method).services

    with {:ok, offered} <- offered_without_credentials(method, country) do
      {:ok, only_allowed(complete_offer(method, country, allowed, offered), allowed)}
    end
  end

  defp complete_offer(method, country, allowed, offered) do
    if all_offered?(allowed, offered) or not credentialed_provider?(method) do
      offered
    else
      case offered_with_credentials(method, country) do
        {:ok, more} -> more
        {:error, _reason} -> offered
      end
    end
  end

  defp all_offered?(allowed, offered),
    do: Enum.all?(allowed, fn key -> Enum.any?(offered, &(&1.key == key)) end)

  defp credentialed_provider?(method) do
    provider = Shipping.context(method, credentials: nil).provider
    not is_nil(provider) and function_exported?(provider, :integration, 0)
  end

  defp only_allowed(offered, allowed), do: Enum.filter(offered, &(&1.key in allowed))

  defp offered_with_credentials(method, country) do
    method
    |> Shipping.context(country: country, timeout: @shipping_lookup_timeout)
    |> Shipping.services()
  end

  defp offered_without_credentials(method, country) do
    method
    |> Shipping.context(credentials: nil, country: country, timeout: @shipping_lookup_timeout)
    |> Shipping.services()
  end

  defp cast_shipping_destination(%Destination{} = destination),
    do: CartQuote.sanitize_destination(destination)

  defp cast_shipping_destination(%{} = map),
    do: map |> Destination.from_map() |> CartQuote.sanitize_destination()

  defp cast_shipping_destination(nil), do: {:ok, nil}
  defp cast_shipping_destination(_other), do: :error

  @doc """
  The request that prices the shipping of this cart:

    * service and origin - from the configuration of the selected method
    * destination - `cart_shipping_destination/1`
    * parcels - `cart_parcels/1`
    * declared value - the subtotal in the BASE currency
    * COD amount - the same sum when the payment option of the cart has the
      code `"cod"`, else `nil`
    * currency - the base currency of the cart

  Errors: `:no_method` (no method selected), `:not_calculated` (the method has
  a fixed price), `:not_needed` (nothing in the cart ships) and
  `:needs_destination` (the service needs a pickup point or an address that is
  missing, or the provider refuses the one given, or the chosen pickup point
  cannot take the parcels of the cart: its weight, size or value limits).
  `{:unavailable, reason}`
  says the kind of destination the service takes cannot be determined: the
  provider is not configured any more or does not list the service (reason
  `"unknown_provider"`, `"unknown_service"`), or cannot list its services
  right now. Nothing can be priced or ordered then.
  """
  @spec build_cart_rate_request(Cart.t()) ::
          {:ok, RateRequest.t()}
          | {:error,
             :no_method
             | :not_calculated
             | :not_needed
             | :needs_destination
             | {:unavailable, String.t()}}
  def build_cart_rate_request(%Cart{} = cart) do
    method = cart_selected_method(cart)

    with {:ok, request} <- shipping_rate_request(cart, method, cart_items_loaded(cart)),
         :ok <- check_shipping_destination(method, request) do
      {:ok, request}
    else
      {:error, {:needs_destination, _reason}} -> {:error, :needs_destination}
      other -> other
    end
  end

  @doc """
  Asks the carrier for the price of the cart's shipping and stores the answer
  in `cart.metadata["shipping_quote"]`, then recalculates the totals.

  The carrier is called OUTSIDE any transaction. Afterwards the cart is locked
  and reloaded, and the answer is stored only if the request built from the
  cart as it is now has the same `PhoenixKitEcommerce.Shipping.request_hash/1`;
  otherwise nothing is written and the result is `{:error, :stale}`.

  The stored status is `"ok"` for an answer, `"unavailable"` when the carrier
  says the method cannot serve this cart (a business error, see
  `PhoenixKitEcommerce.Shipping.business_error?/1`) and `"fallback"` for any
  other failure: the price of the method is charged and flagged.

  Options: `:locale` for the carrier's texts, and `:context_opts` passed to
  `PhoenixKitEcommerce.Shipping.context/2` (`:req_options`, `:timeout`...).

  Errors of `build_cart_rate_request/1`, `:stale`, `:cart_not_found` and
  `:cart_not_active` (the carrier is not asked for a cart that is not active).
  """
  @spec quote_cart_shipping(Cart.t(), keyword()) :: {:ok, Cart.t()} | {:error, term()}
  def quote_cart_shipping(%Cart{} = cart, opts \\ []) when is_list(opts) do
    with %Cart{} = fresh <- get_cart(cart.uuid) || {:error, :cart_not_found},
         :ok <- if(fresh.status == "active", do: :ok, else: {:error, :cart_not_active}),
         {:ok, request} <- build_cart_rate_request(fresh) do
      method = cart_selected_method(fresh)
      context = Shipping.context(method, shipping_context_options(request, opts))
      answer = Shipping.quote(context, request)

      persist_cart_quote(
        fresh.uuid,
        Shipping.request_hash(request),
        CartQuote.provider(method),
        answer
      )
    end
  end

  defp shipping_context_options(
         %RateRequest{currency: currency, country: country, service: service},
         opts
       ) do
    locale = if opts[:locale], do: [locale: opts[:locale]], else: []

    context_opts =
      opts |> Keyword.get(:context_opts, []) |> Keyword.drop([:currency, :country, :service])

    # The currency, the country and the service of the request always win:
    # the quote is read in the one and asked for the other.
    [currency: currency, country: country, service: service] ++ context_opts ++ locale
  end

  defp persist_cart_quote(cart_uuid, request_hash, provider, answer) do
    result =
      repo().transaction(fn ->
        locked =
          cart_uuid
          |> lock_active_cart!()
          |> repo().preload([:items, :shipping_method], force: true)

        method = cart_selected_method(locked)

        # The hash does not name the provider: an answer that was on its way
        # while the method was switched to another provider is not the new
        # one's price.
        if cart_request_hash(locked) == request_hash and CartQuote.provider(method) == provider do
          currencies = [cart_base_currency(locked), locked.currency]
          entry = CartQuote.entry(request_hash, answer, method, currencies)
          metadata = Map.put(locked.metadata || %{}, CartQuote.quote_key(), entry)

          locked |> write_cart_metadata!(metadata) |> recalculate_cart_totals!()
        else
          repo().rollback(:stale)
        end
      end)

    broadcast_shipping_change(result)
  end

  # The hash of the request for the cart as it is, `nil` if nothing is to be
  # priced.
  defp cart_request_hash(cart) do
    case shipping_rate_request(cart, cart_selected_method(cart), cart_items_loaded(cart)) do
      {:ok, request} -> Shipping.request_hash(request)
      {:error, _reason} -> nil
    end
  end

  @doc """
  Where the calculated shipping of the cart stands:

    * `:not_needed` - nothing ships, no method is selected, or its price is fixed
    * `:needs_destination` - the service needs a pickup point or an address
      that is missing (or that the provider refuses: its
      `validate_destination/3`, or a quote answered with
      `:invalid_destination`)
    * `:missing` - no quote yet (`quote_cart_shipping/2`)
    * `:stale` - the quote was asked for a different cart, destination,
      payment or method configuration
    * `:unavailable` - the carrier cannot serve this cart
    * `:ok` - the carrier's price is in effect
    * `:fallback` - the carrier could not be reached, the price of the method
      is in effect
  """
  @spec shipping_quote_status(Cart.t()) ::
          :not_needed | :needs_destination | :missing | :stale | :unavailable | :ok | :fallback
  def shipping_quote_status(%Cart{} = cart) do
    {status, _stored, _reason} =
      cart_quote_state(cart, cart_selected_method(cart), cart_items_loaded(cart))

    status
  end

  @doc """
  The stored quote of the cart, `%{status: :ok | :fallback | :unavailable,
  quote: Quote.t() | nil, reason: String.t() | nil}`, or `nil` when there is
  none or it no longer matches the cart (see `shipping_quote_status/1`).

  An `:unavailable` entry is worked out, not stored, when the method cannot
  serve the cart at all (the provider or its service is gone, the provider
  does not deliver to the country of the cart): it has no quote and a reason.
  """
  @spec cart_shipping_quote(Cart.t()) ::
          %{
            status: :ok | :fallback | :unavailable,
            quote: Quote.t() | nil,
            reason: String.t() | nil
          }
          | nil
  def cart_shipping_quote(%Cart{} = cart) do
    case cart_quote_state(cart, cart_selected_method(cart), cart_items_loaded(cart)) do
      {_status, %{} = stored, _reason} -> Map.take(stored, [:status, :quote, :reason])
      {_status, nil, _reason} -> nil
    end
  end

  @doc """
  Whether checkout has to wait for the shipping: the status of
  `shipping_quote_status/1` is `:needs_destination`, `:missing`, `:stale` or
  `:unavailable`.
  """
  @spec shipping_quote_blocks_checkout?(Cart.t()) :: boolean()
  def shipping_quote_blocks_checkout?(%Cart{} = cart) do
    shipping_quote_status(cart) in @blocking_shipping_statuses
  end

  # `{status, stored, reason}`; `stored` is the stored entry only when it is
  # current, `reason` says why a `:needs_destination` is one (`"point_limits"`:
  # the chosen pickup point cannot take the parcels; `"invalid_destination"`:
  # the carrier's quote refused it) and is `nil` otherwise.
  defp cart_quote_state(cart, method, items, service_lookup \\ nil) do
    with {:ok, request} <- shipping_rate_request(cart, method, items),
         service_result = lookup_shipping_service(service_lookup, method, request),
         :ok <- check_destination(service_result, request) do
      stored_quote_state(
        CartQuote.stored(cart.metadata),
        request,
        method,
        destination_kind(service_result)
      )
    else
      {:error, :needs_destination} ->
        {:needs_destination, nil, nil}

      {:error, {:needs_destination, reason}} ->
        {:needs_destination, nil, reason}

      {:error, {:unavailable, reason}} ->
        {:unavailable, %{status: :unavailable, quote: nil, reason: reason}, nil}

      {:error, _not_needed} ->
        {:not_needed, nil, nil}
    end
  end

  defp stored_quote_state(nil, _request, _method, _kind), do: {:missing, nil, nil}

  # A carrier that refused the destination itself (`:invalid_destination`)
  # asks for another one, when the service takes one the shopper can change
  # (a pickup point, an address); for any other service it is the method
  # that cannot serve the cart.
  defp stored_quote_state(stored, request, method, kind) do
    cond do
      not stored_quote_current?(stored, request, method) -> {:stale, nil, nil}
      refused_destination?(stored, kind) -> {:needs_destination, nil, "invalid_destination"}
      true -> {stored.status, stored, nil}
    end
  end

  defp refused_destination?(%{status: :unavailable, reason: "invalid_destination"}, kind)
       when kind in [:pickup_point, :address],
       do: true

  defp refused_destination?(_stored, _kind), do: false

  defp destination_kind({:ok, %ShippingService{destination: kind}, _context}), do: kind
  defp destination_kind(_service_result), do: nil

  # Asked for this very request, of the provider that prices the method now,
  # and not too long ago.
  defp stored_quote_current?(stored, request, method) do
    stored.request_hash == Shipping.request_hash(request) and
      stored.provider == CartQuote.provider(method) and not CartQuote.expired?(stored)
  end

  # The request for the cart as `items` say it is; no validation of the
  # destination (that needs the provider, see `check_shipping_destination/2`).
  defp shipping_rate_request(cart, method, items) do
    cond do
      is_nil(method) -> {:error, :no_method}
      not ShippingMethod.calculated?(method) -> {:error, :not_calculated}
      not items_require_shipping?(items) -> {:error, :not_needed}
      true -> {:ok, cart_rate_request(cart, method, items)}
    end
  end

  defp cart_rate_request(cart, method, items) do
    config = ShippingMethod.shipping_config(method)
    declared_value = items_base_subtotal(cart, items)

    %RateRequest{
      service: effective_service_key(cart, method),
      origin: config.settings,
      destination: request_destination(cart, method),
      parcels: pack_parcels(items),
      declared_value: declared_value,
      cod_amount: if(cart_cash_on_delivery?(cart), do: declared_value),
      currency: cart_base_currency(cart),
      country: ShippingCodec.country(cart.shipping_country)
    }
  end

  # The place picked for a service the method no longer allows means nothing to
  # the default service the cart fell back to: only the locality is kept, so the
  # shopper is asked again.
  defp request_destination(cart, method),
    do: destination_in_effect(cart, method) || %Destination{}

  defp destination_in_effect(cart, method) do
    destination = cart_shipping_destination(cart)

    if stale_service_choice?(cart, method),
      do: CartQuote.locality_only(destination),
      else: destination
  end

  # The exact base amount of the lines (their own `base_unit_price`), not the
  # display subtotal taken back through the rate: that one is off by a cent
  # now and then, and this is what the carrier insures and collects.
  defp items_base_subtotal(cart, items) do
    Enum.reduce(items, Decimal.new("0"), fn
      %CartItem{base_unit_price: %Decimal{}} = item, acc ->
        Decimal.add(acc, base_line_amount(item, cart.exchange_rate))

      item, acc ->
        Decimal.add(acc, to_base(cart, item.line_total || Decimal.new("0")))
    end)
  end

  defp cart_base_currency(%Cart{base_currency: code}) when is_binary(code), do: code

  defp cart_base_currency(%Cart{}) do
    case Billing.get_base_currency() do
      %Currency{code: code} -> code
      _ -> nil
    end
  end

  # The universal billing code of the cash-on-delivery payment option.
  defp cart_cash_on_delivery?(%Cart{payment_option_uuid: nil}), do: false

  defp cart_cash_on_delivery?(%Cart{payment_option_uuid: uuid}) do
    match?(%{code: "cod"}, Billing.get_payment_option(uuid))
  rescue
    _ -> false
  end

  defp cart_selected_method(%Cart{shipping_method_uuid: nil}), do: nil

  defp cart_selected_method(%Cart{
         shipping_method_uuid: uuid,
         shipping_method: %ShippingMethod{uuid: uuid} = method
       }),
       do: method

  defp cart_selected_method(%Cart{shipping_method_uuid: uuid}),
    do: repo().get_by(ShippingMethod, uuid: uuid)

  # A service that needs a pickup point or an address needs one the provider
  # accepts. `services/1` and `validate_destination/3` are pure by contract
  # (they run from render paths and under the cart lock), cached or cheap,
  # and asked with a short timeout and no credentials - unless the provider
  # does not list the service without them (a keyed carrier API), when the
  # lookup is repeated once with the real ones.
  #
  # When the kind of destination cannot be determined (the provider is gone
  # or cannot list its services right now) the cart is `:unavailable` rather
  # than let through: with no destination an order could not be delivered.
  #
  # A pickup point that is chosen must also take THIS cart: the limits it
  # declares (weight, size, declared value) hold now, not only when the
  # points were listed. The cart may have grown since.
  defp check_shipping_destination(method, request),
    do: check_destination(lookup_shipping_service(nil, method, request), request)

  # The services are looked up for the country of the request: a provider that
  # does not deliver there has none, and the cart is `:unavailable`.
  defp lookup_shipping_service(nil, method, request),
    do: shipping_service(method, request.country, request.service)

  defp lookup_shipping_service(lookup, method, _request), do: lookup.(method)

  defp check_destination(service_result, %RateRequest{} = request) do
    case service_result do
      {:ok, nil, _context} ->
        :ok

      {:ok, %ShippingService{destination: kind} = service, context}
      when kind in [:pickup_point, :address] ->
        check_given_destination(kind, service, context, request)

      {:ok, _service, _context} ->
        :ok

      {:error, reason} ->
        {:error, {:unavailable, CartQuote.error_reason(reason)}}
    end
  end

  defp check_given_destination(kind, service, context, request) do
    destination = request.destination

    cond do
      CartQuote.incomplete?(kind, destination) ->
        {:error, :needs_destination}

      kind == :pickup_point and not point_fits_request?(destination, request) ->
        {:error, {:needs_destination, "point_limits"}}

      Shipping.validate_destination(context, destination, service) != :ok ->
        {:error, :needs_destination}

      true ->
        :ok
    end
  end

  defp point_fits_request?(%Destination{pickup_point: point}, request),
    do: Shipping.fits_point?(point, request.parcels, request.declared_value)

  # `{:ok, service | nil, context}` (`nil`: the provider has no services to
  # choose from) or `{:error, reason}`. `service` is the key of the service in
  # effect for the cart.
  defp shipping_service(method, country, service) do
    context =
      Shipping.context(method,
        credentials: nil,
        country: country,
        service: service,
        timeout: @shipping_lookup_timeout
      )

    case find_shipping_service(context) do
      {:error, :unknown_service} = error ->
        if function_exported?(context.provider, :integration, 0) do
          context =
            Shipping.context(method,
              country: country,
              service: service,
              timeout: @shipping_lookup_timeout
            )

          find_shipping_service(context)
        else
          error
        end

      result ->
        result
    end
  end

  defp find_shipping_service(context) do
    case Shipping.services(context) do
      {:ok, []} ->
        {:ok, nil, context}

      {:ok, services} ->
        case Enum.find(services, &(&1.key == context.service)) do
          nil -> {:error, :unknown_service}
          service -> {:ok, service, context}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  # The amount a current "ok" quote makes the cart pay, in the cart's
  # currency: `{:ok, amount}`, or `:none` when the method-price path applies
  # (not a calculated method, no quote, a stale or non-"ok" one, or a quote
  # in a currency the cart cannot convert from).
  defp quoted_shipping_amount(cart, method, items, base_subtotal) do
    with true <- ShippingMethod.calculated?(method),
         %{status: :ok, quote: %Quote{} = quote} = stored <- CartQuote.stored(cart.metadata),
         {:ok, request} <- shipping_rate_request(cart, method, items),
         true <- stored_quote_current?(stored, request, method) do
      quote_final_amount(cart, method, quote, base_subtotal)
    else
      _ -> :none
    end
  end

  defp quote_final_amount(cart, method, quote, base_subtotal) do
    method
    |> ShippingMethod.shipping_config()
    |> Pricing.final_amount(quote, method, base_subtotal, quote_places(quote.currency, cart))
    |> quote_amount_to_cart_currency(quote.currency, cart)
  end

  # `Pricing` settles a marked-up amount once, on the places of the currency
  # it is in: a base-currency quote on the base's (JPY: none), any other on cents.
  defp quote_places(currency, cart) do
    if is_nil(currency) or currency == cart.base_currency, do: base_decimal_places(), else: 2
  end

  defp quote_amount_to_cart_currency(amount, currency, cart) do
    cond do
      is_nil(currency) or currency == cart.base_currency ->
        {:ok, from_base(amount, cart)}

      currency == cart.currency ->
        {:ok, amount}

      true ->
        :none
    end
  end

  # What the carrier itself would charge, as far as it can be put in the
  # cart's currency (else in the quote's own).
  defp quote_estimate(%Quote{} = quote, cart) do
    raw = Pricing.carrier_estimate(quote)
    convert = &quote_amount_to_cart_currency(&1, raw.currency, cart)

    {amount, cod_fee, currency} =
      with {:ok, amount} <- convert.(raw.amount),
           {:ok, cod_fee} <- if(raw.cod_fee, do: convert.(raw.cod_fee), else: {:ok, nil}) do
        {amount, cod_fee, cart.currency}
      else
        :none -> {raw.amount, raw.cod_fee, raw.currency}
      end

    %{amount: amount, cod_fee: cod_fee, currency: currency, eta: quote.eta, source: quote.source}
  end

  defp lock_cart_shipping_state(cart_uuid) do
    Cart
    |> where([c], c.uuid == ^cart_uuid)
    |> lock("FOR UPDATE")
    |> select([c], {c.shipping_method_uuid, c.metadata})
    |> repo().one()
    |> case do
      {method_uuid, metadata} -> {method_uuid, metadata || %{}}
      nil -> {nil, %{}}
    end
  end

  # What the metadata keeps after the method changed from `previous_uuid` to
  # `method`: nothing of the old quote, and the destination and the service
  # the shopper chose only if the new method goes through the same provider
  # and offers the same default and allowed services.
  defp method_switch_metadata(metadata, previous_uuid, %ShippingMethod{} = method) do
    cond do
      not CartQuote.any?(metadata) or previous_uuid == method.uuid -> metadata
      same_shipping_services?(previous_uuid, method) -> CartQuote.drop_quote(metadata)
      true -> CartQuote.drop_all(metadata)
    end
  end

  defp same_shipping_services?(nil, _method), do: true

  defp same_shipping_services?(previous_uuid, method) do
    case repo().get_by(ShippingMethod, uuid: previous_uuid) do
      nil ->
        true

      previous ->
        shipping_services_key(previous) == shipping_services_key(method)
    end
  end

  defp shipping_services_key(method) do
    config = ShippingMethod.shipping_config(method)
    {config.provider, config.service, config.services}
  end

  # The cart comes back with the metadata of the row as it is now, not the
  # one the caller's struct was loaded with.
  defp reset_shipping_metadata(cart, stored, next) when stored == next,
    do: %{cart | metadata: stored}

  defp reset_shipping_metadata(cart, stored, next),
    do: write_cart_metadata!(%{cart | metadata: stored}, next)

  defp write_cart_metadata!(%Cart{metadata: metadata} = cart, metadata), do: cart

  defp write_cart_metadata!(%Cart{} = cart, metadata) do
    case cart |> Cart.changeset(%{metadata: metadata}) |> repo().update() do
      {:ok, updated} -> updated
      {:error, changeset} -> repo().rollback(changeset)
    end
  end

  defp broadcast_shipping_change({:ok, updated_cart} = result) do
    Events.broadcast_shipping_selected(updated_cart)
    result
  end

  defp broadcast_shipping_change(error), do: error

  @doc """
  Merges guest cart into user cart after login.
  Accepts a user struct or user_uuid (string).
  """
  def merge_guest_cart(session_id, %{uuid: user_uuid}) do
    do_merge_guest_cart(session_id, user_uuid)
  end

  def merge_guest_cart(session_id, user_uuid) when is_binary(user_uuid) do
    do_merge_guest_cart(session_id, user_uuid)
  end

  defp do_merge_guest_cart(session_id, user_uuid) do
    guest_cart = find_active_cart(session_id: session_id)
    user_cart = find_active_cart(user_uuid: user_uuid)

    case {guest_cart, user_cart} do
      {nil, _} ->
        {:ok, user_cart}

      {guest, nil} ->
        # Convert guest cart to user cart
        guest
        |> Cart.changeset(%{
          user_uuid: user_uuid,
          session_id: nil,
          expires_at: nil
        })
        |> repo().update()

      {guest, user} ->
        # Both carts onto the CURRENT base first: a line restamped through
        # its `base_unit_price` below is only meaningful when both sides
        # agree on which base that column is in.
        with {:ok, guest} <- rebase_cart(guest),
             {:ok, user} <- rebase_cart(user) do
          do_merge_guest_cart_items(guest, user)
        end
    end
  end

  defp do_merge_guest_cart_items(guest, user) do
    repo().transaction(fn ->
      # Both cart rows locked, in uuid order like `CartMove`, and the guest's
      # lines read again under the lock. The structs were read without one,
      # and the same guest cart has other consumers: a cross-domain handoff
      # (`CartMove`) that empties it and marks it `merged`, or a second
      # sign-in of the same browser. Copying the stale `guest.items` put the
      # lines in both carts. A guest cart that is no longer active has been
      # dealt with already; nothing is copied.
      {guest, user} = lock_merge_pair!(guest, user)

      if guest.status == "active" do
        merge_locked_guest_items(guest, user)
      else
        repo().get_by!(Cart, uuid: user.uuid) |> repo().preload([:items, :shipping_method])
      end
    end)
  end

  defp lock_merge_pair!(guest, user) do
    locked =
      Cart
      |> where([c], c.uuid in ^[guest.uuid, user.uuid])
      |> order_by([c], asc: c.uuid)
      |> lock("FOR UPDATE")
      |> repo().all()
      |> Map.new(&{&1.uuid, &1})

    case {Map.get(locked, guest.uuid), Map.get(locked, user.uuid)} do
      {%Cart{} = locked_guest, %Cart{status: "active"} = locked_user} ->
        {repo().preload(locked_guest, :items), locked_user}

      {_guest, %Cart{}} ->
        repo().rollback(:cart_not_active)

      _missing ->
        repo().rollback(:cart_not_found)
    end
  end

  defp merge_locked_guest_items(guest, user) do
    Enum.each(guest.items, fn item ->
      merge_cart_item(user, item, guest)
    end)

    guest
    |> Cart.status_changeset("merged", %{merged_into_cart_uuid: user.uuid})
    |> repo().update!()

    recalculate_cart_totals!(user)

    repo().get_by!(Cart, uuid: user.uuid)
    |> repo().preload([:items, :shipping_method])
  end

  defp merge_cart_item(user_cart, item, guest_cart) do
    existing =
      find_cart_item_by_specs(
        user_cart.uuid,
        cart_item_lookup_key(item),
        item.selected_specs || %{},
        SelectedSpecs.keyed?(item)
      )

    case existing do
      nil ->
        attrs =
          Map.from_struct(item)
          |> Map.drop([
            :__meta__,
            :id,
            :uuid,
            :cart,
            :product,
            :inserted_at,
            :updated_at,
            :line_total
          ])
          |> Map.put(:cart_uuid, user_cart.uuid)
          |> restamp_line_into_cart(item, guest_cart, user_cart)

        %CartItem{}
        |> CartItem.changeset(attrs)
        |> repo().insert!()

      existing_item ->
        new_qty = add_quantity(existing_item.quantity, item.quantity)
        existing_item |> CartItem.changeset(%{quantity: new_qty}) |> repo().update!()
    end
  end

  # Guest and user carts freeze independently (often on different domains).
  # Copying display `unit_price` across those frames mixed currencies in
  # the surviving cart — and, even in the SAME currency, mixed rates: two
  # EUR carts frozen a week apart carry different `exchange_rate`s, so a
  # verbatim copy lands a line priced at a rate the user cart never froze.
  # Copy verbatim only when currency AND frozen rate agree; otherwise
  # convert through the guest line's base amount and re-snapshot at the
  # user cart's frozen rate. Same-SKU matches keep the user line's
  # already-frozen price and only bump quantity.
  defp restamp_line_into_cart(attrs, item, guest_cart, user_cart) do
    if item.currency == user_cart.currency and
         same_frozen_rate?(guest_cart.exchange_rate, user_cart.exchange_rate) do
      attrs
    else
      base_unit = item.base_unit_price || to_base(guest_cart, item.unit_price)

      attrs
      |> Map.put(:currency, user_cart.currency)
      |> Map.put(:unit_price, snapshot_unit_price(user_cart, base_unit))
      |> Map.put(:base_unit_price, base_unit)
      |> Map.put(
        :compare_at_price,
        restamp_compare_at(guest_cart, user_cart, item.compare_at_price)
      )
    end
  end

  defp same_frozen_rate?(nil, nil), do: true
  defp same_frozen_rate?(%Decimal{} = a, %Decimal{} = b), do: Decimal.equal?(a, b)
  defp same_frozen_rate?(_guest_rate, _user_rate), do: false

  defp restamp_compare_at(_guest_cart, _user_cart, nil), do: nil

  defp restamp_compare_at(guest_cart, user_cart, compare) do
    snapshot_unit_price(user_cart, to_base(guest_cart, compare))
  end

  @doc """
  Moves every line of `source` into `target`, an active cart of the same
  shopper (or of the shopper the source is handed to), and ends `source` as
  `merged` into `target` (`merged_into_cart_uuid`).

  ## Ownership

  This function does not know whose carts they are. The CALLER must have
  settled that the shopper may hand `source` over and that `target` is theirs:
  the checkout claim holds a redeemed token for an API cart, the cross-domain
  handoff holds the uuid of a guest cart. Nothing here checks identity
  by default, so a caller that passes a cart it has not established is
  moving somebody else's lines. For the one check that can be made here, pass
  `guest_source: true`: judged on the LOCKED row (the caller's read may be many
  events old), the source must be active, have no user, not be an API cart and
  hold lines (`{:error, :not_a_guest_cart}`, `{:error, :cart_empty}`).

  Each line goes through the normal `add_to_cart/4` path, so it is re-read and
  re-validated (the product is still on sale, its options are still offered,
  stock, the quantity ceiling) and priced at the TARGET cart's currency and
  frozen rate and the product's CURRENT price. The line keeps its quantity and
  options and nothing else: the price it was added at is not carried over, so
  the lines of a USD cart land in a EUR cart in EUR. A product the target
  already holds adds up to that line, which keeps its own price, up to the
  ceiling.

  A line that cannot be added is skipped and named, and the rest goes on:
  `%{product_uuid: uuid | nil, name: title, reason: reason}` with `reason` one
  of `:not_found` (gone, hidden or no longer carted), `:not_on_sale`,
  `:invalid_options`, `:quantity_cap` (the target holds it at the ceiling),
  `:insufficient_stock`, or what `add_to_cart/4` refuses for good
  (`:currency_mismatch`, `:shop_disabled`, `:cart_base_unavailable`,
  `:currency_unavailable`). Lines go in in product-uuid order.

  Returns `{:ok, target, %{moved: n, skipped: [...]}}`, `target` as it stands
  afterwards, `moved` the number of lines that went in (a capped one counts).
  An empty source moves nothing and is merged. Calling it again for a source
  that was merged into this same target moves nothing and changes nothing
  (`{:ok, target, %{moved: 0, skipped: []}}`).

  Refusals leave both carts as they were: `{:error, :same_cart}`,
  `{:error, :cart_not_active}` (either cart, judged on the locked rows, a
  source merged into another cart included), `{:error, :cart_not_found}`,
  `{:error, :not_a_guest_cart}` and `{:error, :cart_empty}` (`guest_source:
  true`), and `{:error, :busy}` (a deadlock, or an answer of `add_to_cart/4`
  that is not this line's own: nothing was moved and the call can be repeated).

  ## Events

  With a transaction of its own (called outside one) the move sends no
  per-line `{:item_added, ...}` event: once it has committed it sends ONE
  `{:cart_updated, cart}` for the target and one for the source, as each
  stands, and nothing at all when nothing changed or the move was refused or
  rolled back, so no tab is told of a line that was never saved. Called
  inside a caller's transaction (the checkout claim does) the move cannot know
  when it commits: it sends nothing of its own and `add_to_cart/4` announces
  each line as it goes in, as it always has, so a later rollback of the
  caller can leave other tabs showing lines that were not saved. That is the
  limit, kept for the claim; the caller that cares announces after its own
  commit.

  Everything runs in one transaction (it joins the caller's). The identity locks
  of both carts are taken first, in one order for every caller: the user keys
  sorted, then the session keys sorted (`lock_cart_identity!/2`), then both
  cart rows in uuid order. A caller that already holds a cart row and then
  calls this must itself add in a fixed order and rescue `deadlock_detected`,
  as `API.Claims` does.

  ## Options

    * `:language` - the language of the shopper's page: products are re-read in
      it and the lines' titles snapshotted in it (as for `add_to_cart/4`).
    * `:via` - `:assistant` keeps `add_to_cart/4` from sending its per-line
      "item added" notification, for a move the shopper did not make line by
      line. Default `nil`.
    * `:guest_source` - `true` makes the source a guest cart or a refusal, see
      "Ownership". Default `false`.
    * `:keep_skipped` - `true` is for a move that must not lose lines (the
      handoff): what moved leaves the source, what could not move STAYS in it,
      and the source is `merged` only when nothing is left; otherwise it stays
      active with the remaining lines and its totals recalculated, so a later
      call can try them again. The part of a capped line that did not fit stays
      too and is reported as skipped (`:quantity_cap`) next to the moved line.
      Default `false` (the claim): every line is moved or dropped and the source
      is merged with its lines kept as a record.
    * `:max_quantity` - the most units of one product and option choice the
      target may hold after the move. Default is the cart line's own ceiling
      (`CartItem.max_quantity/0`, what the storefront accepts). The checkout
      claim passes the cart API's lower cap (`API.CartWriter.max_quantity/0`),
      so an agent cart cannot land more than the API allows; the handoff does
      not, so a storefront quantity above that cap moves in full. A value above
      the cart ceiling, or one that is not a positive integer, is the cart
      ceiling.
  """
  @spec move_cart_lines(Cart.t(), Cart.t(), keyword()) ::
          {:ok, Cart.t(),
           %{
             moved: non_neg_integer(),
             skipped: [%{product_uuid: String.t() | nil, name: String.t(), reason: atom()}]
           }}
          | {:error,
             :same_cart
             | :cart_not_active
             | :cart_not_found
             | :not_a_guest_cart
             | :cart_empty
             | :busy}
  def move_cart_lines(%Cart{} = source, %Cart{} = target, opts \\ []) when is_list(opts),
    do: PhoenixKitEcommerce.CartMove.move(source, target, opts)

  @doc """
  Cross-domain handoff, source side: what a visitor carries to another domain
  of the same shop (the shopper switches language, lands on the domain that
  serves it, and keeps their cart).

  Core's `PhoenixKit.Handoff` calls this, and `handoff_apply/2`, on the module
  it has registered for `module_key/0` (this one), found with
  `function_exported?/3`: they are the optional `PhoenixKit.Module` callbacks
  `handoff_snapshot/1` and `handoff_apply/2`.

  `context` is what core builds, `%{user_uuid: uuid | nil, session: map,
  cookies: map}`: `session` the request's Plug session (string keys),
  `cookies` its raw cookies. The visitor's shop session id is read from, in
  order, `:shop_session_id` (a plain-map caller may name it outright), the
  SIGNED `shop_session_id` cookie (verified with the host endpoint's
  `secret_key_base`, as `Web.Plugs.ShopSession` verifies it) and
  `session["shop_session_id"]` (the plug mirrors the id there). An unsigned
  cookie value is never an identity, and an `api:` session is a cart token, not
  a browser. String keys work as well as atoms.

  The answer is `nil` when there is nothing to carry, else a JSON-safe map core
  stores and hands back to `handoff_apply/2` on the target domain:

    * a signed-in account: always `nil`. Their cart is found by user on every
      domain, and the cart and checkout pages bring it into the domain's
      currency when they open it (`redenominate_cart/2`);
    * a guest with no active cart, or an empty one: `nil`;
    * a guest with a non-empty ACTIVE cart: `%{"cart_uuid" => uuid}`.

  Reads only, and never raises: anything that is not a context, a malformed
  `user_uuid` included, answers `nil`.
  """
  @spec handoff_snapshot(term()) :: %{String.t() => String.t()} | nil
  @impl PhoenixKit.Module
  def handoff_snapshot(context), do: PhoenixKitEcommerce.CartHandoff.snapshot(context)

  @doc """
  Cross-domain handoff, target side: applies what `handoff_snapshot/1` took, in
  the request that redeems the handoff (core calls it, with the same
  provisions as `handoff_snapshot/1`, only for a payload that has an entry for
  this module).

  `context` is what core builds, `%{user_uuid: uuid | nil, session: map,
  cookies: map, host: binary, locale: binary | nil}` (the same plain keys
  work: `:shop_session_id`, `:currency`, `:language`). `payload` is what
  `handoff_snapshot/1` returned. The answer is always `{:ok, report}`, never an
  error and never a raise: the caller is a redirect endpoint and does not
  branch on failures. `report` is `%{moved: n, skipped: [...]}` as
  `move_cart_lines/3` reports it, and only when there is something to say
  also:

    * `notices` - translated, shopper-facing lines for the flash, in the
      catalogue of `locale` (the process locale is left alone): one for the
      lines that came along, counted as `moved` counts them (one per product
      and option choice, whatever its quantity; plural-aware), and one naming
      the products that did not, each with a short reason;
    * `cookies` - `[{"shop_session_id", id, opts}]`, for a guest who had no
      shop session on this domain: `id` is minted exactly as the shop plug
      mints it and `opts` are the plug's cookie options (signed, 30 days,
      `same_site: "Lax"`, `http_only`, `secure`), so the browser's next request
      finds the cart. A guest who has a session (in the session map or in a
      verified signed cookie) keeps it and gets no cookie. Nothing is minted,
      and no cart is left under a minted id, when nothing was moved into it.
      Core sets each with `Plug.Conn.put_resp_cookie/4`.

  A browser that sent the `shop_session_id` cookie while the host endpoint or
  its `secret_key_base` cannot be found is not given a new identity: the cookie
  cannot be judged and may be the browser's own cart, so nothing is moved or
  minted (`{:ok, %{moved: 0, skipped: []}}`, the source stays) and one warning
  names the cause. A cookie that fails verification with the secret at hand
  (unsigned, forged, expired) is no session, as before.

  The payload names a guest cart by uuid. It is adopted only if it is ACTIVE,
  has NO user, is not an API cart, has lines and is not the target's own cart:
  a payload is data, so a cart that belongs to a user, was converted, merged
  or abandoned, or is being paid is never touched. That is judged again on the
  locked row (`move_cart_lines/3`, `guest_source: true`), because the first
  read may be many events old. The shopper's cart on this domain (by user when
  `user_uuid` is set, else by the session id) is found or created under the
  identity lock and the lines move into it in ITS currency, re-priced at the
  current price, quantities and options kept. The quantity ceiling is the cart
  line's own, not the cart API's lower cap, so a storefront quantity above
  that cap moves in full.

  The currency: the plain-map `:currency` if given, else none. Core's context
  names no currency (only `host` and `locale`), Billing has no way to ask for
  the currency of a host (the request's display currency lives in the request
  process, which is not the process core runs this in), and it is never guessed
  from `host` or `locale`. So under core an existing target cart keeps the
  currency it has, and a new one is made in the base currency; the cart page
  and the checkout page bring it into the domain's currency when the shopper
  opens them (`redenominate_cart/2`). A caller that does know the currency
  passes `:currency`; one that runs in a request process with a display
  currency set gets that currency for a new cart, as `create_cart/1` gives it.
  A currency the shop does not price in moves nothing.

  A line that cannot be moved STAYS in the guest's cart (`move_cart_lines/3`,
  `keep_skipped: true`): that cart is `merged` only when nothing is left in it,
  else it stays active with its totals recalculated, and the next handoff
  tries the rest again. `skipped` names them. An eligible cart that cannot be
  carried at all (an unusable currency, a deadlock) is kept whole and reported
  as `%{moved: 0, skipped: [every line, with the reason]}`. An unknown, invalid
  or ineligible payload, and any context that names no usable account, is
  `{:ok, %{moved: 0, skipped: []}}`. Applying the same payload again moves
  nothing.
  """
  @spec handoff_apply(term(), term()) ::
          {:ok,
           %{
             required(:moved) => non_neg_integer(),
             required(:skipped) => [
               %{product_uuid: String.t() | nil, name: String.t(), reason: atom()}
             ],
             optional(:notices) => [String.t()],
             optional(:cookies) => [{String.t(), String.t(), keyword()}]
           }}
  @impl PhoenixKit.Module
  def handoff_apply(context, payload),
    do: PhoenixKitEcommerce.CartHandoff.apply_payload(context, payload)

  @doc """
  Lists carts with filters for admin.
  """
  def list_carts_with_count(opts \\ []) do
    page = Keyword.get(opts, :page, 1)
    per_page = Keyword.get(opts, :per_page, 25)
    offset = (page - 1) * per_page
    status = Keyword.get(opts, :status)
    search = Keyword.get(opts, :search)

    base_query = Cart

    base_query =
      if status && status != "" do
        where(base_query, [c], c.status == ^status)
      else
        base_query
      end

    base_query =
      if search && search != "" do
        search_term = search_like_pattern(search)

        base_query
        |> join(:left, [c], u in assoc(c, :user))
        |> where([c, u], ilike(u.email, ^search_term) or c.session_id == ^search)
      else
        base_query
      end

    total = repo().aggregate(base_query, :count)

    carts =
      base_query
      |> order_by([c], desc: c.updated_at)
      |> limit(^per_page)
      |> offset(^offset)
      |> preload([:user, :items])
      |> repo().all()

    {carts, total}
  end

  @doc """
  Marks abandoned carts (no activity for X days).
  """
  def mark_abandoned_carts(days \\ 7) do
    threshold = UtilsDate.utc_now() |> DateTime.add(-days, :day)

    {count, _} =
      Cart
      |> where([c], c.status == "active")
      |> where([c], c.updated_at < ^threshold)
      |> repo().update_all(set: [status: "abandoned"])

    {:ok, count}
  end

  @doc """
  Expires old guest carts.
  """
  def expire_old_carts do
    now = UtilsDate.utc_now()

    {count, _} =
      Cart
      |> where([c], c.status == "active")
      |> where([c], not is_nil(c.expires_at))
      |> where([c], c.expires_at < ^now)
      |> repo().update_all(set: [status: "expired"])

    {:ok, count}
  end

  @doc """
  Counts active carts.
  """
  def count_active_carts do
    Cart
    |> where([c], c.status == "active")
    |> repo().aggregate(:count)
  rescue
    _ -> 0
  end

  # ============================================
  # CHECKOUT / ORDER CONVERSION
  # ============================================

  @doc """
  Converts a cart to a Billing.Order.

  Takes an active cart with items and creates an Order with:
  - All cart items as line_items
  - Shipping as additional line item (if selected)
  - Billing profile snapshot (from profile_uuid or direct billing_data)
  - Cart marked as "converted"

  For guest checkout (no user_uuid on cart), `guest_account_mode/0` decides:
  - `:always` - an unconfirmed guest user (`Auth.create_guest_user/1`, or the
    guest's own earlier one) and the account confirmation email
  - `:opt_in` - with `create_account: true`, the same account and core's
    sign-in link instead of the confirmation; otherwise no user at all
    (`user_uuid: nil`, the email on the billing snapshot) and no account email
  - Order remains in "pending" status

  ## Options

  - `billing_profile_uuid: uuid` - Use existing billing profile (for logged-in users)
  - `billing_data: map` - Use direct billing data (for guest checkout)
  - `user_uuid: uuid` - The logged-in user placing the order, when the cart is
    still a guest cart (it is adopted by that user). Without it the order is a
    guest checkout and a guest user is created from `billing_data`.
  - `create_account: true` - A guest asks for an account. Honoured only while
    `guest_account_choice?/0`; under `shop_guest_account_mode: "opt_in"` a
    guest order without it gets no account and no account email.
  - `ip_address: string` - The buyer's IP address, for core's per-IP limit
    on the sign-in link a `create_account` order sends.
  - `save_billing_profile: true` - With `billing_data`, also save those details
    as a billing profile of the `:user_uuid` user, in the same transaction, and
    reference it from the order instead of a snapshot. Billing makes a user's
    first profile their default. Ignored for guests, without `billing_data`,
    and when `billing_profile_uuid` is given.
  - `language: code` - The language the buyer is checking out in (the page's).
    The confirmation notification links to the order page in it; without one
    (a worker, a script) the link is in the site's primary language.

  ## Returns

  - `{:ok, order}` - Order created successfully
  - `{:error, :cart_not_active}` - Cart is not active
  - `{:error, :cart_empty}` - Cart has no items
  - `{:error, :no_shipping_method}` - No shipping method selected
  - `{:error, :shipping_quote_required}` - The shipping method is calculated by
    a carrier and its quote is missing, stale or unavailable, or the
    destination is not set (see `shipping_quote_blocks_checkout?/1`)
  - `{:error, :email_already_registered}` - Under `shop_guest_account_mode:
    "always"`, the guest email belongs to an account guest checkout does not own
  - `{:error, {:insufficient_stock, lines}}` - Stock tracking is in force and
    stock does not cover these lines (`:name`, `:requested`, `:available`)
  - `{:error, {:billing_incomplete, missing}}` - The billing details lack what
    the order needs; `missing` lists the fields (`"name"`, the address fields,
    `"country"`, and `"phone"` while `shop_require_phone_at_checkout` is on)
  - `{:error, {:billing_profile_invalid, changeset}}` - `save_billing_profile: true`
    was requested and the entered details do not make a valid billing profile
  - `{:error, changeset}` - Validation errors
  """
  def convert_cart_to_order(%Cart{} = cart, opts) when is_list(opts) do
    # Onto the current base BEFORE the conversion transaction (its own
    # transaction, committed first): the order's `base_currency`,
    # `exchange_rate` and `base_total` are frozen from the cart below, and
    # a cart still frozen against a previous base would stamp the order
    # with a base the shop no longer prices in.
    case rebase_cart(get_cart!(cart.uuid)) do
      {:ok, cart} -> do_convert_cart_to_order(cart, opts)
      {:error, _reason} = error -> error
    end
  end

  defp do_convert_cart_to_order(%Cart{} = cart, opts) do
    # Wrap entire conversion in a transaction to ensure atomicity
    # If any step fails after order creation, the order is rolled back
    repo().transaction(fn ->
      # Use atomic status transition to prevent double-conversion on double-click
      # This atomically changes status from "active" to "converting" and fails
      # if another request already started conversion
      with :ok <- validate_shop_enabled(),
           :ok <- validate_cart_convertible(cart),
           {:ok, cart} <- try_lock_cart_for_conversion(cart),
           # AGAIN on the locked, reloaded cart - contents only. Another tab
           # can add a physical line (or empty the cart) between the pre-lock
           # read and the lock; without this a cart that gained a shippable
           # line converts with shipping_method_uuid still nil, i.e. physical
           # goods shipped for free. The STATUS check is deliberately not
           # repeated: the lock has already flipped it to "converting", and
           # winning that flip is what proves it was active.
           :ok <- validate_cart_contents(cart),
           # AFTER the cart lock, on locked product rows: an archive racing
           # the pre-transaction validation window cannot slip a
           # no-longer-active product into the order.
           :ok <- validate_line_products_active(cart),
           :ok <- validate_line_stock(cart),
           :ok <- validate_payment_option(cart),
           :ok <- validate_billing_completeness(cart, opts),
           # Snapshot the placing session from the LOCKED cart, before
           # anything can clear it.
           #
           # `resolve_checkout_user/2` runs next and, for both guest checkout
           # and a logged-in user adopting a guest cart, ends in
           # `assign_cart_to_user/2` — which writes `session_id: nil` onto the
           # cart. Reading `cart.session_id` after that point yields nil, so
           # the order was stamped with no placing session and the cart row
           # lost it too: the guest could not open the confirmation page they
           # were redirected to one line later, and the
           # `cart_uuid -> cart.session_id` fallback could not recover it.
           #
           # Deliberately a local binding rather than an option. This value
           # authorizes the order confirmation page, and
           # `convert_cart_to_order/2` is public (re-exported through
           # `compat/shop.ex`) — threading it through `opts` let a caller
           # supply their own and have it stamped into
           # `metadata["session_id"]`, handing out access to an order they
           # did not place. Derived internally, it cannot be influenced.
           placing_session_id = cart.session_id,
           # Likewise decided here, from the locked cart and never from a
           # caller-chosen flag: the email this order is marked with when
           # the GUEST branch resolves its account (see
           # `guest_checkout_account?/1`), nil on every logged-in path.
           guest_email = guest_checkout_email(cart, opts),
           # What the guest gets: an account with a confirmation email, an
           # account with a sign-in link, or none (`guest_account_choice/2`).
           guest_account = guest_account_choice(guest_email, opts),
           {:ok, user_uuid, cart} <- resolve_checkout_user(cart, opts, guest_account),
           :ok <- validate_billing_profile_owner(opts, user_uuid),
           # After the user is resolved and BEFORE the order is built: the
           # saved profile is created in this same transaction, so a profile
           # failure rolls the whole conversion back and the order can
           # reference the profile it just created.
           {:ok, opts} <- maybe_save_billing_profile(opts, user_uuid),
           {:ok, cart} <- apply_checkout_shipping_country(cart, opts),
           {:ok, cart} <- validate_shipping_method_available(cart),
           :ok <- validate_shipping_quote(cart),
           line_items <- build_order_line_items(cart),
           order_attrs <-
             build_order_attrs(
               cart,
               line_items,
               opts,
               placing_session_id,
               user_uuid && guest_email
             )
             |> put_guest_account(guest_account),
           {:ok, order} <- do_create_order(user_uuid, order_attrs),
           {:ok, _cart} <- mark_cart_converted(cart, order.uuid),
           :ok <- OrderEmails.order_placed(order) do
        {:ok, order}
      else
        {:error, reason} ->
          # Rollback transaction on any error, unwrapping the {:error, _} tuple
          # so the transaction returns {:error, reason} (not {:error, {:error, reason}})
          repo().rollback(reason)

        other ->
          repo().rollback(other)
      end
    end)
    # unwrap the transaction result
    |> case do
      {:ok, {:ok, order}} ->
        # Deliberately AFTER the transaction commits, not inside it.
        #
        # This used to be the last step of the `with` above, which meant an
        # SMTP failure rolled back an order the customer had already paid
        # for, and a slow mail server held the cart row lock open for the
        # length of the network round-trip. A confirmation email is a
        # notification about a committed fact — it must not be able to undo
        # that fact. Failure is logged inside `maybe_send_guest_confirmation/1`
        # and `send_guest_login_link/3`.
        order = deliver_guest_account_mail(order, opts)
        _ = log_order_converted(order)
        _ = PhoenixKitEcommerce.Notifications.order_placed(order, language: opts[:language])
        {:ok, order}

      {:error, reason} ->
        # A failed checkout is exactly what an operator wants to see later
        # ("customers keep bouncing off shipping"), so the attempt is
        # recorded too - PII-safe, no billing details. A repeated submit of
        # a cart that is converting or already became an order is not one:
        # the checkout succeeded.
        _ =
          if not duplicate_conversion?(cart, reason) do
            PhoenixKitEcommerce.Activity.log_failed("shop.order_converted", reason,
              actor_uuid: cart.user_uuid,
              resource_type: "cart",
              resource_uuid: cart.uuid,
              mode: "checkout"
            )
          end

        {:error, reason}
    end
  end

  defp duplicate_conversion?(%Cart{uuid: uuid}, reason)
       when reason in [:cart_not_active, :cart_already_converting] do
    Cart
    |> where([c], c.uuid == ^uuid and c.status in ["converting", "converted"])
    |> repo().exists?()
  end

  defp duplicate_conversion?(_cart, _reason), do: false

  @doc """
  The uuid of the order a cart was converted into, or `nil` when the cart
  is not a converted one.
  """
  @spec converted_order_uuid(term()) :: String.t() | nil
  def converted_order_uuid(cart_uuid) when is_binary(cart_uuid) do
    if UUIDUtils.valid?(cart_uuid) do
      Cart
      |> where([c], c.uuid == ^cart_uuid and c.status == "converted")
      |> select([c], c.metadata["order_uuid"])
      |> repo().one()
    end
  end

  def converted_order_uuid(_cart_uuid), do: nil

  # How long after a checkout the shopper who placed it is still sent to
  # its confirmation rather than told their cart is empty.
  @recent_checkout_seconds 300

  @doc """
  The uuid of the order this shopper placed through checkout in the last
  few minutes, or `nil`.

  A checkout page that loses its process after the conversion committed
  remounts onto no active cart; this is how it finds the order instead of
  reporting an empty cart. Matched on the order's own owner (`:user_uuid`)
  or the session that placed it (`:session_id`, as stamped on the order) —
  the same two facts the confirmation page authorizes on, so the caller
  only ever learns of an order that page would show it.
  """
  @spec recent_checkout_order_uuid(keyword()) :: String.t() | nil
  def recent_checkout_order_uuid(opts) do
    user_uuid = Keyword.get(opts, :user_uuid)
    session_id = Keyword.get(opts, :session_id)
    cutoff = DateTime.add(UtilsDate.utc_now(), -@recent_checkout_seconds, :second)

    query =
      Billing.Order
      |> where([o], o.inserted_at >= ^cutoff)
      |> where([o], fragment("?->>'source' = 'shop_checkout'", o.metadata))
      |> order_by([o], desc: o.inserted_at, desc: o.uuid)
      |> limit(1)
      |> select([o], o.uuid)

    cond do
      is_binary(user_uuid) ->
        query |> where([o], o.user_uuid == ^user_uuid) |> repo().one()

      is_binary(session_id) and session_id != "" ->
        query
        |> where([o], fragment("?->>'session_id' = ?", o.metadata, ^session_id))
        |> repo().one()

      true ->
        nil
    end
  end

  @doc """
  Applies the checkout billing country to the cart and recalculates totals,
  WITHOUT converting anything.

  The review step must show the amount the customer is about to be charged.
  The cart page deliberately leaves `shipping_country` nil ("set at
  checkout"), and tax is zero for a nil-country cart — so before this
  existed, a customer reviewed a pre-tax total and `convert_cart_to_order/2`
  then applied the country, recalculated, and charged more. Cart 100.00 +
  shipping 10.00 at 20%: review said 110.00, the order said 130.00.

  That gap opened the moment tax started working at all, so it ships with
  the same change. Runs the identical country resolution and recalculation
  the conversion uses, so the two cannot disagree.

  Takes the same `:billing_profile_uuid` / `:billing_data` options as
  `convert_cart_to_order/2`. Returns the reloaded cart.
  """
  @spec preview_checkout_totals(Cart.t(), keyword()) :: {:ok, Cart.t()} | {:error, term()}
  def preview_checkout_totals(%Cart{} = cart, opts) when is_list(opts) do
    repo().transaction(fn ->
      case apply_checkout_shipping_country(get_cart!(cart.uuid), opts) do
        {:ok, updated} -> updated
        {:error, reason} -> repo().rollback(reason)
      end
    end)
  end

  # Persist the checkout address's country onto the cart, then recompute
  # totals, BEFORE the order is built from those totals.
  #
  # `set_cart_shipping_country/2` existed but had no caller: the cart page
  # deliberately leaves `shipping_country` nil ("set at checkout based on
  # billing info") and checkout never set it. Since `get_tax_rate/1`
  # returns 0 for a nil-country cart, every order was created tax-free
  # however billing tax was configured.
  #
  # Resolution order is: the address actually being used for this checkout,
  # then whatever the cart already had, then the admin's configured
  # fallback (`Policy.default_tax_country/0`, unset by default). When none
  # of those yields a country the behaviour is unchanged — no country, no
  # tax — because charging tax against a guessed jurisdiction would be
  # worse than charging none.
  defp apply_checkout_shipping_country(%Cart{} = cart, opts) do
    billing_profile_uuid = Keyword.get(opts, :billing_profile_uuid)
    billing_data = Keyword.get(opts, :billing_data)

    country =
      get_shipping_country(billing_profile_uuid, billing_data, cart) ||
        Policy.default_tax_country()

    with {:ok, cart} <- maybe_write_shipping_country(cart, country) do
      # ALWAYS recalculate before the order copies these totals, not only
      # when the country changed.
      #
      # Two reasons. `set_cart_shipping_country/2` writes the column but
      # not the totals, so a newly-applied country leaves tax_amount stale.
      # And a cart that ALREADY had the right country skipped recalculation
      # entirely — so any totals left stale by a concurrent cart edit (see
      # the lock in `recalculate_cart_totals!/1`) were copied onto the order
      # verbatim. Recomputing unconditionally, inside the conversion
      # transaction and under that lock, makes the order's totals a fresh
      # read rather than a trusted cache.
      _ = recalculate_cart_totals!(cart)
      {:ok, get_cart!(cart.uuid)}
    end
  end

  defp maybe_write_shipping_country(%Cart{} = cart, country) do
    if is_nil(country) or country == "" or country == cart.shipping_country do
      {:ok, cart}
    else
      set_cart_shipping_country(cart, country)
    end
  end

  # A billing profile may only be attached to an order by the user who owns
  # it — enforced HERE, in the context, not only in the LiveView.
  #
  # `convert_cart_to_order/2` is public and re-exported through
  # `compat/shop.ex`, and it took `billing_profile_uuid` straight from
  # `opts` and wrote it onto the order. Billing then snapshots that
  # profile's name, address, phone and email onto the order, which the
  # confirmation page renders — so an unchecked uuid was a PII read. The
  # checkout LiveView does check ownership, but a context function must not
  # depend on one caller remembering to.
  #
  # This is the same defect shape as the placing-session override, and it
  # gets the same treatment: the invariant lives with the write.
  defp validate_billing_profile_owner(opts, user_uuid) do
    case Keyword.get(opts, :billing_profile_uuid) do
      nil ->
        :ok

      profile_uuid ->
        case Billing.get_billing_profile(profile_uuid) do
          %{user_uuid: owner_uuid} when not is_nil(owner_uuid) and owner_uuid == user_uuid -> :ok
          _ -> {:error, :billing_profile_not_owned}
        end
    end
  end

  # `save_billing_profile: true` turns the entered `:billing_data` into a
  # saved billing profile of the logged-in user and has the order reference
  # that profile instead of carrying a bare snapshot.
  #
  # Only for the user who is actually logged in: the guest path creates its
  # user inside this very transaction (`resolve_checkout_user/2`), and a
  # throwaway guest account must never own a "saved" profile - so the
  # resolved user has to be the `:user_uuid` the caller passed. A form value
  # alone can never reach this: the whitelist below keeps `user_uuid`,
  # `is_default`, `name` and `metadata` out of the attrs, and billing makes
  # the user's first profile the default itself.
  defp maybe_save_billing_profile(opts, user_uuid) do
    billing_data = Keyword.get(opts, :billing_data)

    if Keyword.get(opts, :save_billing_profile) == true and is_map(billing_data) and
         is_nil(Keyword.get(opts, :billing_profile_uuid)) and not is_nil(user_uuid) and
         Keyword.get(opts, :user_uuid) == user_uuid do
      save_billing_profile(user_uuid, billing_profile_attrs(billing_data), opts)
    else
      {:ok, opts}
    end
  end

  # A blank country is refused here rather than saved: billing's schema
  # defaults a profile's country to "EE", so it would be stored (and then
  # taxed and shipped to) as a country nobody chose.
  defp save_billing_profile(user_uuid, attrs, opts) do
    if blank_field?(attrs["country"]) do
      changeset =
        %PhoenixKitBilling.BillingProfile{}
        |> PhoenixKitBilling.BillingProfile.fields_changeset(attrs)
        |> Ecto.Changeset.add_error(:country, "can't be blank")

      {:error, {:billing_profile_invalid, changeset}}
    else
      case Billing.create_billing_profile(user_uuid, attrs) do
        {:ok, profile} ->
          {:ok,
           opts
           |> Keyword.delete(:billing_data)
           |> Keyword.put(:billing_profile_uuid, profile.uuid)}

        {:error, %Ecto.Changeset{} = changeset} ->
          {:error, {:billing_profile_invalid, changeset}}
      end
    end
  end

  # `name` is a form field but not a checkout one: billing derives it.
  @unsaved_profile_fields ~w(name)

  defp billing_profile_attrs(billing_data) do
    PhoenixKitBilling.BillingProfile.form_fields()
    |> Enum.map(&to_string/1)
    |> Enum.reject(&(&1 in @unsaved_profile_fields))
    |> Enum.flat_map(fn field ->
      case Map.fetch(billing_data, field) do
        {:ok, value} -> [{field, value}]
        :error -> []
      end
    end)
    |> Map.new()
  end

  defp validate_cart_convertible(%Cart{} = cart) do
    if cart.status != "active" do
      {:error, :cart_not_active}
    else
      validate_cart_contents(cart)
    end
  end

  defp validate_cart_contents(%Cart{} = cart) do
    cond do
      Enum.empty?(cart.items) ->
        {:error, :cart_empty}

      # Only carts with a shippable line need a shipping method; a
      # digital-only cart converts without one (and without a charge).
      #
      # A missing method is rejected HERE only when the shop requires one
      # outright (`:off`). `:fallback` and `:always` defer the decision to
      # `validate_shipping_method_available/1`, which runs after
      # `apply_checkout_shipping_country/2` - the skip decision needs the
      # checkout country this cart does not have yet.
      is_nil(cart.shipping_method_uuid) and items_require_shipping?(cart.items) and
          shipping_skip_mode() == :off ->
        {:error, :no_shipping_method}

      true ->
        :ok
    end
  end

  # Every line's product must still be ACTIVE at conversion, checked on
  # LOCKED rows inside the conversion transaction — a pre-transaction check
  # races a concurrent archive between validation and order creation. A line
  # whose product row is gone (or was detached by ON DELETE SET NULL) is not
  # sellable either.
  #
  # A catalogue-backed line has `product_uuid: nil` by design (see
  # `CartItem.from_product/3`), so it is resolved by
  # `metadata["catalogue_item_uuid"]` through the current `ProductSource`
  # instead of the `phoenix_kit_shop_products` row lock — there is no
  # FOR-UPDATE-capable read of a catalogue item exposed to this module, so
  # this half of the check is a plain (unlocked) re-read, not a lock. A line
  # with neither a `product_uuid` nor a resolvable `catalogue_item_uuid` is
  # treated the same as before: not available.
  defp validate_line_products_active(%Cart{items: items}) do
    {legacy_uuids, catalogue_uuids, unresolved} = partition_cart_item_products(items)

    with :ok <- validate_legacy_products_active(legacy_uuids),
         :ok <- validate_catalogue_products_active(catalogue_uuids) do
      if unresolved == [], do: :ok, else: {:error, :product_not_available}
    end
  end

  # Stock is checked on the cart as it stands, not on what each add saw: it can
  # have sold out since, or two tabs can have passed `add_to_cart` together. It
  # is not reserved here, see `StockTracking`.
  defp validate_line_stock(%Cart{items: items}) do
    lines = Enum.group_by(items, &StockTracking.item_uuid/1)

    wanted =
      for {item_uuid, item_lines} <- lines, item_uuid != nil, into: %{} do
        {item_uuid, item_lines |> Enum.map(& &1.quantity) |> Enum.sum()}
      end

    case StockTracking.shortages(wanted) do
      [] ->
        :ok

      short ->
        named = Enum.map(short, &Map.put(&1, :name, hd(lines[&1.item_uuid]).product_title))
        {:error, {:insufficient_stock, named}}
    end
  end

  defp partition_cart_item_products(items) do
    Enum.reduce(items, {[], [], []}, fn item, {legacy, catalogue, unresolved} ->
      cond do
        is_binary(item.product_uuid) ->
          {[item.product_uuid | legacy], catalogue, unresolved}

        is_binary((item.metadata || %{})["catalogue_item_uuid"]) ->
          {legacy, [item.metadata["catalogue_item_uuid"] | catalogue], unresolved}

        true ->
          {legacy, catalogue, [item | unresolved]}
      end
    end)
  end

  defp validate_legacy_products_active([]), do: :ok

  defp validate_legacy_products_active(uuids) do
    active =
      Product
      |> where([p], p.uuid in ^uuids and p.status == "active")
      |> lock("FOR UPDATE")
      |> select([p], p.uuid)
      |> repo().all()

    if length(active) == length(Enum.uniq(uuids)) do
      :ok
    else
      {:error, :product_not_available}
    end
  end

  defp validate_catalogue_products_active([]), do: :ok

  defp validate_catalogue_products_active(uuids) do
    distinct = Enum.uniq(uuids)

    # One `list_products_by_ids/1` read for the whole cart, not a
    # `get_product/2` per line inside the conversion transaction.
    active_count =
      distinct
      |> list_products_by_ids()
      |> Enum.count(&match?(%Product{status: "active"}, &1))

    if active_count == length(distinct), do: :ok, else: {:error, :product_not_available}
  end

  # The selected payment option must still exist, be active, and have its
  # billing-profile requirement satisfied. Until now the selection was
  # simply DISCARDED at conversion — never revalidated, never recorded on
  # the order (`build_order_attrs/5` re-reads it into order metadata).
  # A cart without a selection converts as before.
  defp validate_payment_option(%Cart{payment_option_uuid: nil}), do: :ok

  defp validate_payment_option(%Cart{payment_option_uuid: uuid}) do
    case PhoenixKitBilling.get_payment_option(uuid) do
      %{active: true} -> :ok
      _ -> {:error, :payment_option_unavailable}
    end
  rescue
    _ -> {:error, :payment_option_unavailable}
  end

  @doc """
  The billing check `convert_cart_to_order/2` applies, asked ahead of it:
  `:ok`, or `{:error, {:billing_incomplete, missing}}` for the details it would
  refuse. `opts` as for that function (`:billing_data` or
  `:billing_profile_uuid`); nothing is written.
  """
  @spec check_billing_completeness(Cart.t(), keyword()) ::
          :ok | {:error, term()}
  def check_billing_completeness(%Cart{} = cart, opts) do
    validate_billing_completeness(%{cart | items: cart_items_loaded(cart)}, opts)
  end

  # A cart with a shippable line needs a deliverable address — enforced in
  # the CONTEXT, because the LiveView's completeness check lives on the
  # review step and a crafted confirm_order event skips it, and because
  # saved billing profiles were never required to carry an address at all.
  # A pickup method (`ShippingMethod.pickup?/1`) needs no address: the buyer
  # collects the order, so only who is buying is asked for.
  #
  # A cart that ships nothing needs no address, but a payment option flagged
  # `requires_billing_profile` still needs to know who is paying: the same
  # crafted event would otherwise place that order with no billing details
  # at all.
  #
  # With `shop_require_phone_at_checkout` on, the phone is part of every level,
  # and it is also asked of billing details actually collected where no other
  # level applies: a saved profile has never been required to carry a phone,
  # and a crafted `confirm_order` skips the review step's form validation. The
  # setting adds the phone to a billing form and to saved profiles; it does
  # not introduce a billing step where there was none, so the blank form data
  # of a shopper whose checkout skipped that step asks for nothing.
  defp validate_billing_completeness(%Cart{} = cart, opts) do
    phone? = require_phone_at_checkout?()

    ships? = items_require_shipping?(cart.items)

    cond do
      ships? and not pickup_shipping?(cart) ->
        validate_billing_details(opts, :address, phone?)

      ships? or payment_option_requires_billing?(cart) ->
        validate_billing_details(opts, :identity, phone?)

      phone? and billing_details_given?(opts) ->
        validate_billing_details(opts, :phone_only, phone?)

      true ->
        :ok
    end
  end

  # A saved profile, or details that name someone: the blank form data of a
  # checkout without a billing step carries an email and a country only.
  defp billing_details_given?(opts) do
    data = Keyword.get(opts, :billing_data)

    Keyword.get(opts, :billing_profile_uuid) != nil or
      (is_map(data) and
         not (blank_field?(data["first_name"]) and blank_field?(data["company_name"])))
  end

  defp validate_billing_details(opts, level, phone?) do
    cond do
      uuid = Keyword.get(opts, :billing_profile_uuid) ->
        validate_profile_completeness(uuid, level, phone?)

      is_map(Keyword.get(opts, :billing_data)) ->
        validate_billing_data_completeness(Keyword.get(opts, :billing_data), level, phone?)

      true ->
        {:error, {:billing_incomplete, ["billing details"]}}
    end
  end

  defp payment_option_requires_billing?(%Cart{payment_option_uuid: nil}), do: false

  defp payment_option_requires_billing?(%Cart{payment_option_uuid: uuid}) do
    match?(%{requires_billing_profile: true}, PhoenixKitBilling.get_payment_option(uuid))
  rescue
    _ -> true
  end

  # `level` is `:address` (a deliverable address), `:identity` (who is
  # paying: a name and a country, no street address) or `:phone_only` (the
  # phone and nothing else, for details that no other level asks about).
  defp validate_profile_completeness(uuid, level, phone?) do
    case PhoenixKitBilling.get_billing_profile(uuid) do
      nil ->
        {:error, :billing_profile_not_found}

      profile ->
        name_missing =
          case profile.type do
            "company" -> blank_field?(profile.company_name)
            _ -> blank_field?(profile.first_name) and blank_field?(profile.name)
          end

        missing_billing_fields(
          name_missing,
          &blank_field?(Map.get(profile, String.to_existing_atom(&1))),
          level,
          phone?
        )
    end
  end

  defp validate_billing_data_completeness(data, level, phone?) do
    # Presence decides whether billing was supplied; completeness also requires
    # text, so malformed values cannot satisfy a required field.
    missing? = &(not is_binary(data[&1]) or blank_field?(data[&1]))
    name_missing = missing?.("first_name") and missing?.("company_name")

    missing_billing_fields(name_missing, missing?, level, phone?)
  end

  defp missing_billing_fields(name_missing, blank?, level, phone?) do
    fields =
      case level do
        :address -> ~w(address_line1 city postal_code country)
        :identity -> ~w(country)
        :phone_only -> []
      end

    fields = if phone?, do: fields ++ ["phone"], else: fields
    name_missing = name_missing and level != :phone_only

    missing = if(name_missing, do: ["name"], else: []) ++ Enum.filter(fields, blank?)

    if missing == [], do: :ok, else: {:error, {:billing_incomplete, missing}}
  end

  defp blank_field?(nil), do: true
  defp blank_field?(value) when is_binary(value), do: String.trim(value) == ""
  defp blank_field?(_), do: false

  # No method selected: `validate_cart_contents/1` already let this cart
  # through, which only happens when the skip mode is not `:off`. Now that
  # the checkout country is on the cart, decide for real - `:always` skips
  # unconditionally, `:fallback` only when no method covers this country
  # (a covered country stays a hard requirement), and the decision is
  # stamped onto the in-memory cart for `build_order_attrs/5` to read.
  defp validate_shipping_method_available(%Cart{shipping_method_uuid: nil} = cart) do
    if items_require_shipping?(cart.items) do
      case shipping_skippable?(cart) do
        {:skip, reason} ->
          {:ok,
           %{
             cart
             | metadata: Map.put(cart.metadata || %{}, "shipping_skip_reason", to_string(reason))
           }}

        false ->
          {:error, :no_shipping_method}
      end
    else
      {:ok, cart}
    end
  end

  # Re-validate the shipping method AFTER the checkout country has been
  # applied, not before: a method may be eligible for a country-less cart
  # and ineligible once the billing address supplies a country it does not
  # serve, and running this too early would also wrongly reject that case
  # in reverse.
  defp validate_shipping_method_available(%Cart{} = cart) do
    if selected_shipping_method_available?(cart) do
      {:ok, cart}
    else
      {:error, :shipping_method_unavailable}
    end
  end

  # A calculated method is charged what the carrier quoted for THIS cart.
  # Without a current quote (never asked, the cart changed since, the carrier
  # refused it) the order would carry the price of the method as if it were
  # the carrier's. Runs after the totals were recalculated for the order.
  defp validate_shipping_quote(%Cart{} = cart) do
    if shipping_quote_blocks_checkout?(cart), do: {:error, :shipping_quote_required}, else: :ok
  end

  # A selected shipping method must still be eligible for the cart AS IT IS
  # NOW, not as it was when the customer picked it.
  #
  # Checking only that `shipping_method_uuid` is set was exploitable:
  # `calculate_method_shipping/4` zeroes the cost of a method the cart has
  # outgrown while LEAVING it selected, so a customer could choose a cheap
  # light-parcel method, then load the cart past that method's weight or
  # subtotal cap, and check out with the shipping charge silently at zero.
  # Nothing downstream re-checked. Repeatable, and straight off the margin.
  defp selected_shipping_method_available?(%Cart{shipping_method_uuid: nil}), do: true

  defp selected_shipping_method_available?(%Cart{} = cart) do
    items = cart_items_loaded(cart)

    # Nothing ships: a method left selected from when the cart still had a
    # physical line is irrelevant - it is not being charged for, and it must
    # not be able to block the order.
    if items_require_shipping?(items) do
      case repo().get_by(ShippingMethod, uuid: cart.shipping_method_uuid) do
        nil ->
          false

        method ->
          # SHIPPABLE weight, matching what listing and pricing use. On
          # total weight a mixed cart could be quoted a method (priced on
          # its 100g of physical goods) and then refused at conversion
          # because a 50kg digital line pushed it over the cap.
          ShippingMethod.available_for?(method, %{
            weight_grams: shippable_weight_grams(items),
            # Same base-currency subtotal `get_available_shipping_methods/1`
            # already uses. Comparing the display snapshot here offered a
            # method at listing time and then refused it at conversion
            # (or the reverse) on a non-base cart.
            subtotal: to_base(cart, cart.subtotal || Decimal.new("0")),
            country: cart.shipping_country
          })
      end
    else
      true
    end
  end

  defp build_order_line_items(%Cart{} = cart) do
    product_items = Enum.map(cart.items, &build_product_line_item/1)

    # A digital-only cart gets NO shipping line even when a method is still
    # selected (a mixed cart that lost its last physical line keeps the
    # association loaded); its charge is already zeroed by the totals.
    shipping_item =
      if cart.shipping_method && items_require_shipping?(cart.items) do
        pay_on_delivery? = ShippingMethod.pay_on_delivery?(cart.shipping_method)

        [
          %{
            # Stored line text is resolved in the locale of the process
            # converting the cart - the buyer's - like the description below.
            "name" => gettext("Shipping: %{method}", method: cart.shipping_method.name),
            # The method alone, for text that has its own "Shipping" label.
            "method_name" => cart.shipping_method.name,
            "description" => shipping_line_description(cart.shipping_method, pay_on_delivery?),
            "quantity" => 1,
            "unit_price" => Decimal.to_string(cart.shipping_amount || Decimal.new(0)),
            "total" => Decimal.to_string(cart.shipping_amount || Decimal.new(0)),
            # A shipping line has no product-level base price of its own to
            # carry (unlike a product line's `base_unit_price` above) - the
            # cart's own `base_currency`/`exchange_rate` on the order cover
            # it if a base figure is ever needed.
            "base_unit_price" => nil,
            "type" => "shipping",
            # The line's 0 is what the shop charges, not free shipping: the
            # buyer pays the carrier on delivery. The shop's confirmation and
            # order pages read the flag. Billing does not: its HTML emails
            # and invoice/receipt pages show the explaining description next
            # to the 0.00, its plain-text email part prints no description,
            # and its admin order edit rebuilds lines without this key.
            "pay_on_delivery" => pay_on_delivery?,
            # The buyer collects the order: no address of theirs is where it
            # goes, and the order may carry none.
            "pickup" => ShippingMethod.pickup?(cart.shipping_method)
          }
          |> Map.merge(shipping_line_details(cart))
        ]
      else
        []
      end

    product_items ++ shipping_item
  end

  # What the carrier promised and where it goes, for a calculated method
  # only: an ordinary method's line stays as it always was.
  defp shipping_line_details(%Cart{shipping_method: method} = cart) do
    if ShippingMethod.calculated?(method) do
      %{
        "eta" =>
          cart.metadata
          |> ShippingCodec.get(:shipping_quote)
          |> ShippingCodec.get(:quote)
          |> ShippingCodec.get(:eta)
      }
      |> put_present(
        "destination_label",
        cart |> cart_shipping_destination() |> CartQuote.destination_label()
      )
    else
      %{}
    end
  end

  defp put_present(map, _key, nil), do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)

  defp shipping_line_description(%ShippingMethod{description: description}, false),
    do: description || ""

  defp shipping_line_description(%ShippingMethod{description: description}, true),
    do: PriceDisplay.pay_on_delivery_line_description(description)

  defp build_product_line_item(item) do
    metadata = item.metadata || %{}

    %{
      "name" => item.product_title,
      "description" => format_item_description(item),
      # The LABELS, as an order line has always carried them: an order is a
      # snapshot of what the buyer saw. A keyed line also carries the keys.
      "selected_specs" => SelectedSpecs.labels(item),
      "quantity" => item.quantity,
      "unit_price" => Decimal.to_string(item.unit_price),
      "total" => Decimal.to_string(item.line_total),
      # The base-currency amount `unit_price` was converted FROM at
      # add-to-cart time (§4.5, §2.4/§2.5) — carried so an order/invoice
      # line can show or re-derive the base figure without re-deriving a
      # conversion from a rate that may have since moved (§12.2). `nil`
      # only for a cart item that predates this column.
      "base_unit_price" => item.base_unit_price && Decimal.to_string(item.base_unit_price),
      "sku" => item.product_sku,
      "type" => "product",
      # Carries the catalogue item identity forward past the cart row
      # (whose own `product_uuid` is nil for a catalogue-backed line —
      # see `CartItem.from_product/3`) so the order snapshot can still
      # be traced back to the item it was sold from. nil for a legacy
      # line, matching the absent key on rows created before this
      # shipped.
      "catalogue_item_uuid" => metadata["catalogue_item_uuid"],
      # Carried so a paid order writes off only what is goods. nil on a line
      # whose cart row predates the snapshot; it counts as shipping.
      "requires_shipping" => metadata["requires_shipping"],
      # Carried so invoices and the confirmation page can render the
      # unit the customer saw. Rides billing's existing line-item JSONB;
      # first-class linkage is a billing-side change.
      "price_unit" => metadata["price_unit"],
      # Carried for the same reason and with more at stake: without it the
      # order confirmation and order-details pages fall back to formatting
      # `total`, which for an on-request service is 0 — so a line the
      # customer agreed as "Price on request" reads "0.00" on a COMMITTED
      # order. The cart line snapshots this; the conversion has to forward it
      # or the snapshot dies at the cart/order boundary.
      "price_on_request" => metadata["price_on_request"] == true,
      # Whether the product was subject to tax when it was bought, as the
      # cart line snapshotted it; the tax of the order was worked out over the
      # taxable lines only.
      "taxable" => item.taxable != false
    }
    |> put_selected_spec_keys(item)
  end

  # The identity behind the labels above, for a line that has one. Absent
  # for an unkeyed line, as on every order line written before keys existed.
  defp put_selected_spec_keys(line, %CartItem{} = item) do
    if SelectedSpecs.keyed?(item),
      do: Map.put(line, "selected_spec_keys", item.selected_specs),
      else: line
  end

  defp build_order_attrs(%Cart{} = cart, line_items, opts, placing_session_id, guest_email) do
    billing_profile_uuid = Keyword.get(opts, :billing_profile_uuid)
    billing_data = Keyword.get(opts, :billing_data)

    # Get shipping country from billing data or cart
    shipping_country = get_shipping_country(billing_profile_uuid, billing_data, cart)

    # Use string keys to match Billing.maybe_set_order_number behavior
    base_attrs =
      %{
        "currency" => cart.currency,
        # Frozen at order creation, mirroring the cart's own freeze at
        # cart-creation time (§4.5) - an order must not have its historical
        # base/rate move under it the way a live currency-table lookup
        # would.
        "base_currency" => cart.base_currency,
        "exchange_rate" => cart.exchange_rate,
        "base_total" => base_total(cart),
        "line_items" => line_items,
        "subtotal" => cart.subtotal,
        "tax_amount" => cart.tax_amount || Decimal.new(0),
        "tax_rate" => get_tax_rate(cart),
        "discount_amount" => cart.discount_amount || Decimal.new(0),
        "discount_code" => cart.discount_code,
        "total" => cart.total,
        "status" => "pending",
        "metadata" =>
          %{
            "source" => "shop_checkout",
            "cart_uuid" => cart.uuid,
            "checkout_language" => checkout_language(opts),
            # The shop session that placed this order. This is what lets the
            # confirmation page recognise a guest as the person who just checked
            # out, instead of treating knowledge of the order uuid as proof.
            # See `PhoenixKitEcommerce.Policy.order_lookup_policy/0`.
            #
            # Taken from the snapshot captured in `convert_cart_to_order/2`, NOT
            # from `cart.session_id` — by this point `assign_cart_to_user/2` has
            # already nulled the column for every guest checkout. Passed as an
            # argument rather than through `opts` so a caller of the public
            # `convert_cart_to_order/2` cannot choose it.
            "session_id" => placing_session_id,
            "shipping_country" => shipping_country,
            # nil for a digital-only order even when a stale selection remains
            # on the cart - the order must not reference a method it never
            # charged for.
            "shipping_method_uuid" =>
              if(items_require_shipping?(cart.items), do: cart.shipping_method_uuid),
            # Set by `validate_shipping_method_available/1` when the cart
            # converted without a method under `:always`/`:fallback` - the
            # order's durable record of WHY (the converted cart also keeps
            # the stamp, since `mark_cart_converted/2` writes its metadata).
            "shipping_skipped" =>
              items_require_shipping?(cart.items) and is_nil(cart.shipping_method_uuid),
            "shipping_skip_reason" => (cart.metadata || %{})["shipping_skip_reason"],
            "shipping_pay_on_delivery" => shipping_pay_on_delivery?(cart)
          }
          |> Map.merge(payment_option_metadata(cart))
          |> Map.merge(shipping_order_metadata(cart))
          |> Map.merge(guest_checkout_metadata(guest_email))
      }
      |> maybe_put_payment_option(cart)

    cond do
      # Logged-in user with billing profile
      not is_nil(billing_profile_uuid) ->
        Map.put(base_attrs, "billing_profile_uuid", billing_profile_uuid)

      # Guest checkout with billing data - clean up _unused_ keys from LiveView
      is_map(billing_data) ->
        cleaned_billing_data = clean_billing_data(billing_data)
        Map.put(base_attrs, "billing_snapshot", cleaned_billing_data)

      true ->
        base_attrs
    end
  end

  defp checkout_language(opts), do: opts[:language] || Translations.default_language()

  # What the order keeps of a calculated shipping method: provider and service,
  # where it goes, the carrier's quote the price came from and the parcels it
  # was asked for. Nothing for an ordinary method or a digital-only order.
  defp shipping_order_metadata(%Cart{shipping_method: %ShippingMethod{} = method} = cart) do
    if ShippingMethod.calculated?(method) and items_require_shipping?(cart.items) do
      config = ShippingMethod.shipping_config(method)
      destination = destination_in_effect(cart, method)

      %{
        "shipping_provider" => %{
          "provider" => config.provider,
          "service" => effective_service_key(cart, method)
        },
        "shipping_parcels" => cart |> cart_parcels() |> Enum.map(&Parcel.to_map/1)
      }
      |> put_present("shipping_destination", destination && Destination.to_map(destination))
      |> put_present("shipping_quote", ShippingCodec.get(cart.metadata, :shipping_quote))
    else
      %{}
    end
  end

  defp shipping_order_metadata(%Cart{}), do: %{}

  # The order-level record that the shipping on it is settled with the
  # carrier on delivery, outside this order's total. Same digital-only
  # guard as the shipping line itself.
  defp shipping_pay_on_delivery?(%Cart{} = cart) do
    items_require_shipping?(cart.items) and ShippingMethod.pay_on_delivery?(cart.shipping_method)
  end

  # Get shipping country from billing profile, billing data, or cart
  defp get_shipping_country(billing_profile_uuid, _billing_data, cart)
       when not is_nil(billing_profile_uuid) do
    case Billing.get_billing_profile(billing_profile_uuid) do
      %{country: country} when is_binary(country) -> country
      _ -> cart.shipping_country
    end
  end

  defp get_shipping_country(_billing_profile_uuid, billing_data, cart)
       when is_map(billing_data) do
    billing_data["country"] || cart.shipping_country
  end

  defp get_shipping_country(_billing_profile_uuid, _billing_data, cart) do
    cart.shipping_country
  end

  # Remove _unused_ prefixed keys that Phoenix LiveView adds
  # The money path's audit row. Written after commit, PII-safe (uuids,
  # counts, total - never the customer's name, address or email).
  #
  # ⚠️ The action is DELIBERATELY not the notify action ("shop.order_placed"):
  # `Activity.log/1` auto-derives notifications from registered actions, so
  # reusing it here would deliver a duplicate on top of the explicit
  # fan-out. `target_uuid` stays nil for the same reason - a targeted audit
  # row with a registered action becomes a notification.
  defp log_order_converted(order) do
    PhoenixKitEcommerce.Activity.log("shop.order_converted",
      actor_uuid: order.user_uuid,
      resource_type: "order",
      resource_uuid: order.uuid,
      mode: "checkout",
      metadata: %{
        "order_number" => order.order_number,
        "currency" => order.currency,
        "total" => to_string(order.total),
        "item_count" => length(order.line_items || [])
      }
    )
  end

  # First-class linkage (billing Order.payment_option_uuid, core V162) so an
  # operator can see WHICH configured option a customer chose - several
  # options share one payment_method.
  #
  # ⚠️ The guard checks the host's MIGRATED VERSION, not the schema. The
  # schema always carries the field once billing is updated; what varies is
  # whether the host has actually run `mix phoenix_kit.update`. Checking
  # `__schema__(:fields)` therefore guarded nothing and every order insert
  # died with `column "payment_option_uuid" does not exist` - caught by
  # driving a real checkout in the browser, not by any test or review.
  defp maybe_put_payment_option(attrs, %Cart{payment_option_uuid: nil}), do: attrs

  defp maybe_put_payment_option(attrs, %Cart{payment_option_uuid: uuid}) do
    if payment_option_column_available?() do
      Map.put(attrs, "payment_option_uuid", uuid)
    else
      attrs
    end
  end

  # V162 added the column. Cached in :persistent_term because this runs on
  # every checkout and the answer only changes when an operator migrates -
  # at which point a restart (or a cache clear) picks it up.
  #
  # This constant is the ONLY thing standing between a host below that
  # version and a crash on a missing column, so it has to track the core
  # migration's real number: it was 161 until core merged a different V161
  # (citext username) ahead of this one.
  @payment_option_version 162
  @payment_option_cache_key {__MODULE__, :payment_option_column?}

  defp payment_option_column_available? do
    case :persistent_term.get(@payment_option_cache_key, :unknown) do
      :unknown ->
        # `Migration.migrated_version/0` only works INSIDE a migration
        # runner - at runtime it raises "could not find migration runner
        # process", which the rescue below turned into a permanent false.
        # `migrated_version_runtime/1` is core's runtime accessor (the same
        # one `phoenix_kit.status` and the module coordinator use).
        available? =
          PostgresMigrations.migrated_version_runtime([]) >=
            @payment_option_version

        :persistent_term.put(@payment_option_cache_key, available?)
        available?

      cached ->
        cached
    end
  rescue
    # Cannot tell -> do not write the column. An order that records the
    # payment option only in metadata is a smaller failure than an order
    # that cannot be placed at all.
    _ -> false
  end

  # The customer's validated payment choice, also recorded in metadata: the
  # column carries the LINK (nulled if the option is later deleted), the
  # metadata carries the code and type, so deleting or editing the option
  # cannot change whether this order was placed with online payment.
  defp payment_option_metadata(%Cart{payment_option_uuid: nil}), do: %{}

  defp payment_option_metadata(%Cart{payment_option_uuid: uuid}) do
    case PhoenixKitBilling.get_payment_option(uuid) do
      %{code: code, type: type} ->
        %{
          "payment_option_uuid" => uuid,
          "payment_option_code" => code,
          "payment_option_type" => type
        }

      _ ->
        %{"payment_option_uuid" => uuid}
    end
  rescue
    _ -> %{"payment_option_uuid" => uuid}
  end

  # A field left blank is left out, not stored as "": billing's order and
  # invoice pages test an address field for presence, and "" would print the
  # separators around nothing (a pickup order may carry no address at all).
  defp clean_billing_data(data) when is_map(data) do
    data
    |> Enum.reject(fn {key, value} ->
      key_str = if is_atom(key), do: Atom.to_string(key), else: key
      String.starts_with?(key_str, "_unused_") or blank_field?(value)
    end)
    |> Map.new()
  end

  # Resolve user for checkout: logged-in user or create guest user
  defp resolve_checkout_user(%Cart{user_uuid: user_uuid} = cart, _opts, _guest_account)
       when not is_nil(user_uuid) do
    # Cart already has a user (logged-in checkout)
    {:ok, user_uuid, cart}
  end

  defp resolve_checkout_user(%Cart{user_uuid: nil} = cart, opts, guest_account) do
    # Check if logged-in user_uuid was passed in opts (user is logged in but has guest cart)
    case Keyword.get(opts, :user_uuid) do
      user_uuid when not is_nil(user_uuid) ->
        resolve_logged_in_user_with_guest_cart(cart, user_uuid)

      nil ->
        resolve_guest_checkout(cart, opts, guest_account)
    end
  end

  defp resolve_logged_in_user_with_guest_cart(cart, user_uuid) do
    user = Auth.get_user(user_uuid)

    case user && assign_cart_to_user(cart, user) do
      {:ok, updated_cart} -> {:ok, user_uuid, updated_cart}
      _ -> {:ok, user_uuid, cart}
    end
  end

  # No account asked for under `opt_in`: the order belongs to no user. Billing
  # takes a guest order with the email on its snapshot, and the confirmation
  # page recognises the placing session, not the account.
  defp resolve_guest_checkout(cart, _opts, "none"), do: {:ok, nil, cart}

  defp resolve_guest_checkout(cart, opts, guest_account) do
    billing_data = Keyword.get(opts, :billing_data)

    if valid_billing_data?(billing_data) do
      create_guest_user_and_assign_cart(cart, billing_data, guest_account)
    else
      {:ok, nil, cart}
    end
  end

  # nil on every path but a guest's; see `guest_account_mode/0`.
  defp guest_account_choice(nil, _opts), do: nil

  defp guest_account_choice(_guest_email, opts) do
    cond do
      guest_account_mode() == :always -> "confirm"
      Keyword.get(opts, :create_account) == true and guest_account_choice?() -> "login_link"
      true -> "none"
    end
  end

  defp put_guest_account(attrs, nil), do: attrs

  defp put_guest_account(attrs, guest_account),
    do: Map.update!(attrs, "metadata", &Map.put(&1, "guest_account", guest_account))

  defp valid_billing_data?(data), do: is_map(data) and Map.has_key?(data, "email")

  # The typed email, when this conversion will take the guest branch of
  # `resolve_checkout_user/2`: a cart nobody owns and no logged-in user.
  defp guest_checkout_email(%Cart{user_uuid: nil}, opts) do
    billing_data = Keyword.get(opts, :billing_data)

    if is_nil(Keyword.get(opts, :user_uuid)) and valid_billing_data?(billing_data),
      do: normalize_email(billing_data["email"])
  end

  defp guest_checkout_email(%Cart{}, _opts), do: nil

  defp guest_checkout_metadata(nil), do: %{}

  defp guest_checkout_metadata(email),
    do: %{"guest_checkout" => true, "guest_checkout_email" => email}

  defp normalize_email(email) when is_binary(email),
    do: email |> String.trim() |> String.downcase()

  defp normalize_email(_email), do: nil

  # An unconfirmed account somebody REGISTERED has a password its creator
  # knows, and the typed email proves nothing about who that is: attaching
  # the order to it hands the shopper's name, address and phone to whoever
  # signed up with their address first. Only an account guest checkout itself
  # created (random password) is reused, and it is reused as it is:
  # `Auth.create_guest_user/1` writes the typed name onto the unconfirmed row
  # it finds, so it is called only when no account holds the email.
  #
  # Where the page is the same for every address (a guest who asked for an
  # account under `opt_in`), a new account costs a password hash
  # (`create_guest_user/1`) and a found one costs the same
  # (`equalize_account_timing/0`), so how long the checkout takes does not
  # tell whether the address has an account. Under `always` a foreign account
  # is refused openly, so there is nothing to hide.
  defp create_guest_user_and_assign_cart(cart, billing_data, guest_account) do
    email = billing_data["email"]

    case is_binary(email) && Auth.get_user_by_email(email) do
      %{} = user ->
        if guest_account == "login_link", do: equalize_account_timing()

        if guest_checkout_account?(user),
          do: assign_cart_and_return(cart, user),
          else: registered_account_order(cart, guest_account)

      _none ->
        do_create_guest_user_and_assign_cart(cart, billing_data, guest_account)
    end
  end

  defp do_create_guest_user_and_assign_cart(cart, billing_data, guest_account) do
    case Auth.create_guest_user(%{
           email: billing_data["email"],
           first_name: billing_data["first_name"],
           last_name: billing_data["last_name"]
         }) do
      {:ok, user} ->
        assign_cart_and_return(cart, user)

      # Created by a concurrent checkout since the lookup above. Core has
      # already written the typed name onto that row by now (it updates the
      # unconfirmed account it finds); closing that race needs core's
      # `create_guest_user/1` to leave an existing row alone.
      {:error, :email_exists_unconfirmed, user} ->
        if guest_checkout_account?(user),
          do: assign_cart_and_return(cart, user),
          else: registered_account_order(cart, guest_account)

      {:error, :email_exists_confirmed} ->
        registered_account_order(cart, guest_account)

      {:error, changeset} ->
        {:error, changeset}
    end
  end

  # The password hash `Auth.create_guest_user/1` makes for a new account, done
  # on nothing.
  defp equalize_account_timing, do: Bcrypt.no_user_verify()

  # The email belongs to an account guest checkout does not own. Under
  # `always` the shopper is asked to sign in, as before. A guest who asked for
  # an account under `opt_in` is not told the account exists: the order is
  # placed without one, and the sign-in link goes to the address like it does
  # for a new account, so the page and the mail read the same either way.
  defp registered_account_order(_cart, "confirm"), do: {:error, :email_already_registered}
  defp registered_account_order(cart, _guest_account), do: {:ok, nil, cart}

  # Core's `"source"` stamp alone is not proof: `custom_fields` is a column
  # the account's own profile form writes, so whoever is signed in to an
  # account can put the stamp there. The proof is an order the guest branch
  # of this module placed for the account UNDER ITS CURRENT EMAIL - order
  # metadata is written only by the conversion, and the email binding means
  # an account that guest checkout did create stops qualifying once its
  # address is changed to somebody else's.
  defp guest_checkout_account?(
         %{
           confirmed_at: nil,
           custom_fields: %{"source" => "guest_checkout"}
         } = user
       ),
       do: guest_order_placed_for?(user)

  defp guest_checkout_account?(_user), do: false

  defp guest_order_placed_for?(%{uuid: user_uuid, email: email})
       when is_binary(user_uuid) and is_binary(email) do
    Billing.Order
    |> where([o], o.user_uuid == ^user_uuid)
    |> where([o], fragment("?->>'guest_checkout' = 'true'", o.metadata))
    |> where(
      [o],
      fragment("?->>'guest_checkout_email' = ?", o.metadata, ^normalize_email(email))
    )
    |> repo().exists?()
  end

  defp guest_order_placed_for?(_user), do: false

  defp assign_cart_and_return(cart, %{uuid: user_uuid} = user) do
    case assign_cart_to_user(cart, user) do
      {:ok, updated_cart} -> {:ok, user_uuid, updated_cart}
      {:error, _} -> {:ok, user_uuid, cart}
    end
  end

  # Assign cart to user (for guest -> user conversion)
  defp assign_cart_to_user(%Cart{} = cart, %{uuid: user_uuid}) do
    cart
    |> Cart.changeset(%{user_uuid: user_uuid, session_id: nil})
    |> repo().update()
  end

  # Create order with or without user
  defp do_create_order(nil, order_attrs) do
    Billing.create_order(order_attrs)
  end

  defp do_create_order(user_uuid, order_attrs) do
    Billing.create_order(user_uuid, order_attrs)
  end

  # The order comes back with what the sign-in link came to
  # (`metadata["guest_account_mail"]`), so the confirmation page promises only
  # a link that went.
  defp deliver_guest_account_mail(%{metadata: %{"guest_account" => "login_link"}} = order, opts) do
    billing_data = Keyword.get(opts, :billing_data) || %{}

    outcome =
      send_guest_login_link(order, normalize_email(billing_data["email"]), opts)

    put_order_metadata(order, "guest_account_mail", outcome)
  end

  defp deliver_guest_account_mail(%{metadata: %{"guest_account" => "none"}} = order, _opts),
    do: order

  defp deliver_guest_account_mail(order, _opts) do
    _ = maybe_send_guest_confirmation(order.user_uuid)
    order
  end

  # One key of a committed order's metadata, under the row lock: an order
  # email's job may be writing its marks at the same moment
  # (`OrderEmails`). A failure leaves the order as it was.
  defp put_order_metadata(order, key, value) do
    {:ok, metadata} =
      repo().transaction(fn ->
        current =
          repo().one!(from(o in Billing.Order, where: o.uuid == ^order.uuid, lock: "FOR UPDATE"))

        metadata = Map.put(current.metadata || %{}, key, value)

        repo().update_all(from(o in Billing.Order, where: o.uuid == ^order.uuid),
          set: [metadata: metadata]
        )

        metadata
      end)

    %{order | metadata: metadata}
  rescue
    error ->
      Logger.error(
        "[Shop] order #{order.order_number}: #{key} not recorded: " <> Exception.message(error)
      )

      order
  end

  # The one email of a guest who asked for an account under `opt_in`: core's
  # sign-in link, which confirms the address when it is used and lands on the
  # buyer's orders. Core limits the links per email address, per IP address
  # (`:ip_address`) and site-wide, and lets each live
  # `MagicLink.expiry_minutes/0`; a refused or failed link fails nothing here,
  # the order stands and the sign-in page can send another. After commit, and
  # never raising, for the reasons given at `maybe_send_guest_confirmation/1`.
  #
  # `"sent"` or `"refused"`. An address core sends no link to (a service
  # account: `:user_not_found`) counts as sent, so the page cannot tell that
  # account apart; a limit is honest to report, as core counts the address
  # before it looks the account up.
  defp send_guest_login_link(order, email, opts) when is_binary(email) do
    language = opts[:language]

    case MagicLink.request_magic_link(email, opts[:ip_address]) do
      {:ok, user, token, _request_id} ->
        locale = RecipientLocale.for_mail(user, language)

        orders =
          Routes.path("/dashboard/orders",
            locale: url_locale(language || Translations.default_language())
          )

        url =
          RecipientLocale.in_locale(locale, fn -> MagicLink.magic_link_url(token) end) <>
            Routes.return_to_query(orders)

        case PhoenixKit.Mailer.send_magic_link_email(user, url, locale: locale) do
          {:error, reason} ->
            Logger.error(
              "[Shop] order #{order.order_number}: guest sign-in link not delivered: " <>
                inspect(reason)
            )

            "refused"

          _sent ->
            "sent"
        end

      {:error, :user_not_found} ->
        "sent"

      {:error, reason} ->
        Logger.warning(
          "[Shop] order #{order.order_number}: guest sign-in link not sent: #{inspect(reason)}"
        )

        "refused"
    end
  rescue
    error ->
      Logger.error(
        "[Shop] order #{order.order_number}: guest sign-in link failed: " <>
          Exception.format(:error, error, __STACKTRACE__)
      )

      "refused"
  catch
    kind, value ->
      Logger.error(
        "[Shop] order #{order.order_number}: guest sign-in link failed: " <>
          Exception.format(kind, value, __STACKTRACE__)
      )

      "refused"
  end

  defp send_guest_login_link(_order, _email, _opts), do: "refused"

  # Send confirmation email to guest users.
  #
  # Runs after the checkout transaction commits, so a failure here must stay
  # here: the caller's next steps are the order's activity record and the
  # operator's "new order" notification, and above all its own caller is the
  # checkout LiveView. An exception escaping this function killed that view
  # mid-checkout — the shopper was bounced to a freshly created empty cart and
  # told it was empty, with the order sitting in the database and nobody
  # notified. The mail path is a whole stack of other people's code (template
  # lookup, rendering, SMTP); it is not the place to trust that nothing raises.
  defp maybe_send_guest_confirmation(nil), do: :ok

  defp maybe_send_guest_confirmation(user_uuid) do
    case Auth.get_user(user_uuid) do
      %{confirmed_at: nil} = user ->
        # Guest user - send confirmation email
        Auth.deliver_user_confirmation_instructions(
          user,
          &Routes.url("/users/confirm/#{&1}")
        )

        :ok

      _ ->
        # Already confirmed user - no action needed
        :ok
    end

    # `Logger.error`, where the rest of this module logs swallowed failures at
    # `warning`: a customer completed a checkout and the account they were
    # given has no way to confirm itself. That needs an operator, not a line
    # someone reads later. The message says "guest confirmation" rather than
    # "the email", because the rescue also covers the user lookup above it —
    # which must not be narrowed out, since a database fault there would kill
    # the checkout LiveView just as surely as a mail failure did.
  rescue
    error ->
      Logger.error(
        "[Shop] guest confirmation failed for user #{inspect(user_uuid)}: " <>
          Exception.format(:error, error, __STACKTRACE__)
      )

      :ok
  catch
    kind, value ->
      # Same `Exception.format/3` as the `rescue` above: a bare
      # `:throw :mailer_gone` names the value and nothing else, and the
      # operator this line exists for needs to know WHERE it came from.
      Logger.error(
        "[Shop] guest confirmation failed for user #{inspect(user_uuid)}: " <>
          Exception.format(kind, value, __STACKTRACE__)
      )

      :ok
  end

  # Atomically transition cart from "active" to "converting" status.
  # This prevents double-conversion when user double-clicks checkout button.
  # If another request already started conversion, this returns error.
  defp try_lock_cart_for_conversion(%Cart{uuid: cart_uuid}) do
    # Use atomic UPDATE with WHERE clause to ensure only one request wins
    {count, _} =
      Cart
      |> where([c], c.uuid == ^cart_uuid and c.status == "active")
      |> repo().update_all(set: [status: "converting", updated_at: UtilsDate.utc_now()])

    if count == 1 do
      # Successfully locked - reload cart with new status
      {:ok, get_cart!(cart_uuid)}
    else
      # Another request already started conversion
      {:error, :cart_already_converting}
    end
  end

  defp mark_cart_converted(%Cart{} = cart, order_uuid) do
    cart
    |> Cart.status_changeset("converted", %{
      converted_at: UtilsDate.utc_now(),
      metadata: Map.put(cart.metadata || %{}, "order_uuid", order_uuid)
    })
    |> repo().update()
  end

  # ============================================
  # BASE CURRENCY CHANGE (§4.9 steps 2-4)
  # ============================================

  @doc """
  Reprices the catalog after a base-currency change (spec §4.9, steps 2-4).

  This is the `:reprice` callback `PhoenixKitBilling.change_base_currency/2`
  invokes — see that function's moduledoc for the full contract. Nothing
  wires it in automatically: whoever calls `change_base_currency/2` (a
  host script, an admin action) must pass this function explicitly as
  `reprice: &PhoenixKitEcommerce.reprice_for_base_change/3`, alongside the
  `catalog_size:` billing requires. In short: it runs INSIDE billing's own
  transaction, AFTER every currency rate has already been renormalized and
  BEFORE the new base is promoted. Inside a transaction its `repo()` calls
  join it; returning `{:error, _}` rolls back the ENTIRE base-currency
  change, including the rate renormalization — the catalog and the currency
  table can never end up disagreeing about which currency is base. A direct
  call (no transaction open) wraps the whole operation in one of its own,
  with no time limit, and rolls it back on `{:error, _}`, so it too is all or
  nothing. Inside billing's transaction the caller's timeout applies instead:
  `PhoenixKitBilling.change_base_currency/2` opens its transaction with the
  repo's default `:timeout` (15 s unless the host configures one) and takes
  no option to raise it, and DBConnection's deadline covers the whole
  transaction. A catalogue large enough to need longer (each item is several
  round trips) makes every attempt raise and roll back until the host raises
  its repo's `:timeout`.
  A lock wait that is cut short (a deadlock Postgres resolves, a timeout) does
  not come back as `{:error, _}`: it RAISES, and the transaction is rolled
  back.

  `multiplier` is the new base currency's PRE-operation exchange rate
  (billing hands it over explicitly because it stops being derivable from
  the currency table the moment renormalization has run). It must be
  positive, otherwise `{:error, {:invalid_multiplier, multiplier}}` comes
  back before anything is written. Every stored FIXED authoring amount is
  multiplied by it and rounded to `new_base_code`'s `decimal_places` —
  nothing else. This is arithmetic on stored prices, not a display
  conversion: `Currency.present/3` and `rounding_rule` (§5) never enter here
  (§4.9's third consequence).

  A multiplier of exactly 1 means "relabel only": the prices are already in
  the new base (the base was switched without this operation) and only the
  currency labels are stale. Every amount is then left exactly as stored —
  not rounded, and a catalogue amount keeps its JSON type (a number stays a
  number) — and only the labels change. A legacy product's metadata is not
  put back at all, so the normalizer described under "GUARDED HAZARD" never
  sees its overrides: an explicit override map keeps its shape. An option
  list (global, a legacy category's or a catalogue category's) that comes out
  as it went in is not written back, so a stored list that fails validation
  does not stop a relabel. The modifier counts in the result are 0.

  Touches, regardless of a product's own currency:

    - `products.price`, `.compare_at_price`, `.cost_per_item`, `.currency`
      (set to `new_base_code` — §4.6: the field means "the currency the
      stored price is in")
    - the global option schema's and every category's option schema's
      FIXED `price_modifiers` entries (percent entries are currency-free
      and are left untouched)
    - a product's own `metadata["_price_modifiers"]` overrides whose
      EFFECTIVE type — its own explicit override type if given, else the
      schema option's `modifier_type` — is fixed
    - `shipping_methods.price`, `.free_above_amount`, `.min_order_amount`,
      `.max_order_amount`
    - catalogue items of the shop's catalogue: `base_price` and, under
      `data["ecommerce"]`, `compare_at_price`, `cost_per_item`, `currency`,
      the fixed `price_modifiers` leaves and the money fields of
      `["shopify"]["price_fit"]` (`max_over`, `max_under`, `base_offset`)
    - the catalogue categories' own option schemas
      (`data["ecommerce"]["option_schema"]`), fixed `price_modifiers` only

  GUARDED HAZARD: a product write here runs the same
  `MetadataValidator.normalize_product_attrs/1` every `update_product/2`
  save runs (the write itself is a direct changeset + `repo().update/1`,
  NOT `update_product/2` — that function broadcasts a per-product
  `product_updated` event, which must not fire from inside billing's
  still-uncommitted transaction; billing broadcasts `currencies_changed`
  itself once the change commits). The normalizer collapses an explicit
  `%{"type" => ..., "value" => ...}` override to a bare string on ANY
  save, this one included — so a product whose
  override type disagrees with its option schema's default would
  silently have that override's type reverted, an operation where an
  operator has the least reason to expect unrelated data to move. Rather
  than let that happen silently, this function scans every product's
  overrides BEFORE any write and refuses the ENTIRE operation with
  `{:error, {:ambiguous_modifier_overrides, mismatches}}` — `mismatches`
  a list of `%{product_uuid:, option_key:, stored_type:, schema_type:}`
  — if any explicit override's own type disagrees with its option's
  schema default. An explicit override whose type AGREES with the
  schema default is harmless (the normalizer's collapse is lossless
  there) and does not refuse. See `MetadataValidator.normalize_product_attrs/1`
  for the underlying behavior this guards against.

  Never touches carts or orders (§4.9 step 6) — they carry their own
  frozen `currency`/`exchange_rate` (§4.4, §4.5), which is the entire
  point of freezing them; this function does not reference either schema.
  A cart that outlives the change is caught up lazily, by `rebase_cart/1`,
  the next time anything adds to, reprices, merges or converts it.

  ## Product source scope

  Both stores are repriced: the legacy `PhoenixKitEcommerce.Product`
  table, and the catalogue product source
  (`PhoenixKitEcommerce.ProductSource.Catalogue`, backed by
  `phoenix_kit_catalogue`). Both passes always run: a store can carry rows
  from both during a migration window, and leaving either unrepriced would
  be the silent mispricing §4.9 exists to prevent. The legacy pass is a
  harmless no-op once its table is empty.

  The catalogue pass is scoped to the shop's own catalogue — the one the
  `shop_catalogue` config names, found by name directly so a trashed
  catalogue is still found. Another catalogue's rows are never touched.
  The name is resolved inside the operation's own transaction and the row
  is re-checked under the advisory lock, so a permanent delete interleaved
  with the lookup refuses the same way. When the catalogue source is active
  and that catalogue cannot be resolved, the operation refuses with
  `{:error, :no_shop_catalogue}` before any write
  (`base_currency_change_supported/0` says the same);
  under the legacy source the catalogue pass is skipped instead.

  Inside that catalogue there is no status filter: trashed items and
  categories (and those under a trashed category or catalogue) are repriced
  too, since a restore brings a row back with whatever price it was
  trashed with. That is why the rows are queried through the schemas
  instead of `Catalogue.list_items/1` and friends, whose shopper-facing
  default hides `status == "deleted"`.

  Each catalogue row is locked and re-read right before it is written and
  the new values are computed from that fresh row, so a value another
  writer stored after this operation started is not overwritten with a
  stale copy. The write carries `data_owned_paths` for exactly the `data`
  paths this operation changes, `mode: "auto"`,
  `log_metadata: %{"via" => "base_currency_change"}` and `broadcast: false`
  (the catalogue would announce the change before billing's transaction
  commits). `markup_percentage`/`discount_percentage` are percentages, read
  at display time against `base_price`, and are deliberately untouched.

  Catalogue amounts are read the way the storefront reads them
  (`ProductSource.Catalogue.View`): a decimal string or a JSON number, and
  written back as a decimal string (the legacy pass reads strings only). An
  item's `price_modifiers` carry no per-value type. Each key is fixed or
  percent according to the PRICE-AFFECTING option of that key in the merged
  global + category option schema; any other key (an attribute-set key, an
  option that does not affect price) is a discovered option, which the
  storefront prices as fixed, so it is repriced as fixed. An explicit `%{"type", "value"}`
  override keeps its shape and only its `"value"` is scaled.
  Like the legacy scan, a pre-flight scan refuses an explicit override whose
  type disagrees with its option's. Each locked item is checked again so an
  intervening edit gets the same refusal and rolls back earlier writes.

  POLICY: a catalogue item whose stored currency label is missing or is
  neither `old_base_code` nor `new_base_code` is repriced and relabelled all
  the same — the storefront showed its amounts as old-base money, so the new
  base is what they must become. Such items are counted in
  `catalogue_items_relabelled_from_other` so an operator can see how many
  there were; an item already labelled `new_base_code` is not counted.

  Search index: the index holds the base-currency `price`, `compare_at_price`
  and `discount_pct`, and the silent writes above reach it through no event,
  so after the last write the operation queues one rebuild of the whole index
  (`Search.Jobs.enqueue_rebuild/1`) when it wrote a legacy product or a
  catalogue item. The job is inserted inside the transaction: it exists only if
  the change commits. A multiplier of 1 queues none, as it moves no amount and
  the index holds no currency label. The rebuild runs a few seconds after the
  commit; until then the index still answers in old-base terms.

  Locks are taken in one order: the shop catalogue's advisory lock, then every
  catalogue category FOR UPDATE (by uuid), then each item (by uuid) with its
  category FOR SHARE and itself FOR UPDATE, all held until the transaction
  ends. That is the order an item save takes them in, so the two cannot
  deadlock. Neither `create_item` nor `create_category` takes the advisory
  lock, so a category or item created after its worklist was read is picked
  up by one more pass at the end — categories first, then items, in the same
  lock order; one created after that pass is not.

  Returns `{:ok, %{products: n, shipping_methods: n, global_modifiers: n,
  category_modifiers: n, product_modifiers: n, catalogue_items: n,
  catalogue_category_modifiers: n, catalogue_item_modifiers: n,
  catalogue_items_relabelled_from_other: n}}` on success. The modifier counts
  are broken out per store — rather than a single total — because the admin
  confirmation screen (§4.9's first required consequence) has to show an
  operator the blast radius of what they are about to commit to. Each is the
  number of individual FIXED price-modifier VALUES changed in that store;
  percent entries are never counted because they are never touched, and a
  multiplier of 1 changes no value, so every count is 0.
  `catalogue_items` counts every catalogue item processed (its `currency`
  label is always set, like `products`). Returns `{:error, term}` on the
  first failure encountered — including `{:error, {:ambiguous_modifier_overrides, _}}`
  from an override scan. The scans of the legacy products and of the catalogue
  worklist refuse before any write; the one of the late pass (rows created
  during the run) runs after the earlier writes, so it can refuse after them,
  and everything written so far is rolled back with the transaction. A
  failed catalogue write comes back as
  `{:error, {:catalogue_item_reprice_failed, item_uuid, reason}}` or
  `{:error, {:catalogue_category_reprice_failed, category_uuid, reason}}`,
  `reason` being the changeset of the write that was refused, or
  `:malformed_ecommerce_data` when the row's `data` or `data["ecommerce"]`
  is not a JSON object (storable only by raw SQL) — such a row refuses with
  that tagged error instead of raising.
  """
  @spec reprice_for_base_change(String.t(), String.t(), Decimal.t()) ::
          {:ok,
           %{
             products: non_neg_integer(),
             shipping_methods: non_neg_integer(),
             global_modifiers: non_neg_integer(),
             category_modifiers: non_neg_integer(),
             product_modifiers: non_neg_integer(),
             catalogue_items: non_neg_integer(),
             catalogue_category_modifiers: non_neg_integer(),
             catalogue_item_modifiers: non_neg_integer(),
             catalogue_items_relabelled_from_other: non_neg_integer()
           }}
          | {:error, term()}
  def reprice_for_base_change(old_base_code, new_base_code, %Decimal{} = multiplier)
      when is_binary(old_base_code) and is_binary(new_base_code) do
    with :ok <- validate_multiplier(multiplier) do
      atomically(fn -> reprice_in_transaction(old_base_code, new_base_code, multiplier) end)
    end
  end

  # The catalogue scope is resolved INSIDE the transaction, so the name
  # lookup and the advisory lock below cannot straddle a permanent delete of
  # the shop catalogue.
  defp reprice_in_transaction(old_base_code, new_base_code, multiplier) do
    with {:ok, catalogue_uuid} <- resolve_catalogue_scope() do
      do_reprice_for_base_change(old_base_code, new_base_code, multiplier, catalogue_uuid)
    end
  end

  defp validate_multiplier(%Decimal{coef: coef} = multiplier) when is_integer(coef) do
    if Decimal.gt?(multiplier, 0), do: :ok, else: {:error, {:invalid_multiplier, multiplier}}
  end

  defp validate_multiplier(multiplier), do: {:error, {:invalid_multiplier, multiplier}}

  # Inside a caller's transaction (billing's) the caller decides, timeout
  # included. A direct call opens its own, so that a failure midway leaves
  # nothing half-repriced; it is uncapped because a large catalogue is
  # repriced row by row under locks, far beyond the default 15 s.
  defp atomically(fun) do
    if repo().in_transaction?(),
      do: fun.(),
      else: repo().transaction(fn -> commit_or_rollback(fun.()) end, timeout: :infinity)
  end

  defp commit_or_rollback({:ok, result}), do: result
  defp commit_or_rollback({:error, reason}), do: repo().rollback(reason)

  defp do_reprice_for_base_change(old_base_code, new_base_code, multiplier, catalogue_uuid) do
    # Held to the end of the transaction: every trash and restore of a
    # catalogue takes this lock first, so none can interleave with the rows
    # this operation locks one by one.
    :ok = lock_shop_catalogue(catalogue_uuid)

    products = repo().all(Product)
    global_options = Options.get_enabled_global_options()
    catalogue_items = fetch_catalogue_items(catalogue_uuid)

    # Both pre-flight scans of the worklists run BEFORE either store's writes
    # start — see the doc's "GUARDED HAZARD" paragraph. The late pass scans its
    # own items after the earlier writes; a refusal there rolls them back.
    with :ok <- verify_shop_catalogue_exists(catalogue_uuid),
         :ok <- reject_ambiguous_modifier_overrides(products),
         :ok <- reject_ambiguous_catalogue_modifier_overrides(catalogue_items, global_options),
         {:ok, decimal_places} <- fetch_currency_decimal_places(new_base_code),
         {:ok, product_count, product_modifiers} <-
           reprice_products_for_base_change(products, new_base_code, multiplier, decimal_places),
         {:ok, global_modifiers} <-
           reprice_global_options_for_base_change(multiplier, decimal_places),
         {:ok, category_modifiers} <-
           reprice_category_options_for_base_change(multiplier, decimal_places),
         {:ok, shipping_methods} <-
           reprice_shipping_methods_for_base_change(
             new_base_code,
             multiplier,
             decimal_places
           ),
         {:ok, catalogue_category_modifiers, category_uuids} <-
           reprice_catalogue_categories_for_base_change(
             catalogue_uuid,
             multiplier,
             decimal_places
           ),
         {:ok, catalogue_totals, late_category_modifiers} <-
           reprice_catalogue_items_for_base_change(
             catalogue_uuid,
             catalogue_items,
             category_uuids,
             %{
               old_base_code: old_base_code,
               new_base_code: new_base_code,
               multiplier: multiplier,
               decimal_places: decimal_places,
               # The global options writer lock is now held until commit.
               global_options: Options.get_enabled_global_options()
             }
           ),
         :ok <-
           enqueue_search_rebuild(multiplier, product_count + catalogue_totals.written) do
      {:ok,
       %{
         products: product_count,
         shipping_methods: shipping_methods,
         global_modifiers: global_modifiers,
         category_modifiers: category_modifiers,
         product_modifiers: product_modifiers,
         catalogue_items: catalogue_totals.items,
         catalogue_category_modifiers: catalogue_category_modifiers + late_category_modifiers,
         catalogue_item_modifiers: catalogue_totals.modifiers,
         catalogue_items_relabelled_from_other: catalogue_totals.relabelled_from_other
       }}
    end
  end

  # The search index holds the base-currency `price`, `compare_at_price` and
  # `discount_pct` of every product, and the writes above are silent (the
  # catalogue broadcast is off), so the index is rebuilt: inside the
  # transaction, so the job exists only if the change commits. The whole
  # index rather than one catalogue: it covers the shop's one product source
  # only, and a rebuild with no arguments is the job billing's
  # `currencies_changed` announcement asks for after the commit, so the two
  # are one job. A relabel moves no amount and the index holds no currency
  # label, so it has nothing to rebuild.
  defp enqueue_search_rebuild(multiplier, written) do
    if written > 0 and not relabel_only?(multiplier) do
      case SearchJobs.enqueue_rebuild(nil) do
        {:ok, _job} -> :ok
        {:error, reason} -> {:error, {:search_rebuild_failed, reason}}
      end
    else
      :ok
    end
  end

  # Pre-flight, before any write: refuses the WHOLE operation if any
  # product's override is stored in the explicit `%{"type" => ...,
  # "value" => ...}` format with a type that disagrees with its option's
  # schema default — see the moduledoc's "GUARDED HAZARD" paragraph for
  # why. Reuses `override_effective_type_and_amount/2` rather than a
  # second parser: that function's contract already guarantees its
  # returned type can differ from the schema default ONLY when the
  # override carried an explicit, disagreeing `"type"` of its own — a
  # bare-string or type-less override always echoes the schema default
  # back unchanged (see that function's clauses).
  defp reject_ambiguous_modifier_overrides(products) do
    case Enum.flat_map(products, &product_modifier_mismatches/1) do
      [] -> :ok
      mismatches -> {:error, {:ambiguous_modifier_overrides, mismatches}}
    end
  end

  defp product_modifier_mismatches(product) do
    overrides = get_in(product.metadata || %{}, ["_price_modifiers"]) || %{}

    if overrides == %{} do
      []
    else
      schema_by_key = product_option_schema_by_key(product)

      Enum.flat_map(overrides, fn {key, values} ->
        option_modifier_mismatches(product.uuid, key, values, Map.get(schema_by_key, key))
      end)
    end
  end

  defp option_modifier_mismatches(product_uuid, key, values, schema_type) when is_map(values) do
    Enum.reduce(values, [], fn {_value, modifier}, acc ->
      accumulate_modifier_mismatch(acc, product_uuid, key, modifier, schema_type)
    end)
  end

  defp option_modifier_mismatches(_product_uuid, _key, _values, _schema_type), do: []

  defp accumulate_modifier_mismatch(acc, product_uuid, key, modifier, schema_type) do
    case override_effective_type_and_amount(modifier, schema_type) do
      {stored_type, amount}
      when not is_nil(schema_type) and not is_nil(amount) and stored_type != schema_type ->
        mismatch = %{
          product_uuid: product_uuid,
          option_key: key,
          stored_type: stored_type,
          schema_type: schema_type
        }

        [mismatch | acc]

      _ ->
        acc
    end
  end

  @doc """
  Whether a base-currency change can be made on this shop right now: `:ok`,
  or the `{:error, reason}` `reprice_for_base_change/3` would refuse with.

  A screen that offers the change asks this BEFORE its confirmation step,
  shows `PhoenixKitEcommerce.Errors.message/1` of the reason and disables
  the confirm action, so the refusal is stated up front rather than
  surfacing as a failed save.
  """
  @spec base_currency_change_supported() :: :ok | {:error, :no_shop_catalogue}
  def base_currency_change_supported do
    with {:ok, _catalogue_uuid} <- resolve_catalogue_scope() do
      :ok
    end
  end

  defp fetch_currency_decimal_places(code) do
    case repo().get_by(Currency, code: code) do
      %Currency{decimal_places: places} -> {:ok, places}
      nil -> {:error, {:unknown_currency, code}}
    end
  end

  defp reprice_amount(nil, _multiplier, _decimal_places), do: nil

  defp reprice_amount(%Decimal{} = amount, multiplier, decimal_places) do
    if relabel_only?(multiplier) do
      amount
    else
      amount
      |> Decimal.mult(multiplier)
      |> Decimal.round(decimal_places)
    end
  end

  # A multiplier of 1 only relabels: amounts stay as stored, unrounded.
  defp relabel_only?(multiplier), do: Decimal.equal?(multiplier, 1)

  # What a recognised fixed modifier value adds to a counter: the counters say
  # how many values were CHANGED, and a relabel changes none.
  defp changed_values(multiplier), do: if(relabel_only?(multiplier), do: 0, else: 1)

  defp maybe_put_repriced(attrs, _field, nil, _multiplier, _decimal_places), do: attrs

  defp maybe_put_repriced(attrs, field, %Decimal{} = amount, multiplier, decimal_places) do
    Map.put(attrs, field, reprice_amount(amount, multiplier, decimal_places))
  end

  # Reprices a FIXED modifier's stored decimal string. Non-numeric or
  # empty values are left untouched rather than raising — a malformed
  # stored value is a pre-existing data problem this operation should not
  # newly fail on.
  defp reprice_modifier_string(amount_str, _multiplier, _decimal_places)
       when not is_binary(amount_str),
       do: :skip

  defp reprice_modifier_string(amount_str, multiplier, decimal_places) do
    case Decimal.parse(amount_str) do
      {decimal, ""} ->
        if relabel_only?(multiplier) do
          {:ok, amount_str}
        else
          {:ok,
           decimal |> reprice_amount(multiplier, decimal_places) |> Decimal.to_string(:normal)}
        end

      _ ->
        :skip
    end
  end

  # ---- Products ----

  defp reprice_products_for_base_change(products, new_base_code, multiplier, decimal_places) do
    Enum.reduce_while(products, {:ok, 0, 0}, fn product, {:ok, products, modifiers} ->
      {new_metadata, changed} = reprice_product_overrides(product, multiplier, decimal_places)

      attrs =
        %{"currency" => new_base_code}
        |> Map.put("price", reprice_amount(product.price, multiplier, decimal_places))
        |> maybe_put_repriced(
          "compare_at_price",
          product.compare_at_price,
          multiplier,
          decimal_places
        )
        |> maybe_put_repriced("cost_per_item", product.cost_per_item, multiplier, decimal_places)
        |> maybe_put_metadata(changed, new_metadata)
        # The same normalizer `update_product/2` applies, then a DIRECT
        # write: `update_product/2` itself broadcasts a per-product
        # `product_updated` event, and this runs INSIDE billing's still-open
        # transaction — every open storefront tab would re-read a price the
        # transaction may yet roll back. Billing broadcasts
        # `{:currencies_changed, _}` once the base change commits, which is
        # what the storefront reloads on.
        |> MetadataValidator.normalize_product_attrs()

      case product |> Product.changeset(attrs) |> repo().update() do
        {:ok, _updated} -> {:cont, {:ok, products + 1, modifiers + changed}}
        {:error, reason} -> {:halt, {:error, {:product_reprice_failed, product.uuid, reason}}}
      end
    end)
  end

  defp maybe_put_metadata(attrs, 0, _new_metadata), do: attrs

  defp maybe_put_metadata(attrs, _changed, new_metadata),
    do: Map.put(attrs, "metadata", new_metadata)

  # Reprices a product's own `metadata["_price_modifiers"]` overrides
  # (options/options.ex) whose EFFECTIVE type is fixed. An override may be
  # a bare decimal string (inherits the option's own `modifier_type`) or a
  # `%{"type" => ..., "value" => ...}` map (explicit override type) —
  # `options/options.ex`'s `get_effective_modifier_info/3` uses the same
  # precedence to decide what a shopper is charged.
  defp reprice_product_overrides(product, multiplier, decimal_places) do
    overrides = get_in(product.metadata || %{}, ["_price_modifiers"]) || %{}

    if overrides == %{} do
      {product.metadata, 0}
    else
      schema_by_key = product_option_schema_by_key(product)

      {new_overrides, count} =
        Enum.reduce(overrides, {%{}, 0}, fn {key, values}, {acc, count} ->
          default_type = Map.get(schema_by_key, key)

          {new_values, changed} =
            reprice_override_values(
              values,
              default_type,
              multiplier,
              decimal_places,
              &override_effective_type_and_amount/2
            )

          {Map.put(acc, key, new_values), count + changed}
        end)

      {Map.put(product.metadata, "_price_modifiers", new_overrides), count}
    end
  end

  # Shared by the reprice pass and the pre-flight ambiguous-override scan
  # — both need "what modifier_type does the merged (global + category)
  # option schema declare for this product's option key", keyed for O(1)
  # lookup per override key.
  defp product_option_schema_by_key(product) do
    product
    |> Options.get_option_schema_for_product()
    |> Map.new(fn opt -> {opt["key"], opt["modifier_type"]} end)
  end

  # `effective` reads a modifier's type and amount: the legacy and the
  # catalogue store differ in which stored shapes it understands.
  defp reprice_override_values(values, default_type, multiplier, decimal_places, effective)
       when is_map(values) do
    Enum.reduce(values, {%{}, 0}, fn {value, modifier}, {acc, count} ->
      reprice_one_override_value(
        {acc, count},
        value,
        modifier,
        effective.(modifier, default_type),
        multiplier,
        decimal_places
      )
    end)
  end

  defp reprice_override_values(values, _default_type, _multiplier, _decimal_places, _effective),
    do: {values, 0}

  defp reprice_one_override_value(
         {acc, count},
         value,
         modifier,
         {"fixed", amount_str},
         multiplier,
         decimal_places
       ) do
    case reprice_modifier_string(amount_str, multiplier, decimal_places) do
      {:ok, new_amount} ->
        # A multiplier of 1 keeps the modifier as stored, whatever its JSON type.
        repriced =
          if relabel_only?(multiplier),
            do: modifier,
            else: put_modifier_amount(modifier, new_amount)

        {Map.put(acc, value, repriced), count + changed_values(multiplier)}

      :skip ->
        {Map.put(acc, value, modifier), count}
    end
  end

  defp reprice_one_override_value(
         {acc, count},
         value,
         modifier,
         _not_fixed,
         _multiplier,
         _decimal_places
       ) do
    {Map.put(acc, value, modifier), count}
  end

  # An explicit `%{"type", "value"}` override keeps its shape; only the
  # amount moves.
  defp put_modifier_amount(%{} = modifier, amount), do: Map.put(modifier, "value", amount)
  defp put_modifier_amount(_modifier, amount), do: amount

  # Mirrors the precedence `options/options.ex`'s private
  # `get_override_info/2` + `parse_modifier_value/1` use: an explicit
  # `"type"` on the override wins, otherwise the option schema's own
  # `modifier_type` applies.
  defp override_effective_type_and_amount(%{"type" => type, "value" => value}, default_type)
       when is_binary(value) and value != "" do
    {type || default_type, value}
  end

  defp override_effective_type_and_amount(%{"value" => value}, default_type)
       when is_binary(value) and value != "" do
    {default_type, value}
  end

  defp override_effective_type_and_amount(value, default_type)
       when is_binary(value) and value != "" do
    {default_type, value}
  end

  defp override_effective_type_and_amount(_modifier, _default_type), do: {nil, nil}

  # The same, for a catalogue item: its writer may have stored a JSON number,
  # which the storefront reads as the string `normalize_amount/1` makes. The
  # normalized copy is only read, never written back for a multiplier of 1.
  defp catalogue_effective_type_and_amount(modifier, default_type) do
    modifier
    |> CatalogueView.normalize_amount()
    |> override_effective_type_and_amount(default_type)
  end

  # ---- Option schemas (global + category) ----

  defp reprice_global_options_for_base_change(multiplier, decimal_places) do
    # Read, re-price and write under the options lock: a list read before it
    # and written back whole would erase an option or value another writer
    # (a CSV import, a second admin) added in between.
    result =
      Options.transform_global_options(fn
        [] ->
          {:unchanged, 0}

        options ->
          options
          |> reprice_option_definitions(multiplier, decimal_places)
          |> write_if_changed(options)
      end)

    case result do
      {:ok, count} -> {:ok, count}
      {:error, reason} -> {:error, {:global_options_reprice_failed, reason}}
    end
  end

  defp reprice_category_options_for_base_change(multiplier, decimal_places) do
    Category
    |> repo().all()
    |> Enum.reduce_while({:ok, 0}, fn category, {:ok, count} ->
      reprice_one_category(category, count, multiplier, decimal_places)
    end)
  end

  defp reprice_one_category(%Category{option_schema: []}, count, _multiplier, _decimal_places) do
    {:cont, {:ok, count}}
  end

  # Re-priced from the list as it is stored under the category's lock, not
  # from the copy `reprice_category_options_for_base_change/2` listed.
  defp reprice_one_category(%Category{} = category, count, multiplier, decimal_places) do
    result =
      Options.transform_category_options(category, fn current ->
        current
        |> reprice_option_definitions(multiplier, decimal_places)
        |> write_if_changed(current)
      end)

    case result do
      {:ok, changed} ->
        {:cont, {:ok, count + changed}}

      {:error, reason} ->
        {:halt, {:error, {:category_options_reprice_failed, category.uuid, reason}}}
    end
  end

  # A list that comes out as it went in (a relabel, or nothing fixed in it) is
  # not written back, so a stored list that no longer passes validation does
  # not stop the operation.
  defp write_if_changed({options, count}, options), do: {:unchanged, count}
  defp write_if_changed({new_options, count}, _stored), do: {:ok, new_options, count}

  # A definition with no `modifier_type` is a fixed one: the storefront
  # prices it that way (`Options.get_effective_modifier_info/3`'s fallback,
  # `Map.get(opt, "modifier_type", "fixed")` elsewhere), and a catalogue
  # category's `option_schema` is stored as written, without the
  # `put_new("modifier_type", "fixed")` the legacy schemas get. Matching only
  # an explicit `"fixed"` left such a surcharge in the old currency.
  defp reprice_option_definitions(options, multiplier, decimal_places) do
    Enum.map_reduce(options, 0, fn opt, count ->
      if fixed_definition?(opt) do
        {new_modifiers, changed} =
          reprice_modifier_map(opt["price_modifiers"], multiplier, decimal_places)

        {Map.put(opt, "price_modifiers", new_modifiers), count + changed}
      else
        {opt, count}
      end
    end)
  end

  defp fixed_definition?(%{"price_modifiers" => modifiers} = opt) when is_map(modifiers),
    do: Map.get(opt, "modifier_type", "fixed") == "fixed"

  defp fixed_definition?(_opt), do: false

  defp reprice_modifier_map(modifiers, multiplier, decimal_places) do
    Enum.reduce(modifiers, {%{}, 0}, fn {value, amount_str}, {acc, count} ->
      case reprice_modifier_string(amount_str, multiplier, decimal_places) do
        {:ok, new_amount} ->
          {Map.put(acc, value, new_amount), count + changed_values(multiplier)}

        :skip ->
          {Map.put(acc, value, amount_str), count}
      end
    end)
  end

  # ---- Shipping methods ----

  defp reprice_shipping_methods_for_base_change(new_base_code, multiplier, decimal_places) do
    ShippingMethod
    |> repo().all()
    |> Enum.reduce_while({:ok, 0}, fn method, {:ok, count} ->
      attrs =
        %{}
        |> Map.put("price", reprice_amount(method.price, multiplier, decimal_places))
        |> maybe_put_repriced(
          "free_above_amount",
          method.free_above_amount,
          multiplier,
          decimal_places
        )
        |> maybe_put_repriced(
          "min_order_amount",
          method.min_order_amount,
          multiplier,
          decimal_places
        )
        |> maybe_put_repriced(
          "max_order_amount",
          method.max_order_amount,
          multiplier,
          decimal_places
        )
        |> Map.put("currency", new_base_code)

      case update_shipping_method(method, attrs) do
        {:ok, _updated} ->
          {:cont, {:ok, count + 1}}

        {:error, reason} ->
          {:halt, {:error, {:shipping_method_reprice_failed, method.uuid, reason}}}
      end
    end)
  end

  # ---- Catalogue product source ----
  #
  # See `reprice_for_base_change/3`'s doc ("Product source scope").

  @base_change_log_metadata %{"via" => "base_currency_change"}
  @item_write_failure_key {__MODULE__, :catalogue_item_write_failure}
  @price_fit_money_fields ["max_over", "max_under", "base_offset"]

  defp catalogue_loaded? do
    Code.ensure_loaded?(PhoenixKitCatalogue.Catalogue)
  end

  # `{:ok, uuid}` of the shop's catalogue, `{:ok, nil}` when there is none
  # to reprice (no catalogue package, or the legacy source with nothing
  # named), `{:error, :no_shop_catalogue}` when the catalogue source cannot
  # say which catalogue is the shop's.
  defp resolve_catalogue_scope do
    cond do
      not catalogue_loaded?() -> {:ok, nil}
      uuid = shop_catalogue_uuid() -> {:ok, uuid}
      ProductSource.current() == ProductSource.Catalogue -> {:error, :no_shop_catalogue}
      true -> {:ok, nil}
    end
  end

  # Straight from the table by name rather than `Query.catalogue_uuid/0`,
  # which lists only non-deleted catalogues: a trashed shop catalogue is
  # still the shop's. A live catalogue wins over a trashed one of that name.
  defp shop_catalogue_uuid do
    case get_config("shop_catalogue") do
      name when is_binary(name) and name != "" ->
        repo().one(
          from(c in CatCatalogue,
            where: c.name == ^name,
            order_by: [
              asc: fragment("? = 'deleted'", c.status),
              asc: c.position,
              asc: fragment("lower(?)", c.name),
              asc: c.uuid
            ],
            limit: 1,
            select: c.uuid
          )
        )

      _ ->
        nil
    end
  end

  # `nil`: no catalogue package, or nothing to reprice (`resolve_catalogue_scope/0`).
  defp lock_shop_catalogue(nil), do: :ok
  defp lock_shop_catalogue(catalogue_uuid), do: Catalogue.lock_catalogue!(catalogue_uuid)

  # The advisory lock is keyed on the uuid, not on the row, so it does not
  # prove the catalogue still exists: a permanent delete interleaved with
  # the name lookup (both inside this transaction) must refuse, not reprice
  # a phantom catalogue.
  defp verify_shop_catalogue_exists(nil), do: :ok

  defp verify_shop_catalogue_exists(catalogue_uuid) do
    if repo().get(CatCatalogue, catalogue_uuid), do: :ok, else: {:error, :no_shop_catalogue}
  end

  # No status filter: see the doc. Used for the pre-flight scan and as the
  # worklist; every row is re-read under its lock before it is written.
  defp fetch_catalogue_items(nil), do: []

  defp fetch_catalogue_items(catalogue_uuid) do
    repo().all(
      from(i in CatItem,
        where: i.catalogue_uuid == ^catalogue_uuid,
        order_by: i.uuid,
        preload: [:category]
      )
    )
  end

  # The worklists were read before the row locks were taken, so a row
  # created since is not in them. One more pass at the end picks up what is
  # not yet in the new base — categories first, then items, in the same
  # lock order the main passes take; it does not loop, a row created after
  # it is a window this operation leaves open.
  defp reprice_catalogue_items_for_base_change(catalogue_uuid, items, category_uuids, ctx) do
    with {:ok, totals} <- reprice_catalogue_item_list(items, ctx),
         {:ok, late_category_modifiers} <-
           reprice_late_catalogue_categories(catalogue_uuid, category_uuids, ctx),
         {:ok, late_totals} <- reprice_late_catalogue_items(catalogue_uuid, items, ctx) do
      {:ok, Map.merge(totals, late_totals, fn _key, a, b -> a + b end), late_category_modifiers}
    end
  end

  defp reprice_late_catalogue_items(catalogue_uuid, items, ctx) do
    late = fetch_late_catalogue_items(catalogue_uuid, items, ctx.new_base_code)

    with :ok <- reject_ambiguous_catalogue_modifier_overrides(late, ctx.global_options) do
      reprice_catalogue_item_list(late, ctx)
    end
  end

  # `Catalogue.create_category/2` takes no catalogue advisory lock, so —
  # like an item — a category created after the categories worklist was
  # read is picked up here, before the late item pass.
  defp reprice_late_catalogue_categories(nil, _seen_category_uuids, _ctx), do: {:ok, 0}

  defp reprice_late_catalogue_categories(catalogue_uuid, seen_category_uuids, ctx) do
    late =
      repo().all(
        from(c in CatCategory,
          where: c.catalogue_uuid == ^catalogue_uuid and c.uuid not in ^seen_category_uuids,
          order_by: c.uuid,
          select: c.uuid
        )
      )

    reprice_catalogue_category_uuids(late, ctx.multiplier, ctx.decimal_places)
  end

  defp fetch_late_catalogue_items(nil, _items, _new_base_code), do: []

  defp fetch_late_catalogue_items(catalogue_uuid, items, new_base_code) do
    seen = Enum.map(items, & &1.uuid)

    repo().all(
      from(i in CatItem,
        where: i.catalogue_uuid == ^catalogue_uuid and i.uuid not in ^seen,
        where:
          fragment("(? #>> '{ecommerce,currency}') IS DISTINCT FROM ?", i.data, ^new_base_code),
        order_by: i.uuid,
        preload: [:category]
      )
    )
  end

  defp reprice_catalogue_item_list(items, ctx) do
    initial = %{items: 0, written: 0, modifiers: 0, relabelled_from_other: 0}

    Enum.reduce_while(items, {:ok, initial}, fn item, {:ok, totals} ->
      case reprice_one_catalogue_item(item, ctx) do
        {:ok, :gone} ->
          {:cont, {:ok, totals}}

        {:ok, outcome} ->
          {:cont, {:ok, add_item_outcome(totals, outcome)}}

        {:error, {:ambiguous_modifier_overrides, _}} = error ->
          {:halt, error}

        {:error, reason} ->
          {:halt, {:error, {:catalogue_item_reprice_failed, item.uuid, reason}}}
      end
    end)
  end

  defp add_item_outcome(totals, outcome) do
    %{
      items: totals.items + 1,
      written: totals.written + if(outcome.written?, do: 1, else: 0),
      modifiers: totals.modifiers + outcome.modifiers,
      relabelled_from_other:
        totals.relabelled_from_other + if(outcome.other_label?, do: 1, else: 0)
    }
  end

  # `with_locked_items/2` answers any failed transaction with one generic
  # row error, so the write's own reason (a changeset) is handed past it
  # through the process dictionary and put back into `{:error, _}`.
  defp reprice_one_catalogue_item(item, ctx) do
    Process.delete(@item_write_failure_key)

    result =
      CatalogueWrites.with_locked_items([item], fn locked ->
        case Map.fetch(locked, item.uuid) do
          {:ok, fresh} when fresh.catalogue_uuid == item.catalogue_uuid ->
            reprice_fetched_item(fresh, ctx)

          _ ->
            {:ok, :gone}
        end
      end)

    # Taken in both branches: a refusal that rolled nothing back inside the
    # catalogue (an ambiguous override, a malformed row) comes back as
    # `{:ok, {:error, _}}` and must not leave the key in the caller's process.
    failure = Process.delete(@item_write_failure_key)

    case result do
      {:ok, outcome} -> outcome
      {:error, generic} -> {:error, failure || generic}
    end
  end

  # Any error the locked pass returns is handed past `with_locked_items/2`'s
  # generic row error through the process dictionary.
  defp reprice_fetched_item(fresh, ctx) do
    case reprice_locked_item(fresh, ctx) do
      {:error, reason} = error ->
        Process.put(@item_write_failure_key, reason)
        error

      other ->
        other
    end
  end

  defp reprice_locked_item(item, ctx) do
    fresh = repo().preload(item, :category)

    with :ok <- reject_ambiguous_catalogue_modifier_overrides([fresh], ctx.global_options) do
      write_repriced_item(fresh, ctx)
    end
  end

  defp write_repriced_item(fresh, ctx) do
    # A corrupt row — a non-map `data` or `ecommerce`, storable only by raw
    # SQL — refuses with a tagged error instead of raising: the contract is
    # `{:error, term}`, and only a cut-short lock wait raises.
    with %{} = data <- fresh.data || %{},
         %{} = ecommerce <- Map.get(data, "ecommerce", %{}),
         modifiers when is_map(modifiers) or is_nil(modifiers) <- ecommerce["price_modifiers"] do
      do_write_repriced_item(fresh, data, ecommerce, ctx)
    else
      _ -> {:error, :malformed_ecommerce_data}
    end
  end

  defp do_write_repriced_item(fresh, data, ecommerce, ctx) do
    types = catalogue_modifier_types(ctx.global_options, fresh.category)

    {new_ecommerce, modifiers} = reprice_catalogue_ecommerce(ecommerce, types, ctx)
    new_data = Map.put(data, "ecommerce", new_ecommerce)
    new_price = reprice_amount(fresh.base_price, ctx.multiplier, ctx.decimal_places)

    outcome = %{
      modifiers: modifiers,
      written?: false,
      other_label?: Map.get(ecommerce, "currency") not in [ctx.old_base_code, ctx.new_base_code]
    }

    if new_data == data and same_amount?(new_price, fresh.base_price) do
      {:ok, outcome}
    else
      paths = ShopifyAttribution.changed_paths(data, new_data)

      opts = [
        data_owned_paths: paths,
        logged_data_paths: paths,
        mode: "auto",
        broadcast: false,
        log_metadata: @base_change_log_metadata
      ]

      case Catalogue.update_item(fresh, %{"data" => new_data, "base_price" => new_price}, opts) do
        {:ok, _updated} ->
          {:ok, %{outcome | written?: true}}

        {:error, reason} ->
          {:error, reason}
      end
    end
  end

  defp same_amount?(nil, nil), do: true
  defp same_amount?(%Decimal{} = a, %Decimal{} = b), do: Decimal.equal?(a, b)
  defp same_amount?(_a, _b), do: false

  defp reprice_catalogue_ecommerce(ecommerce, types, ctx) do
    repriced =
      ecommerce
      |> Map.put("currency", ctx.new_base_code)
      |> reprice_stored_amount("compare_at_price", ctx)
      |> reprice_stored_amount("cost_per_item", ctx)
      |> reprice_price_fit(ctx)

    case Map.get(ecommerce, "price_modifiers") do
      %{} = stored when map_size(stored) > 0 ->
        {price_modifiers, modifiers} =
          reprice_catalogue_price_modifiers(stored, types, ctx.multiplier, ctx.decimal_places)

        {Map.put(repriced, "price_modifiers", price_modifiers), modifiers}

      _ ->
        {repriced, 0}
    end
  end

  # An amount a catalogue writer stored as a decimal string or a JSON
  # number, read like the storefront reads it and written back as a string.
  # A multiplier of 1 leaves it as stored.
  defp reprice_stored_amount(map, key, ctx) do
    with false <- relabel_only?(ctx.multiplier),
         %Decimal{} = amount <- CatalogueView.to_decimal(Map.get(map, key)) do
      repriced = reprice_amount(amount, ctx.multiplier, ctx.decimal_places)
      Map.put(map, key, Decimal.to_string(repriced, :normal))
    else
      _ -> map
    end
  end

  defp reprice_price_fit(%{"shopify" => %{"price_fit" => %{} = fit} = shopify} = ecommerce, ctx) do
    new_fit = Enum.reduce(@price_fit_money_fields, fit, &reprice_stored_amount(&2, &1, ctx))
    Map.put(ecommerce, "shopify", Map.put(shopify, "price_fit", new_fit))
  end

  defp reprice_price_fit(ecommerce, _ctx), do: ecommerce

  # A key that is not a PRICE-AFFECTING option of the merged schema is
  # repriced as fixed: the storefront prices every other key (one from an
  # attribute set, or from an option that does not affect price) as a
  # discovered option, and discovered options are always fixed. On a shop
  # synced from Shopify that is the ordinary case, every variant price lives
  # under a set key, so skipping those would leave every surcharge in the old
  # currency next to a repriced `base_price`.
  defp reprice_catalogue_price_modifiers(price_modifiers, types, multiplier, decimal_places) do
    Enum.reduce(price_modifiers, {%{}, 0}, fn {key, values}, {acc, count} ->
      default_type = Map.get(types, key) || "fixed"

      {new_values, changed} =
        reprice_override_values(
          values,
          default_type,
          multiplier,
          decimal_places,
          &catalogue_effective_type_and_amount/2
        )

      {Map.put(acc, key, new_values), count + changed}
    end)
  end

  # The merge `Options.get_option_schema_for_product/1` does (category over
  # global by key), restricted to the options the storefront prices from the
  # schema. It cannot call that function: it matches
  # `PhoenixKitEcommerce.Category`, and a catalogue item's category is a
  # `PhoenixKitCatalogue.Schemas.Category`.
  defp catalogue_modifier_types(global_options, category) do
    global_options
    |> Options.merge_schemas(catalogue_category_option_schema(category))
    |> Options.get_price_affecting_specs()
    |> Map.new(fn opt -> {opt["key"], opt["modifier_type"]} end)
  end

  defp catalogue_category_option_schema(%{data: data}) when is_map(data) do
    case safe_get_in(data, ["ecommerce", "option_schema"]) do
      options when is_list(options) -> options
      _ -> []
    end
  end

  # Also an uncategorised item (`nil`).
  defp catalogue_category_option_schema(_category), do: []

  # `get_in/2` raises on a non-map intermediate (a corrupt JSON shape
  # storable only by raw SQL); the scans must not raise — the write refuses
  # the row with a tagged error when it reaches it.
  defp safe_get_in(term, []), do: term
  defp safe_get_in(term, _path) when not is_map(term), do: nil
  defp safe_get_in(map, [key | rest]), do: safe_get_in(Map.get(map, key), rest)

  # Pre-flight: same contract as `reject_ambiguous_modifier_overrides/1`,
  # with `item_uuid:` in the mismatches so the two sources are never
  # conflated. Before any write for the worklist; the late pass runs it after
  # the earlier writes, which the transaction then rolls back.
  defp reject_ambiguous_catalogue_modifier_overrides(items, global_options) do
    case Enum.flat_map(items, &catalogue_item_modifier_mismatches(&1, global_options)) do
      [] -> :ok
      mismatches -> {:error, {:ambiguous_modifier_overrides, mismatches}}
    end
  end

  defp catalogue_item_modifier_mismatches(item, global_options) do
    price_modifiers = safe_get_in(item.data, ["ecommerce", "price_modifiers"]) || %{}

    if not is_map(price_modifiers) or map_size(price_modifiers) == 0 do
      []
    else
      types = catalogue_modifier_types(global_options, item.category)

      Enum.flat_map(price_modifiers, fn {key, values} ->
        catalogue_option_modifier_mismatches(item.uuid, key, values, Map.get(types, key))
      end)
    end
  end

  defp catalogue_option_modifier_mismatches(item_uuid, key, values, schema_type)
       when is_map(values) do
    Enum.reduce(values, [], fn {_value, modifier}, acc ->
      accumulate_catalogue_modifier_mismatch(acc, item_uuid, key, modifier, schema_type)
    end)
  end

  defp catalogue_option_modifier_mismatches(_item_uuid, _key, _values, _schema_type), do: []

  defp accumulate_catalogue_modifier_mismatch(acc, item_uuid, key, modifier, schema_type) do
    case catalogue_effective_type_and_amount(modifier, schema_type) do
      {stored_type, amount}
      when not is_nil(schema_type) and not is_nil(amount) and stored_type != schema_type ->
        mismatch = %{
          item_uuid: item_uuid,
          option_key: key,
          stored_type: stored_type,
          schema_type: schema_type
        }

        [mismatch | acc]

      _ ->
        acc
    end
  end

  # ---- Catalogue categories ----

  defp reprice_catalogue_categories_for_base_change(nil, _multiplier, _decimal_places),
    do: {:ok, 0, []}

  defp reprice_catalogue_categories_for_base_change(catalogue_uuid, multiplier, decimal_places) do
    category_uuids =
      repo().all(
        from(c in CatCategory,
          where: c.catalogue_uuid == ^catalogue_uuid,
          order_by: c.uuid,
          select: c.uuid
        )
      )

    with {:ok, count} <-
           reprice_catalogue_category_uuids(category_uuids, multiplier, decimal_places) do
      {:ok, count, category_uuids}
    end
  end

  defp reprice_catalogue_category_uuids(category_uuids, multiplier, decimal_places) do
    Enum.reduce_while(category_uuids, {:ok, 0}, fn category_uuid, {:ok, count} ->
      reprice_one_catalogue_category(category_uuid, count, multiplier, decimal_places)
    end)
  end

  defp reprice_one_catalogue_category(category_uuid, count, multiplier, decimal_places) do
    # Re-read under the row lock; the catalogue lock is already held.
    category =
      repo().one(from(c in CatCategory, where: c.uuid == ^category_uuid, lock: "FOR UPDATE"))

    options = catalogue_category_option_schema(category)

    {new_options, changed} =
      if options == [],
        do: {options, 0},
        else: reprice_option_definitions(options, multiplier, decimal_places)

    if new_options == options do
      {:cont, {:ok, count + changed}}
    else
      write_repriced_category(category, new_options, count + changed)
    end
  end

  defp write_repriced_category(category, new_options, new_count) do
    data = category.data || %{}
    ecommerce = Map.put(Map.get(data, "ecommerce") || %{}, "option_schema", new_options)

    # The item writes log their changed paths; the category write logs its one
    # path the same way, so its `category.updated` entry shows the change.
    opts = [
      data_owned_paths: [["ecommerce", "option_schema"]],
      logged_data_paths: [["ecommerce", "option_schema"]],
      mode: "auto",
      broadcast: false,
      log_metadata: @base_change_log_metadata
    ]

    case Catalogue.update_category(
           category,
           %{"data" => Map.put(data, "ecommerce", ecommerce)},
           opts
         ) do
      {:ok, _updated} ->
        {:cont, {:ok, new_count}}

      {:error, reason} ->
        {:halt, {:error, {:catalogue_category_reprice_failed, category.uuid, reason}}}
    end
  end

  # ============================================
  # PRIVATE HELPERS
  # ============================================

  # Format cart item description including selected_specs
  defp format_item_description(%CartItem{product_slug: slug, selected_specs: specs})
       when specs == %{} or is_nil(specs) do
    slug
  end

  defp format_item_description(%CartItem{product_slug: slug} = item) do
    specs_text =
      item
      |> SelectedSpecs.labels()
      |> Enum.map_join(", ", fn {key, value} -> "#{Options.humanize_key(key)}: #{value}" end)

    "#{slug} (#{specs_text})"
  end

  # The dashboard's totals come from the ACTIVE product source: under the
  # catalogue source the legacy tables are empty or stale.
  defp count_products(opts \\ []) do
    ProductSource.current().count_products(opts)
  rescue
    _ -> 0
  end

  defp count_products_by_status(status), do: count_products(status: status)

  defp count_products_by_type(product_type), do: count_products(product_type: product_type)

  defp count_categories do
    ProductSource.current().count_categories()
  rescue
    _ -> 0
  end

  # Max length for a user-supplied search term. Anything longer is
  # truncated: ILIKE against unindexed JSONB expansions is linear in both
  # pattern and row count, so an unbounded public `?search=` param would be
  # a cheap seq-scan amplifier.
  @max_search_term_length 100

  # Builds a safe `%term%` ILIKE pattern from raw user input: caps the
  # length, strips NUL bytes (Postgres rejects them in text params), and
  # escapes LIKE metacharacters so `%`, `_`, and `\` match literally —
  # a search for "100%" must not match every "100", and SKUs routinely
  # contain underscores.
  defp search_like_pattern(search) do
    escaped =
      search
      |> String.replace(<<0>>, "")
      |> String.slice(0, @max_search_term_length)
      |> String.replace("\\", "\\\\")
      |> String.replace("%", "\\%")
      |> String.replace("_", "\\_")

    "%#{escaped}%"
  end

  defp maybe_preload(query, nil), do: query
  defp maybe_preload(query, preloads), do: preload(query, ^preloads)

  # Shipping filters
  defp filter_shipping_by_active(query, nil), do: query
  defp filter_shipping_by_active(query, active), do: where(query, [s], s.active == ^active)

  # Cart helpers

  # Find cart item by product identity (see `product_lookup_key/1` and
  # `cart_item_lookup_key/1`) and selected_specs. A legacy product matches
  # on the row's own `product_uuid`; a catalogue-backed one has that column
  # nil, so it matches on `metadata["catalogue_item_uuid"]` instead - without
  # this, re-adding the same catalogue product would never find the line it
  # just inserted and would duplicate the row on every add instead of
  # bumping quantity.
  #
  # `keyed?` says which shape `specs` is in (`PhoenixKitEcommerce.SelectedSpecs`):
  # value keys only ever match a keyed line, and labels only an unkeyed one,
  # so a new selection is never added onto a line stored before keys were the
  # identity whose label merely reads the same as some value's key.
  defp find_cart_item_by_specs(cart_uuid, {:product_uuid, product_uuid}, specs, _keyed?)
       when map_size(specs) == 0 do
    CartItem
    |> where([i], i.cart_uuid == ^cart_uuid and i.product_uuid == ^product_uuid)
    |> where([i], i.selected_specs == ^%{})
    |> repo().one()
  end

  defp find_cart_item_by_specs(cart_uuid, {:product_uuid, product_uuid}, specs, _keyed?)
       when is_map(specs) do
    CartItem
    |> where([i], i.cart_uuid == ^cart_uuid and i.product_uuid == ^product_uuid)
    |> where([i], i.selected_specs == ^specs)
    |> repo().one()
  end

  defp find_cart_item_by_specs(cart_uuid, {:catalogue_item_uuid, item_uuid}, specs, _keyed?)
       when map_size(specs) == 0 do
    CartItem
    |> where(
      [i],
      i.cart_uuid == ^cart_uuid and
        fragment("?->>'catalogue_item_uuid' = ?", i.metadata, ^item_uuid)
    )
    |> where([i], i.selected_specs == ^%{})
    |> repo().one()
  end

  defp find_cart_item_by_specs(cart_uuid, {:catalogue_item_uuid, item_uuid}, specs, keyed?)
       when is_map(specs) do
    CartItem
    |> where(
      [i],
      i.cart_uuid == ^cart_uuid and
        fragment("?->>'catalogue_item_uuid' = ?", i.metadata, ^item_uuid)
    )
    |> where([i], i.selected_specs == ^specs)
    |> where_selection_keyed(keyed?)
    |> repo().one()
  end

  defp where_selection_keyed(query, true),
    do: where(query, [i], fragment("?->'selection'->>'format' = '2'", i.metadata))

  defp where_selection_keyed(query, false),
    do: where(query, [i], fragment("?->'selection'->>'format' IS NULL", i.metadata))

  # Lock a cart row and refuse to mutate it unless it is still active.
  #
  # Two jobs, and the ORDER of the lock is what makes both work. Item
  # mutations previously changed a child row and only then recalculated,
  # so the cart lock inside `recalculate_cart_totals!/1` came too late to
  # serialize the mutation against a concurrent conversion: a quantity
  # edit could commit AFTER the order was created, leaving the order
  # saying one thing and `cart_items` another. Taking the lock first
  # closes that window.
  #
  # It also enforces the status invariant nothing was checking — a
  # converted or abandoned cart is finished business and must not accept
  # edits at all. Raises inside the caller's transaction so the whole
  # mutation rolls back.
  #
  # Lock ordering note: callers that also lock a PRODUCT row take
  # product-then-cart; conversion locks only the cart. API.CartWriter and
  # the claim's add merge already hold a cart row: they add in product-uuid
  # order and rescue deadlock_detected (see their transaction boundaries).
  defp lock_active_cart!(cart_uuid) do
    cart =
      Cart
      |> where([c], c.uuid == ^cart_uuid)
      |> lock("FOR UPDATE")
      |> repo().one()

    case cart do
      %Cart{status: "active"} = cart -> cart
      %Cart{} -> repo().rollback(:cart_not_active)
      nil -> repo().rollback(:cart_not_found)
    end
  end

  # Totals over the lines a cart holds now, for `CartMove`, with the cart's
  # currency and rate left alone even when it ends up empty (an emptied cart is
  # otherwise moved on to the request's currency). The caller holds the lock.
  @doc false
  def recalculate_totals_keeping_currency!(%Cart{} = cart),
    do: recalculate_cart_totals!(cart, fx_refresh: false)

  defp recalculate_cart_totals!(%Cart{} = cart, opts \\ []) do
    # Serialize concurrent recalculations of the SAME cart.
    #
    # Callers lock only the PRODUCT row, which does not serialize two adds
    # of DIFFERENT products: at READ COMMITTED both transactions insert
    # their item, each then recalculated over a snapshot containing only
    # its own, and the second cart UPDATE — which blocked on the first's
    # row lock — overwrote the totals with a value computed from stale
    # data. Both items persisted; the totals reflected one. Real money,
    # not just a UI glitch, since conversion copies these totals onto the
    # order.
    #
    # Taking the cart row lock HERE rather than in each of the eight
    # callers is what makes it correct: the lock must be held before the
    # item read, so the loser of the race re-reads after the winner
    # commits and sees both items. Contention is per-cart, so the cost is
    # negligible; the checkout conversion path is unaffected, it already
    # serializes on an atomic status transition.
    _locked =
      Cart
      |> where([c], c.uuid == ^cart.uuid)
      |> lock("FOR UPDATE")
      |> select([c], c.uuid)
      |> repo().one()

    items = CartItem |> where([i], i.cart_uuid == ^cart.uuid) |> repo().all()

    subtotal =
      Enum.reduce(items, Decimal.new("0"), fn i, acc ->
        Decimal.add(acc, i.line_total || Decimal.new("0"))
      end)

    total_weight =
      Enum.reduce(items, 0, fn i, acc ->
        acc + (i.weight_grams || 0) * i.quantity
      end)

    items_count =
      Enum.reduce(items, 0, fn i, acc ->
        acc + i.quantity
      end)

    # No shippable line, no shipping charge - the selected method (if any)
    # prices at zero and the order will omit the shipping line entirely.
    # Method pricing sees only the SHIPPABLE weight, so digital lines can't
    # move a mixed cart across a method's weight brackets.
    shipping_amount =
      if items_require_shipping?(items) do
        calculate_shipping(cart, subtotal, shippable_weight_grams(items), items)
      else
        Decimal.new("0")
      end

    # Calculate tax over the TAXABLE portion of the cart only.
    #
    # `CartItem` snapshots the product's `taxable` flag at add-to-cart
    # time, and every product form exposes it — but tax was charged on the
    # whole subtotal regardless, so a mixed cart over-collected on its
    # zero-rated lines. This was invisible until now only because tax was
    # always zero (the cart's shipping_country was never set), so fixing
    # that fix makes this one load-bearing.
    #
    # The discount is apportioned to the taxable share rather than
    # subtracted whole: taking it all off the taxable base would let a
    # discount on a zero-rated item wipe out tax owed on a standard-rated
    # one.
    tax_rate = get_tax_rate(cart)

    tax_amount =
      items
      |> taxable_base(subtotal, cart.discount_amount || Decimal.new("0"))
      |> Decimal.mult(tax_rate)
      |> Decimal.round(2)

    # Calculate total
    total =
      subtotal
      |> Decimal.add(shipping_amount)
      |> Decimal.add(tax_amount)
      |> Decimal.sub(cart.discount_amount || Decimal.new("0"))

    # `fx_refresh: false` is for `redenominate_cart/2`, which has just written
    # the currency it was asked for: an emptied cart must not be moved on to
    # the request's currency instead.
    fx_refresh =
      if Keyword.get(opts, :fx_refresh, true), do: fx_refresh_if_emptied(cart, items), else: %{}

    cart
    |> Cart.totals_changeset(
      Map.merge(
        %{
          subtotal: subtotal,
          shipping_amount: shipping_amount,
          tax_amount: tax_amount,
          total: total,
          total_weight_grams: total_weight,
          items_count: items_count
        },
        fx_refresh
      )
    )
    |> repo().update!()
    |> repo().preload([:items, :shipping_method], force: true)
  end

  # §4.4: a cart's base and rate are frozen at creation and NEVER re-read
  # from the currency table while it holds items — a shopper must not
  # have their cart's prices moved under them within a currency. (Its
  # CURRENCY follows the request when the shopper opens the cart:
  # `redenominate_cart/2`, because a cart is paid in the currency of the
  # site it is paid on.) Emptying it is the one safe moment for the rate:
  # nothing left to reprice, so this is where a stale mapping/rate
  # catches up before the next item freezes it again.
  # The request-scoped code wins over the cart's own stale currency when
  # both are available, since a shopper on a still-open tab may have
  # since navigated to a different domain.
  defp fx_refresh_if_emptied(_cart, items) when items != [], do: %{}

  defp fx_refresh_if_emptied(cart, []) do
    base = Billing.get_base_currency()
    display = Billing.resolve_display_currency(Currency.get_request_currency() || cart.currency)

    # `resolve_display_currency/1` returns nil when the currency table
    # has no base row. Leave the frozen triple untouched rather than
    # crashing the empty-cart path on `nil.code` — `create_cart/1` already
    # fails closed in the same situation.
    if display && base do
      %{
        currency: display.code,
        base_currency: base.code,
        exchange_rate: Currency.effective_rate(display, base)
      }
    else
      %{}
    end
  end

  # The portion of the cart tax actually applies to.
  #
  # `CartItem` snapshots the product's `taxable` flag, but tax used to be
  # charged on the whole subtotal, so a mixed cart over-collected on its
  # zero-rated lines.
  #
  # The discount is apportioned to the taxable share rather than subtracted
  # whole: taking it all off the taxable base would let a discount on a
  # zero-rated item wipe out tax owed on a standard-rated one.
  defp taxable_base(items, subtotal, discount) do
    taxable_subtotal =
      Enum.reduce(items, Decimal.new("0"), fn i, acc ->
        if i.taxable == false, do: acc, else: Decimal.add(acc, i.line_total || Decimal.new("0"))
      end)

    zero = Decimal.new("0")

    if Decimal.equal?(taxable_subtotal, zero) or Decimal.equal?(subtotal, zero) do
      zero
    else
      # Multiply BEFORE dividing. Computing `share = taxable / subtotal`
      # first rounds to Decimal's default 28 significant digits and the
      # error survives the multiplication: with taxable 1.05, subtotal
      # 10.02, discount 8.35 at 20%, the divide-first form yields a base of
      # 0.1749999999999999999999999999999999 and tax 0.03, where the exact
      # answer is 0.175 and 0.04. A cent, but a cent on every mixed cart.
      allocated_discount =
        discount
        |> Decimal.mult(taxable_subtotal)
        |> Decimal.div(subtotal)

      taxable_subtotal
      |> Decimal.sub(allocated_discount)
      |> Decimal.max(zero)
    end
  end

  @doc false
  # Public conversions for the public cart API, which reports shipping
  # thresholds in the cart's currency next to the base-currency amount the shop
  # compares against.
  @spec cart_amount_to_base(Cart.t(), Decimal.t()) :: Decimal.t()
  def cart_amount_to_base(%Cart{} = cart, amount), do: to_base(cart, amount)

  # The exact conversion at the cart's frozen rate, for an amount that is not a
  # price (a distance to a limit): `from_base/2` would also apply the currency's
  # rounding rule (`charm_99` and the like), which only a price may go through.
  @doc false
  @spec cart_amount_from_base(Decimal.t(), Cart.t()) :: Decimal.t()
  def cart_amount_from_base(amount, %Cart{currency: same, base_currency: same}), do: amount
  def cart_amount_from_base(amount, %Cart{exchange_rate: nil}), do: amount
  def cart_amount_from_base(amount, %Cart{exchange_rate: rate}), do: Decimal.mult(amount, rate)

  @doc """
  What a shopper sees for a shipping method on THIS cart: the method's
  price in the cart's currency, and whether the cart's subtotal already
  clears its free-shipping threshold. A pay-on-delivery method
  (`ShippingMethod.pay_on_delivery?/1`) is flagged as such and is never
  `free?`: its 0 is what the shop charges, while the buyer still pays the
  carrier on delivery.

  `ShippingMethod.price` and `free_above_amount` are BASE authoring
  amounts (§4.7); `cart.subtotal` is the cart's own display-currency
  snapshot (§4.4). Rendering `method.price` next to the cart's currency
  symbol labelled a $10.00 method "€10.00" on a EUR cart, and comparing
  the EUR subtotal straight against a USD threshold granted or denied the
  FREE badge on the wrong number. Same round trip through base as
  `calculate_shipping/3`, so the listed price and the charged
  `shipping_amount` cannot disagree.

  For the calculated method the cart has selected:

    * `quote_status` is `shipping_quote_status/1` (`:not_needed` for every
      other method, `:missing` for a calculated one that is not selected)
    * `price` is what the cart is charged while the quote is current and
      `:ok` (0 for a pay-on-delivery method), else the price of the method
    * `estimate` is what the carrier itself asks, `%{amount, cod_fee, currency,
      eta, source}`, in the cart's currency where it converts; `nil` unless
      the quote is current and `:ok`. For a pay-on-delivery method it is the
      figure the buyer pays the carrier.
  """
  @spec present_shipping_method(Cart.t(), ShippingMethod.t()) ::
          %{
            price: Decimal.t() | nil,
            free?: boolean(),
            pay_on_delivery?: boolean(),
            quote_status:
              :not_needed
              | :needs_destination
              | :missing
              | :stale
              | :unavailable
              | :ok
              | :fallback,
            estimate:
              %{
                amount: Decimal.t() | nil,
                cod_fee: Decimal.t() | nil,
                currency: String.t() | nil,
                eta: Quote.eta() | nil,
                source: Quote.source()
              }
              | nil
          }
  def present_shipping_method(%Cart{} = cart, %ShippingMethod{} = method) do
    shipping_quote_snapshot(cart, method).presented
  end

  @doc """
  Everything a page needs to know about the shipping of a cart at one moment,
  worked out once (packing, the request hash, the payment lookup, the
  service list and the provider's check of the destination are not free, so
  pages compute this when the cart changes and pass it down, never per
  render):

    * `status` - `shipping_quote_status/1`
    * `reason` - why a `:needs_destination` is one when it is not just a
      missing destination: `"point_limits"` (the chosen pickup point cannot
      take the parcels of the cart, by weight, size or declared value),
      `"invalid_destination"` (the carrier's quote refused the destination);
      `nil` otherwise
    * `entry` - `cart_shipping_quote/1`
    * `presented` - `present_shipping_method/2` (`nil` without a method)
    * `blocks?` - `shipping_quote_blocks_checkout?/1`
    * `service` - the `PhoenixKitEcommerce.Shipping.Service` in effect for a
      selected calculated method (the one the shopper chose, else the default
      of the method; a service that asks for nothing when the provider lists
      none), else `nil`
    * `choices` - the services of the method the shopper may choose from (see
      `set_cart_shipping_service/2`), in the provider's order; `[]` when there
      is nothing to choose from, or they cannot be listed. The shop offers a
      choice when there are two or more
    * `service_error` - why the services cannot be listed (`nil` when they can)
    * `transient?` - the service listing failed in a way that may pass (a
      timeout, a crash) rather than for good (the provider or the service is
      gone, or it does not deliver to the country of the cart); the buyer is
      offered a retry

  Without a method argument it describes the cart's selected one. A calculated
  method that is not the selected one has no quote (`:missing`).
  """
  @spec shipping_quote_snapshot(Cart.t(), ShippingMethod.t() | nil | :selected) :: %{
          status:
            :not_needed
            | :needs_destination
            | :missing
            | :stale
            | :unavailable
            | :ok
            | :fallback,
          reason: String.t() | nil,
          entry: map() | nil,
          presented: map() | nil,
          blocks?: boolean(),
          service: ShippingService.t() | nil,
          choices: [ShippingService.t()],
          service_error: term(),
          transient?: boolean()
        }
  def shipping_quote_snapshot(cart, method \\ :selected)

  def shipping_quote_snapshot(%Cart{} = cart, :selected),
    do: shipping_quote_snapshot(cart, cart_selected_method(cart))

  def shipping_quote_snapshot(%Cart{}, nil) do
    %{
      status: :not_needed,
      reason: nil,
      entry: nil,
      presented: nil,
      blocks?: false,
      service: nil,
      choices: [],
      service_error: nil,
      transient?: false
    }
  end

  def shipping_quote_snapshot(%Cart{} = cart, %ShippingMethod{} = method) do
    items = cart_items_loaded(cart)
    {{status, stored, reason} = state, service_result} = snapshot_state(cart, method, items)
    {service, service_error} = snapshot_service(service_result)

    %{
      status: status,
      reason: reason,
      entry: stored && Map.take(stored, [:status, :quote, :reason]),
      presented: present_state(cart, method, state),
      blocks?: status in @blocking_shipping_statuses,
      service: service,
      choices: snapshot_choices(cart, method, service_result),
      service_error: service_error,
      transient?:
        service_error not in [nil, :unknown_provider, :unknown_service] and
          not Shipping.business_error?(service_error)
    }
  end

  # `{{status, stored, reason}, service_result}`; the service is looked up only for
  # the selected calculated method of a cart that ships something.
  defp snapshot_state(cart, method, items) do
    cond do
      not ShippingMethod.calculated?(method) ->
        {{:not_needed, nil, nil}, nil}

      not items_require_shipping?(items) ->
        {{:not_needed, nil, nil}, nil}

      # The quote on the cart belongs to the selected method alone.
      method.uuid != cart.shipping_method_uuid ->
        {{:missing, nil, nil}, nil}

      true ->
        result =
          shipping_service(method, cart.shipping_country, effective_service_key(cart, method))

        {cart_quote_state(cart, method, items, fn _method -> result end), result}
    end
  end

  # Only a method with something to choose from lists its services (the
  # provider's list is cached per service in effect, so this may ask again).
  # When the service in effect is not offered for the country, even a single
  # remaining service is listed: it is the shopper's way out, and choosing it
  # stores it, so the price and the order follow the service the cart really
  # has (the service in effect is never swapped silently, it is read offline
  # by the pricing and the order).
  defp snapshot_choices(_cart, _method, nil), do: []

  # A listing that failed for any other reason is not asked a second time: the
  # carrier that just timed out would be waited on again for nothing, and there
  # is no service list to choose from anyway.
  defp snapshot_choices(_cart, _method, {:error, reason}) when reason != :unknown_service,
    do: []

  defp snapshot_choices(cart, method, service_result) do
    case allowed_shipping_services(method, cart.shipping_country) do
      {:ok, [_, _ | _] = services} -> services
      {:ok, [_ | _] = services} when service_result == {:error, :unknown_service} -> services
      _ -> []
    end
  end

  defp snapshot_service(nil), do: {nil, nil}
  defp snapshot_service({:error, reason}), do: {nil, reason}

  defp snapshot_service({:ok, nil, context}),
    do: {%ShippingService{key: context.service, destination: :none}, nil}

  defp snapshot_service({:ok, service, _context}), do: {service, nil}

  defp present_state(cart, method, state) do
    base_subtotal = to_base(cart, cart.subtotal || Decimal.new("0"))
    pay_on_delivery? = ShippingMethod.pay_on_delivery?(method)

    presented = %{
      price: method.price && from_base(method.price, cart),
      free?: not pay_on_delivery? and ShippingMethod.free_for?(method, base_subtotal),
      pay_on_delivery?: pay_on_delivery?,
      quote_status: :not_needed,
      estimate: nil
    }

    case state do
      {:ok, %{quote: %Quote{} = quote}, _reason} ->
        presented
        |> Map.put(:quote_status, :ok)
        |> Map.put(:estimate, quote_estimate(quote, cart))
        |> put_quoted_price(quote_final_amount(cart, method, quote, base_subtotal))

      {status, _stored, _reason} ->
        %{presented | quote_status: status}
    end
  end

  defp put_quoted_price(presented, {:ok, amount}), do: %{presented | price: amount}
  defp put_quoted_price(presented, :none), do: presented

  # Shipping methods are admin-configured in BASE currency (their price,
  # `free_above_amount`, min/max order amount thresholds — §4.7, §2.11).
  # `subtotal` here is the cart's own, potentially non-base, display-currency
  # snapshot (§4.4), so a EUR cart's subtotal was being compared against a
  # USD-denominated free-shipping threshold and priced with a USD-denominated
  # per-method rate as if both were the same number. Convert the subtotal TO
  # base before it reaches `calculate_method_shipping/4` (unchanged — it and
  # `ShippingMethod` know nothing about display currency, §12.3), then
  # convert the resulting cost back to the cart's currency before it's
  # written onto `shipping_amount`.
  #
  # A calculated method with a current "ok" quote is priced from the quote
  # instead (`quoted_shipping_amount/4`; no network here, the quote was
  # fetched earlier). Without one - none yet, stale, unavailable, fallback -
  # it costs the price of the method, and checkout waits for the quote
  # (`shipping_quote_blocks_checkout?/1`).
  defp calculate_shipping(cart, subtotal, total_weight, items) do
    if cart.shipping_method_uuid do
      base_subtotal = to_base(cart, subtotal)
      method = repo().get_by(ShippingMethod, uuid: cart.shipping_method_uuid)

      params = %{
        weight_grams: total_weight,
        subtotal: base_subtotal,
        country: cart.shipping_country
      }

      with %ShippingMethod{} <- method,
           true <- ShippingMethod.available_for?(method, params),
           {:ok, amount} <- quoted_shipping_amount(cart, method, items, base_subtotal) do
        amount
      else
        _ ->
          method
          |> calculate_method_shipping(base_subtotal, total_weight, cart.shipping_country)
          |> from_base(cart)
      end
    else
      # No method selected, no charge - never echo back a stale
      # `cart.shipping_amount` from a previously-selected method that was
      # since cleared. This function's result is written straight back onto
      # the cart's `shipping_amount` by the caller, so echoing a stale value
      # here would persist it indefinitely.
      Decimal.new("0")
    end
  end

  # The inverse of `snapshot_unit_price/2` (§10.14/§10.16): that one takes a
  # LIVE base amount forward into the cart's currency at add-to-cart time;
  # this takes the cart's OWN already-converted subtotal backward into base
  # so it can be compared against a base-currency shipping threshold. Same
  # currency (including an unmapped/no-currency cart) or no frozen rate
  # (nothing to invert) both mean "already base, or as close as this cart
  # can get" - pass the amount through unchanged rather than divide by a
  # rate that isn't there.
  defp to_base(%Cart{currency: same, base_currency: same}, amount), do: amount
  defp to_base(%Cart{exchange_rate: nil}, amount), do: amount

  defp to_base(%Cart{exchange_rate: rate}, amount) do
    amount |> Decimal.div(rate) |> Decimal.round(base_decimal_places())
  end

  # The base currency's own `decimal_places` (a cached read, §13), falling
  # back to 2 when no base is configured or the read fails: a shop based
  # in a zero-decimal currency rounds its base figures to 0 places, not
  # to a hard-coded 2.
  defp base_decimal_places do
    case Billing.get_base_currency() do
      %Currency{decimal_places: places} when is_integer(places) -> places
      _ -> 2
    end
  rescue
    _ -> 2
  end

  # Forward leg of the round trip: a base-currency shipping cost back into
  # the cart's currency, through `Currency.present/3`'s frozen-rate path
  # (§12.1 - the one function that does this arithmetic) so a disabled
  # display currency can't silently drop the conversion (§12.2).
  defp from_base(amount, %Cart{currency: same, base_currency: same}), do: amount
  defp from_base(amount, %Cart{exchange_rate: nil}), do: amount

  defp from_base(amount, %Cart{} = cart) do
    Currency.present(amount, cart.currency, rate: cart.exchange_rate)
  end

  # `cart.total` expressed in base currency, frozen onto the order (§4.5,
  # §2.4/§2.5). Unlike `to_base/2` above - which is used for a LIVE
  # threshold comparison, where "no rate" is close enough treated as
  # "already base" - a `nil` rate here means the frozen figure genuinely
  # cannot be computed, so this returns `nil` rather than the display
  # total mislabeled as base.
  #
  # The PRODUCT portion is summed from each line's own EXACT base
  # components (`base_unit_price × quantity`) rather than dividing the
  # cart's already-twice-rounded display `total` back by the rate: 138.00
  # base -> 125.45 display -> naive total/rate gives 137.99, a cent under
  # the real 138.00, purely from rounding the SAME number twice in
  # opposite directions. Summing the base amounts that were never rounded
  # away avoids that entirely. `unit_price / rate` is the fallback ONLY
  # for a line that predates the `base_unit_price` column.
  #
  # Shipping/tax/discount have no per-line base figure to sum (a shipping
  # method's cost and a tax rate are computed once over the whole cart,
  # not per line) - that non-product remainder IS divided back through
  # the rate, same as before. This is therefore an approximation, not an
  # exact frozen figure the way the product subtotal is: good enough for
  # a REPORTING total (§4.5), not a value anything charges against.
  defp base_total(%Cart{currency: same, base_currency: same} = cart), do: cart.total
  defp base_total(%Cart{exchange_rate: nil}), do: nil

  defp base_total(%Cart{} = cart) do
    items = cart.items || []

    product_base =
      Enum.reduce(items, Decimal.new("0"), fn item, acc ->
        Decimal.add(acc, base_line_amount(item, cart.exchange_rate))
      end)

    non_product =
      (cart.shipping_amount || Decimal.new("0"))
      |> Decimal.add(cart.tax_amount || Decimal.new("0"))
      |> Decimal.sub(cart.discount_amount || Decimal.new("0"))
      |> Decimal.div(cart.exchange_rate)

    product_base |> Decimal.add(non_product) |> Decimal.round(base_decimal_places())
  end

  defp base_line_amount(%CartItem{base_unit_price: %Decimal{}} = item, _rate) do
    Decimal.mult(item.base_unit_price, item.quantity)
  end

  defp base_line_amount(%CartItem{} = item, rate) do
    item.unit_price |> Decimal.mult(item.quantity) |> Decimal.div(rate)
  end

  defp calculate_method_shipping(nil, _subtotal, _weight, _country), do: Decimal.new("0")

  defp calculate_method_shipping(method, subtotal, total_weight, country) do
    if ShippingMethod.available_for?(method, %{
         weight_grams: total_weight,
         subtotal: subtotal,
         country: country
       }) do
      ShippingMethod.calculate_cost(method, subtotal)
    else
      Decimal.new("0")
    end
  end

  defp get_tax_rate(%Cart{shipping_country: nil}), do: Decimal.new("0")

  defp get_tax_rate(%Cart{shipping_country: _country}) do
    # Use billing module's tax rate as single source of truth
    billing_tax_rate()
  end

  defp repo, do: PhoenixKit.RepoHelper.repo()

  # Guards the legacy write path: while the catalogue source is active,
  # `phoenix_kit_shop_products`/`phoenix_kit_shop_categories` must never
  # gain a row a catalogue-backed storefront read will never surface
  # (spec principle — "no write path targets phoenix_kit_shop_products
  # while the switch is on").
  defp catalogue_source_active? do
    ProductSource.current() == ProductSource.Catalogue
  end

  # ============================================
  # TAX RATE (from Billing module — single source of truth)
  # ============================================

  defp billing_tax_enabled? do
    if Code.ensure_loaded?(PhoenixKitBilling) do
      PhoenixKitBilling.tax_enabled?()
    else
      Settings.get_setting_cached("billing_tax_enabled", "false") == "true"
    end
  end

  defp billing_tax_rate do
    if Code.ensure_loaded?(PhoenixKitBilling) do
      PhoenixKitBilling.get_tax_rate()
    else
      # Mirror PhoenixKitBilling.get_tax_rate/0, which yields 0 when tax is
      # disabled: without this gate the fallback would apply the default rate
      # even with billing_tax_enabled = "false".
      if billing_tax_enabled?(), do: fallback_tax_rate(), else: Decimal.new("0")
    end
  end

  defp fallback_tax_rate do
    rate = Settings.get_setting_cached("billing_default_tax_rate", "0")

    case Decimal.parse(rate) do
      {decimal, _rest} ->
        Decimal.div(decimal, Decimal.new("100"))

      :error ->
        Logger.warning(
          "Failed to parse billing_default_tax_rate setting #{inspect(rate)} as a decimal; " <>
            "falling back to a 0 tax rate."
        )

        Decimal.new("0")
    end
  end

  defp billing_tax_rate_percent do
    if Code.ensure_loaded?(PhoenixKitBilling) do
      PhoenixKitBilling.get_tax_rate_percent()
    else
      # Same enabled-gate as billing_tax_rate/0 so a configured default rate
      # is not reported while tax is disabled.
      if billing_tax_enabled?(), do: fallback_tax_rate_percent(), else: 0
    end
  end

  defp fallback_tax_rate_percent do
    rate = Settings.get_setting_cached("billing_default_tax_rate", "0")

    case Integer.parse(rate) do
      {value, _} ->
        value

      :error ->
        Logger.warning(
          "Failed to parse billing_default_tax_rate setting #{inspect(rate)} as an integer; " <>
            "falling back to a 0 tax-rate percent."
        )

        0
    end
  end

  # ============================================
  # IMPORT LOGS
  # ============================================

  alias PhoenixKitEcommerce.ImportLog

  @doc """
  Creates a new import log entry.
  """
  def create_import_log(attrs) do
    %ImportLog{}
    |> ImportLog.create_changeset(attrs)
    |> repo().insert()
  end

  @doc """
  Gets an import log by ID.
  """
  def get_import_log(id, opts \\ [])

  def get_import_log(uuid, opts) when is_binary(uuid) do
    ImportLog
    |> maybe_preload(Keyword.get(opts, :preload))
    |> repo().get_by(uuid: uuid)
  end

  @doc """
  Gets an import log by ID, raises if not found.
  """
  def get_import_log!(id) when is_binary(id) do
    case get_import_log(id) do
      nil -> raise Ecto.NoResultsError, queryable: ImportLog
      log -> log
    end
  end

  @doc """
  Lists recent import logs.
  """
  def list_import_logs(opts \\ []) do
    limit = Keyword.get(opts, :limit, 20)

    ImportLog
    |> order_by([l], desc: l.inserted_at)
    |> limit(^limit)
    |> repo().all()
    |> repo().preload(:user)
  end

  @doc """
  Updates an import log.
  """
  def update_import_log(%ImportLog{} = import_log, attrs) do
    import_log
    |> ImportLog.update_changeset(attrs)
    |> repo().update()
  end

  @doc """
  Marks import as started.
  """
  def start_import(%ImportLog{} = import_log, total_rows) do
    import_log
    |> ImportLog.start_changeset(total_rows)
    |> repo().update()
  end

  @doc """
  Updates import progress.
  """
  def update_import_progress(%ImportLog{} = import_log, attrs) do
    import_log
    |> ImportLog.progress_changeset(attrs)
    |> repo().update()
  end

  @doc """
  Marks import as completed.
  """
  def complete_import(%ImportLog{} = import_log, stats) do
    import_log
    |> ImportLog.complete_changeset(stats)
    |> repo().update()
  end

  @doc """
  Marks import as failed.
  """
  def fail_import(%ImportLog{} = import_log, error) do
    import_log
    |> ImportLog.fail_changeset(error)
    |> repo().update()
  end

  @doc """
  Deletes an import log.
  """
  def delete_import_log(%ImportLog{} = import_log) do
    # Also delete the temp file if it exists
    if import_log.file_path && File.exists?(import_log.file_path) do
      File.rm(import_log.file_path)
    end

    repo().delete(import_log)
  end

  # ============================================
  # IMPORT CONFIG CRUD
  # ============================================

  @doc """
  Lists all active import configs.
  """
  def list_import_configs(opts \\ []) do
    query =
      ImportConfig
      |> order_by([c], desc: c.is_default, asc: c.name)

    query =
      if Keyword.get(opts, :active_only, true) do
        where(query, [c], c.active == true)
      else
        query
      end

    repo().all(query)
  end

  @doc """
  Gets an import config by ID.
  """
  def get_import_config(uuid) when is_binary(uuid) do
    repo().get_by(ImportConfig, uuid: uuid)
  end

  @doc """
  Gets an import config by ID, raises if not found.
  """
  def get_import_config!(id) when is_binary(id) do
    case get_import_config(id) do
      nil -> raise Ecto.NoResultsError, queryable: ImportConfig
      config -> config
    end
  end

  @doc """
  Gets the default import config, if one exists.
  """
  def get_default_import_config do
    ImportConfig
    |> where([c], c.is_default == true and c.active == true)
    |> limit(1)
    |> repo().one()
  end

  @doc """
  Gets an import config by name.
  """
  def get_import_config_by_name(name) when is_binary(name) do
    repo().get_by(ImportConfig, name: name)
  end

  @doc """
  Creates an import config.
  """
  def create_import_config(attrs \\ %{}) do
    result =
      %ImportConfig{}
      |> ImportConfig.changeset(attrs)
      |> repo().insert()

    # If this is the new default, clear other defaults
    case result do
      {:ok, %ImportConfig{is_default: true} = config} ->
        clear_other_defaults(config.uuid)
        {:ok, config}

      other ->
        other
    end
  end

  @doc """
  Updates an import config.
  """
  def update_import_config(%ImportConfig{} = config, attrs) do
    result =
      config
      |> ImportConfig.changeset(attrs)
      |> repo().update()

    # If this is the new default, clear other defaults
    case result do
      {:ok, %ImportConfig{is_default: true} = updated_config} ->
        clear_other_defaults(updated_config.uuid)
        {:ok, updated_config}

      other ->
        other
    end
  end

  @doc """
  Deletes an import config.
  """
  def delete_import_config(%ImportConfig{} = config) do
    repo().delete(config)
  end

  defp clear_other_defaults(except_uuid) do
    ImportConfig
    |> where([c], c.is_default == true and c.uuid != ^except_uuid)
    |> repo().update_all(set: [is_default: false])
  end

  @doc """
  Returns a changeset for tracking import config changes.
  """
  def change_import_config(%ImportConfig{} = config, attrs \\ %{}) do
    ImportConfig.changeset(config, attrs)
  end

  @doc """
  Creates the default import config if no configs exist.

  Returns `{:created, config}` if a new config was created,
  or `:exists` if configs already exist.
  """
  def ensure_default_import_config do
    if repo().aggregate(ImportConfig, :count) == 0 do
      attrs = Map.from_struct(ImportConfig.default_config())
      {:ok, config} = create_import_config(attrs)
      {:created, config}
    else
      :exists
    end
  end

  @doc """
  Ensures a default Prom.ua import config exists.
  Creates one if no config with name "prom_ua_default" is found.
  """
  def ensure_prom_ua_import_config do
    case repo().get_by(ImportConfig, name: "prom_ua_default") do
      nil ->
        attrs =
          ImportConfig.from_prom_ua_defaults()
          |> Map.from_struct()
          |> Map.drop([:__meta__, :id, :uuid, :inserted_at, :updated_at])

        {:ok, config} = create_import_config(attrs)
        {:created, config}

      config ->
        {:exists, config}
    end
  end

  # ============================================
  # PRODUCT UPSERT
  # ============================================

  @doc """
  Creates or updates a product by slug.

  Uses explicit find-or-create pattern with proper localized field merging.
  After V47 migration, slug is a JSONB map (e.g., %{"en-US" => "my-slug"}),
  so ON CONFLICT doesn't work correctly - this function handles the lookup manually.

  Returns {:ok, product, action} where action is :inserted or :updated.

  ## Parameters

    - `attrs` - Product attributes including localized fields as maps

  ## Examples

      # Create new product
      iex> upsert_product(%{title: %{"en-US" => "Planter"}, slug: %{"en-US" => "planter"}, price: 10})
      {:ok, %Product{}, :inserted}

      # Update existing product (found by slug)
      iex> upsert_product(%{title: %{"en-US" => "Planter V2"}, slug: %{"en-US" => "planter"}, price: 15})
      {:ok, %Product{}, :updated}

      # Add translation to existing product
      iex> upsert_product(%{title: %{"es-ES" => "Maceta"}, slug: %{"es-ES" => "maceta", "en-US" => "planter"}, price: 10})
      {:ok, %Product{title: %{"en-US" => "Planter", "es-ES" => "Maceta"}}, :updated}

  """
  def upsert_product(attrs) do
    slug_map = get_attr(attrs, :slug) || %{}

    case find_product_by_slug_map(slug_map) do
      nil ->
        # New product - create it
        case create_product(attrs) do
          {:ok, product} -> {:ok, product, :inserted}
          error -> error
        end

      existing ->
        # Existing product - merge localized fields and update
        merged_attrs = merge_localized_attrs(existing, attrs)

        case update_product(existing, merged_attrs) do
          {:ok, product} -> {:ok, product, :updated}
          error -> error
        end
    end
  end

  @doc """
  Finds an existing product by any slug in the provided slug map.

  Searches through each slug value in the map to find a matching product.
  Returns the first product found, or nil if no match.

  ## Examples

      iex> find_product_by_slug_map(%{"en-US" => "planter"})
      %Product{} | nil

      iex> find_product_by_slug_map(%{"en-US" => "planter", "es-ES" => "maceta"})
      %Product{} | nil  # Finds by first matching slug
  """
  def find_product_by_slug_map(slug_map) when map_size(slug_map) == 0, do: nil

  def find_product_by_slug_map(slug_map) when is_map(slug_map) do
    # Try to find by any slug in the map
    Enum.find_value(slug_map, fn {lang, slug} ->
      case get_product_by_slug_localized(slug, lang) do
        {:ok, product} -> product
        _ -> nil
      end
    end)
  end

  @doc """
  Merges import attributes into an existing product.

  A feed states what it knows; it cannot state what it does not know. The
  importers always emit the full attribute set, so a column the file omits
  arrives as a blank — and treating that blank as an instruction meant a
  routine second import DELETED data the file never mentioned:

    * a blank Body (HTML) cell erased that product's description in *every*
      language, not merely the imported one;
    * a feed with no image columns cleared the product's images and vendor;
    * `metadata` was rebuilt from the feed, dropping the admin's option
      price modifiers, image mappings, price-display unit and custom keys.

  So a blank incoming value leaves the stored one alone, localized maps
  merge per language, and `metadata` merges per key. Anything the feed does
  carry still wins — including a value that clears a single translation.

  ## Examples

      iex> merge_localized_attrs(%Product{title: %{"en-US" => "Old"}}, %{title: %{"es-ES" => "Nuevo"}})
      %{title: %{"en-US" => "Old", "es-ES" => "Nuevo"}}
  """
  @localized_import_fields [:title, :slug, :description, :body_html, :seo_title, :seo_description]

  def merge_localized_attrs(existing, new_attrs) do
    language = import_language(new_attrs)

    @localized_import_fields
    |> Enum.reduce(new_attrs, fn field, acc ->
      merge_localized_field(acc, existing, field, language)
    end)
    |> merge_import_metadata(existing)
  end

  defp merge_localized_field(attrs, existing, field, language) do
    existing_map = Map.get(existing, field) || %{}
    new_map = get_attr(attrs, field) || %{}

    cond do
      map_size(new_map) > 0 ->
        put_attr(attrs, field, Map.merge(existing_map, new_map))

      # The column IS in the file and its cell is empty: clear that one
      # language. Writing `%{}` here erased every OTHER language too, which
      # no feed ever asked for.
      has_attr?(attrs, field) and is_binary(language) ->
        put_attr(attrs, field, Map.delete(existing_map, language))

      true ->
        drop_attr(attrs, field)
    end
  end

  # The language a set of import attrs is written in — read off whichever
  # localized map carries one. `title` is required, so this is nil only for a
  # row that will fail validation anyway.
  defp import_language(attrs) do
    Enum.find_value(@localized_import_fields, fn field ->
      case get_attr(attrs, field) do
        map when is_map(map) and map_size(map) > 0 -> map |> Map.keys() |> List.first()
        _ -> nil
      end
    end)
  end

  # `metadata` is DERIVED (option values, price modifiers, image mappings),
  # not a column, so an import that describes no options is not asking to
  # delete the admin's — or another importer's — namespaces.
  #
  # The merge is DEEP because these namespaces are keyed by option: a feed
  # that ships `_price_modifiers => %{"size" => …}` says nothing about the
  # admin-created `engraving` option living beside it, and a top-level merge
  # deleted it. A leaf the feed does carry still wins.
  defp merge_import_metadata(attrs, existing) do
    case get_attr(attrs, :metadata) do
      nil ->
        attrs

      incoming ->
        put_attr(attrs, :metadata, deep_merge(Map.get(existing, :metadata) || %{}, incoming))
    end
  end

  defp deep_merge(stored, incoming) when is_map(stored) and is_map(incoming) do
    Map.merge(stored, incoming, fn _key, old, new -> deep_merge(old, new) end)
  end

  defp deep_merge(_stored, incoming), do: incoming

  # Helper to get attribute from either atom or string keyed map
  defp get_attr(attrs, key) when is_atom(key) do
    Map.get(attrs, key) || Map.get(attrs, to_string(key))
  end

  defp has_attr?(attrs, key) when is_atom(key) do
    Map.has_key?(attrs, key) or Map.has_key?(attrs, to_string(key))
  end

  # Remove an attribute under either key spelling, so the changeset never
  # sees it and the stored value survives.
  defp drop_attr(attrs, key) when is_atom(key) do
    attrs |> Map.delete(key) |> Map.delete(to_string(key))
  end

  # Helper to put attribute preserving the map's key type.
  #
  # When the key is absent entirely, follow the spelling the REST of the map
  # uses: Ecto refuses a params map with mixed atom and string keys, so
  # adding `:metadata` to an otherwise string-keyed import row raised a
  # CastError instead of saving.
  defp put_attr(attrs, key, value) when is_atom(key) do
    cond do
      Map.has_key?(attrs, key) -> Map.put(attrs, key, value)
      Map.has_key?(attrs, to_string(key)) -> Map.put(attrs, to_string(key), value)
      Enum.any?(Map.keys(attrs), &is_binary/1) -> Map.put(attrs, to_string(key), value)
      true -> Map.put(attrs, key, value)
    end
  end

  # ============================================
  # LOCALIZED API (Multi-Language Support)
  # ============================================

  alias PhoenixKitEcommerce.SlugResolver
  alias PhoenixKitEcommerce.Translations

  @doc """
  Gets a product by slug with language awareness.

  Searches both translated slugs and canonical slug for the specified language.

  ## Parameters

    - `slug` - The URL slug to search for
    - `language` - Language code (e.g., "es-ES" or base code "en")
    - `opts` - Options: `:preload`, `:status`

  ## Examples

      iex> Shop.get_product_by_slug_localized("maceta-geometrica", "es-ES")
      {:ok, %Product{}}

      iex> Shop.get_product_by_slug_localized("geometric-planter", "en")
      {:ok, %Product{}}
  """
  def get_product_by_slug_localized(slug, language, opts \\ []) do
    ProductSource.current().get_product_by_slug_localized(slug, language, opts)
  end

  @doc """
  Gets a category by slug with language awareness.

  Searches both translated slugs and canonical slug for the specified language.

  ## Parameters

    - `slug` - The URL slug to search for
    - `language` - Language code (e.g., "es-ES" or base code "en")
    - `opts` - Options: `:preload`, `:status`

  ## Examples

      iex> Shop.get_category_by_slug_localized("jarrones-macetas", "es-ES")
      {:ok, %Category{}}
  """
  def get_category_by_slug_localized(slug, language, opts \\ []) do
    ProductSource.current().get_category_by_slug_localized(slug, language, opts)
  end

  @doc """
  Updates translation for a specific language on a product.

  ## Parameters

    - `product` - The product struct
    - `language` - Language code (e.g., "es-ES")
    - `attrs` - Translation attributes: title, slug, description, body_html, seo_title, seo_description

  ## Examples

      iex> Shop.update_product_translation(product, "es-ES", %{
      ...>   "title" => "Maceta Geométrica",
      ...>   "slug" => "maceta-geometrica"
      ...> })
      {:ok, %Product{}}
  """
  def update_product_translation(%Product{} = product, language, attrs)
      when is_binary(language) do
    # Convert attrs to atom-keyed map for changeset_attrs_multi
    field_values =
      attrs
      |> Enum.map(fn {k, v} -> {to_atom(k), v} end)
      |> Map.new()

    translation_attrs = Translations.changeset_attrs_multi(product, language, field_values)
    update_product(product, translation_attrs)
  end

  defp to_atom(key) when is_atom(key), do: key
  defp to_atom(key) when is_binary(key), do: String.to_existing_atom(key)

  @doc """
  Updates translation for a specific language on a category.

  ## Parameters

    - `category` - The category struct
    - `language` - Language code (e.g., "es-ES")
    - `attrs` - Translation attributes: name, slug, description

  ## Examples

      iex> Shop.update_category_translation(category, "es-ES", %{
      ...>   "name" => "Jarrones y Macetas",
      ...>   "slug" => "jarrones-macetas"
      ...> })
      {:ok, %Category{}}
  """
  def update_category_translation(%Category{} = category, language, attrs)
      when is_binary(language) do
    # Convert attrs to atom-keyed map for changeset_attrs_multi
    field_values =
      attrs
      |> Enum.map(fn {k, v} -> {to_atom(k), v} end)
      |> Map.new()

    translation_attrs = Translations.changeset_attrs_multi(category, language, field_values)
    update_category(category, translation_attrs)
  end

  @doc """
  Lists products with translated fields for a specific language.

  Returns products with an additional `:localized` virtual map containing
  translated fields with fallback to defaults.

  ## Parameters

    - `language` - Language code for translations
    - `opts` - Standard list options: `:page`, `:per_page`, `:status`, `:category_uuid`, etc.

  ## Examples

      iex> Shop.list_products_localized("es-ES", status: "active")
      [%Product{localized: %{title: "Maceta...", ...}}, ...]
  """
  def list_products_localized(language, opts \\ []) do
    products = list_products(opts)

    Enum.map(products, fn product ->
      Map.put(product, :localized, build_localized_product(product, language))
    end)
  end

  @doc """
  Lists categories with translated fields for a specific language.

  ## Parameters

    - `language` - Language code for translations
    - `opts` - Standard list options

  ## Examples

      iex> Shop.list_categories_localized("es-ES", status: "active")
      [%Category{localized: %{name: "Jarrones...", ...}}, ...]
  """
  def list_categories_localized(language, opts \\ []) do
    categories = list_categories(opts)

    Enum.map(categories, fn category ->
      Map.put(category, :localized, build_localized_category(category, language))
    end)
  end

  @doc """
  Gets the localized slug for a product.

  Returns translated slug if available, otherwise canonical slug.

  ## Examples

      iex> Shop.get_product_slug(product, "es-ES")
      "maceta-geometrica"
  """
  def get_product_slug(%Product{} = product, language) do
    SlugResolver.product_slug(product, language)
  end

  @doc """
  Gets the localized slug for a category.

  ## Examples

      iex> Shop.get_category_slug(category, "es-ES")
      "jarrones-macetas"
  """
  def get_category_slug(%Category{} = category, language) do
    SlugResolver.category_slug(category, language)
  end

  @doc """
  Returns the image URL for a category, regardless of which
  `ProductSource` adapter produced it.

  Delegates to `Category.get_image_url/2` today; kept as a facade seam
  because the catalogue adapter's view-struct categories won't have a
  `:featured_product` Ecto preload to fall back on.
  """
  def category_image_url(category, opts \\ []) do
    Category.get_image_url(category, opts)
  end

  @doc """
  Finds a product by slug in any language.

  Searches across all translated slugs to find the product.
  Useful for cross-language redirect when user visits with a slug
  from a different language.

  ## Examples

      iex> Shop.get_product_by_any_slug("maceta-geometrica")
      {:ok, %Product{}, "es"}

      iex> Shop.get_product_by_any_slug("nonexistent")
      {:error, :not_found}
  """
  def get_product_by_any_slug(slug, opts \\ []) do
    ProductSource.current().get_product_by_any_slug(slug, opts)
  end

  @doc """
  Finds a category by slug in any language.

  ## Examples

      iex> Shop.get_category_by_any_slug("jarrones-macetas")
      {:ok, %Category{}, "es"}
  """
  def get_category_by_any_slug(slug, opts \\ []) do
    ProductSource.current().get_category_by_any_slug(slug, opts)
  end

  # ============================================
  # URL GENERATION
  # ============================================

  @doc """
  Generates a localized URL for a product.

  Returns the correct locale-prefixed URL with translated slug.
  The URL respects the PhoenixKit URL prefix configuration.

  ## Parameters

    - `product` - The Product struct
    - `language` - Language code (e.g., "en-US", "ru", "es-ES")

  ## Examples

      iex> Shop.product_url(product, "es-ES")
      "/es/shop/product/maceta-geometrica"

      iex> Shop.product_url(product, "ru")
      "/ru/shop/product/geometricheskoe-kashpo"

      iex> Shop.product_url(product, "en")
      "/shop/product/geometric-planter"  # Default language - no prefix
  """
  @spec product_url(Product.t(), String.t()) :: String.t()
  def product_url(%Product{} = product, language) do
    slug = SlugResolver.product_slug(product, language)
    base = url_locale(language)
    # Let Routes.path handle locale prefix - it adds prefix for non-default locales
    Routes.path("/shop/product/#{slug}", locale: base)
  end

  @doc """
  Generates a localized URL for a category.

  Returns the correct locale-prefixed URL with translated slug.

  ## Parameters

    - `category` - The Category struct
    - `language` - Language code (e.g., "en-US", "ru", "es-ES")

  ## Examples

      iex> Shop.category_url(category, "es-ES")
      "/es/shop/category/jarrones-macetas"

      iex> Shop.category_url(category, "en")
      "/shop/category/vases-planters"  # Default language - no prefix
  """
  @spec category_url(Category.t(), String.t()) :: String.t()
  def category_url(%Category{} = category, language) do
    slug = SlugResolver.category_slug(category, language)
    base = url_locale(language)
    # Let Routes.path handle locale prefix - it adds prefix for non-default locales
    Routes.path("/shop/category/#{slug}", locale: base)
  end

  @doc """
  Generates a localized URL for the shop catalog.

  ## Examples

      iex> Shop.catalog_url("es-ES")
      "/es/shop"

      iex> Shop.catalog_url("en")
      "/shop"
  """
  @spec catalog_url(String.t()) :: String.t()
  def catalog_url(language) do
    base = url_locale(language)
    # Let Routes.path handle locale prefix - it adds prefix for non-default locales
    Routes.path("/shop", locale: base)
  end

  @doc """
  Generates a localized URL for the cart page.

  ## Examples

      iex> Shop.cart_url("ru")
      "/ru/cart"

      iex> Shop.cart_url("en")
      "/cart"
  """
  @spec cart_url(String.t()) :: String.t()
  def cart_url(language) do
    base = url_locale(language)
    # Let Routes.path handle locale prefix - it adds prefix for non-default locales
    Routes.path("/cart", locale: base)
  end

  @doc """
  Generates a localized URL for the checkout page.

  ## Examples

      iex> Shop.checkout_url("ru")
      "/ru/checkout"

      iex> Shop.checkout_url("en")
      "/checkout"
  """
  @spec checkout_url(String.t()) :: String.t()
  def checkout_url(language) do
    base = url_locale(language)
    # Let Routes.path handle locale prefix - it adds prefix for non-default locales
    Routes.path("/checkout", locale: base)
  end

  @doc """
  The `:locale` option every storefront link is built with.

  A single-language site (multi-language support off) carries no locale
  segment in any URL, so its links are built with `:none` — otherwise the
  segment would come from whichever language the caller happened to hold (the
  page's, a product slug's, a Gettext fallback) and one page could mix
  `/en/shop` with `/uk/shop/product/...`. On a multilingual site it is the
  base code of `language`, and `Routes.path/2` still drops the primary
  language's segment when the site serves it prefixless.
  """
  @spec url_locale(String.t()) :: String.t() | :none
  def url_locale(language) do
    if Languages.enabled?(), do: DialectMapper.extract_base(language), else: :none
  end

  @doc """
  Gets the default language code (base code, e.g., "en").

  The site's primary language (`Translations.default_language/0`), whether or
  not multi-language support is on.
  """
  @spec get_default_language() :: String.t()
  def get_default_language do
    DialectMapper.extract_base(Translations.default_language())
  end

  @doc """
  Checks if a product slug exists for a language.

  Useful for validation during translation editing.

  ## Examples

      iex> Shop.product_slug_exists?("maceta-geometrica", "es-ES")
      true

      iex> Shop.product_slug_exists?("maceta-geometrica", "es-ES", exclude_uuid: "some-uuid")
      false
  """
  def product_slug_exists?(slug, language, opts \\ []) do
    SlugResolver.product_slug_exists?(slug, language, opts)
  end

  @doc """
  Checks if a category slug exists for a language.

  ## Examples

      iex> Shop.category_slug_exists?("jarrones-macetas", "es-ES")
      true
  """
  def category_slug_exists?(slug, language, opts \\ []) do
    SlugResolver.category_slug_exists?(slug, language, opts)
  end

  @doc """
  Returns translation helpers module for direct access.

  ## Examples

      iex> Shop.translations()
      PhoenixKitEcommerce.Translations
  """
  def translations, do: Translations

  # Build localized map for a product
  defp build_localized_product(product, language) do
    %{
      title: Translations.get_field(product, :title, language),
      slug: Translations.get_field(product, :slug, language) || product.slug,
      description: Translations.get_field(product, :description, language),
      body_html: Translations.get_field(product, :body_html, language),
      seo_title: Translations.get_field(product, :seo_title, language),
      seo_description: Translations.get_field(product, :seo_description, language)
    }
  end

  # Build localized map for a category
  defp build_localized_category(category, language) do
    %{
      name: Translations.get_field(category, :name, language),
      slug: Translations.get_field(category, :slug, language) || category.slug,
      description: Translations.get_field(category, :description, language)
    }
  end
end
