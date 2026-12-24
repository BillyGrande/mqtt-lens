defmodule MqttLensWeb.AuthHTML do
  @moduledoc """
  The pages of `MqttLensWeb.AuthController`. The 403 page is generic: it
  shows no user data and no group values (features/oidc-login.md).

  The logged-out page is a full document with no root layout: the root layout
  has a CSRF token that changes and writes the session, and this page must be
  the same for each request (features/routes.md "Local logout page").
  """
  use MqttLensWeb, :html

  import MqttLensWeb.EntryComponents

  embed_templates "auth_html/*"
end
