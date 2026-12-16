defmodule PhoenixKitEcommerce.Web.SettingsGuestAccountModeTest do
  @moduledoc "Admin Settings page: the \"Create a guest's account only when they ask\" switch."

  use PhoenixKitEcommerce.LiveCase, async: false

  alias PhoenixKit.Settings
  alias PhoenixKitEcommerce, as: Shop

  @settings_path "/en/admin/shop/settings"
  @toggle "#toggle-shop-guest-account-opt-in"

  setup %{conn: conn} do
    on_exit(fn ->
      Settings.update_setting_with_module("shop_guest_account_mode", "always", "shop")
      Settings.update_boolean_setting("magic_link_login_enabled", true)
    end)

    {:ok, conn: put_test_scope(conn, fake_scope())}
  end

  test "the switch flips the mode and is audited", %{conn: conn} do
    {:ok, view, _html} = live(conn, @settings_path)

    refute has_element?(view, @toggle <> "[checked]")
    assert Shop.guest_account_mode() == :always

    view |> element(@toggle) |> render_click()

    assert Shop.guest_account_mode() == :opt_in
    assert has_element?(view, @toggle <> "[checked]")

    row = assert_activity_logged("shop.guest_account_mode_changed")
    assert row.metadata["guest_account_mode"] == "opt_in"

    view |> element(@toggle) |> render_click()

    assert Shop.guest_account_mode() == :always
  end

  test "warns that with sign-in links off no guest gets an account", %{conn: conn} do
    Settings.update_setting_with_module("shop_guest_account_mode", "opt_in", "shop")
    {:ok, view, _html} = live(conn, @settings_path)
    refute has_element?(view, "#shop-guest-account-magic-link-off")

    Settings.update_boolean_setting("magic_link_login_enabled", false)
    {:ok, view, _html} = live(conn, @settings_path)
    assert has_element?(view, "#shop-guest-account-magic-link-off")
  end
end
