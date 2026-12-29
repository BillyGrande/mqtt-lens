defmodule MqttLens.AuditLimitsTest do
  @moduledoc """
  The limits of `MqttLens.Audit` that the other audit tests do not reach (ml-orl.4, criteria 2
  and 5): the number of lines that wait, a device that stops during the stop of the writer, and
  messages that are not for the writer.
  """
  use ExUnit.Case, async: false

  alias MqttLens.Audit
  alias MqttLens.TestAuditDevice, as: Device
  alias MqttLens.TestAuditLogEvents, as: LogEvents

  @moduletag :capture_log

  @secret String.duplicate("audit-limits-secret-", 4)

  defp start_audit(device) do
    opts = [name: __MODULE__.Writer, device: device, secret_key_base: @secret]
    start_supervised!({Audit, opts}, id: :audit, restart: :temporary)
  end

  defp fields(changes \\ %{}) do
    Map.merge(
      %{
        send_id: Audit.new_send_id(),
        sub: "user-1",
        session_ref: "a1b2c3d4e5f60718",
        roles: ["lab-tester"],
        topic: "lab/test/1/set",
        payload: "on",
        stage: :confirm,
        anonymous: false
      },
      Map.new(changes)
    )
  end

  test "a line over the limit of the lines that wait gets its error at once" do
    audit = start_audit(start_supervised!({Device, :stuck}))

    results =
      1..1_100
      |> Enum.map(fn _ ->
        Task.async(fn -> :timer.tc(fn -> Audit.publish_start(fields(), audit) end) end)
      end)
      |> Task.await_many(30_000)

    assert Enum.all?(results, fn {_us, result} -> result == {:error, :audit_failed} end)
    # 10 lines are in the device and 1 000 wait. The other 90 do not wait for the time limit.
    assert Enum.count(results, fn {us, _result} -> us < 900_000 end) >= 90
  end

  test "a device that stops during the stop of the writer gives the failure event" do
    device = Device.start(:stuck)
    audit = start_audit(device)
    fields = fields(result: :refused, reason: :rate_limited)
    assert Audit.publish_result(fields, audit) == :ok

    LogEvents.attach()
    on_exit(&LogEvents.detach/0)

    spawn(fn ->
      # The stop writes the line, and then the device goes away with no answer.
      wait_for_write(device)
      Process.exit(device, :kill)
    end)

    :ok = stop_supervised(:audit)

    hex = Base.encode16(fields.send_id, case: :lower)
    assert_receive {:log_event, %{meta: %{event: :publish_audit_failed}} = event}
    assert LogEvents.text(event) == "publish_audit_failed send_id=#{hex} line=result"
  end

  test "a message that is not for the writer changes nothing" do
    audit = start_audit(start_supervised!({Device, :ok}))
    send(audit, :other)
    send(audit, {:io_reply, make_ref(), :ok})
    assert Audit.publish_start(fields(), audit) == :ok
  end

  defp wait_for_write(device) do
    if Device.writes(device) == [] do
      Process.sleep(10)
      wait_for_write(device)
    end
  end
end
