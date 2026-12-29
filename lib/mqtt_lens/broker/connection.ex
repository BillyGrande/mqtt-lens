defmodule MqttLens.Broker.Connection do
  @moduledoc """
  The rules that the two MQTT connections share: `MqttLens.Broker` (read) and
  `MqttLens.Publisher` (send). There is one source for the TLS options and for the mapping of a
  reason to a fixed atom.

  Spec: features/broker-ingest.md, features/publish.md (P3.3), architecture/observability.md.
  """

  alias MqttLens.Config.Files

  @doc """
  The `ssl` options for the `[broker]` table. With `tls: true` the server certificate and the
  host name are always checked. A `ca_file` that cannot be used is an error, never a connection
  with no check.
  """
  @spec tls_opts(map()) :: {:ok, keyword()} | {:error, :tls_error}
  def tls_opts(%{tls: true} = broker) do
    with {:ok, cacerts} <- cacerts(broker.ca_file) do
      {:ok,
       [
         ssl: true,
         ssl_opts: [
           versions: [:"tlsv1.3", :"tlsv1.2"],
           verify: :verify_peer,
           server_name_indication: String.to_charlist(broker.host),
           customize_hostname_check: [
             match_fun: :public_key.pkix_verify_hostname_match_fun(:https)
           ],
           cacerts: cacerts,
           ciphers: ciphers()
         ]
       ]}
    end
  end

  def tls_opts(_plain), do: {:ok, []}

  # Without a :ciphers key emqtt offers ssl:cipher_suites(all, V), which for
  # TLS 1.2 includes RC4, DES and 3DES. Give only the OTP default suites.
  defp ciphers do
    :ssl.cipher_suites(:default, :"tlsv1.3") ++ :ssl.cipher_suites(:default, :"tlsv1.2")
  end

  defp cacerts(nil) do
    {:ok, :public_key.cacerts_get()}
  rescue
    _ -> {:error, :tls_error}
  end

  defp cacerts(path) do
    with {:ok, pem} <- Files.read(path),
         [_ | _] = ders <- pem_certs(pem) do
      {:ok, ders}
    else
      _ -> {:error, :tls_error}
    end
  end

  defp pem_certs(pem) do
    for {:Certificate, der, :not_encrypted} <- :public_key.pem_decode(pem), do: der
  end

  # --- reduced reasons (T17) --------------------------------------------------------------

  @doc "The MQTT reason code of a DISCONNECT as a fixed atom."
  @spec code_reason(integer()) :: atom()
  def code_reason(0), do: :normal
  def code_reason(code) when code in [0x86, 0x87], do: :not_authorized
  def code_reason(0x95), do: :frame_too_large
  def code_reason(_code), do: :other

  # The exit reason of a client or an error of connect/subscribe to a fixed atom. Only the
  # shape is looked at; no part of the term is kept.
  @doc "The exit reason or the error of an MQTT client as a fixed atom (T17)."
  @spec exit_reason(term()) :: atom()
  def exit_reason(:normal), do: :normal
  def exit_reason(:closed), do: :closed
  def exit_reason(:tcp_closed), do: :closed
  def exit_reason(:timeout), do: :timeout
  def exit_reason(:econnrefused), do: :econnrefused
  def exit_reason(:nxdomain), do: :nxdomain
  def exit_reason(:tls_error), do: :tls_error
  def exit_reason(:frame_too_large), do: :frame_too_large
  def exit_reason(:frame_parse_error), do: :frame_parse_error
  def exit_reason({:frame_parse_error, :frame_too_large}), do: :frame_too_large
  def exit_reason(:not_authorized), do: :not_authorized
  def exit_reason(:unauthorized_client), do: :not_authorized
  def exit_reason(:bad_username_or_password), do: :not_authorized
  def exit_reason(:subscribe_denied), do: :subscribe_denied
  def exit_reason({:shutdown, inner}), do: exit_reason(inner)
  def exit_reason({:tls_alert, _}), do: :tls_error
  def exit_reason({:ssl_error, _}), do: :tls_error
  def exit_reason({:timeout, _}), do: :timeout
  def exit_reason({:frame_too_large, _}), do: :frame_too_large
  def exit_reason({:frame_parse_error, _}), do: :frame_parse_error
  def exit_reason({:disconnected, code, _props}) when is_integer(code), do: code_reason(code)
  def exit_reason({:unauthorized_client, _}), do: :not_authorized
  def exit_reason({:not_authorized, _}), do: :not_authorized
  def exit_reason(_other), do: :other
end
