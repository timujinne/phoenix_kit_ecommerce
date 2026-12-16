# Engineering reference

Detailed architecture, integration contracts, settings and test-harness notes
for `phoenix_kit_ecommerce`, moved from the root agent instructions.
Read [AGENTS.md](../../AGENTS.md) first; consult the relevant sections here
before changing a subsystem. Paths in this guide are relative to the repository
root unless stated otherwise. Keep this guide and the root instructions in sync
when a contract changes.

## Overview

E-commerce for PhoenixKit: products, categories, guest and authenticated
carts, checkout, shipping methods, CSV and Shopify imports. It is a library
plugged into a host Phoenix app, not a standalone app. Content is
multi-language, product options carry fixed and percentage price modifiers,
and checkout hands off to `phoenix_kit_billing` for orders and payment. It
ships admin LiveViews for the whole workflow plus the public storefront
pages.

- **Depends on:** `phoenix_kit` `>= 3.12.0 and < 4.0.0` (Hex — the first core
  with `Languages.display_name/2`, which names a language in the translation
  tabs, the product preview switcher and the order-email language menu).
  On single-language shops, the preview uses the primary locale for the name
  and flag and the content code for the button value. Core also carries the
  module callbacks `file_references/0`, `expected_schema/0`,
  `handoff_snapshot/1` and `handoff_apply/2`, the public API tool registry and
  confirmation flow, canonical language-domain URLs,
  `ImageProcessor.limit_args/0` and `pinned_input/2`, `PhoenixKitWeb.Actor`
  and `Activity.log/3`. The compound requirement accepts later core 3.x minors.
  The shop requires `phoenix_kit_billing`
  `~> 0.25` (hard; 0.25 supplies durable order events for stock write-off and
  paid-order emails, above 0.20's
  `BillingProfileFields` and `BillingProfile.fields_changeset/3`, which
  checkout renders and validates over),
  `phoenix_kit_ai` `~> 0.27` (optional — the
  AI-translate UI, both translation adapters, the sweep worker and the
  translations page use it, and all of them compile out when it is absent;
  `ProductForm` evaluates the quoted Embed setup only after the capability
  check, since a bare `use` inside an `if` still expands without the package;
  0.20 is the first engine that binds `{{SourceFields}}` and forwards
  `opts[:source_fields]`, `test/ai_pin_conformance_test.exs` guards it),
  `phoenix_kit_warehouse` `~> 0.7` (optional — only `StockTracking` calls
  it, for the switch, the stock of an item and the goods issue of a paid
  order),
  `phoenix_kit_web_analytics` (optional — the V5 migration step reads
  `PhoenixKitWebAnalytics.Config.default_exclusions/0`, to add the claim path
  to the analytics exclusion list, and `Web.ClaimController` calls
  `PhoenixKitWebAnalytics.Plug.skip/1` when it is loaded; the dialyzer ignore
  file names both).
  Also `phoenix`, `phoenix_live_view ~> 1.1`, `ecto_sql ~> 3.12`,
  `oban ~> 2.20`, `uuidv7`, `nimble_csv`, `req`, `jason`, `mdex`,
  `gettext ~> 1.0`. `phoenix_kit_catalogue` `~> 0.50` and
  `phoenix_kit_entities` `~> 0.7` are optional: a host on the Legacy product
  source needs neither. The extension slot is discovered duck-typed. The code
  that calls `PhoenixKitCatalogue.*` directly (the `ProductSource.Catalogue`
  adapter, `Catalogue.Writer`, the Shopify variants/collections/media sync)
  only runs behind `Code.ensure_loaded?/1` or `ProductSource.current/0`, with
  `@compile {:no_warn_undefined, …}` for hosts without it. Its
  `:catalogue`-tagged tests run whenever the package is loaded, which this
  repo's own build always has.
- **Consumed by:** no sibling declares a dependency on this module. Core
  calls `PhoenixKitEcommerce.*` by its own name (the route module, the
  session plug, the two customer order pages), and `phoenix_kit_catalogue`
  discovers `catalogue_extensions/0` by duck typing. Nothing in core or a
  sibling references the deprecated `PhoenixKit.Modules.Shop.*` names in
  `lib/phoenix_kit_ecommerce/compat/`; only a host written against them does.
- **Admin surface:** tab `E-Commerce` at `/admin/shop`, subtabs Dashboard,
  Products, Categories, Shipping, Carts, CSV Import, Shopify Sync (hidden
  while `shop_shopify_enabled` is off), Translations
  (`/admin/shop/translations`, hidden until `shop_translations_enabled`) and
  Shipments (`/admin/shop/shipments`); a
  settings subtab at `/admin/shop/settings`; user-dashboard tabs Shop
  (`/shop`) and My Cart (`/cart`, also in the avatar dropdown via the
  `Tab` option `user_menu: true`). Public storefront routes: `/shop`,
  `/shop/category/:slug`, `/shop/product/:slug`, `/cart`, `/checkout`,
  `/checkout/complete/:uuid`, and the assistant checkout hand-off
  `/checkout/claim/:token` (GET and POST, no locale prefix; a controller route
  emitted by `Web.Routes.generate/1`, not a LiveView). The shipment labels,
  `GET /shop-shipments/labels?ids=...` (`Web.ShipmentLabelsController`), are
  the other controller route there: no locale prefix and not under `/admin`
  (core does not rewrite these routes for a renamed admin path), behind
  `:phoenix_kit_admin_only`; the controller checks `shop.manage_shipments`
  itself, and links to it are built with `Routes.path(path, locale: :none)`.
- **The claim token is in the request path** (`GET /checkout/claim/<token>`).
  Three log lines carry the path before any controller runs: the endpoint's
  request logger (`Plug.Telemetry`, `GET /checkout/claim/...` at info) and core's
  `PhoenixKitWeb.Plugs.RequestTimer` (a `START` line at debug and an `END` line
  at info), which sits in the `:phoenix_kit_auto_setup` pipeline the claim route
  goes through. This module cannot keep them out (`filter_parameters` covers the
  `Parameters:` line only): the host needs a primary `:logger` filter that drops
  messages containing `/checkout/claim/` (the exact filter is in the README, in
  the hand-off paragraph of the assistant cart section), and core could skip the
  path in `RequestTimer`. The module's own
  guards: a claim is single-use, short-lived (`api_checkout_claim_ttl_minutes`)
  and only its digest is stored; the page sends `referrer-policy: no-referrer`,
  `cache-control: no-store` and `x-robots-tag: noindex, nofollow`, logs no
  token, and keeps itself out of web analytics twice over: the controller marks
  the request with `PhoenixKitWebAnalytics.Plug.skip/1` (an analytics version
  without it is simply not marked), and the V5 migration step appends
  `/checkout/claim/*` to `web_analytics_exclude_paths` when the analytics
  tables already existed at that moment (analytics installed later: add the
  pattern by hand).
- **Module key** `"shop"`; settings prefix `shop_`.

## What this module does NOT do

- **No payment logic.** Checkout converts a cart to an order through
  `PhoenixKitBilling`; tax configuration (`billing_tax_enabled`,
  `billing_default_tax_rate`) is read from billing, never redefined here.
  The same goes for online payment: `OnlinePayment` only asks
  `PhoenixKitBilling.start_order_payment/2` (looked up with
  `function_exported?/3`, so a billing without it keeps the old behaviour, and
  `OnlinePayment.awaiting?/1` is then false everywhere) for a checkout URL.
  Invoice, session and the "paid" fact are billing's; the provider's webhook,
  never the return URL, confirms a payment. While an online order is unpaid
  the admins get "New order ... awaiting online payment" at once, the buyer's
  "Your order is confirmed" waits for `InvoicePaymentHandler` (billing's
  durable invoice-event handler, `billing_invoice_event_handlers/0`), and
  `CheckoutComplete` shows "Awaiting payment" with "Pay now", updating on
  billing's `:order_paid` PubSub event on the buyer's own order topic (never the
  shop-wide one, which carries every order). An abandoned online order stays
  `pending`: nothing times it out. Tests swap the billing module through the
  `:online_payment_module` app env (`FakeOnlinePayment`); the real chain
  (`online_payment_chain_test.exs`, tag `:billing_start_order_payment`) runs
  once the resolved billing has the function. Checkout snapshots
  `checkout_language` and `payment_option_type` in order metadata: a delayed
  confirmation uses the buyer's language, and an edited or deleted option
  cannot change whether an order was placed online. Older orders fall back
  to the current option. The invoice handler locks the order and commits its
  `_shop_payment_notified` marker with the notification; redelivery is a
  no-op. Only a supported, positive-total online payment defers the
  confirmation (`OnlinePayment.required?/1`); free orders and older billing
  keep their immediate confirmation and the handler sends nothing more. So
  does an order with a price-on-request line, which is placed without a
  payment: the line counts 0 in the total, and a paid order can no longer be
  edited to add the quoted amount. The shop collects the whole amount itself.
  That internal marker changes neither the business revision nor
  `updated_at`; a notification insertion error rolls both writes back so
  billing's worker can retry.
- **No module-owned top-level layout.** The storefront is the host's
  surface and renders inside the host's configured `layouts_module`.
- **No scope on the public context API.** `PhoenixKitEcommerce.create_product/1`
  and friends (including the `compat/` re-exports) stay scope-less: hosts
  call them from their own controllers, workers and scripts, and the library
  cannot know whose authority those run under. Sub-permissions are checked in
  the bundled admin UI instead.
- **No order, payment or address through the API.** The public cart tools
  only fill a cart and hand the buyer to the site's own checkout.
- **No LiveView hooks.** `js_sources/0` ships one small file,
  `priv/static/assets/phoenix_kit_ecommerce.js`, with two delegated listeners
  that stand in for inline event handlers (see AGENTS.md,
  "Content-Security-Policy").
- **No tables owned by another module.** This module's chain adopts the ten
  baseline shop tables where core 2.x created them, and builds them itself
  on core 3.x. It also creates `phoenix_kit_shop_search_index` (V4) and
  `phoenix_kit_shop_cart_claims` (V5). Billing owns the order tables; the shop's
  migration entry point runs billing's chain before adding its billing foreign
  key, so either module's host migration may run first.

## Architecture

A library that registers itself with core through `use PhoenixKit.Module`;
core discovers it from `.beam` files at startup and generates routes at
compile time from `admin_tabs/0` / `route_module/0`. `settings_tabs/0` adds
the settings page, `user_dashboard_tabs/0` the user-facing entries,
`permission_metadata/0` the permission tree, `notification_types/0` the
notification tree, and `migration_module/0` the migration chain. Settings
persist through `PhoenixKit.Settings` (DB-backed in the host), never
application env. `required_modules/0` declares `"billing"`;
`required_integrations/0` and `integration_providers/0` declare the Shopify
provider only while `shop_shopify_enabled` is on (off by default).

