defmodule PhoenixKitEcommerce.Web.CheckoutPickupStepTest do
  @moduledoc """
  A pickup method under `shop_shipping_selection_position: "checkout"`, where
  the billing step comes before the method is chosen. While no method is
  selected and a pickup is offered for the form's country, billing does not
  ask for the address; choosing a delivered method on the shipping step then
  sends a shopper without one back to billing. The billing form follows the
  selected method whenever the shopper returns to it.
  """

  use PhoenixKitEcommerce.LiveCase, async: false

  alias PhoenixKit.Settings
  alias PhoenixKitEcommerce, as: Shop

  @form "#checkout-billing-form"
  @address "#checkout-billing-address_line1"

  setup %{conn: conn} do
    Settings.update_setting_with_module("shop_shipping_selection_position", "checkout", "shop")

    {:ok, product} =
      Shop.create_product(%{
        "title" => %{"en" => "Pickup Step Widget"},
        "price" => Decimal.new("25.00"),
        "status" => "active",
        "currency" => "USD",
        "product_type" => "physical",
        "requires_shipping" => true,
        "weight_grams" => 500
      })

    session_id = "checkout-pickup-step-#{System.unique_integer([:positive])}"
    {:ok, cart} = Shop.create_cart(session_id: session_id)
    {:ok, cart} = Shop.add_to_cart(cart, product, 1)

    conn =
      Plug.Test.init_test_session(conn, %{
        "shop_session_id" => session_id,
        "shop_session_trusted" => true
      })

    {:ok, conn: conn, cart: cart}
  end

  describe "a pickup offered for the country" do
    setup do
      {:ok, pickup: method!(pickup: true), courier: method!(pickup: false)}
    end

    test "billing does not ask for the address, and the pickup places the order without one",
         %{conn: conn, cart: cart, pickup: pickup} do
      {:ok, view, _html} = live(conn, "/checkout")

      fill(view, no_address())
      refute has_element?(view, @address <> "[required]")

      html = view |> element("button[phx-click='proceed_to_review']") |> render_click()
      assert html =~ "id=\"checkout-shipping-step\""

      choose(view, pickup)
      view |> element("#checkout-shipping-continue") |> render_click()

      view |> element("button[phx-click='confirm_order']") |> render_click()
      assert_redirect(view)
      assert Shop.get_cart!(cart.uuid).status == "converted"
    end

    test "a delivered method chosen without an address goes back to billing for it",
         %{conn: conn, cart: cart, courier: courier} do
      {:ok, view, _html} = live(conn, "/checkout")

      fill(view, no_address())
      view |> element("button[phx-click='proceed_to_review']") |> render_click()

      choose(view, courier)
      html = view |> element("#checkout-shipping-continue") |> render_click()

      assert has_element?(view, @form)
      assert has_element?(view, @address <> "[required]")
      assert has_element?(view, @address <> ".input-error")
      assert html =~ "Please complete the billing address"
      refute has_element?(view, "button[phx-click='confirm_order']")

      # With the address added, the same method goes through.
      fill(view, complete_billing("EE", "checkout-pickup-step"))
      view |> element("button[phx-click='proceed_to_review']") |> render_click()
      assert has_element?(view, "button[phx-click='confirm_order']")
      assert Shop.get_cart!(cart.uuid).status == "active"
    end

    test "the billing form follows the method when the shopper returns to it",
         %{conn: conn, pickup: pickup, courier: courier} do
      {:ok, view, _html} = live(conn, "/checkout")

      fill(view, no_address())
      view |> element("button[phx-click='proceed_to_review']") |> render_click()

      choose(view, courier)
      render_click(view, "back_to_billing", %{})
      assert has_element?(view, @address <> "[required]")

      fill(view, complete_billing("EE", "checkout-pickup-step"))
      view |> element("button[phx-click='proceed_to_review']") |> render_click()
      assert has_element?(view, "button[phx-click='confirm_order']")

      render_click(view, "back_to_shipping", %{})
      choose(view, pickup)
      render_click(view, "back_to_billing", %{})
      assert has_element?(view, @form)
      refute has_element?(view, @address <> "[required]")
    end

    test "missing details of a pickup order get a neutral message",
         %{conn: conn, pickup: pickup} do
      {:ok, view, _html} = live(conn, "/checkout")

      fill(view, no_address())
      view |> element("button[phx-click='proceed_to_review']") |> render_click()
      choose(view, pickup)
      view |> element("#checkout-shipping-continue") |> render_click()

      # A crafted change on the review step: the context refuses the order.
      render_hook(view, "update_billing", %{
        "billing" => %{"first_name" => "", "last_name" => ""}
      })

      html = view |> element("button[phx-click='confirm_order']") |> render_click()

      assert has_element?(view, @form)
      assert html =~ "Please complete your billing details"
      refute html =~ "this payment method needs them"
      refute html =~ "a physical order needs one"
    end
  end

  test "a pickup for another country does not excuse the address", %{conn: conn} do
    _pickup = method!(pickup: true, countries: ["US"])
    _courier = method!(pickup: false)

    {:ok, view, _html} = live(conn, "/checkout")

    fill(view, no_address())
    assert has_element?(view, @address <> "[required]")

    fill(view, Map.put(no_address(), "country", "US"))
    refute has_element?(view, @address <> "[required]")
  end

  test "a method selected on the cart page decides at once", %{conn: conn, cart: cart} do
    _pickup = method!(pickup: true)
    {:ok, _cart} = Shop.set_cart_shipping(cart, method!(pickup: false), "EE")

    {:ok, view, _html} = live(conn, "/checkout")

    assert has_element?(view, @address <> "[required]")
  end

  defp fill(view, billing), do: view |> form(@form, billing: billing) |> render_change()

  defp choose(view, method) do
    view
    |> element("#checkout-shipping-method-#{method.uuid} input[type='radio']")
    |> render_click()
  end

  defp no_address do
    "EE"
    |> complete_billing("checkout-pickup-step")
    |> Map.merge(%{"address_line1" => "", "city" => "", "postal_code" => ""})
  end

  defp method!(opts) do
    {:ok, method} =
      Shop.create_shipping_method(%{
        "name" => "Step Method #{System.unique_integer([:positive])}",
        "price" => Decimal.new("5.00"),
        "active" => true,
        "pickup" => Keyword.fetch!(opts, :pickup),
        "countries" => Keyword.get(opts, :countries, [])
      })

    method
  end
end
