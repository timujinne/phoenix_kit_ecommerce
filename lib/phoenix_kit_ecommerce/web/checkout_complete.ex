defmodule PhoenixKitEcommerce.Web.CheckoutComplete do
  @moduledoc """
  Order confirmation page after successful checkout. Once the order has a
  shipment the buyer is shown, the page names the carrier, the tracking number
  and the tracking link, and the status follows the shipment
  (`Shipments.buyer_order_status/2`).
  """

  use PhoenixKitEcommerce.Web, :live_view

  alias PhoenixKitBilling, as: Billing
  alias PhoenixKitEcommerce, as: Shop
  alias PhoenixKitEcommerce.Errors
  alias PhoenixKitEcommerce.NamePrefix
  alias PhoenixKitEcommerce.OnlinePayment
  alias PhoenixKitEcommerce.Policy
  alias PhoenixKitEcommerce.PriceDisplay
  alias PhoenixKitEcommerce.Shipments
  alias PhoenixKitEcommerce.Web.Components.ShippingDisplay
  alias PhoenixKitEcommerce.Web.Components.ShopLayouts
  alias PhoenixKitEcommerce.Web.Helpers
  alias PhoenixKitEcommerce.Web.StatusLabels

  import PhoenixKitEcommerce.Web.Helpers,
    only: [
      format_price: 2,
      profile_display_name: 1,
      profile_address: 1,
      profile_email: 1,
      get_current_user: 1
    ]

  alias PhoenixKit.Users.Auth
  alias PhoenixKit.Users.MagicLink

  @impl true
  def mount(%{"uuid" => uuid} = params, session, socket) do
    # Without this the page renders English whatever the locale — see
    # Helpers.put_content_locale/1.
    _ = Helpers.put_content_locale_from(socket)
    user = get_current_user(socket)

    # Only a session id of trusted provenance may unlock an order. An id
    # adopted from a pre-signing cookie is replayable by anyone who obtained
    # it out-of-band, so it identifies a CART but proves nothing about who
    # placed an order. See `ShopSession.put_shop_session/3`.
    shop_session_id =
      if session["shop_session_trusted"] == true, do: session["shop_session_id"]

    case Billing.get_order_by_uuid(uuid) do
      nil ->
        {:ok, redirect_with_error(socket, gettext("Order not found"))}

      order ->
        handle_order_access(socket, order, user, shop_session_id, params["payment"])
    end
  end

  defp handle_order_access(socket, order, user, shop_session_id, payment_hint) do
    if has_order_access?(order, user, shop_session_id) do
      {socket, order} = follow_order(assign(socket, :poll_expired, false), order)

      {:ok,
       socket
       |> setup_order_assigns(order)
       |> assign(:payment_hint, payment_hint)
       |> assign(:payment_error, nil)
       |> assign_awaiting(order)}
    else
      {:ok, redirect_with_error(socket, gettext("You don't have access to this order"))}
    end
  end

  # A paid-up order page must update the moment billing records the payment,
  # which can come after the shopper is back (the provider's webhook is separate
  # from their return). The buyer's own topic, not the shop-wide one: this is a
  # public page, and that topic would hand every open one every order in the
  # shop. The topic is only known once the order is, so the order is read again
  # after subscribing: a payment recorded in between would otherwise be missed
  # and the page would wait for a message that is gone.
  #
  # An order with no account has no topic of its own (billing broadcasts it on
  # the user topic with an empty suffix, shared by every such order), so its
  # page reads the order again every few seconds while it awaits payment, for
  # a while (`:order_page_poll`, default every 5 s for 15 minutes); then it
  # asks the buyer to reload.
  defp follow_order(socket, %{user_uuid: nil} = order) do
    if connected?(socket) and OnlinePayment.awaiting?(order) do
      {every_ms, for_ms} = poll_config()
      Process.send_after(self(), :poll_order, every_ms)
      assign(socket, :poll_until, System.monotonic_time(:millisecond) + for_ms)
    else
      socket
    end
    |> then(&{&1, order})
  end

  defp follow_order(socket, order) do
    if connected?(socket) do
      Billing.Events.subscribe_user_orders(order.user_uuid)
      {socket, Billing.get_order_by_uuid(order.uuid) || order}
    else
      {socket, order}
    end
  end

  defp poll_config do
    config = Application.get_env(:phoenix_kit_ecommerce, :order_page_poll, [])
    {Keyword.get(config, :every_ms, 5_000), Keyword.get(config, :for_ms, 15 * 60_000)}
  end

  # Who may read an order confirmation — including its billing snapshot
  # (name, address, phone, email), which this page renders.
  #
  # Ownership by the logged-in user always grants access. Beyond that the
  # behaviour is an admin choice; see
  # `PhoenixKitEcommerce.Policy.order_lookup_policy/0`.
  #
  #   :strict (default) — the visitor must hold the shop session that
  #     placed the order. This is what makes a guest's own confirmation
  #     page work right after checkout without making it world-readable.
  #
  #   :link — knowing the uuid is enough, for shops that deliberately mail
  #     "view your order" links and accept the URL as the credential.
  #
  # The previous behaviour was unconditionally :link for guests, and worse
  # than it looked: `guest_user_order?` returned true for ANY order whose
  # owner had `confirmed_at: nil`, and guest checkout creates exactly such
  # users — so every guest order, and every order of a registered but
  # unconfirmed user, was readable forever by anyone with the uuid.
  defp has_order_access?(order, user, shop_session_id) do
    cond do
      not is_nil(user) and order.user_uuid == user.uuid -> true
      placed_in_session?(order, shop_session_id) -> true
      Policy.order_lookup_policy() == :link -> true
      true -> false
    end
  end

  # Orders record the shop session that placed them (see the metadata built
  # in `PhoenixKitEcommerce.build_order_attrs/*`).
  #
  # Orders placed BEFORE that was recorded fall back to the cart: they
  # carry `metadata["cart_uuid"]`, and the cart row survives conversion
  # with its `session_id`. Without this fallback, tightening order access
  # would have locked every existing guest out of their own past
  # confirmation pages on upgrade — a silent break for every deployed
  # shop, not just a theoretical one.
  #
  # The fallback costs one narrow query, and only for orders that predate
  # the change AND are being viewed by someone who is not the owner.
  defp placed_in_session?(_order, nil), do: false
  defp placed_in_session?(_order, ""), do: false

  defp placed_in_session?(%{metadata: metadata}, shop_session_id) when is_map(metadata) do
    case Map.get(metadata, "session_id") do
      stored when is_binary(stored) and stored != "" ->
        Plug.Crypto.secure_compare(stored, shop_session_id)

      _ ->
        legacy_cart_session?(metadata, shop_session_id)
    end
  end

  defp placed_in_session?(_order, _shop_session_id), do: false

  defp legacy_cart_session?(metadata, shop_session_id) do
    case Shop.cart_session_id(Map.get(metadata, "cart_uuid")) do
      stored when is_binary(stored) and stored != "" ->
        Plug.Crypto.secure_compare(stored, shop_session_id)

      _ ->
        false
    end
  end

  defp setup_order_assigns(socket, order) do
    currency = Shop.currency_for_code(order.currency)
    billing_profile = get_billing_profile(order)
    {is_guest_order, order_email} = check_guest_order(order)

    # Check if user is authenticated
    authenticated = not is_nil(socket.assigns[:phoenix_kit_current_user])

    socket
    |> assign(:page_title, gettext("Order Confirmed"))
    |> assign(:order, order)
    |> assign(:currency, currency)
    |> assign(:billing_profile, billing_profile)
    |> assign(:is_guest_order, is_guest_order)
    |> assign(:guest_account_notice, is_guest_order && guest_account_notice(order))
    |> assign(:guest_link_refused?, order.metadata["guest_account_mail"] == "refused")
    |> assign(:order_email, order_email)
    |> assign(:authenticated, authenticated)
    |> assign_shipments(order)
  end

  defp assign_shipments(socket, order) do
    shipments = Map.get(Shipments.buyer_shipments([order.uuid]), order.uuid, [])

    socket
    |> assign(:shipments, shipments)
    |> assign(:display_status, Shipments.buyer_order_status(order, shipments))
  end

  # The order's own snapshot is the record of who it was billed to; the
  # live profile is a fallback for orders that predate snapshots (it is
  # editable, so preferring it made history mutable).
  defp get_billing_profile(order) do
    Helpers.order_billing_identity(order) || live_billing_profile(order)
  end

  defp live_billing_profile(%{billing_profile_uuid: nil}), do: nil
  defp live_billing_profile(%{billing_profile_uuid: uuid}), do: Billing.get_billing_profile(uuid)

  # The address shown is the one the buyer typed (the snapshot's), whatever
  # account the order belongs to: an account's own spelling of it would tell
  # a guest's earlier account apart from somebody else's.
  defp check_guest_order(%{user_uuid: nil} = order) do
    email = snapshot_email(order)
    {not is_nil(email), email}
  end

  defp check_guest_order(%{user_uuid: user_uuid} = order) do
    case Auth.get_user(user_uuid) do
      %{confirmed_at: nil, email: email} -> {true, snapshot_email(order) || email}
      _ -> {false, nil}
    end
  end

  defp snapshot_email(order), do: get_in(order.billing_snapshot || %{}, ["email"])

  # The email the conversion sent a guest, from the order's `guest_account`
  # stamp: none at all, a sign-in link, or (an order from before the stamp,
  # and `shop_guest_account_mode: "always"`) the account confirmation.
  defp guest_account_notice(%{metadata: %{"guest_account" => "none"}}), do: nil
  defp guest_account_notice(%{metadata: %{"guest_account" => "login_link"}}), do: :login_link
  defp guest_account_notice(_order), do: :confirm

  defp redirect_with_error(socket, message) do
    socket
    |> put_flash(:error, message)
    |> push_navigate(to: Helpers.page_path(socket.assigns, "/shop"))
  end

  defp assign_awaiting(socket, order) do
    awaiting? = OnlinePayment.awaiting?(order)

    socket
    |> assign(:awaiting_payment, awaiting?)
    |> assign(:page_title, page_title(order, awaiting?))
  end

  defp page_title(_order, true), do: gettext("Awaiting payment")

  defp page_title(%{status: status}, _) when status in ~w(cancelled refunded),
    do: gettext("Order Details")

  defp page_title(_order, false), do: gettext("Order Confirmed")

  # "Pay now": the order exists, only the payment is (re)started. Open to
  # whoever may see this page, which is who placed the order.
  @impl true
  def handle_event("pay_now", _params, %{assigns: %{awaiting_payment: true}} = socket) do
    case OnlinePayment.start(socket.assigns.order, socket.assigns,
           origin: OnlinePayment.origin(socket)
         ) do
      {:ok, url} ->
        {:noreply, redirect(socket, external: url)}

      :paid ->
        {:noreply, refresh_order(socket)}

      {:error, reason} ->
        {:noreply,
         socket
         |> assign(:payment_hint, "failed")
         |> assign(:payment_error, Errors.message(reason))}
    end
  end

  # This page takes no other events; one pushed at it anyway is ignored.
  def handle_event(event, _params, socket), do: Helpers.ignore_event(event, socket)

  @impl true
  def handle_info({event, %{uuid: uuid}}, %{assigns: %{order: %{uuid: uuid}}} = socket)
      when event in [
             :order_paid,
             :order_confirmed,
             :order_updated,
             :order_cancelled,
             :order_refunded
           ] do
    {:noreply, refresh_order(socket)}
  end

  def handle_info(:poll_order, socket) do
    socket = refresh_order(socket)

    cond do
      not socket.assigns.awaiting_payment ->
        {:noreply, socket}

      System.monotonic_time(:millisecond) >= socket.assigns.poll_until ->
        {:noreply, assign(socket, :poll_expired, true)}

      true ->
        {every_ms, _for_ms} = poll_config()
        Process.send_after(self(), :poll_order, every_ms)
        {:noreply, socket}
    end
  end

  def handle_info(message, socket), do: Helpers.ignore_message(message, socket)

  defp refresh_order(socket) do
    case Billing.get_order_by_uuid(socket.assigns.order.uuid) do
      nil ->
        socket

      order ->
        socket |> assign(:order, order) |> assign_shipments(order) |> assign_awaiting(order)
    end
  end

  @impl true
  def render(assigns) do
    ~H"""
    <ShopLayouts.shop_layout {assigns}>
      <div class="p-6 max-w-3xl mx-auto">
        <%!-- Header: an online order that is still unpaid is not "confirmed" --%>
        <%= if @awaiting_payment do %>
          <div id="awaiting-payment" class="text-center mb-8">
            <div class="w-20 h-20 bg-warning/20 rounded-full flex items-center justify-center mx-auto mb-4">
              <.icon name="hero-credit-card" class="w-12 h-12 text-warning" />
            </div>
            <h1 class="text-3xl font-bold mb-2">{gettext("Awaiting payment")}</h1>
            <p
              :if={@payment_hint == "success" and not @poll_expired}
              id="payment-processing"
              class="text-base-content/60"
            >
              {gettext(
                "Thank you! Your payment is being processed. This page updates as soon as it is confirmed."
              )}
            </p>
            <p
              :if={@payment_hint == "success" and @poll_expired}
              id="payment-poll-expired"
              class="text-base-content/60"
            >
              {gettext(
                "Thank you! Your payment is still being processed. Reload this page to see whether it has been confirmed."
              )}
            </p>
            <p :if={@payment_hint != "success"} class="text-base-content/60">
              {gettext("Your order is saved and will be processed as soon as it is paid.")}
            </p>
            <div :if={@payment_hint == "failed"} id="payment-start-failed" class="alert alert-error mt-4">
              {@payment_error || Errors.message(:payment_start_failed)}
            </div>
            <div :if={@payment_hint == "cancelled"} id="payment-cancelled" class="alert alert-warning mt-4">
              {gettext("The payment was not completed. You can pay now or come back to this page later.")}
            </div>
            <button
              id="pay-now-button"
              type="button"
              phx-click="pay_now"
              phx-disable-with={gettext("Starting payment...")}
              class="btn btn-primary mt-4"
            >
              <.icon name="hero-credit-card" class="w-5 h-5 mr-2" /> {gettext("Pay now")}
            </button>
          </div>
        <% else %>
          <%= if @order.status in ~w(cancelled refunded) do %>
            <div id="order-closed" class="text-center mb-8">
              <div class="w-20 h-20 bg-base-200 rounded-full flex items-center justify-center mx-auto mb-4">
                <.icon name="hero-x-circle" class="w-12 h-12 text-base-content/60" />
              </div>
              <h1 class="text-3xl font-bold mb-2">{StatusLabels.order(@order.status)}</h1>
            </div>
          <% else %>
            <div class="text-center mb-8">
              <div class="w-20 h-20 bg-success/20 rounded-full flex items-center justify-center mx-auto mb-4">
                <.icon name="hero-check-circle" class="w-12 h-12 text-success" />
              </div>
              <h1 class="text-3xl font-bold mb-2">{gettext("Order Confirmed!")}</h1>
              <p class="text-base-content/60">
                {gettext("Thank you for your order. We've received your order and will process it shortly.")}
              </p>
              <%= if @order.metadata["shipping_skipped"] do %>
                <div id="shipping-pending-notice" class="alert alert-info mt-4">
                  {gettext("We will contact you to arrange shipping and confirm your order details.")}
                </div>
              <% end %>
            </div>
          <% end %>
        <% end %>

        <%!-- Guest Order Sign-in Link: refused by a limit or the mail server --%>
        <%= if @guest_account_notice == :login_link and @guest_link_refused? do %>
          <div id="guest-account-notice" class="card bg-warning/10 border border-warning mb-6">
            <div class="card-body">
              <div class="flex items-start gap-4">
                <.icon name="hero-exclamation-triangle" class="w-8 h-8 text-warning flex-shrink-0" />
                <div>
                  <h3 class="font-semibold text-lg">
                    {gettext("We couldn't send the sign-in link")}
                  </h3>
                  <p class="text-sm mt-1">
                    {gettext("Your order is placed. Ask for a link on the sign-in page with")}
                    <strong>{@order_email}</strong>.
                  </p>
                  <.link
                    id="guest-account-sign-in"
                    href={Helpers.page_path(assigns, "/users/magic-link")}
                    class="btn btn-sm btn-primary mt-3"
                  >
                    {gettext("Go to the sign-in page")}
                  </.link>
                </div>
              </div>
            </div>
          </div>
        <% end %>

        <%!-- Guest Order Sign-in Link Reminder --%>
        <%= if @guest_account_notice == :login_link and not @guest_link_refused? do %>
          <div id="guest-account-notice" class="card bg-info/10 border border-info mb-6">
            <div class="card-body">
              <div class="flex items-start gap-4">
                <.icon name="hero-envelope" class="w-8 h-8 text-info flex-shrink-0" />
                <div>
                  <h3 class="font-semibold text-lg">{gettext("Check your inbox")}</h3>
                  <p class="text-sm mt-1">
                    {gettext("We've sent a link to sign in to your account to")}
                    <strong>{@order_email}</strong>.
                  </p>
                  <p class="text-sm mt-3 text-base-content/80">
                    {gettext("Click it to confirm your address and sign in.")}
                  </p>
                  <p class="text-xs text-base-content/50 mt-3">
                    {ngettext(
                      "The link works for %{count} minute. If it has expired, ask for a new one on the sign-in page. Don't see the email? Check your spam or junk folder.",
                      "The link works for %{count} minutes. If it has expired, ask for a new one on the sign-in page. Don't see the email? Check your spam or junk folder.",
                      MagicLink.expiry_minutes()
                    )}
                  </p>
                </div>
              </div>
            </div>
          </div>
        <% end %>

        <%!-- Guest Order Email Confirmation Reminder --%>
        <%= if @guest_account_notice == :confirm do %>
          <div id="guest-account-notice" class="card bg-info/10 border border-info mb-6">
            <div class="card-body">
              <div class="flex items-start gap-4">
                <.icon name="hero-envelope" class="w-8 h-8 text-info flex-shrink-0" />
                <div>
                  <h3 class="font-semibold text-lg">{gettext("Check your inbox")}</h3>
                  <p class="text-sm mt-1">
                    {gettext("We've sent a confirmation email to")}
                    <strong>{@order_email}</strong>.
                  </p>
                  <ol class="text-sm mt-3 space-y-1.5 list-decimal list-inside text-base-content/80">
                    <li>
                      {gettext("Open the email titled")}
                      <strong>{gettext("Confirm your account")}</strong>
                    </li>
                    <li>{gettext("Click the confirmation link inside")}</li>
                    <li>{gettext("Your account will be activated and you can track your order")}</li>
                  </ol>
                  <p class="text-xs text-base-content/50 mt-3">
                    {gettext("Don't see it? Check your spam or junk folder. The email may take a minute to arrive.")}
                  </p>
                </div>
              </div>
            </div>
          </div>
        <% end %>

        <%!-- Order Number --%>
        <div class="card bg-base-100 shadow-lg mb-6">
          <div class="card-body text-center">
            <div class="text-sm text-base-content/60">{gettext("Order Number")}</div>
            <div class="text-2xl font-mono font-bold">{@order.order_number}</div>
            <%= unless @is_guest_order do %>
              <%!-- Deliberately does NOT promise a confirmation email: a shop can
                   turn them off and an order awaiting online payment gets none
                   (`OrderEmails`). A sentence that promised one used to sit here,
                   when it was simply false, and a live shop reported it. --%>
              <div class="text-sm text-base-content/60 mt-2">
                {gettext("You can follow this order from your account at any time.")}
              </div>
            <% end %>
          </div>
        </div>

        <%!-- Order Details --%>
        <div class="card bg-base-100 shadow-lg mb-6">
          <div class="card-body">
            <h2 class="card-title mb-4">{gettext("Order Details")}</h2>

            <%!-- Billing Info --%>
            <%= if @billing_profile do %>
              <div class="mb-6">
                <h3 class="font-medium text-sm text-base-content/70 mb-2">{gettext("Billing Information")}</h3>
                <div class="text-sm">
                  <div class="font-medium">{profile_display_name(@billing_profile)}</div>
                  <div class="text-base-content/60">{profile_address(@billing_profile)}</div>
                  <%= if profile_email(@billing_profile) do %>
                    <div class="text-base-content/60">{profile_email(@billing_profile)}</div>
                  <% end %>
                </div>
              </div>
            <% else %>
              <%!-- Guest order - show billing snapshot --%>
              <%= if @order.billing_snapshot && map_size(@order.billing_snapshot) > 0 do %>
                <div class="mb-6">
                  <h3 class="font-medium text-sm text-base-content/70 mb-2">{gettext("Billing Information")}</h3>
                  <div class="text-sm">
                    <div class="font-medium">
                      {@order.billing_snapshot["first_name"]} {@order.billing_snapshot["last_name"]}
                    </div>
                    <div class="text-base-content/60">
                      {[
                        @order.billing_snapshot["address_line1"],
                        @order.billing_snapshot["city"],
                        @order.billing_snapshot["postal_code"],
                        @order.billing_snapshot["country"]
                      ]
                      |> Enum.filter(&(&1 && &1 != ""))
                      |> Enum.join(", ")}
                    </div>
                    <%= if @order.billing_snapshot["email"] do %>
                      <div class="text-base-content/60">{@order.billing_snapshot["email"]}</div>
                    <% end %>
                  </div>
                </div>
              <% end %>
            <% end %>

            <%!-- Items --%>
            <div class="mb-6">
              <h3 class="font-medium text-sm text-base-content/70 mb-2">{gettext("Items")}</h3>
              <div class="space-y-3">
                <%= for item <- @order.line_items || [] do %>
                  <% display_name = NamePrefix.strip(item["name"]) %>
                  <div
                    id={item["type"] == "shipping" && "order-line-shipping"}
                    class="flex justify-between items-center text-sm"
                  >
                    <div>
                      <span class="font-medium">{display_name}</span>
                      <%= if item["type"] != "shipping" do %>
                        <span class="text-base-content/60 ml-2">× {item["quantity"]}</span>
                      <% end %>
                      <ShippingDisplay.order_shipping_details
                        :if={item["type"] == "shipping"}
                        item={item}
                        metadata={@order.metadata}
                      />
                    </div>
                    <%!-- The unit belongs to the UNIT price, never to the line
                          total: "€40.00 per hour" × 2 hours is a line total of
                          €80.00, and rendering that as "€80.00 per hour"
                          misstates the rate the customer agreed to. Same
                          split as the cart page. --%>
                    <% line_por = PriceDisplay.line_on_request?(item) %>
                    <div class="font-medium text-right">
                      <%= if PriceDisplay.line_pay_on_delivery?(item) do %>
                        {gettext("Paid on delivery")}
                      <% else %>
                        {PriceDisplay.render(nil, @currency, :order,
                          amount: item["total"],
                          on_request: line_por
                        )}
                      <% end %>
                      <%= if !line_por and item["price_unit"] not in [nil, ""] do %>
                        <div class="text-xs font-normal text-base-content/50">
                          {gettext("%{price} each",
                            price:
                              PriceDisplay.render(nil, @currency, :order,
                                amount: item["unit_price"],
                                unit: item["price_unit"]
                              )
                          )}
                        </div>
                      <% end %>
                    </div>
                  </div>
                <% end %>
              </div>
            </div>

            <%!-- Totals --%>
            <div class="border-t pt-4 space-y-2">
              <div class="flex justify-between text-sm">
                <span class="text-base-content/70">{gettext("Subtotal")}</span>
                <span>{format_price(@order.subtotal, @currency)}</span>
              </div>

              <%= if @order.tax_amount && Decimal.compare(@order.tax_amount, Decimal.new("0")) == :gt do %>
                <div class="flex justify-between text-sm">
                  <span class="text-base-content/70">{gettext("Tax")}</span>
                  <span>{format_price(@order.tax_amount, @currency)}</span>
                </div>
              <% end %>

              <%= if @order.discount_amount && Decimal.compare(@order.discount_amount, Decimal.new("0")) == :gt do %>
                <div class="flex justify-between text-sm text-success">
                  <span>{gettext("Discount")}</span>
                  <span>-{format_price(@order.discount_amount, @currency)}</span>
                </div>
              <% end %>

              <div class="flex justify-between text-lg font-bold pt-2 border-t">
                <span>{gettext("Total")}</span>
                <span>{format_price(@order.total, @currency)}</span>
              </div>

              <%!-- The receipt for a committed order must not imply the total is
                    everything owed when an on-request line contributed 0 to it. --%>
              <%= if PriceDisplay.any_line_on_request?(@order.line_items) do %>
                <p class="text-xs text-base-content/60">
                  {gettext("Items priced on request are not included in this total.")}
                </p>
              <% end %>

              <%= if PriceDisplay.order_shipping_pay_on_delivery?(@order) do %>
                <p id="order-shipping-pay-on-delivery-note" class="text-xs text-base-content/60">
                  {gettext(
                    "Shipping is not included in this total: you pay the carrier at their rates on delivery."
                  )}
                </p>
              <% end %>
            </div>
          </div>
        </div>

        <%!-- Status --%>
        <div class="card bg-base-100 shadow-lg mb-6">
          <div class="card-body">
            <div class="flex items-center justify-between">
              <div>
                <h3 class="font-medium">{gettext("Order Status")}</h3>
                <p class="text-sm text-base-content/60">
                  <%= if @awaiting_payment do %>
                    {gettext("Waiting for payment")}
                  <% else %>
                    {gettext("Your order is being processed")}
                  <% end %>
                </p>
              </div>
              <div id="order-status-badge" class={"badge #{StatusLabels.order_badge_class(@display_status)} badge-lg capitalize"}>{StatusLabels.order(@display_status)}</div>
            </div>
            <div :if={@shipments != []} class="border-t border-base-200 pt-4 mt-4">
              <ShippingDisplay.order_shipments shipments={@shipments} />
            </div>
          </div>
        </div>

        <%!-- Actions --%>
        <div class="flex justify-center gap-4">
          <.link navigate={Helpers.page_path(assigns, "/shop")} class="btn btn-primary">
            <.icon name="hero-shopping-bag" class="w-5 h-5 mr-2" /> {gettext("Continue Shopping")}
          </.link>
          <%= if @authenticated do %>
            <.link navigate={Helpers.page_path(assigns, "/dashboard/orders")} class="btn btn-outline">
              <.icon name="hero-clipboard-document-list" class="w-5 h-5 mr-2" /> {gettext("My Orders")}
            </.link>
          <% end %>
        </div>
      </div>
    </ShopLayouts.shop_layout>
    """
  end

  # Helpers
end