```
lib/phoenix_kit_ecommerce.ex          # PhoenixKit.Module behaviour + the main context
lib/phoenix_kit_ecommerce/
├── schemas/          # Product, Category, Cart, CartItem, CartClaim, ShippingMethod,
│                     # ShopConfig, ImportConfig, ImportLog
├── options/          # option schema management, type system, metadata validation
├── import/           # CSV: format behaviour, detector, parser/validator/analyzer,
│                     # Shopify + Prom.ua + generic formats, transformer, filter
├── shopify/          # Shopify integration: provider, admin/storefront clients,
│                     # source, sync, product + text diffs
├── product_source.ex # Legacy | Catalogue adapter switch (shop_product_source)
├── product_source/   # Legacy (shop tables) and Catalogue (query + view) adapters
├── catalogue/        # duck-typed phoenix_kit_catalogue extension slot:
│                     # Extension, ItemCommerce, CategoryCommerce, ShopSections,
│                     # ShopStatusColumn, Writer (Shopify -> catalogue),
│                     # ShopifyAttribution, ValueResolver, SetSlug,
│                     # RelatedPicker (LiveComponent: the hand-picked product
│                     # lists inside the Shop section of the item form)
├── api.ex            # the admin API tools offered to core (api_tools/0)
├── api/              # the tools' handlers, plans and adapters to core/catalogue
├── warehouse_source_kind.ex # the shop_order kind offered to Warehouse
├── compat/           # deprecated PhoenixKit.Modules.Shop.* delegate shims
├── services/         # image download + batch image migration
├── workers/          # Oban: CSVImportWorker, ImageMigrationWorker,
│                     # ShopifyMediaSyncWorker, TranslationSweepWorker,
│                     # SearchReindexWorker, SearchRebuildWorker (queue shop_search),
│                     # ApiCartSweepWorker, ApiCartPruneWorker, ApiClaimPruneWorker,
│                     # ShipmentTrackingWorker (the stuck sweep + tracking cron)
├── search/           # public search index: Entry, Dictionary, Trigram, OptionKeys,
│                     # Document, Indexer, Query, Jobs, Subscriber
├── api/              # public shop API tools: Visibility, Facts, Record, Loader, Context,
│                     # Cards, PlainText, SearchParams, PublicTools, Public.Schemas,
│                     # Public.Search, Public.Catalog; the cart tools: CartTools,
│                     # CartHandlers, CartToken, CartStore, CartWriter, CartOptions,
│                     # CartView, CartMoney, CartSettings, Signals, Claims
├── mix_tasks/        # install, deduplicate_products,
│                     # backfill_translation_fingerprints (one-shot),
│                     # backfill_image_fingerprints (after upgrading),
│                     # list_unstamped_prices (read-only audit)
├── web/              # LiveViews, components, plugs, routes, helpers, authz,
│                     # ClaimController + ClaimHTML (the checkout claim page);
│                     # ShipmentLabelsController (the labels' download);
│                     # components/related_products.ex (product page block),
│                     # components/cross_sells.ex (cart "Add to your order")
├── activity.ex       # activity-log wrapper (module + actor metadata, never raises)
├── policy.ex         # secure-by-default admin policy settings
├── vocabulary.ex     # "products" / "services" / "mixed" storefront wording
├── price_display.ex  # units, "From", price on request
├── selected_specs.ex # a cart line's option selection: value keys + label snapshot
├── item_image.ex    # a cart line's picture: product photo, else the host's :item_image_fallback
├── notifications.ex  # notification fan-out
├── errors.ex         # atom -> gettext-backed message dispatch
├── events.ex         # PubSub broadcasts
├── translations.ex   # multi-language content utilities
├── localized_slug.ex # slug projections
├── slug_resolver.ex  # multi-language slug lookup across products and categories
├── html_text.ex      # description sanitizing
├── html_to_markdown.ex # Shopify body_html -> Markdown on sync
├── name_prefix.ex    # display-time storefront name-prefix stripping
├── ai_translatable.ex# duck-typed phoenix_kit_ai translation adapter (products)
├── category_ai_translatable.ex # the same for categories
├── translation_fingerprint.ex  # staleness: hash, four states, write-narrowing, candidate SQL
├── translation_sweep_settings.ex # settings reader for translations + the sweep
├── stock_tracking.ex # Stock tracking switch, stock reads, goods issue of a sale (optional phoenix_kit_warehouse)
├── order_stock_handler.ex # billing's order event: writes a paid order's goods off
├── order_emails.ex   # who gets which order email and when; sends them once
├── order_email_defaults.ex # their default copy, variables and preview entries
├── order_email_handler.ex # billing's order event: queues a paid order's emails
├── related_products.ex # a product's hand-picked "You may also like" and cart cross-sell lists + their settings
├── availability.ex   # can a product be offered now (stock, or the host's hook)
├── prompt_rollout.ex # content-sha rollout of the code-managed AI prompts
├── gettext.ex        # PhoenixKitEcommerce.Gettext backend
└── migrations.ex     # module-owned migration chain
```

### Schemas and tables

All use UUIDv7 primary keys.

| Schema | Table | Notes |
|---|---|---|
| `Product` | `phoenix_kit_shop_products` | physical/digital, multi-language title/slug/description, pricing, images, SEO, status `draft → active → archived` |
| `Category` | `phoenix_kit_shop_categories` | hierarchical via `parent_uuid`, multi-language, per-category `option_schema`, position ordering |
| `Cart` | `phoenix_kit_shop_carts` | guest (session-based, 30-day expiry) and user (persistent); status `active → converted \| merged \| abandoned \| expired` |
| `CartItem` | `phoenix_kit_shop_cart_items` | price snapshots, selected specs, weight |
| `CartClaim` | `phoenix_kit_shop_cart_claims` | one-time checkout claim of a cart the public cart API created: hashed token, expiry, used and superseded stamps |
| `Shipment` | `phoenix_kit_shop_shipments` | a paid order's shipment with a carrier: context snapshot, data sent, the carrier's answer, masked events and error; status `creating \| unknown → created → in_transit → ready_for_pickup → delivered \| returned`, `cancelled`, `failed`; one live shipment per order (partial unique index) |
| `ShippingMethod` | `phoenix_kit_shop_shipping_methods` | weight/price constraints, geographic restrictions, free-shipping thresholds, delivery estimates |
| `ShopConfig` | `phoenix_kit_shop_config` | JSONB key-value store; also carries the migration marker |
| `ImportConfig` | `phoenix_kit_shop_import_configs` | CSV import profiles: keyword filtering, category rules, option mappings |
| `ImportLog` | `phoenix_kit_shop_import_logs` | import run tracking: progress, row counts, errors |

Two further tables, `phoenix_kit_shop_product_slugs` and
`phoenix_kit_shop_category_slugs`, are slug projections maintained by
Postgres functions and triggers; they have no Ecto schema.

### Product options and pricing

Two levels: **global options** defined in `ShopConfig` and available to every
product, and **category options** defined per category via `option_schema`.
Option types are text, number, boolean, select and multiselect. Price
modifiers are fixed amounts or percentages.

### Imports

CSV formats are implementations of the `ImportFormat` behaviour — Shopify,
Prom.ua, and a generic configurable column mapping — with automatic format
detection, keyword filtering, category assignment rules and product upsert by
slug matching. The Shopify integration additionally syncs live through the
Admin and Storefront APIs.

### PubSub topics

Broadcast and subscribed through `PhoenixKitEcommerce.Events`, which uses
`PhoenixKit.PubSub.Manager` — core's own PubSub server, not the one
`PhoenixKit.PubSubHelper` resolves from the host's config. A publisher on one
and a subscriber on the other never meet and nothing fails, so a new topic
gets its topic, subscribe and broadcast functions in `Events`.

| Topic | Carries |
|---|---|
| `shop:products` | product created/updated/deleted, bulk status changes |
| `shop:products:<product_uuid>` | one product's changes |
| `shop:categories` | category created/updated/deleted, bulk status/parent/delete |
| `shop:inventory` | inventory changes |
| `shop:imports`, `shop:import:<import_log_uuid>` | CSV import completion, and one import's progress |
| `shop:image_migration:batch`, `shop:image_migration:<product_uuid>` | image migration start/cancel/per-product completion, and one product's progress |
| per-user and per-session cart topics | cart sync for real-time storefront updates |

`Search.Subscriber` listens to the two topics above **and** to the catalogue's
own topic (`PhoenixKitCatalogue.Catalogue.PubSub`, on the host's PubSub, a
different server) and turns events into Oban jobs; it never indexes inline.

### Web layer

- **Public LiveViews:** ShopCatalog, CatalogCategory, CatalogProduct,
  CartPage, CheckoutPage, CheckoutComplete. `UserOrders` and
  `UserOrderDetails` also live here; their routes (`/dashboard/orders`,
  `/dashboard/orders/:uuid`, localized and not) are declared by core's
  `PhoenixKitWeb.Integration` inside its authenticated session, against
  these modules by name. `Web.Routes` must not declare the same paths — its
  public routes land in a session without the login requirement.
- **Admin LiveViews:** Dashboard, Products, ProductForm, ProductDetail,
  Categories, CategoryForm, ShippingMethods, ShippingMethodForm, Carts,
  Settings, OptionsSettings, Imports, ImportShow, ImportConfigs, ShopifySync,
  Translations, TestShop, Shipments.
- **Components:** ShopLayouts, ShopCards, CatalogSidebar, FilterHelpers,
  TranslationTabs, ShipmentDestinationEditor (the Shipments page's own
  destination editor over the provider's lookups; the checkout picker is
  bound to a cart and is not reused).
- **Plug:** `Plugs.ShopSession` mints and reads the signed `shop_session_id`
  cookie (30 days) plus the Phoenix session entry, so a guest keeps one cart
  across pages. A disabled shop does not MINT a new identity but still
  RECOGNISES an existing signed one — the order-confirmation page is
  deliberately reachable while the shop is disabled, because it is a receipt.

### Admin API tools

The `PhoenixKit.Module` callback `PhoenixKitEcommerce.api_tools/0` includes
the catalogue tools from `PhoenixKitEcommerce.API.tools/0`,
`ecommerce.get_prices`,
`ecommerce.set_prices`, `ecommerce.set_availability`, `ecommerce.attach_images`,
`ecommerce.detach_images`.
`api_tools/0` adds `PhoenixKitEcommerce.API.OrderTools.tools/0` (list_orders,
get_orders, get_order_customers, set_order_sync), which is `[]` unless the
loaded billing exports `PhoenixKitBilling.put_order_sync/2`.
Rules that must hold:

- **Admin write handlers require the key owner's live `"catalogue"` permission**
  as well as core's `shop.manage_catalog` scope check, matching the catalogue
  editor. `API.Gate.authorize_catalogue/1` checks the owner with
  `Scope.for_user(narrow: false)` before any write handler or dry run;
  missing actors, revoked access and permission-layer failures deny the call.
- **The write tools are offered only when core enforces the confirmation
  gate** (`Keys.active?/1` and `Flow.gate/1`, see
  `API.confirmation_available?/0`). A core that cannot hold a dangerous call
  for confirmation would run a large price cut on the first call.
- **The batch reads and writes go through three adapters:** `API.Gate` (the
  product source is the catalogue and the catalogue is new enough, judged by
  what it exports, not by its version), `API.Refs`
  (`PhoenixKitCatalogue.API.resolve_refs/2`) and `API.CatalogueWrites`
  (`Catalogue.update_items/2`). Two more call sites reach the catalogue
  directly: `AttachImages` (`Attachments.attach_files/3`), `DetachImages`
  (`Catalogue.update_item/3` and core's `ResourceFolders.detach/2`) and `SetPrices`
  (`AttributeSets.resolve_for_items/2`); `Gate.catalogue_api_ready?/0` does not
  probe them. Anything the gate refuses answers `unsupported_source` and
  writes nothing.
- **`CatalogueWrites.with_locked_items/2` queries the catalogue's own tables**
  (`PhoenixKitCatalogue.Schemas.Item` and `Category`, no public function of
  the catalogue does it) and **copies the catalogue's lock order**: the
  categories involved `FOR SHARE`, then the items `FOR UPDATE`, each sorted by
  uuid, as `lock_items_for_batch` in `Catalogue` does. A catalogue that
  changes that order makes a deadlock with its own batch or a category trash
  possible, so a change of the order there means a change here (the proper
  fix is a public `lock_items/2` in the catalogue). `Gate.catalogue_api_ready?/0`
  probes the two schemas and the columns the query uses, not the order. The
  transaction can fail to commit (a write inside it rolled the transaction
  back, as a nested rollback does to the one around it); the helper then
  answers `{:error, row_error}` (it does not raise a `MatchError`), and the callers answer a row
  failure (`database_error`) for the rows it was to write.
- **Writes are limited to the `data` sub-paths a row changes**
  (`data_owned_paths`; an option price is one path per leaf), so a concurrent
  writer of any other field, the Shopify sync included, is never overwritten.
  The Shopify writer does the same (`Catalogue.ShopifyAttribution`), and a
  write that changes no `data` path sends `data_owned_paths: []`, never no
  option. A default that `ItemCommerce.cast/2` fills in for a field the sync
  did not touch is therefore not stored by the sync.
- **A product's own status is read with the storefront's rule**
  (`View.merchant_status/1`, `View.product_status/2`, made public for this):
  a product with no `shop_status` counts as `active`. Never a second copy.
  `get_prices` calls the result `shop_status_visible`: it does not look at
  the product's category, which the storefront also checks.
- **Only `set_prices` and `detach_images` have a `danger` function** (the price rule; a row that would leave a product with no picture). The size of
  a batch is core's rule (`api_confirm_batch_over`, applied to every admin
  write tool by the executor). The danger check, the plan of the call and the
  write each read the prices, so the handler closes the gaps: a call without a
  confirmation code (`ctx.confirmation_uuid` is `nil`) whose own plan has
  become dangerous is refused, and `API.Batch.write_if_unchanged/4` locks the
  items, plans them again and writes only the rows whose current values are the
  ones they were planned from (the others fail alone, `changed_since_planned`).
