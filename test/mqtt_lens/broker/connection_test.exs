defmodule MqttLens.Broker.ConnectionTest do
  @moduledoc """
  The rules that the read and the send connection share (ml-orl.7, for the coverage gate): the
  mapping of a reason to a fixed atom (T17) and the root certificates of the TLS options.

  Specs: features/broker-ingest.md, features/publish.md (P3.3), architecture/observability.md.

  Not async: one test changes the root certificates of the VM.
  """
  use ExUnit.Case, async: false

  alias MqttLens.Broker.Connection

  @marker "marker-reason-3e9a"

  for {code, reason} <- [
        {0x00, :normal},
        {0x86, :not_authorized},
        {0x87, :not_authorized},
        {0x95, :frame_too_large},
        {0x04, :other},
        {0x80, :other},
        {0x8B, :other}
      ] do
    test "the reason code #{code} is #{reason}" do
      assert Connection.code_reason(unquote(code)) == unquote(reason)

      # The exit of the client after a DISCONNECT.
      exit = {:shutdown, {:disconnected, unquote(code), %{"Reason-String": @marker}}}
      assert Connection.exit_reason(exit) == unquote(reason)
    end
  end

  for {term, reason} <- [
        {:normal, :normal},
        {:closed, :closed},
        {:tcp_closed, :closed},
        {:timeout, :timeout},
        {:econnrefused, :econnrefused},
        {:nxdomain, :nxdomain},
        {:tls_error, :tls_error},
        {:frame_too_large, :frame_too_large},
        {:frame_parse_error, :frame_parse_error},
        {:not_authorized, :not_authorized},
        {:unauthorized_client, :not_authorized},
        {:bad_username_or_password, :not_authorized},
        {:subscribe_denied, :subscribe_denied},
        {{:frame_parse_error, :frame_too_large}, :frame_too_large},
        {{:frame_parse_error, @marker}, :frame_parse_error},
        {{:frame_too_large, @marker}, :frame_too_large},
        {{:tls_alert, {:unknown_ca, @marker}}, :tls_error},
        {{:ssl_error, @marker}, :tls_error},
        {{:timeout, {:gen_statem, :call, [@marker]}}, :timeout},
        {{:unauthorized_client, %{"Reason-String": @marker}}, :not_authorized},
        {{:not_authorized, %{"Reason-String": @marker}}, :not_authorized},
        {{:disconnected, @marker, %{}}, :other},
        {:enetunreach, :other},
        {{:badarg, [@marker]}, :other},
        {@marker, :other},
        {nil, :other}
      ] do
    test "the reason #{inspect(term)} is #{reason}, also in a shutdown" do
      term = unquote(Macro.escape(term))
      assert Connection.exit_reason(term) == unquote(reason)
      assert Connection.exit_reason({:shutdown, term}) == unquote(reason)
      assert Connection.exit_reason({:shutdown, {:shutdown, term}}) == unquote(reason)
    end
  end

  describe "tls_opts/1" do
    @broker %{tls: true, ca_file: nil, host: "broker.example.org"}

    test "with no TLS there is no option" do
      assert Connection.tls_opts(%{@broker | tls: false}) == {:ok, []}
    end

    test "with the root certificates of the system the certificate is checked" do
      assert {:ok, opts} = Connection.tls_opts(@broker)
      assert opts[:ssl] == true
      assert opts[:ssl_opts][:verify] == :verify_peer
      assert [_ | _] = opts[:ssl_opts][:cacerts]
    end

    test "a system with no root certificates is an error, not a connection with no check" do
      old = Application.fetch_env(:public_key, :cacerts_path)

      on_exit(fn ->
        case old do
          {:ok, path} -> Application.put_env(:public_key, :cacerts_path, path)
          :error -> Application.delete_env(:public_key, :cacerts_path)
        end

        :public_key.cacerts_clear()
      end)

      Application.put_env(:public_key, :cacerts_path, ~c"/no-such-folder/no-such-file.pem")
      :public_key.cacerts_clear()
      assert Connection.tls_opts(@broker) == {:error, :tls_error}
    end

    @tag :tmp_dir
    test "a ca_file that cannot be used is an error", %{tmp_dir: dir} do
      empty = Path.join(dir, "empty.pem")
      File.write!(empty, "")

      for path <- [empty, Path.join(dir, "missing.pem")],
          do: assert(Connection.tls_opts(%{@broker | ca_file: path}) == {:error, :tls_error})
    end
  end
end
