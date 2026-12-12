defmodule MqttLensWeb.AuthHTML do
  @moduledoc """
  The pages of `MqttLensWeb.AuthController`. The 403 page is generic: it
  shows no user data and no group values (features/oidc-login.md).
  """
  use MqttLensWeb, :html

  embed_templates "auth_html/*"
end