- **`detach_images` removes only what the product's gallery names** (its
  `media_order` and featured pointer): a file id or a URL that is not in it
  is reported in `not_attached` and changes nothing, which is also what makes
  a retry `unchanged`. The file leaves the product by core's folder rule
  (`ResourceFolders.detach/2`, the catalogue editor's remove button): a link
  is dropped, a file homed in the product's folder moves to another product's
  folder that holds it, else it is trashed (never hard deleted). The files are
  released and the gallery written in one transaction (a gallery that cannot be
  written rolls the releases back). Removing the featured picture clears the
  pointer, as the editor does. Its `danger` check is "a row would leave a
  product with no picture"; removing the main picture alone is not held. The
  danger check, the plan and the write each read the gallery, so the row lock
  re-checks: a gallery (order and featured pointer) that is no longer the one
  planned fails the row `changed_since_planned` and releases nothing. A URL is
  matched against the files the product's own gallery names (any Storage
  status), never the shop-wide one-file-per-URL index, and every gallery file
  from that URL goes. At most 50 pictures per product and 500 per call; files
  are released in sorted order so two calls sharing files cannot lock them
  crosswise. **Known:** core announces `{:phoenix_kit_file_trashed, uuid}`
  inside `ResourceFolders.detach/2`, before this transaction commits; a
  subscriber that re-reads on the event can read the file as still active,
  committed or not, and core's `FeaturedImage` does not look a settled lookup
  up again on its own, so a host that refreshes it on this event can keep the
  stale picture until something else prods it. A row rolled back afterwards
  has announced a file that is still active. Only core can announce later.
- **A dry run of a tool with a `danger` rule says whether the real call would
  be held:** `API.Batch.with_confirmation/3` adds `requires_confirmation`
  (`Batch.dangerous?/1`, the same function the `danger` check answers, or more
  rows than core's `api_confirm_batch_over`) and `confirmation_rules` (the
  thresholds). Every write tool answers it: a tool with no `danger` function
  (`set_availability`, `attach_images`) passes no rule, so the flag is core's
  row threshold alone. A dry run creates no confirmation code.
  `API.Batch.ensure_not_newly_dangerous/3` is the shared re-check of a call
  without a confirmation whose plan has become dangerous.
- **Prices are decimal strings with at most 2 decimals** (`API.Money`). A
  third decimal is refused, never rounded.
- **`attach_images` always passes `private_networks: :forbid`** to the
  downloader; `shop_image_import_allow_private_networks` is for the shop's
  own CSV import and does not apply to an API caller. It also passes
  `require_raster: true` (the bytes must be a PNG, JPEG, GIF or WebP picture
  of the declared type; an SVG is refused whatever `shop_allow_svg_uploads`
  says) and `redact_query: true` (a signed URL's query string is a credential
  and reaches no log line and no stored `source_url`; the path of the URL
  reaches no log line either, it can carry a signed token), a 10 MB limit per
  picture, and, on a core with the field, a `cost` of one rate-limit unit per
  picture. The downloads can take a minute and a half, so each product is read
  again with its row locked when its pictures are attached; one trashed or
  moved out of the shop catalogue meanwhile answers `not_found` and gets
  nothing.
- **A pinned download makes no pool.** The importer, the admin API and the
  Shopify storefront connect to the one address the private-network guard
  checked (`ImageDownloader.pinned_request/2`) through `Services.PinnedAdapter`,
  a Mint connection per request, with the `Host` header's name as SNI and
  certificate name. Never `connect_options: [hostname: ...]`: `Req` starts a
  `Finch` pool with a new atom per distinct value and never stops it, so every
  hostname a caller names would stay in the node. Every name lookup of the
  guard has a deadline (`:image_dns_timeout`, 3 s) and fails closed. The
  adapter is an adapter module and delegates a `plug:` request to
  `Req.Plug.run/1`, so `mix.exs` requires Req 0.7 (`dependency_floor_test.exs`
  pins it). **Cost:** with no pool there is no keep-alive, so every picture
  pays two TCP+TLS handshakes (the HEAD preflight and the GET), and each
  redirect hop one more. That is nothing for the API (20 URLs a call); the
  Shopify media sync and the CSV import fetch hundreds of pictures through the
  same path, so measure a real run on the stand before relying on their old
  timings.
- **A write that changed a product clears `StorefrontCache`** (once per call,
  after the rows are committed, in `API.Batch.write/3`,
  `API.Batch.write_if_unchanged/4` and `API.AttachImages`), like the Shopify
  sync does. A dry run and an unchanged row leave it alone.
- **Shopify is optional.** Nothing in the tools needs a product to be linked
  to it; the descriptions of the four write tools and the row warning
  `shopify_sync_may_overwrite` mention the sync only while it is on. "Linked"
  is one rule, `ItemCommerce.shopify_linked?/1` (a Shopify handle or product
  id), shared with the settings of the product form. `set_availability`
  warns on a visibility change and `attach_images` and `detach_images` on a
  picture, because the sync writes the shop status and replaces the picture order.
- `api_confirm_price_change_pct` (default 30, `API.Settings`) is the one
  e-commerce setting of the API; it has no `shop_` prefix, it shares the
  `api_` prefix of core's other API settings (`api_confirm_batch_over`).
  Changing it takes `shop.manage_settings` **and** core's `api` permission
  (`Web.Authz.can_manage_api?/1`).
- **The order tools** (`API.OrderTools`) read `PhoenixKitBilling.Order` only.
  The revision, the mark (`metadata["sync"]`) and the `sync` filter belong to
  billing (`Order.revision/1`, `Order.sync/1`, `Order.where_sync/2`,
  `put_order_sync/2`); nothing here writes an order. The buyer's contacts are
  part of an answer only when `ctx.scopes` holds `ecommerce.orders:customer`
  (`OrderTools.contacts?/1`); the serializer (`API.OrderExport`) takes them
  only through its `:contacts` option, so a caller that sends the order to the
  external system passes `contacts: true` on purpose. A scope is granted
  through the tools that declare it (core's `Keys.allowed_scopes_for/1`), which
  is why `ecommerce.get_order_customers` exists. All four order tools declare
  `shop.manage_orders`, so `contacts?/1` (scope only) is reached only by an
  owner who holds it: on every call core drops from a key the scopes whose
  tools' permission the owner no longer holds. `set_order_sync` is an admin
  write like the others: a batch above `api_confirm_batch_over` is held for
  confirmation by core, and the handler answers a dry run with a preview and
  no write. The order feed leaves out `draft` orders unless `statuses` names them.
- `PhoenixKitEcommerce.warehouse_source_kinds/0` offers the `shop_order` kind
  to Warehouse (`WarehouseSourceKind`); only orders placed by the storefront
  checkout count, and no label shows the customer. Its lines follow
  `shop_warehouse_lines_by_options` (see the stock settings).
- A `validation_failed` answer with `context.reason` `database_error`,
  `storage_error` or `unexpected` is not the caller's fault and is worth
  retrying; any other `validation_failed` should be fixed first.

Tests: the API's tests are tagged by what they need (`:catalogue_api`,
`:old_catalogue`, `:no_catalogue`, `:core_api`, `:core_confirm`,
`:core_no_confirm`, `:warehouse`, `:warehouse_line_options`; see
`test/test_helper.exs`). Run the suite
once per build and read the excluded count each time.

### Permissions

The `"shop"` key opens the admin area's dashboard and nothing else. Six
sub-permissions carry the pages and capabilities (core enforces
sub-implies-base); each page is refused at mount without its key:

| Key | Covers |
|-----|--------|
| `shop.manage_catalog` | products + categories (list, form and detail pages); viewing the translations page; the test shop page |
| `shop.manage_orders` | every order tool of the API, reads included: orders carry the buyers' data and the totals |
| `shop.manage_carts` | the carts admin — **read included**, the rows carry customer contact details |
| `shop.manage_settings` | the settings page (security policy and the rest), product options, shipping methods (list and form); every translations-page action (translate, stamp, reset, stop, run sweep, sweep settings) |
| `shop.run_imports` | CSV imports and their detail pages, import configurations, Shopify sync |
| `shop.manage_shipments` | the Shipments page — **read included**, the rows carry the recipients' contact details — every action on it, and the label download route |

⚠️ Core auto-grants a newly discovered sub-permission to the Admin system
role only. A CUSTOM role holding base `"shop"` keeps the dashboard but loses
every other page until an operator grants the sub-keys — secure by default
and deliberate, but a breaking authorization change on upgrade. Reading
orders through the API needs `shop.manage_orders` the same way.

Tests that show a capability refused inside a page open it with the key and
then take it away (`LiveCase.live_narrowed/2`, `swap_scope/2`): mounting with
the narrow scope is now refused before any event can be sent.

### Notifications and the audit trail

`notification_types/0` declares five sub-types under `"shop"`: admin `orders`,
customer `order_confirmations`, `stock` (a paid order that could not be written
off, a refunded order whose goods were not put back, a sale that reached an
item's minimum), `imports`, and `cart_activity`. They are
separate so an operator can mute the order firehose without silencing their
own receipts.

⚠️ **The audit action strings are deliberately DIFFERENT from the notify
action strings** (`shop.order_converted` vs `shop.order_placed`;
`shop.import_run_completed/failed` vs `shop.import_completed/failed`). Core's
`Activity.log/1` auto-derives notifications from registered actions, so
reusing a notify action in an audit row delivers a duplicate on top of the
explicit fan-out. A test pins this contract — keep it.

Recipients union permission holders with **Owner-role holders and `"*"`
superadmins**: neither has permission rows, so a key-only query misses the
primary operator of a default install.

### Order emails

`OrderEmails` sends real emails, apart from the notifications above and from
each user's preferences. Four templates, overridable and previewable like any
other (`email_templates/0`, layout group `shop`): `shop_order_confirmation`,
`shop_order_paid` and `shop_order_shipped` to the buyer, `shop_order_received`
to the shop.

- **When.** On placing, the buyer's confirmation and the shop's email, unless the
  order awaits online payment; on `:paid`, the buyer's paid email and the shop's
  email if it has not gone yet. An online order is not confirmed until the money
  lands, so an abandoned payment mails nobody.
- **How.** One `Workers.OrderEmailWorker` job per email, on `default`. The placing
  jobs are queued in the conversion transaction, the paid ones by
  `OrderEmailHandler` from billing's durable order event, so the checkout never
  waits for a mail server and a failure cannot reach it.
- **Once.** A job is unique per order and email while it waits or runs
  (`states: :incomplete`; a completed no-op must not block a later queue), and
  a sent email is marked in `metadata["_shop_emails"]`, which outlives the job
  row (Oban prunes those): the mark, not the job, is what sends it once.
  A delivery claims the email first: under the order's row lock it reads the
  stored mark and status, writes `%{"claimed_at" => unix_seconds}` in the mark's
  place, and commits. Then it sends, and writes `true` over the claim. A second
  delivery that finds a claim sends nothing and answers `{:snooze, seconds}`, so
  overlapping deliveries cannot both send. A send that fails or raises gives its
  claim back, and the retry sends at once. Cancelled and refunded orders send
  nothing, even if a job or a caller's copy of the order predates the change.
- **The send runs in no transaction of this module.** An email provider
  (`phoenix_kit_emails`) writes its log on the same connection and rescues its
  own errors. Inside a transaction a failed statement of its would abort the
  transaction: the mail goes, the mark cannot be written, and each retry mails
  again. Keep the send outside; `order_emails_test.exs` pins it with a provider
  whose log write fails.
- **A crash.** The mark changes neither the revision nor `updated_at`. A delivery
  that dies between the send and the mark leaves its claim, which is good for
  five minutes; the next delivery after that sends, so a crash can repeat an
  email and never loses one. A buyer email and its copy are claimed and marked
  separately, so a failed copy keeps the buyer's mark.
- **Copies.** Each buyer email that goes is sent again, unchanged (same template,
  language and order link, replies to the buyer, no `user_uuid`), to the copy
  addresses. It is a second message, not a `Bcc:`: core's
  `Mailer.send_from_template/4` takes no `:bcc`. It runs in the buyer email's job
  after the buyer's send, with its own mark (`"buyer_placed_copy"`,
  `"buyer_paid_copy"`), so a failed copy retries without mailing the buyer
  twice, and an email the buyer did not get (turned off, no address) has no copy.
