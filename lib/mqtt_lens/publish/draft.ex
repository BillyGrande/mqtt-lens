defmodule MqttLens.Publish.Draft do
  @moduledoc """
  A message that a user prepared and has not confirmed (features/publish.md, P4.9).

  The page keeps at most one draft, only in the memory of its process. `inspect/1` shows no
  topic and no payload.
  """

  @derive {Inspect, only: [:id, :made_at]}
  @enforce_keys [:id, :topic, :payload, :made_at]
  defstruct [:id, :topic, :payload, :made_at]

  @typedoc "`id` is 32 hexadecimal digits. `made_at` is a monotonic time in ms."
  @type t :: %__MODULE__{
          id: String.t(),
          topic: String.t(),
          payload: String.t(),
          made_at: integer()
        }
end
