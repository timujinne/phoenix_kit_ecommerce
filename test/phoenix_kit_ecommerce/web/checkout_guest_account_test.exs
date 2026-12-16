defmodule PhoenixKitEcommerce.Web.CheckoutGuestAccountTest do
  @moduledoc """
  What a guest sees of `shop_guest_account_mode`: the notice on the checkout
  steps, the "Create an account" box under `opt_in`, and the confirmation page,
  which promises only the email that was actually sent.
  """

  use PhoenixKitEcommerce.LiveCase, async: false

  alias PhoenixKit.Settings
  alias PhoenixKit.Users.Auth
  alias PhoenixKit.Users.RateLimiter
  alias PhoenixKitBilling, as: Billing
  alias PhoenixKitEcommerce, as: Shop
  alias PhoenixKitEcommerce.OrderEmails
  alias PhoenixKitEcommerce.Test.Repo

  @form "#checkout-billing-form"

  setup %{conn: conn} do
    on_exit(fn ->
      Settings.update_setting_with_module("shop_guest_account_mode", "always", "shop")
      Settings.update_boolean_setting("magic_link_login_enabled", true)
      OrderEmails.set_buyer_emails_enabled(true)
    end)

    {:ok, product} =
      Shop.create_product(%{
        "title" => %{"en" => "Guest Account Widget"},
        "price" => Decimal.new("10.00"),
        "status" => "active",
        "currency" => "USD",
        "product_type" => "digital",
        "requires_shipping" => false
      })

    {:ok, conn: conn, product: product}
  end

  describe "always" do
    test "promises the confirmation email and offers no box", ctx do
      {conn, _cart} = guest_session(ctx)
      {:ok, view, html} = live(conn, "/checkout")

      assert html =~ "we&#39;ll send a confirmation email"
      refute has_element?(view, "#checkout-create-account")

      order = place(view, conn, unique_email())
      {:ok, _view, html} = live(conn, "/checkout/complete/#{order.uuid}")

      assert html =~ "Confirm your account"
    end
  end

  describe "opt_in" do
    setup do
      Settings.update_setting_with_module("shop_guest_account_mode", "opt_in", "shop")
      :ok
    end

    test "offers an unticked box and promises no confirmation", ctx do
      {conn, _cart} = guest_session(ctx)
      {:ok, view, html} = live(conn, "/checkout")

      assert has_element?(view, "#checkout-create-account")
      refute has_element?(view, "#checkout-create-account[checked]")
      refute html =~ "we&#39;ll send a confirmation email"
      assert has_element?(view, "#checkout-guest-notice")
    end

    test "without the box: no account, and the confirmation page asks nothing of the inbox",
         ctx do
      {conn, _cart} = guest_session(ctx)
      {:ok, view, _html} = live(conn, "/checkout")
      email = unique_email()

      order = place(view, conn, email)

      assert is_nil(order.user_uuid)
      assert is_nil(Auth.get_user_by_email(email))

      {:ok, page, html} = live(conn, "/checkout/complete/#{order.uuid}")

      refute has_element?(page, "#guest-account-notice")
      refute html =~ "Confirm your account"
      refute html =~ "Check your inbox"
    end

    test "with the box: the page tells of a sign-in link, the same for a new and a known address",
         ctx do
      {conn, _cart} = guest_session(ctx)
      {:ok, view, _html} = live(conn, "/checkout")
      new_email = unique_email()
      new_order = place(view, conn, new_email, create_account: true)
      assert new_order.user_uuid

      {:ok, owner} =
        Auth.register_user(%{"email" => unique_email(), "password" => "owner-password-123"})

      owner |> Ecto.Changeset.change(confirmed_at: DateTime.utc_now(:second)) |> Repo.update!()

      {conn2, _cart} = guest_session(ctx)
      {:ok, view2, _html} = live(conn2, "/checkout")
      known_order = place(view2, conn2, owner.email, create_account: true)
      assert is_nil(known_order.user_uuid)

      new_notice = notice_text(conn, new_order, new_email)
      known_notice = notice_text(conn2, known_order, owner.email)

      assert new_notice =~ "link to sign in to your account"
      refute new_notice =~ "opens your orders"
      refute new_notice =~ "Confirm your account"
      assert new_notice == known_notice
    end

    test "the box ticked and then unticked: no account", ctx do
      {conn, _cart} = guest_session(ctx)
      {:ok, view, _html} = live(conn, "/checkout")
      email = unique_email()

      billing = "EE" |> complete_billing("guest-account") |> Map.put("email", email)
      view |> form(@form, billing: Map.put(billing, "create_account", "true")) |> render_change()
      view |> form(@form, billing: Map.put(billing, "create_account", "false")) |> render_change()

      order = place(view, conn, email)

      assert is_nil(order.user_uuid)
      assert is_nil(Auth.get_user_by_email(email))
    end

    test "a link core refused: the page says so and sends the buyer to the sign-in page",
         ctx do
      email = unique_email()
      exhaust_link_limit!(email)
      {conn, _cart} = guest_session(ctx)
      {:ok, view, _html} = live(conn, "/checkout")

      order = place(view, conn, email, create_account: true)
      {:ok, page, html} = live(conn, "/checkout/complete/#{order.uuid}")

      assert html =~ "We couldn&#39;t send the sign-in link"
      refute html =~ "Check your inbox"
      assert has_element?(page, "#guest-account-sign-in[href*='/users/magic-link']")
    end

    test "the link is asked for with the visitor's IP address, so core's limit on it holds",
         ctx do
      ip = {198, 51, 100, 23}

      Enum.find_value(1..50, fn _ ->
        match?(
          {:error, :rate_limit_exceeded},
          RateLimiter.check_magic_link_rate_limit(unique_email(), "198.51.100.23")
        )
      end) || flunk("core's per-IP limit was never reached")

      {conn, _cart} = guest_session(ctx)
      conn = Plug.Test.put_peer_data(conn, %{address: ip, port: 443, ssl_cert: nil})
      {:ok, view, _html} = live(conn, "/checkout")

      order = place(view, conn, unique_email(), create_account: true)

      assert order.metadata["guest_account_mail"] == "refused"
    end

    test "the guest's own earlier account and somebody else's get the same page", ctx do
      {conn, _cart} = guest_session(ctx)
      {:ok, view, _html} = live(conn, "/checkout")
      own_email = unique_email()
      first = place(view, conn, own_email, create_account: true)
      assert first.user_uuid

      {conn2, _cart} = guest_session(ctx)
      {:ok, view2, _html} = live(conn2, "/checkout")
      own_order = place(view2, conn2, String.upcase(own_email), create_account: true)
      assert own_order.user_uuid == first.user_uuid

      {:ok, other} =
        Auth.register_user(%{"email" => unique_email(), "password" => "other-password-123"})

      {conn3, _cart} = guest_session(ctx)
      {:ok, view3, _html} = live(conn3, "/checkout")
      other_order = place(view3, conn3, String.upcase(other.email), create_account: true)
      assert is_nil(other_order.user_uuid)

      own_notice = notice_text(conn2, own_order, String.upcase(own_email))
      other_notice = notice_text(conn3, other_order, String.upcase(other.email))

      assert own_notice =~ "EMAIL"
      assert own_notice == other_notice
    end

    test "a service account: the page reads as if the link went", ctx do
      {conn, _cart} = guest_session(ctx)
      {:ok, view, _html} = live(conn, "/checkout")
      new_email = unique_email()
      new_order = place(view, conn, new_email, create_account: true)

      {:ok, service} =
        Auth.register_user(%{"email" => unique_email(), "password" => "service-password-123"})

      service |> Ecto.Changeset.change(api_only: true) |> Repo.update!()

      {conn2, _cart} = guest_session(ctx)
      {:ok, view2, _html} = live(conn2, "/checkout")
      service_order = place(view2, conn2, service.email, create_account: true)

      assert notice_text(conn2, service_order, service.email) ==
               notice_text(conn, new_order, new_email)
    end

    test "an order without an account is not readable from another session or anonymously",
         ctx do
      {conn, _cart} = guest_session(ctx)
      {:ok, view, _html} = live(conn, "/checkout")
      order = place(view, conn, unique_email())
      assert is_nil(order.user_uuid)

      {other_conn, _cart} = guest_session(ctx)
      path = "/checkout/complete/#{order.uuid}"

      for visitor <- [other_conn, Phoenix.ConnTest.build_conn()] do
        assert {:error, {:live_redirect, %{flash: %{"error" => message}}}} = live(visitor, path)
        assert message =~ "access"
      end
    end

    test "the page of an order without an account follows no buyer's topic", ctx do
      {conn, _cart} = guest_session(ctx)
      {:ok, view, _html} = live(conn, "/checkout")
      order = place(view, conn, unique_email())

      {:ok, page, _html} = live(conn, "/checkout/complete/#{order.uuid}")

      topics = Registry.keys(:phoenix_kit_internal_pubsub, page.pid)
      refute Enum.any?(topics, &String.contains?(&1, "billing:orders:user:"))
    end

    test "with buyer emails off the notice promises no order details", ctx do
      Settings.update_boolean_setting("magic_link_login_enabled", false)
      {:ok, false} = OrderEmails.set_buyer_emails_enabled(false)
      {conn, _cart} = guest_session(ctx)
      {:ok, view, _html} = live(conn, "/checkout")

      notice = view |> element("#checkout-guest-notice") |> render()

      assert notice =~ "placed without an account"
      refute notice =~ "order details"
    end

    test "with an online payment the order details are promised once it is paid", ctx do
      Settings.update_boolean_setting("magic_link_login_enabled", false)

      for option <- Billing.list_payment_options() do
        {:ok, _} = Billing.update_payment_option(option, %{"active" => false})
      end

      attrs = %{
        "type" => "online",
        "provider" => "stripe",
        "active" => true,
        "requires_billing_profile" => false
      }

      {:ok, _online} =
        case Billing.get_payment_option_by_code("stripe") do
          nil ->
            Billing.create_payment_option(
              Map.merge(attrs, %{"name" => "stripe", "code" => "stripe"})
            )

          option ->
            Billing.update_payment_option(option, attrs)
        end

      {conn, _cart} = guest_session(ctx)
      {:ok, view, _html} = live(conn, "/checkout")

      assert view |> element("#checkout-guest-notice") |> render() =~ "once it is paid"
    end

    test "while sign-in links are off the box is not offered", ctx do
      Settings.update_boolean_setting("magic_link_login_enabled", false)
      {conn, _cart} = guest_session(ctx)
      {:ok, view, _html} = live(conn, "/checkout")

      refute has_element?(view, "#checkout-create-account")
    end
  end

  defp guest_session(%{conn: conn, product: product}) do
    session_id = "guest-account-#{System.unique_integer([:positive])}"
    {:ok, cart} = Shop.create_cart(session_id: session_id)
    {:ok, cart} = Shop.add_to_cart(cart, product, 1)

    conn =
      Plug.Test.init_test_session(conn, %{
        "shop_session_id" => session_id,
        "shop_session_trusted" => true
      })

    {conn, cart}
  end

  defp place(view, _conn, email, opts \\ []) do
    billing =
      "EE"
      |> complete_billing("guest-account")
      |> Map.put("email", email)
      |> then(&if(opts[:create_account], do: Map.put(&1, "create_account", "true"), else: &1))

    view |> form(@form, billing: billing) |> render_change()
    view |> element("button[phx-click='proceed_to_review']") |> render_click()
    view |> element("button[phx-click='confirm_order']") |> render_click()

    {path, _flash} = assert_redirect(view)
    [uuid] = Regex.run(~r{/checkout/complete/([0-9a-f-]+)}, path, capture: :all_but_first)
    PhoenixKitBilling.get_order(uuid)
  end

  defp notice_text(conn, order, email) do
    {:ok, page, _html} = live(conn, "/checkout/complete/#{order.uuid}")

    page
    |> element("#guest-account-notice")
    |> render()
    |> String.replace(email, "EMAIL")
  end

  defp exhaust_link_limit!(email) do
    Enum.find_value(1..50, fn _ ->
      match?({:error, :rate_limit_exceeded}, RateLimiter.check_magic_link_rate_limit(email))
    end) || flunk("core's per-address limit was never reached")
  end

  defp unique_email, do: "guest-account-#{System.unique_integer([:positive])}@example.com"
end