- **Language.** The buyer's emails use `metadata["checkout_language"]`. The shop's
  uses `OrderEmails.shop_email_language/0`: the language chosen for it while the
  site still serves it, the primary language otherwise. Order lines keep the
  text the buyer saw.
- **The order link.** A confirmed account gets `/dashboard/orders/:uuid`. A guest
  gets `/checkout/complete/:uuid` only under the `:link` lookup policy: under
  `:strict` that page opens only in the placing session, so the link is left out.
- **Shipped.** `shop_order_shipped` goes once per SHIPMENT (kind
  `buyer_shipped`; the job's args and unique key carry `shipment_uuid`; marks
  `"buyer_shipped:<shipment uuid>"` and `"buyer_shipped_copy:<shipment uuid>"`),
  with `{{carrier}}`, `{{tracking_number}}` and `{{tracking_url}}` (only a web
  address, `Shipments.web_url/1`). `Shipments` queues it at the first
  `in_transit`, `ready_for_pickup` or `delivered` the tracking run stores (in
  that write's transaction), or at `created` for a provider without
  `track/2` (after the write, never failing it). A delivery sends nothing for
  a shipment that is no longer `Shipments.shipped?/1` or not the order's; one already `delivered` when it goes gets the "has been delivered" subject and intro (`{{shipment_delivered}}`), the same kind and mark.
- **Delivery line.** `{{delivery}}` follows the templates' own "Delivery:"
  label, so it starts with the bare method name: `"method_name"` on the
  shipping line; for a line stored before it, the name of the method in
  `metadata["shipping_method_uuid"]`, else the stored "Shipping: <method>"
  name with that label taken off (as rendered in the order's
  `checkout_language`, then in the email's). Then comes a carrier's
  `destination_label`; otherwise the billing address, or the method's
  description when the order has no address (a street, postal code or city;
  the country alone is none). A line flagged `"pickup"` (written by the pickup
  shipping method feature; an order without the flag falls back to the
  address or the description) shows the description, where and when to
  collect the order, instead of the address. A description shown on the
  delivery line is left off the order table's shipping row, so it is said
  once, and `{{delivery}}` is the variable every default template carries
  (the shipped email has no table). An order that skipped shipping shows the
  billing address alone.
- **Settings**, through `OrderEmails`: `shop_order_emails_to_buyer` (default on,
  a read error counts as off), `shop_order_email_shipped` (the shipped email
  alone; default on like the other buyer emails, a read error counts as off), `shop_order_email_recipients` (addresses; none
  means no shop email), `shop_order_email_copy_recipients` (addresses; none means
  no copies) and `shop_order_email_language` (an enabled language code, `""` for
  the primary language; the selector shows only with two or more languages
  enabled, and a code the site no longer serves falls back). An address list with
  one bad entry is refused whole.

### Settings keys

All stored via `PhoenixKit.Settings`. Keys are **`shop_`-prefixed**, except `api_confirm_price_change_pct`.

**Behaviour**

- `shop_enabled` — module master switch (default: `false`)
- `shop_inventory_tracking` — legacy; no longer exposed on the settings
  page and read only into the unused `config.inventory_tracking`
- `shop_product_source` — `"legacy"` (default) or `"catalogue"`; stored in
  `phoenix_kit_shop_config`, not `PhoenixKit.Settings`. Read through
  `PhoenixKitEcommerce.ProductSource.current/0`, which fails closed to
  Legacy when `phoenix_kit_catalogue` is not loaded or the read fails. The
  value is memoized per process for `:product_source_memo_ms` (application
  env, default 1000, `0` in tests): nothing in this package writes the row,
  so there is no write to invalidate a shared cache on.
- `shop_catalogue` — the name of the one catalogue the shop reads under the
  Catalogue source; stored in `phoenix_kit_shop_config`. It has no default and
  no writer here: a host on that source sets it. Unset, or naming no catalogue,
  `Query.catalogue_uuid/0` answers `nil`: the storefront is empty, each
  resolution logs a warning, and the admin API refuses with
  `no_shop_catalogue`. It never picks a catalogue by itself, because creating
  an unrelated catalogue must not change what the shop sells.
- `shop_allow_price_override` — allow per-product price overrides (default: `false`)
- `shop_enforce_product_currency` — refuse, rather than warn, when a product's
  currency does not match the shop's (default: `false`). Read through
  `enforce_product_currency?/0`.
- `shop_require_phone_at_checkout` — require a phone number at checkout
  (default: `false`). Read through `require_phone_at_checkout?/0`. The checkout
  form requires it, and `convert_cart_to_order` refuses details without one
  (`{:billing_incomplete, ["phone"]}`), a saved profile included: a profile was
  never required to carry a phone, and a crafted `confirm_order` skips the
  form. The setting adds the phone to a billing form and to saved profiles;
  it does not introduce a billing step where there was none (a checkout that
  skipped the step passes blank form data, which asks for nothing). Billing's
  own `require_phone` option is only an extra: the shop's check
  does not depend on it (it only marks the input required).
- `shop_guest_account_mode` — `"always"` (default; an unknown value or a read
  error counts as it) or `"opt_in"`. Read through `guest_account_mode/0`; see
  the "Guest accounts" feature note.

**Admin API**

- `api_confirm_price_change_pct` — percent; a price above zero that moves by
  more than this needs a confirmation, and so does an option price added,
  changed or removed by more than this percent of the product's current price (default: `30`; it has no `shop_` prefix). Read through `API.Settings.price_change_pct/0`, which
  reads any invalid value as the default.

**Storefront display**

- `shop_name_prefixes` — comma-separated prefixes ("3D Printed"), empty by
  default (longest configured prefix wins on overlap). Read through
  `PhoenixKitEcommerce.NamePrefix`, never directly. Strips a matching
  prefix from a product/category name at DISPLAY time only — the stored
  name (and a cart/order line's snapshotted `product_title`/`"name"`) is
  never rewritten, so a re-sync from Shopify (which owns these names)
  can never be silently overwritten by, or diverge from, a cosmetic
  rename. Applied on every storefront page a shopper sees a name on,
  browse through order confirmation and their own order history alike
  (`Translations.get_display/3` for a live product/category read,
  `NamePrefix.strip/1` directly on a cart/order line's snapshot string).
  Admin edit pages and the Shopify diff/apply path always read the raw
  stored value.
- `shop_category_name_display` — `"truncate"` (default) or `"wrap"`
- `shop_category_icon_mode` — `"none"` (default), icon rendering mode
- `shop_sidebar_show_categories` — show the category sidebar (default: `true`)
- `shop_sidebar_enabled` — render the desktop sidebar on `/shop` and the
  category pages (default: `true`). Off drops the `<aside>`, gives the
  products the full width (a 2 / 3 / 4 column grid) and keeps the filters
  button and the category list at every width, because the sidebar was where
  they lived. Read through `Web.Helpers.sidebar_enabled?/0`.
- `shop_category_display` — `"cards"` (default) or `"buttons"`. `buttons` is
  one wrapping row (`CatalogSidebar.category_chips/1`: "All" first, the current
  category highlighted) that replaces the cards and the phone category list.
  On `/shop` it follows `shop_sidebar_show_categories` like the cards do; on a
  category page it always shows. A stored value neither reader understands
  counts as `"cards"`. Read through `Web.Helpers.category_display/0`.
- `shop_show_cart_bar` — show the compact Shop/Cart bar on catalog pages
  (default: `true`). The storefront renders inside the HOST's layout, so a
  host whose header already links to the cart turns this off; a host whose
  header does not must leave it on, or shoppers have no way back to their
  cart. Only an explicit `"false"` turns it off. Read through
  `Web.Helpers.cart_bar_enabled?/0`; the toggle logs `shop.cart_bar_changed`.
- `shop_show_admin_edit_button` — show an Edit button (shop index "Manage
  Shop", category, product) in the storefront bar for admins (default:
  `false`). The same target is always handed to the host layout as
  `assigns[:admin_edit_url]` / `:admin_edit_label`, but core renders no
  account menu on a storefront page: the entry exists only if the host layout
  reads those assigns (e.g. with core's `user_dropdown/1`). A host that does
  not show it turns this on. The permission gate is
  `Web.Helpers.maybe_assign_admin_edit/4` either way. Read through
  `Web.Helpers.admin_edit_button_enabled?/0`; the toggle logs
  `shop.admin_edit_button_changed`.
- `shop_show_index_breadcrumbs` — render the shop index's breadcrumb row
  (default: `true`). The index is the shop's front page, so the row is one
  crumb, itself, linking nowhere; on, it shares the row with the storefront
  bar exactly as before. Off, the index has no breadcrumbs and the bar sits
  alone, right-aligned (nothing at all when the cart bar and the Edit button
  are both off). Category and product pages keep their breadcrumbs either
  way. Read through `Web.Helpers.index_breadcrumbs_enabled?/0`.
- `shop_catalog_vocabulary` — `"products"` (default), `"services"` or
  `"mixed"`. What the storefront calls what it sells. Read through
  `PhoenixKitEcommerce.Vocabulary`, never directly. Each variant is a
  SEPARATE complete `gettext` literal, not a noun swapped into a sentence:
  Russian and Estonian inflect the noun for a case the surrounding sentence
  chooses (`товаров` vs `услуг` share neither stem nor ending), so a
  `"No %{noun} available"` template cannot be translated correctly for a noun
  the translator never saw. Adding a vocabulary means adding a clause and a
  literal to every function in that module.
- `shop_hide_zero_decimals` — render `40` rather than `40.00` when the
  fractional part is entirely zero (default: `false`). **Storefront only.**
  Invoices, receipts and credit notes call billing's `format_amount/2`
  directly and keep two decimals, which is the auditable form.

**Related products — read through `PhoenixKitEcommerce.RelatedProducts`, never directly**

- A product's "You may also like" list is `related_product_uuids`, and its
  cart cross-sell list `cross_sell_product_uuids` (each at most 12 uuids, the
  merchant's order). Legacy: keys in `metadata`, edited in the product form's
  "Related products" and "Cross-sells" cards (core's `SearchPicker`; both keys
  are in `@form_owned_metadata_keys` and the lists live in socket assigns).
  Catalogue: the same keys in the item's `data["ecommerce"]` (`ItemCommerce`
  normalizes them; the catalogue view copies them into the view-struct's
  `metadata`), edited by `Catalogue.RelatedPicker`, a LiveComponent inside the
  Shop section of the catalogue item form (it submits hidden
  `item[ecommerce][...][]` inputs, plus an always-present empty one so an
  emptied list can be cleared). No column, no migration. Every reader goes through `RelatedProducts.normalize/2`: it
  keeps only well-formed uuid strings, once each, never the product itself;
  any other shape reads as empty. The block renders only products
  `Legacy.list_listed_by_ids/1` returns (status `active`, category not
  `hidden`) that `PhoenixKitEcommerce.Availability.available?/1` accepts
  (`Legacy.list_listed_by_ids/1`, `Catalogue.list_listed_by_ids/2`);
  `Availability` answers false for a product stock tracking counts with
  nothing on hand, unless the host answers instead (`config
  :phoenix_kit_ecommerce, :availability, {Module, :function}`; a hook that is
  missing, has another arity, raises, exits or throws counts as available and
  is logged as a warning, so a broken hook never crashes a product page). Dangling ids are skipped on read and dropped when the
  merchant next saves the form (a legacy product's form drops a deleted product
  from its chips; the catalogue picker does the same); nothing sweeps them. The cart's "Add to your order" block (`CartPage`,
  `Web.Components.CrossSells`) is `RelatedProducts.cross_sells/2`: the
  cross-sell lists of the products in the cart together, in cart order
  (oldest `inserted_at` first, then ascending line UUID to break ties),
  minus what is already in the cart (a catalogue line is matched by
  `metadata["catalogue_item_uuid"]`). Its "Add" button only exists for a
  product with nothing to choose (no selectable option); any other gets a
  link to its page. The Add event reloads the originating cart and its offers,
  rechecking visibility, availability and selectable options before adding;
  an old button cannot add a removed offer or bypass a newly introduced choice.
  The destination is the shopper's active cart, so a page left open across
  checkout starts a new cart. Both `add_to_cart` paths lock and reload the cart
  after locking/reloading the product, before inserting or incrementing a line;
  checkout winning that lock refuses the add with `{:error, :cart_not_active}`.
- `shop_related_fallback` — `"off"` (default) or `"category"`: when nothing
  the merchant picked can be shown, listed products of the
  product's own category stand in (legacy: newest first; catalogue: the
  catalogue's own order, by position and name). Off keeps a page without a
  list exactly as it was.
- `shop_related_limit` — products each block shows, 1..12 (default 4); any
  other stored value reads as 4.

**Shipping — read through `PhoenixKitEcommerce`, never directly**

- `shop_shipping_skip_mode` — `"off"` (default, a shippable cart must carry
  a method), `"fallback"` (an order may convert without one when no active
  method covers the buyer's country) or `"always"` (never ask). Read via
  `shipping_skip_mode/0`; the skip decision itself is
  `shipping_skippable?/1`, which **must run after
  `apply_checkout_shipping_country/2`** — it is a question about the
  checkout country, which the cart does not carry until then. Skipped
  orders stamp `metadata["shipping_skipped"]` +
  `metadata["shipping_skip_reason"]`, add no shipping line and no charge.
- `shop_shipping_selection_position` — `"cart"` (default) or `"checkout"`.
  Read via `shipping_selection_position/0`. ⚠️ Under `"checkout"` the cart
  page renders **no** shipping section at all, so nothing may redirect a
  shopper there to "pick another method"; `CheckoutPage` re-enters its own
  `:shipping` step instead.
- `shop_shipping_auto_create` — boolean (default off): register a paid
  order's shipment with its carrier on billing's `:paid`
  (`ShipmentAutoCreateHandler`). Read via `shipping_auto_create?/0` (a read
  error is off), written via `set_shipping_auto_create/1`; the settings
  LiveView logs `shop.shipping_auto_create_changed`.
- `shop_shipping_label_format` — `"a4"` (default), `"a5"` or `"a6"`: the
  paper size shipment labels are asked in (`LabelOptions.format`). Read via
  `shipping_label_format/0`; an unknown value is `:a4`.
- `shop_shipping_parcel_defaults` — JSON `%{"length_mm", "width_mm",
  "height_mm", "weight_g"}`: the standard box and the weight assumed for a
  line without one. Read via `shipping_parcel_defaults/0`, written via
  `update_shipping_parcel_defaults/1` (validates; the settings LiveView
  logs `shop.shipping_parcel_defaults_changed`).
- Packing data has no columns: a product's size lives in
  `metadata["dimensions_mm"]` (virtual `length_mm`/`width_mm`/`height_mm`,
  `Product.dimensions_mm/1`; catalogue items keep it in
  `data["ecommerce"]`), a category's in `metadata["parcel_defaults"]`
  (`Category.parcel_defaults/1`; catalogue: `CategoryCommerce.parcel_*`,
  exposed by `View.category_view/2` through the same metadata key). Adding a
  line freezes `metadata["shipping_profile"]` on it (`Shipping.CartPacking`);
  `cart_parcels/1` packs from those snapshots, never from the live product.
- A shipping method's `metadata["shipping_provider"]` is set through the
  top-level `shipping_provider` param of `ShippingMethod.changeset/2`
  (validated by `Shipping.MethodParams`), never as `metadata` itself, which
  `cast/3` would replace whole. The `"fixed"` provider is the not-calculated
  path: it has no settings or service and never asks for a destination, and a
  stored fixed block is read as no block. Price rounding is off unless
  `pricing.round_to` is a positive step.
- The block's `"services"` are the services the shopper may choose from
  (`"service"` is the default, the first of them; a block with only
  `"service"` reads as a list of that one, so older methods need no data
  migration). The shopper's choice is `cart.metadata["shipping_service"]`
  (`set_cart_shipping_service/2`); the service in effect is the choice when
  the method still allows it, else the default (`cart_shipping_service_key/1`).
  It goes into `RateRequest.service`, so a quote for another service is stale,
  and into the order's `shipping_provider.service`. Never read
  `shipping_config(method).service` for a cart: use the service in effect.
  A choice the admin has since unticked is stale: until a destination is
  stored (which records the service now in effect) or another service is chosen,
  the destination counts only as its locality (`request_destination/2`,
  `destination_in_effect/2`), so the shopper is asked for a place again.
  Saving a nonempty destination records
  its service even when the shopper used the default without clicking its radio:
  changing the default must not reinterpret an existing pickup point. A legacy
  destination without a recorded service requires confirmation once, since its
  historical default is unknown.
- The limits of a chosen pickup point (weight, size, value) are re-checked
  against the cart whenever its shipping status is worked out
  (`check_destination`): a point that no longer takes the parcels makes the
  status `:needs_destination` with snapshot `reason: "point_limits"`, which
  blocks checkout like any other missing destination. A current quote the
  carrier answered with `:invalid_destination` (for any provider) is
  `:needs_destination` too, with `reason: "invalid_destination"`, rather than
  `:unavailable`, when the service takes a pickup point or an address: the
  shopper is asked for another place. For a service that takes none it stays
  `:unavailable`.
- Locality search and pickup point listing are rate limited per provider
  (`Shipping.RateLimit`, `:shipping_lookup_rate`, default 20/s; `{:error,
  :rate_limited}` is transient and never cached) and their cache entries are
  bounded apart (`:shipping_cache_max_lookup_entries`,
  `:shipping_cache_max_list_size`). Both need `Shipping.Cache` running (it
  owns the tables).

**Public cart API** (core's `api_` namespace, not `shop_`)

- `api_cart_idle_days` (7, 1..365), `api_checkout_claim_ttl_minutes` (30,
  1..1440), `api_signal_per_cart_per_hour` (3, 0..1000) and
  `api_signal_global_per_hour` (30, 0..100000). Read through
  `API.CartSettings` (defaults and ranges live there) and edited on the shop
  settings page. The two cart-row limits belong to core.

**Storefront notifications**

- `shop_notify_cart_first_item`, `shop_notify_cart_item`,
  `shop_notify_checkout_started` — per-event toggles, all `"false"` by
  default. Read through `notify_event?/1`.
- `shop_notification_recipients` — `%{"uuids" => [...]}` (a bare list is
  rejected: core's `value_json` casts through an Ecto `:map` field). Empty
  or unset means "every shop admin". The stored list is intersected with
  current `shop.manage_carts` holders on every send — the setting is a
  snapshot of who was an operator that day, and revoking shop access has to
  stop the cart-activity feed too.

**Policy — read through `PhoenixKitEcommerce.Policy`, never directly**

Every one is **secure by default**, and every reader fails *closed* on a
settings-layer error.

- `shop_order_lookup_policy` — `"strict"` (default) requires the session that
  placed an order to view its confirmation page; `"link"` makes the UUID
  sufficient. Only choose `"link"` if you deliberately mail order links and
  accept the URL as the credential — the page renders the billing snapshot.
- `shop_allow_raw_html_descriptions` — `false` (default) sanitizes product
  descriptions. Turning it on trusts everyone who can edit a product *or
  supply a CSV import feed* with script execution in every shopper's browser.
- `shop_allow_svg_uploads` — `false` (default) rejects SVG in the image
  importer. SVG can carry script and stored files are served inline.
- `shop_image_import_allow_private_networks` — `false` (default) blocks
  loopback/private/link-local/metadata addresses in the image importer.
- `shop_default_tax_country` — optional two-letter fallback country for tax
  when checkout supplied no address. Unset by default: charging tax against
  a guessed jurisdiction is worse than charging none.
- `shop_import_cleanup_scope` — `"auto_created"` (default) limits post-import
  cleanup to categories the import created; `"all_empty"` deletes *every*
  empty category, including deliberate placeholders.
- `shop_legacy_cookie_until` — ISO8601 cutoff after which pre-signing
  `shop_session_id` cookies stop being adopted. ⚠️ Unset means "still
  migrating"; this is the one key here where leaving the default forever is
  wrong, because nothing prunes carts so the window never self-closes.

**Shopify — read through `PhoenixKitEcommerce.shopify_enabled?/0`**

- `shop_shopify_enabled` — default `false`, and a failing settings read also
  answers `false` (fail closed). Off hides the Shopify Sync tab, redirects the
  sync page, empties `integration_providers/0` and `required_integrations/0`
  (the provider cache is cleared on toggle). The stored connection and its
  token are never touched.
- The connection's `shop_domain` is accepted only as a bare
  `<store>.myshopify.com` host (`Shopify.ShopDomain`): it is interpolated
  into the URL every Admin API request goes to with the access token
  attached. For the same reason `Shopify.AdminClient` follows no redirect
  and no next-page link to another host, and bounds a paginated read by
  page count and wall clock. Installs that used Shopify under the old default of
  `true` get the row written by the chain's V3 step (below).
- **No price is written from Shopify while the shop has no base currency.**
  `Shopify.Sync.currency_verdict/1` answers `:missing_base_currency` before
  it looks at the store at all: creates are refused, price fields are
  dropped from an update (its other fields still apply), the variants sync
  writes no modifier, and the sync page disables those actions under a
  banner. An amount stored with no currency is read as whatever the base
  later becomes. `mix phoenix_kit_ecommerce.list_unstamped_prices` lists the
  catalogue items that already carry one; it stamps nothing.
- **A base-currency change reprices the catalogue source too.**
  `reprice_for_base_change/3` reprices the legacy tables and the shop's
  catalogue (the one `shop_catalogue` names, a trashed one included): items'
  `base_price` and their `data["ecommerce"]` money (`compare_at_price`,
  `cost_per_item`, `currency`, fixed `price_modifiers`, the `price_fit`
  amounts) and the catalogue categories' option schemas. Other catalogues are
  not touched. Each row is locked and re-read before it is written, and the
  write is attributed (`via: "base_currency_change"`, mode `auto`) and not
  broadcast, so nothing tells the search index (it stores base-currency
  prices): after the last write the operation queues one rebuild
  (`Search.Jobs.enqueue_rebuild(nil)`) inside its transaction, so the job
  exists only if the change commits. A refused enqueue rolls back the
  reprice. A multiplier of 1 relabels only and leaves every amount as stored
  (legacy product metadata and unchanged option lists are not written back,
  the modifier counts are 0, no rebuild is queued as the index holds no
  currency label); that is the repair for a base that was switched without
  the operation. A direct call is one transaction. The catalogue name is
  resolved inside that transaction and the row is re-checked under the
  advisory lock, so a permanent delete interleaved with the lookup refuses
  the same way. The repricer checks modifier types again under each item
  lock. An intervening edit or a newly created item or category (neither
  create takes the advisory lock) is picked up by one late pass — categories
  first, then items, in the same lock order — and a conflicting override in
  it rolls back the change. A row whose `data["ecommerce"]` is not a JSON
  object refuses with a tagged error instead of raising. With the catalogue
  source active and no resolvable shop catalogue it refuses with
  `:no_shop_catalogue`. A screen offering the change asks
  `base_currency_change_supported/0` before its confirmation step and shows
  `Errors.message/1` of the reason. Every refusal of the run itself has a
  clause there too, which names a failed row by uuid and never inspects its
  changeset. A direct call runs with no time limit. Through
  `PhoenixKitBilling.change_base_currency/2` it runs inside billing's
  transaction, which has the repo's default `:timeout` (15 s unless the host
  configures one) for the whole transaction, and billing takes no option to
  raise it. A host with a large catalogue raises its repo's `:timeout` before
  changing the base. A catalogue category option with no `modifier_type`
  counts as fixed and is repriced, as the storefront charges it.

**Stock tracking — read through `PhoenixKitEcommerce.StockTracking`**

- `shop_stock_tracking_enabled` — default `false`. The effective state is
  this setting AND `phoenix_kit_warehouse` installed AND enabled, so
  disabling or removing Warehouse switches tracking off without touching the
  key. `StockTracking.set_enabled(true)` is refused (`:warehouse_not_installed`
  / `:warehouse_disabled`) in the context, not only greyed out on the settings
  page; turning it off always works. `warehouse_status/0` is
  `:not_installed | :disabled | :no_default_location | :ready`. The Warehouse
  modules are reached by variable-module calls behind `Code.ensure_loaded?/1`
  (no compile-time reference, so a host without the package compiles
  unchanged) and a failing probe counts as `:disabled`; tests swap them via
  the `:stock_tracking_modules` app env (`test/support/fake_warehouse.ex`).
- **What is limited.** While `StockTracking.location/0` answers (tracking on and
  a default warehouse chosen), stock at that location limits a sale. A catalogue
  item that ships is counted, and one with no stock row has none, so turning the
  switch on before receiving goods makes them out of stock. A Legacy product has
  no warehouse item and a line with `requires_shipping: false` is not goods;
  neither is limited. Quantities are whole units: a fraction on hand is not a
  unit. A failed stock read is logged and limits nothing.
- **Where it is refused.** `add_to_cart/4` and `update_cart_item/2` answer
  `{:error, {:insufficient_stock, [line]}}` counting every line of the item, and
  lowering a quantity is always allowed. An add checks before its transaction
  opens. An update locks the cart and re-reads the line before checking, so an
  older, larger quantity cannot make an increase look like a decrease or hide
  an update from Ecto. A refusal returns without rolling back either caller's
  transaction: `API.CartWriter` and the claim's merge can continue other lines.
  `convert_cart_to_order/2` decides again on
  the locked cart. `shop.set_cart_items` makes it the line's `insufficient_stock`
  error with `allowed.max`; the claim's merge skips and names the line.
- **The write-off.** `OrderStockHandler.handle_order_event(:paid, order)` posts
  one goods issue through `StockTracking.post_sale/3`: reason `sale`, the order
  number as `external_ref`, a `shop_order` source reference, no performer. Only
  `metadata["source"] == "shop_checkout"` orders still `paid` at delivery count.
  `external_ref` makes a redelivery a no-op. A goods issue is all or nothing: a
  short line posts nothing and the job ends `:ok`, with one
  `shop.order_stock_short` notification to shop operators and warehouse keepers,
  held to one by `metadata["_shop_stock_short"]` on the locked order. The keeper
  posts the issue by hand. Order events reach the handler on billing's `billing`
  queue.
- **The low-stock reminder.** A write-off that takes an item to or below its
  Warehouse minimum (`MinStockSettings`, compared with the item's stock in every
  warehouse together, as Warehouse's deficits are) sends one `shop.stock_low`
  notification to the same audience (`StockTracking.crossed_minimum/1`). It is
  sent when the issue crosses the line, so further sales below the minimum say
  nothing until stock comes back above it. Best-effort: a failed read is logged,
  and a redelivery that finds the sale already posted sends none. Two orders
  posted at the same moment can both see the crossing.
- **A refund.** Billing moves a paid order only to `refunded` (never to
  `cancelled`), with no word on whether the goods came back. When
  `StockTracking.sale_issue/1` finds the order's sale,
  `shop_stock_refund_action` decides (`StockTracking.refund_action/0`, default
  `"notify"`, anything else stored reads as `"notify"`): `"notify"` sends one
  `shop.order_refunded_stock` notification, held to one by
  `metadata["_shop_refund_stock_told"]`; `"receipt"` posts a goods receipt with
  the issue's items and quantities at the issue's location, `external_ref`
  `"<order number>/return"` (idempotent), a `shop_order` source reference and no
  performer. A receipt Warehouse refuses is logged and notifies instead, so the
  job does not retry a refusal. An order flagged short at payment had nothing
  written off automatically and always notifies. `:cancelled` changes nothing.
  The `:paid` and `:refunded` deliveries are separate jobs on billing's queue
  and can overlap, so a `:refunded` may run before the sale is posted and find
  nothing. The `:paid` delivery re-reads the order after its write-off (posted,
  already posted or flagged short) and handles a refund that landed meanwhile;
  a return posted twice at once loses to the unique `external_ref` and counts
  as done.
  Every posting broadcasts `{:inventory_updated, item_uuid, :issued | :returned}`
  so an open product page re-reads its stock.
- **The product page.** `Availability.offer/1` answers `:available`,
  `{:few_left, n}` or `:sold_out`. A sold-out product hides the quantity selector
  and line total and shows a disabled "Out of stock" button.
  `{:few_left, n}` shows "Only n left" while `n` is at most
  `shop_stock_low_threshold` (`StockTracking.low_stock_threshold/0`, a whole
  number from 0 to 1000, default `0` = never; a malformed value reads as 0). An
  application's `:availability` hook answers instead and never says how many.
- **Lines by options.** `shop_warehouse_lines_by_options` (module `shop`,
  default `false`; `StockTracking.lines_by_options?/0`) decides what
  `WarehouseSourceKind.item_lines/1` gives Warehouse, for the write-off of a paid
  order and for an internal order built from a shop order: off, one line per item
  with the quantities summed; on, one line per item and chosen options, each with
  `"options"` (`[%{"key", "value", "label"}]`: option key, value key, and the
  label the buyer saw; a line without value keys is identified by its labels).
  Lines are grouped by Warehouse's own `PhoenixKitWarehouse.LineOptions.line_key/1`,
  so the shop never sends what Warehouse would refuse as a duplicate. Before
  grouping, texts lose control characters and are cut to 255 characters, a key
  counts once and at most 20 options are kept (Warehouse's limits). Should
  Warehouse still refuse a write-off's lines (`:invalid_lines`,
  `:duplicate_lines`), the order is written off again with one summed line per
  item and a warning is logged. A Warehouse without that module (`line_key/1`
  and `text/1`) keeps getting summed lines (logged once per node) and the
  switch cannot be turned on. The refund receipt mirrors the lines of the posted
  sale, whatever the setting says by then. Stock, shortages and the low-stock
  reminder stay per item. Independent of the tracking switch.
- **Not there yet (#82).** Nothing is reserved: a cart or an unpaid order holds
  no stock, so the last unit can be sold twice and the second order is flagged.
  The catalog cards show no stock. Native (Legacy) products are never limited:
  per-variant stock means one catalogue item per variant.

**AI translations — read through `PhoenixKitEcommerce.TranslationSweepSettings`**

- `shop_translations_enabled` — default `false`. The feature exists at all:
  page, tab, manual actions. Turning it off also turns the sweep off; turning
  it on is refused without a usable AI endpoint or under the catalogue
  product source.
- `shop_translation_sweep_enabled` — default `false`. Automatic ticks only;
  the page's "Run sweep" ignores it.
- `shop_translation_interval_minutes` (`60`), `shop_translation_batch` (`3`,
  resources per tick), `shop_translation_max_in_flight` (`6`, incomplete
  shop `TranslateWorker` JOBS). The page refuses a batch or ceiling below 1;
  a ceiling below the target-language count admits the languages that fit
  and leaves the rest for a later tick.
- `shop_translation_languages` — `%{"codes" => [...]}`, default every enabled
  language but the primary; intersected with enabled languages on every read.
- `shop_translation_statuses` — `%{"statuses" => [...]}`, default
  `["active"]`; products only, categories are never status-filtered.
- The last tick's outcome is not a `shop_` key: `phoenix_kit_ai`'s sweep
  engine keeps it (`TranslationSweepWorker.last_run/0` reads it).

**Consumed from billing** (owned by `phoenix_kit_billing`, read here)

- `billing_tax_enabled`, `billing_default_tax_rate`

## Database & migrations

Owns a versioned chain: `PhoenixKitEcommerce.Migrations` via
`migration_module/0`, marker `pke_schema:<N>` as a COMMENT ON
`phoenix_kit_shop_config`, currently V7. `mix phoenix_kit.update` applies it
in hosts (and `mix phoenix_kit.status` reports it); tests apply it by running
`up_statements/1` directly. A marker-less or foreign-comment table reads as
version 0 — the core-baseline shape from before the chain existed.

`up/1` and `down/1` both honour `:version`. `up(version: N)` applies V1
through VN and stamps N — the call a generated host migration makes — and
leaves a database already past N untouched; with no `:version` it goes to
`current_version/0`. A target outside `1..current_version/0` raises.
`up_statements/2` takes the same target.

Before its own statements `up/1` runs billing's chain (`PhoenixKitBilling.Migrations.up/1`,
to billing's current version): this chain's foreign key points at
`phoenix_kit_payment_options`, core 3.x no longer creates it, and a host's
migration files written under core 2.x can run this chain before billing's.
A run re-applies billing's chain and stamps its current version. That changes
nothing, because its statements are idempotent and it seeds a table only when
it creates it (`migrations_up_version_test.exs` pins this). A database already
past the target is left as it is, so a host's older billing file cannot lower
the marker.
`up_statements/2` stays this chain's SQL only.

V1 is **adoptive**: under core 2.x all ten shop tables are core baseline tables,
so V1 changes no shape — it stamps the marker and claims future ownership. Core
3.x no longer creates them, and the same `CREATE TABLE IF NOT EXISTS` statements
build them. V2 is the chain's first deliberate divergence: it drops the
`DEFAULT 'USD'` core declares on the `currency` column of
`phoenix_kit_shop_carts`, `…_cart_items`, `…_products` and
`…_shipping_methods`, so an insert that names no currency stores NULL.
Existing rows are untouched. V3 writes `shop_shopify_enabled = "true"` for an
install that already uses Shopify (a Shopify integration connection, or
catalogue items / legacy products carrying a Shopify product id) and has no
such row yet, so flipping the default to off does not switch its sync off on
upgrade. It never overwrites an existing row; `down/1` leaves the row alone.
V4 creates `phoenix_kit_shop_search_index` (one row per listed product per
enabled language: weighted `tsvector`, lower-cased `title_trgm`, filter and
sort keys; unique on `(item_uuid, language)`, GIN on `document`,
`category_path_uuids` and `option_pairs`) and tries
`CREATE EXTENSION IF NOT EXISTS pg_trgm`, building the trigram index only
when the extension exists. The table is derived data: `down/1` leaves it, and
`Search.Indexer.rebuild/0` refills it.
V5 creates `phoenix_kit_shop_cart_claims` (one-time checkout claims of the
public cart API: a unique `token_hash`, the cart it belongs to with
`ON DELETE CASCADE`, the hash of the cart token it was issued for, the
language, `expires_at`, `used_at`, `superseded_at`) and, when the analytics
module's events table exists, appends `<url_prefix>/checkout/claim/*` to
`web_analytics_exclude_paths` (the trailing `*` matters: analytics matches any
other pattern as an exact path). `down/1` keeps the table and the setting.
V6 adds the base-currency columns core's V186 added (`base_currency` and
`exchange_rate` on `phoenix_kit_shop_carts`, `base_unit_price` on
`phoenix_kit_shop_cart_items`) with `ADD COLUMN IF NOT EXISTS`, so the chain
builds the shop tables without core. No backfill; `down/1` keeps the columns.
V7 creates `phoenix_kit_shop_shipments` (`Shipment`): the order (`ON DELETE
CASCADE` to billing's `phoenix_kit_orders`) and its method (`ON DELETE SET
NULL`), the provider, service, connection and `context_snapshot`, the data
sent, the carrier's answer, `events` and `error`, `created_by_uuid` and
`last_tracked_at`, `submitted_at` (the claim of the current attempt); the
carrier's `tracking_number`, `carrier_ref` and `carrier_label` are `text` (a
carrier's answer has no length a column may refuse); indexes on `order_uuid`
and `(status, last_tracked_at NULLS FIRST)` (the tracking run's order), and the
partial unique `idx_shop_shipments_live_order` on `order_uuid` over the live
statuses. `down/1` keeps the table.

Rules for the chain, all of which have been broken at least once:

1. **Never edit a shipped version** — V1 or any later one. A shape change
   is a new version: a new `version_statements/3` clause, a new digest in
   `migrations_test.exs` for the new target. The digests of the shipped
   targets never change.
2. **`down/1` drops nothing.** It unstamps the marker and restores the V2
   column defaults; it never drops a table, function or trigger. The tables
   are core-created and rolling back this chain must not destroy data.
3. **Every statement is parameterized by the prefix.** A hardcoded `public.`
   aborts a prefixed install, or writes into a schema this module does not own.
4. **Object names mirror core's, including how core names them per schema.**
   Core embeds the schema name in exactly five shop index names under a
   non-public prefix — the `*_uuid_idx` on `phoenix_kit_shop_cart_items`,
   `…_carts`, `…_categories`, `…_products` and `…_shipping_methods` (core's
   `pn` helper; `__PK_NAME_EXEMPT__` in its expected-schema manifest). Every
   other index is named identically in every schema. A bare name for those
   five does not match core's index, so `CREATE … IF NOT EXISTS` silently
   builds a duplicate.

The chain is emitted as data (`up_statements/1`, `down_statements/2`) and
`test/phoenix_kit_ecommerce/migrations_test.exs` scans it without a database —
object counts, names, the prefix rules above, and that no statement can drop
or truncate. When adding a version, extend those scans; they are the only
check that runs, since the test repo deliberately applies core's DDL and this
chain, nothing else.

## Testing

Test database `phoenix_kit_ecommerce_test` (`createdb` it once). The suite is
two-tiered: unit tests (schemas, changesets, pure functions) always run, and
integration tests — tagged `:integration` by the case templates — are excluded
automatically when Postgres is unavailable, so `mix test` never hard-fails on
a fresh checkout.

`test/test_helper.exs` boots `PhoenixKitEcommerce.Test.Repo`, builds the
schema with `PhoenixKit.Migration.ensure_current/2` (the same call a host
makes in production), then executes this module's own chain on top via
`PhoenixKitEcommerce.Migrations.up_statements/1`, and puts the Ecto sandbox in
`:manual` mode. It also starts the services the context layer needs:
`PhoenixKit.PubSub.Manager`, `PhoenixKit.ModuleRegistry` (registered with this
module — without it every `Scope.can?/2` answers false and the authorization
tests would pass for the wrong reason), `PhoenixKit.Users.RateLimiter.Backend`,
and the test Endpoint. It forces core's URL prefix to `/`. Admin paths in
tests carry the default-locale prefix (`/en/admin/shop`) on a core that always
emits one; a core with the URL language policy drops the segment on a
single-language site (`/admin/shop`). The test router serves BOTH shapes inside
one `live_session`, because a `push_patch` may not cross sessions — so build an
expected admin href with `Routes.path/1`, never as a literal.

Register each new support file and its module in `test/test_helper.exs`.
The helper loads the compiled module with `Code.ensure_loaded?/1` and falls
back to `Code.require_file/2` if its BEAM is missing.

- `PhoenixKitEcommerce.DataCase` — context/schema tests: sandbox connection
  plus Ecto query/changeset helpers.
- `PhoenixKitEcommerce.LiveCase` — LiveView tests: the test endpoint/router
  and conn helpers on top of `DataCase`.
- `ActivityLogAssertions`, `NotificationAssertions`, `CheckoutFixtures`,
  `TestLayouts` (a host-consumer layout fixture), `FakeWarehouse` (stand-in
  for the optional Warehouse package), `Hooks`, `TestRepo`, `TestRouter`,
  `TestEndpoint`.

Postgres connection settings come from `PGUSER` (default `postgres`),
`PGPASSWORD`, `PGHOST`, `PGDATABASE`, `PGPOOL` and `MIX_TEST_PARTITION`. On a
machine whose Postgres has no `postgres` role, export `PGUSER` or integration
tests fail as pool timeouts that look like flakiness.

Core 3.12.0 supplies the i18n, transliteration, avatar-menu, single-language,
language-name, handoff, public API, MCP, confirmation and canonical URL APIs
unconditionally. Their tests run on every supported core. The language-domain API
link tests always exercise canonical URLs.

These tag families are excluded when their prerequisite is missing:
`:integration` (no database), `:catalogue` (no catalogue package),
`:requires_billing_user_menu` (billing without `user_menu_with_shop?/1`),
`:billing_order_sync` (billing without `put_order_sync/2`),
`:billing_start_order_payment` (billing without `start_order_payment/2`),
`:analytics` (no `phoenix_kit_web_analytics`) and `:requires_pg_trgm` (a database
without the `pg_trgm` extension). Billing capability checks remain because its
minimum is independent of core's.

The admin API's dependency-specific families are `:catalogue_api`,
`:old_catalogue`, `:no_catalogue`, `:warehouse` and `:warehouse_line_options`
(a Warehouse with `LineOptions`). They are excluded or
included by what the build has (`test/test_helper.exs` prints the excluded
set); `:old_catalogue` and `:no_catalogue` exercise the corresponding missing
capability. Run the suite once per applicable build and read the excluded
count. `test/support/api_case.ex` and `api_fixtures.ex` are the shared case
and fixtures.

Three conformance tests run without a database and guard cross-repo contracts:
`core_pin_conformance_test.exs` (the compound core requirement),
`phoenix_kit_ecommerce/dependency_floor_test.exs` (the core migration
version the floor promises),
and `schema_prefix_conformance_test.exs` (every table-backed schema uses
`PhoenixKit.SchemaPrefix`). Dialyzer suppressions live in
`.dialyzer_ignore.exs`.

## Feature notes

| Feature | Constraint that must hold | Where |
|---|---|---|
| Guest accounts | `shop_guest_account_mode` decides what a guest checkout gives the buyer, stamped as the order's `metadata["guest_account"]` and read by `CheckoutComplete` (no stamp: the old confirmation card). `"confirm"` (`always`): an unconfirmed account (`Auth.create_guest_user/1`) and core's confirmation email; an email held by an account guest checkout does not own is refused with `:email_already_registered`, as before. `"none"` (`opt_in`, box unticked, or sign-in links off): the order has `user_uuid: nil` and the email only on its snapshot; no account, no account email, and the order never joins an account made later. `"login_link"` (`opt_in` with `create_account: true`, honoured only while `guest_account_choice?/0`, i.e. core's `magic_link_login_enabled` is on): an unconfirmed account and, after commit, core's magic link (`MagicLink.request_magic_link/2`, `Mailer.send_magic_link_email/3`) with `return_to` the orders dashboard; redeeming it confirms the address and signs in. Its lifetime is core's `magic_link_for_login_expiry_minutes` (15 by default), shown on the confirmation page; core limits the links per email address, per IP address (the checkout passes the visitor's, read at mount from the socket's connect info with `IpAddress.client_address_from_socket/1`, as `:ip_address`) and site-wide. The host's LiveView socket must pass `:peer_data`, and behind a proxy `:x_headers` too; without them the address is nil and only the per-email and site-wide limits apply. The link's fate is recorded after the attempt as `metadata["guest_account_mail"]`: `"sent"`, or `"refused"` (a limit, or the mailer failed; logged with the order number, never failing the order), and on `"refused"` the confirmation page says the link did not go and points to the sign-in page instead of promising an email. A service account (`api_only`, or managed by members), to which core sends no link (`:user_not_found`), is recorded as `"sent"`, so the page cannot tell it apart; a refused limit gives nothing away, as core counts the address before it looks the account up. An email held by an account guest checkout does not own (confirmed, or registered with a password) gets the same page and the same link, and the order is placed without an account, so the page never tells whether the address is registered: the page shows the address from the order's billing snapshot, as typed, whatever account the order is on, and a found account costs the same password hash a new one does (`Bcrypt.no_user_verify/0`, only on this path: under `always` a foreign account is refused openly), so the checkout's time does not tell either. A service account is still told apart by time in one respect: core inserts no token and nothing is mailed for it, while a real link costs a token insert and the mailer call; matching that would mean sending mail to nobody. **Known limitation:** that order (a returning buyer with a confirmed account who did not sign in and ticked the box) is not on their account: the link signs them in, but the order is not attached by email, as that is how an order could be pushed into somebody else's account. The page and the notice therefore promise a link to sign in to the account, not that this order is in it; a new account's order is on it from the start. The confirmation page of an order with no account follows no buyer topic (billing broadcasts such an order on `"phoenix_kit:billing:orders:user:"` with an empty suffix, which every such page would share), so while the order awaits payment that page reads it again every 5 s for up to 15 minutes (`config :phoenix_kit_ecommerce, :order_page_poll, every_ms: …, for_ms: …`), then asks the buyer to reload. A per-order topic in billing would make that a live update. Under every mode an existing account is never renamed: a guest stub is reused as it is, and `create_guest_user/1` (which writes the typed name onto the unconfirmed row it finds) is called only when no account holds the email. Two concurrent first checkouts with one new address are the exception: the second gets `{:error, :email_exists_unconfirmed, user}` after core has already written its typed name onto the row; closing that needs core's `create_guest_user/1` to leave an existing row alone. The shop settings warn that with sign-in links off `opt_in` places every guest order without an account | `PhoenixKitEcommerce.convert_cart_to_order/2`, `Web.CheckoutPage`, `Web.CheckoutComplete`, `guest_account_mode_test.exs` |
| Price display and storefront i18n | "Price on request" is snapshotted onto the cart line and the order line, never read live; every public LiveView calls `put_content_locale/1` in `mount/3`; `push_event` names, paths, route segments and setting keys are never wrapped in `gettext` | `dev_docs/guides/storefront.md` |
| AI translation control | Fingerprints are hashed identically in Elixir and SQL (`sql_trim_chars/0`); the sweep never auto-queues `unknown`; a write whose field fingerprint still matches is narrowed away; nothing enqueues under the catalogue product source. The sweep's chain, gates and budget are `PhoenixKitAI.TranslationSweep`'s — the worker supplies only the shop's gates, settings, candidates and prompts, and answers `:ai_unavailable` when the installed `phoenix_kit_ai` has no engine | `TranslationFingerprint`, `Workers.TranslationSweepWorker`, `Web.Translations` moduledocs |
| Shipping destination picker | `Web.Components.ShippingDestinationPicker` (the storefront's one LiveComponent, justified in its moduledoc; the admin side has `Catalogue.RelatedPicker`) is embedded by `CartPage` and `CheckoutPage` under the selected calculated method. Shipping is worked out ONCE per cart change by the parent (`Shop.shipping_quote_snapshot/2`: status, entry, presented, `blocks?`, service) and passed down — never recompute it in `render/1` or per component (packing, hashing, the service list and the provider's destination check are not free). The picker keeps no cart of its own: it saves, the shipping broadcast reaches the parent, the parent passes the new cart down; `:shipping_recheck` asks the parent to recompute when only the answer changed. Anything that calls the carrier on behalf of an anonymous shopper is bounded (one lookup in flight, `:shipping_lookup_interval`, capped texts, `Web.ShippingRequote` for automatic quotes: once per cart state, at most 3 in a row). A transient service failure is a retry, never "not available for this order". The shared display lines (ETA, COD fee, estimate note, reasons) are `Web.Components.ShippingDisplay`; DOM ids inside the picker derive from its `id`. The checkout passes the optional `suggestion` assign (`Shipping.DestinationSuggestion`, the billing address; the cart page passes none): it offers the city only while the cart holds no part of a place and the address whenever no address is stored (also beside a stored city), fills only blank fields, once per editor session, never submits or stores a complete destination, and the city search chooses a city for the shopper only when the carrier's whole answer holds exactly one city of that name. An automatic choice marks the destination on the locked cart. An explicit choice removes the marker, even for the same city. The one search a new editor session starts for it keeps the lookup clock of one mounted component (`reset_editor/1`), so a service switch obeys `:shipping_lookup_interval` like typed text; entering the step mounts the component anew, and that one search is bounded only by the facade (cache by lowercased query, `Shipping.RateLimit` per provider) | `Web.Components.ShippingDestinationPicker`, `Web.ShippingRequote`, `PhoenixKitEcommerce.shipping_quote_snapshot/2` |
| Cart currency and handoff | A cart's RATE is frozen while it stays in one currency (`refresh_cart_rate/1` is the shopper's explicit choice) and every CHANGE of currency re-freezes it at the CURRENT rate: a EUR cart frozen at an old rate, opened on the USD domain and then on the EUR domain, comes back at today's rate with no drift notice (accepted; pinned in `cart_redenominate_test.exs`). The CURRENCY follows the request, and only a page MOUNT moves it: the cart and checkout pages call `Web.Helpers.cart_in_request_currency/2`, which runs `redenominate_cart/2` (cart row locked, `rebase_cart/1` first, lines re-derived from `base_unit_price`, a stored carrier quote dropped, `compare_at_price` inverted through base with the old cart). An open page follows the cart it holds, whatever its currency (every place a page stores a cart goes through `assign_cart/2`, which sets `:currency` and, on checkout, `:fx_drift`) and never re-denominates on a broadcast. A request currency the shop cannot price in (disabled, unknown) is shown as the base but moves no cart (`cart_in_request_currency/1`); a cart that is not active is never touched. Charged amounts survive any number of round trips exactly; `compare_at_price` does not (it goes through the old currency's rounded amount: up to a cent into a plain 2-decimal currency, up to the rule's step into one with a rounding rule, `charm_99`: 180.00 -> 162.99 -> 179.29) and a line whose `compare_at_price` does not end up above its `unit_price` loses it. `move_cart_lines/3` (shared by the claim's "add" merge and the handoff) re-adds every line through `add_to_cart/4` at the target's currency and the current price. The quantity ceiling is the cart line's own (`CartItem.max_quantity/0`) unless the caller passes `:max_quantity`: the claim passes the cart API's cap, and the handoff does not, so a storefront quantity above that cap moves in full. It takes the user keys then the session keys sorted; ownership is the CALLER's to establish (`guest_source: true` re-checks, under the row lock, that the source is active, user-less, not an API cart and non-empty); `keep_skipped: true` (the handoff) leaves what cannot move in the source, which is `merged` only when nothing is left; outside a caller's transaction it announces once per cart after commit (`add_to_cart/4 broadcast: false` per line), inside one (the claim) the lines are announced as they go in. `handoff_snapshot/1` and `handoff_apply/2` are plain public functions on `PhoenixKitEcommerce` (the module core registers for `"shop"`), called by core's `PhoenixKit.Handoff` through `function_exported?/3` (optional callbacks, annotated when the installed core declares them); they never raise and `handoff_apply/2` always answers `{:ok, %{moved:, skipped:}}` plus `notices` (translated flash lines) and `cookies` (a minted `shop_session_id` for a guest's first arrival, with the plug's signing and lifetime options, letting core set the secure flag for the target scheme) when there is something to say. The shop session id is read from the verified signed cookie or the session, never from an unsigned value; when the endpoint's secret cannot be found, a cookie the browser sent cannot be judged and nothing is minted or moved (one warning), so it is not replaced. The currency is the caller's `:currency`, else none: core runs the hook in a task with no process dictionary and its context holds no currency (Billing has no currency-for-host hook), so an existing target cart keeps its own and a new one is made in the base currency, which the cart page re-denominates when the shopper opens it. A cart made under a minted id is deleted again when nothing moved into it (a session the visitor already had is never touched). The guest cart a payload names by uuid is adopted only while active, ownerless, not an API cart and not the target's own, judged again under the lock. A cart that cannot be brought into the request currency on a page mount shows the shopper a notice only for `:currency_unavailable`; any other reason is logged. The request currency is process state (`PhoenixKitBilling.Currency.put_request_currency/1`), and neither core nor billing sets it in a LiveView: a host with a currency per domain sets it in a plug AND in an `on_mount` hook (`config :phoenix_kit, :extra_live_session_on_mount`). With the plug alone, the dead mount moves the cart into the domain's currency and the connected mount, seeing none, moves it back to the base, two locked rewrites per page view (and the carrier quote dropped twice on checkout). `merge_guest_cart/2` locks the guest and user cart rows (uuid order, as `CartMove`) and reads the guest's lines again under the lock: a guest cart a handoff or a second sign-in emptied meanwhile is not copied again (`cart_merge_race_test.exs`). Known limitation, core's to fix: a GUEST handoff (`user_uuid: nil`) into a browser that is signed in on the target domain lands in a guest cart under that browser's shop session, because core strips the target's auth keys from the hook context and so the shop cannot see who is signed in there. When that user already has an active cart, `find_active_cart/1` finds it first and the moved lines are invisible until they sign out or sign in again (`merge_guest_cart/2`). Nothing is lost, but the notice says the cart came along | `lib/phoenix_kit_ecommerce/cart_move.ex`, `lib/phoenix_kit_ecommerce/cart_handoff.ex`, `Web.Plugs.ShopSession` |
| Public read API and search index | Visibility is decided only by `API.Visibility` and every public tool loads products through `API.Loader`; the index holds listed products and base-currency prices only; `Indexer` upserts first and deletes stale rows last, so a rebuild never empties the index, and does nothing when the shop catalogue cannot be resolved; a hidden product, a malformed id and an unknown id answer alike; products and cards are always read live while the `count`, the facets and the category counts come from the index and lag a change by the reindex delay, so every write path of a product source must enqueue its reindex (`Search.Jobs`; the Legacy bulk category change and bulk delete and the base-currency reprice, which writes silently, do it themselves, the rest reaches `Search.Subscriber` as events, and the events of other catalogues are dropped there); a UUID from a caller is accepted only through `API.Loader.canonical_uuid/1`; money is converted only by `API.Context.money/2`; no value in a public answer is a `Decimal`, a `DateTime` or a struct | `API.Visibility`, `Search.Indexer`, `Search.Query`, `API.Public.*` moduledocs |
| Public cart API | The cart token is a signed bearer value and is never stored, logged or put in a notification; the cart row is created only by the first write, under core's cart-row limits; option keys are the ones `Search.OptionKeys` announces and `CartOptions` only maps them back; a line is addable only when `API.Visibility` says `:listed`, and a UUID from a caller goes through `API.Loader.canonical_uuid/1`; only the refusals `add_to_cart` makes before it opens its own transaction and that a retry cannot change (`CartWriter` `@line_refusals`) are that line's error, any other answer rolls the whole batch back for a retryable `state_changed`, because a refusal inside the writer's transaction dooms it; `shop.clear_cart` asks for confirmation only when the cart has lines; a carrier-priced method has no price until the buyer picks a destination; while a cart is checking out only `shop.get_cart` answers it (`checking_out`, no lines): the other read, `shop.get_shipping_options`, refuses it with `cart_locked` like a write (deliberate, pinned by a test); the claim route has no locale prefix, the claim URL's host must be one of `ctx.hosts` or the host of the `site_url` setting (else the first of `ctx.hosts`, else the `site_url` origin; no host to use at all refuses the call before a claim exists, a dry run refusing in exactly the same cases; core fills `hosts` with the request's Host header unless the host app's `:api_request_context` hook names the domains, so with core's defaults any Host header is believed and a multi-domain install should name its domains) and a GET never consumes a claim; the claim page's form carries the revision of the cart it showed, and a POST made after the agent changed the cart, or without that revision, shows the page again (`Claims.redeem/3` requires `revision` and answers `:reshow` for a missing or different one) instead of claiming lines the buyer did not see | `API.CartTools`, `API.Claims`, `API.CartStore` moduledocs |
| Shipments | `Shipments.begin_shipment/2` checks before it writes (order `paid`, `Shipping.supports?(ctx, :create_shipment)`, the point still listed by the provider and accepted by `validate_destination/3`) and inserts `creating` holding the order row; `submit_shipment/2` runs one attempt in a process under `Shipments.TaskSupervisor`, not linked to the caller (a closed LiveView tab does not lose the answer), which claims the row (`submitted_at`, only while the order is still `paid`), calls the carrier outside any transaction, logs the answer and stores it only while the row is still `creating` under that claim (`created`; `failed` for `Shipping.definite_failure?/1`; `unknown` for anything else, resolved by the admin, never retried automatically); a retry is a compare-and-set `failed → creating` on the same row; the error and events are masked (`Shipments.Mask`); context functions log no Activity | `shipments.ex`, `shipping.ex`, `shipping/provider.ex` |
| Shipment tracking, auto-registration, buyer view | `Workers.ShipmentTrackingWorker` (cron `7,37 * * * *`, `default`, no-op while the shop is off) runs `Shipments.sweep_stuck/0` (`creating` for 10 minutes → `unknown`, conditional, with an event) and `Shipments.track_shipments/1`: `created`/`in_transit`/`ready_for_pickup` rows younger than 60 days of providers exporting `track/2`, grouped by provider, connection and environment, one `Shipping.track/2` call per group (60 s by default; `track/2` answers for the refs with news, silence means no change, and the adapter splits them into carrier calls; every shipment of an answered group is stamped `last_tracked_at`, a short answer logged by count; at most 1000 a run, oldest `last_tracked_at` first); one group's error never stops another (a context is rebuilt from the group's first shipment only; a failure run is one masked `tracking_failed` event per shipment, tag only, closed by `tracking_resumed`, and the Shipments page shows `Shipments.tracking_failing_since/1`); a status never moves backwards (an update must rank higher, `created < in_transit < ready_for_pickup < delivered < returned`; `occurred_at` decides only between two updates of the same status); each write is conditional on the status it was weighed against, and a write that misses re-reads the row and weighs the update once more against its current status (an adapter that reports only changes never repeats it). Runs do not overlap: the worker is unique while incomplete, for six hours. Carrier strings are cleaned before they are stored (`Codec.text/1`, `Codec.storable/1`: valid UTF-8, no NUL). `ShipmentAutoCreateHandler` (billing `:paid`, behind `shop_shipping_auto_create` and the shop being enabled) re-reads the order, checks for any existing shipment again under the order write lock after destination validation, so a retried job never calls the carrier twice, and logs Activity as the system (it holds a `billing` slot for the carrier calls, about a minute at worst; the tracking run holds a `default` slot for up to 60 s per carrier group). The buyer's pages show shipments from `created` on (`Shipments.buyer_shipments/1`, one query for a list page) and the order label follows them (`Shipments.buyer_order_status/2`) | `shipments.ex`, `shipment_auto_create_handler.ex`, `workers/shipment_tracking_worker.ex`, `web/components/shipping_display.ex` |
| Pickup shipping methods | A method flagged `metadata["pickup"]` (the admin form's "Pickup by the customer", a top-level `pickup` param like `pay_on_delivery`, stored only while true) is collected by the buyer: `Shop.cart_requires_billing_address?/1` is false for a shippable cart that selected it, so the checkout form drops the address requirement and `convert_cart_to_order` validates the `:identity` level (name, country, and the phone under `shop_require_phone_at_checkout`) instead of `:address`. No method, an unflagged one or a switch away from it needs the address again; a loaded `shipping_method` is trusted only while its uuid is the cart's `shipping_method_uuid`. Under `shop_shipping_selection_position: "checkout"` billing comes before the choice: while no method is selected, skipping is not `:always` and a pickup is offered for the form's country (`get_available_shipping_methods/1` asked with that country, nothing written), the billing step does not require the address; `shipping_continue` then runs `check_billing_completeness/2` (the conversion's own rule) and sends a shopper who chose a delivered method without an address back to billing, the fields marked. The billing form is rebuilt whenever the cart changes (`put_cart/2`), on `back_to_billing`, and from the cart re-read when the conversion refuses incomplete details. The country stays required (tax and method coverage read it); billing's form ties its asterisk to the address requirement, as on a digital cart. The order's shipping line carries `"pickup"`, and the admin API shows it as `pickup` next to `pay_on_delivery` (order export `shipping`, cart `shipping.method`, `shop.get_shipping_options`). The emails show no address made of the country alone. **Behaviour change for every guest order:** `clean_billing_data` now leaves blank fields out of the billing snapshot (a key with `""` or only whitespace is not stored), not only for pickup, so billing's pages print no empty address parts; a reader of `billing_snapshot` must treat a missing key as blank | `ShippingMethod.pickup?/1`, `PhoenixKitEcommerce.cart_requires_billing_address?/1`, `PhoenixKitEcommerce.check_billing_completeness/2`, `Web.CheckoutPage` |
| Agentic Commerce / ACP | Assessed and deliberately not built: a bridge plugin, not code in this module, is the shape if it is ever built | `dev_docs/agentic_commerce_acp_research.md` |
