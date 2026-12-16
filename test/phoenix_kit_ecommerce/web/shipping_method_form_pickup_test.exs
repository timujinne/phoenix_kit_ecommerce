defmodule PhoenixKitEcommerce.Web.ShippingMethodFormPickupTest do
  @moduledoc """
  The "Pickup" checkbox of the shipping method form: it shows the stored
  flag and saves it into the metadata without dropping the other keys.
  """

  use PhoenixKitEcommerce.LiveCase, async: false

  alias PhoenixKitEcommerce, as: Shop
  alias PhoenixKitEcommerce.ShippingMethod

  @form "#shipping-method-form"

  setup %{conn: conn} do
    {:ok, method} =
      Shop.create_shipping_method(%{
        "name" => "Store #{System.unique_integer([:positive])}",
        "price" => "0",
        "active" => true,
        "metadata" => %{"note" => "kept"}
      })

    %{conn: put_test_scope(conn, fake_scope()), method: method}
  end

  test "ticking the box saves the flag, unticking clears it", %{conn: conn, method: method} do
    {:ok, view, _html} = live(conn, "/en/admin/shop/shipping/#{method.uuid}/edit")

    assert has_element?(view, "#shipping-method-pickup")
    refute has_element?(view, "#shipping-method-pickup[checked]")

    view |> form(@form, %{"shipping_method" => %{"pickup" => "true"}}) |> render_submit()

    saved = Shop.get_shipping_method(method.uuid)
    assert ShippingMethod.pickup?(saved)
    assert saved.metadata["note"] == "kept"

    {:ok, view, _html} = live(conn, "/en/admin/shop/shipping/#{method.uuid}/edit")
    assert has_element?(view, "#shipping-method-pickup[checked]")

    view |> form(@form, %{"shipping_method" => %{"pickup" => "false"}}) |> render_submit()

    refute method.uuid |> Shop.get_shipping_method() |> ShippingMethod.pickup?()
  end
end
