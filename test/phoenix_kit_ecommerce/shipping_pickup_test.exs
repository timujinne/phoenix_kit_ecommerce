defmodule PhoenixKitEcommerce.ShippingPickupTest do
  @moduledoc """
  A pickup shipping method (`metadata["pickup"]`): the buyer collects the
  order, so checkout does not ask for the buyer's address. The name, the
  country and, with `shop_require_phone_at_checkout`, the phone are still
  required.
  """

  use PhoenixKitEcommerce.DataCase, async: false

  alias PhoenixKit.Settings
  alias PhoenixKitBilling, as: Billing
  alias PhoenixKitEcommerce, as: Shop
  alias PhoenixKitEcommerce.OrderEmails
  alias PhoenixKitEcommerce.ShippingMethod

  @no_address %{
    "email" => "pickup@example.com",
    "first_name" => "Pat",
    "last_name" => "Collector",
    "address_line1" => "",
    "address_line2" => "",
    "city" => "",
    "state" => "",
    "postal_code" => "",
    "country" => "EE"
  }

  setup do
    {:ok, cart} = Shop.create_cart(session_id: "pickup-#{System.unique_integer([:positive])}")
    {:ok, cart} = Shop.add_to_cart(cart, pickup_product(), 1)

    %{cart: cart}
  end

  describe "ShippingMethod.changeset/2" do
    test "stores the flag as a real boolean and keeps the other metadata keys" do
      method = method!("Store", pickup: false)
      {:ok, method} = Shop.update_shipping_method(method, %{"metadata" => %{"note" => "kept"}})

      {:ok, flagged} = Shop.update_shipping_method(method, %{"pickup" => "true"})
      assert flagged.metadata == %{"note" => "kept", "pickup" => true}
      assert ShippingMethod.pickup?(flagged)

      {:ok, untouched} = Shop.update_shipping_method(flagged, %{"name" => "Store renamed"})
      assert ShippingMethod.pickup?(untouched)

      {:ok, cleared} = Shop.update_shipping_method(untouched, %{"pickup" => "false"})
      assert cleared.metadata == %{"note" => "kept"}
      refute ShippingMethod.pickup?(cleared)
    end

    test "pickup?/1 is false for anything but a stored true" do
      refute ShippingMethod.pickup?(nil)
      refute ShippingMethod.pickup?(%Ecto.Association.NotLoaded{})
      refute ShippingMethod.pickup?(%ShippingMethod{metadata: %{"pickup" => "true"}})
      assert ShippingMethod.pickup?(%ShippingMethod{metadata: %{"pickup" => true}})
    end
  end

  describe "cart_requires_billing_address?/1" do
    test "a shippable cart needs one until a pickup method is selected", %{cart: cart} do
      assert Shop.cart_requires_billing_address?(cart)

      {:ok, courier_cart} = Shop.set_cart_shipping(cart, method!("Courier", price: "5.00"), "EE")
      assert Shop.cart_requires_billing_address?(courier_cart)

      {:ok, pickup_cart} = Shop.set_cart_shipping(cart, method!("Store", pickup: true), "EE")
      refute Shop.cart_requires_billing_address?(pickup_cart)
    end

    test "does not trust a loaded method that is no longer the selected one", %{cart: cart} do
      {:ok, courier_cart} = Shop.set_cart_shipping(cart, method!("Courier", price: "5.00"), "EE")
      {:ok, pickup_cart} = Shop.set_cart_shipping(cart, method!("Store", pickup: true), "EE")

      assert Shop.cart_requires_billing_address?(%{
               courier_cart
               | shipping_method: pickup_cart.shipping_method
             })

      refute Shop.cart_requires_billing_address?(%{
               pickup_cart
               | shipping_method: courier_cart.shipping_method
             })
    end

    test "reads the method when the association is not loaded", %{cart: cart} do
      {:ok, cart} = Shop.set_cart_shipping(cart, method!("Store", pickup: true), "EE")

      refute Shop.cart_requires_billing_address?(%{
               cart
               | shipping_method: %Ecto.Association.NotLoaded{}
             })
    end
  end

  describe "convert_cart_to_order/2" do
    test "a pickup order converts without an address, and stores no blank address fields",
         %{cart: cart} do
      method = method!("Store", pickup: true, description: "Main warehouse, 9-18")
      {:ok, cart} = Shop.set_cart_shipping(cart, method, "EE")

      assert {:ok, order} = Shop.convert_cart_to_order(cart, billing_data: @no_address)

      line = Enum.find(order.line_items, &(&1["type"] == "shipping"))
      assert line["pickup"] == true

      assert order.billing_snapshot["country"] == "EE"
      assert order.billing_snapshot["first_name"] == "Pat"

      for key <- ~w(address_line1 address_line2 city state postal_code) do
        refute Map.has_key?(order.billing_snapshot, key)
      end
    end

    test "a saved profile without an address converts, and billing prints no address parts" do
      user = fixture_user()

      {:ok, profile} =
        Billing.create_billing_profile(user, %{
          "first_name" => "Pat",
          "last_name" => "Collector",
          "email" => "saved-pickup@example.com",
          "country" => "EE"
        })

      {:ok, cart} = Shop.create_cart(user_uuid: user.uuid)
      {:ok, cart} = Shop.add_to_cart(cart, pickup_product(), 1)
      {:ok, cart} = Shop.set_cart_shipping(cart, method!("Store", pickup: true), "EE")

      assert {:ok, order} =
               Shop.convert_cart_to_order(cart,
                 user_uuid: user.uuid,
                 billing_profile_uuid: profile.uuid
               )

      {:ok, invoice} = order.uuid |> Billing.get_order() |> Billing.create_invoice_from_order()

      assert is_nil(invoice.billing_details["address_line1"])
      assert Billing.format_company_address(invoice.billing_details) == "Estonia"
    end

    test "an ordinary method still needs the address", %{cart: cart} do
      {:ok, cart} = Shop.set_cart_shipping(cart, method!("Courier", price: "5.00"), "EE")

      assert {:error, {:billing_incomplete, missing}} =
               Shop.convert_cart_to_order(cart, billing_data: @no_address)

      assert missing == ~w(address_line1 city postal_code)
      assert Shop.get_cart!(cart.uuid).status == "active"
    end

    test "a courier order's line carries the flag as false", %{cart: cart} do
      {:ok, cart} = Shop.set_cart_shipping(cart, method!("Courier", price: "5.00"), "EE")

      assert {:ok, order} =
               Shop.convert_cart_to_order(cart, billing_data: complete_billing("EE", "pickup"))

      line = Enum.find(order.line_items, &(&1["type"] == "shipping"))
      assert line["pickup"] == false
    end

    test "a pickup order still needs the name and the country", %{cart: cart} do
      {:ok, cart} = Shop.set_cart_shipping(cart, method!("Store", pickup: true), "EE")
      data = Map.merge(@no_address, %{"first_name" => "", "country" => ""})

      assert {:error, {:billing_incomplete, ["name", "country"]}} =
               Shop.convert_cart_to_order(cart, billing_data: data)
    end

    test "a pickup order still needs the phone when the shop requires one", %{cart: cart} do
      Settings.update_boolean_setting_with_module("shop_require_phone_at_checkout", true, "shop")

      {:ok, cart} = Shop.set_cart_shipping(cart, method!("Store", pickup: true), "EE")

      assert {:error, {:billing_incomplete, ["phone"]}} =
               Shop.convert_cart_to_order(cart, billing_data: @no_address)

      assert {:ok, _order} =
               Shop.convert_cart_to_order(cart,
                 billing_data: Map.put(@no_address, "phone", "+3725555555")
               )
    end
  end

  describe "the shop's order email" do
    test "shows no address when the buyer gave only the country", %{cart: cart} do
      {:ok, _} = OrderEmails.set_shop_recipients("shop@example.com")
      {:ok, cart} = Shop.set_cart_shipping(cart, method!("Store", pickup: true), "EE")
      {:ok, order} = Shop.convert_cart_to_order(cart, billing_data: @no_address)

      assert :ok = OrderEmails.deliver("shop", Billing.get_order(order.uuid))
      mail = shop_mail!()

      assert mail.text_body =~ "Pat Collector"
      refute mail.text_body =~ "Address:"
      refute mail.html_body =~ "Address:"
    end

    test "still shows an address that has more than the country", %{cart: cart} do
      {:ok, _} = OrderEmails.set_shop_recipients("shop@example.com")
      {:ok, cart} = Shop.set_cart_shipping(cart, method!("Store", pickup: true), "EE")
      data = Map.merge(@no_address, %{"city" => "Tartu"})
      {:ok, order} = Shop.convert_cart_to_order(cart, billing_data: data)

      assert :ok = OrderEmails.deliver("shop", Billing.get_order(order.uuid))
      mail = shop_mail!()

      assert mail.text_body =~ "Address: Tartu, EE"
    end
  end

  # The guest's account confirmation is mailed too; the shop's goes to its
  # own address.
  defp shop_mail! do
    receive do
      {:email, %{to: to} = mail} ->
        if Enum.any?(to, &match?({_, "shop@example.com"}, &1)), do: mail, else: shop_mail!()
    after
      0 -> flunk("the shop's email was not sent")
    end
  end

  defp pickup_product do
    {:ok, product} =
      Shop.create_product(%{
        "title" => %{"en" => "Pickup Widget #{System.unique_integer([:positive])}"},
        "price" => Decimal.new("25.00"),
        "status" => "active",
        "currency" => "USD",
        "product_type" => "physical",
        "requires_shipping" => true,
        "weight_grams" => 500
      })

    product
  end

  defp method!(name, opts) do
    attrs = %{
      "name" => "#{name} #{System.unique_integer([:positive])}",
      "price" => Keyword.get(opts, :price, "0"),
      "description" => Keyword.get(opts, :description),
      "pickup" => Keyword.get(opts, :pickup, false),
      "active" => true
    }

    {:ok, method} = Shop.create_shipping_method(attrs)
    method
  end
end
