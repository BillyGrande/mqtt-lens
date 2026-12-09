defmodule MqttLens.Store.Entry do
  @moduledoc """
  One stored message of `MqttLens.Store`.

  `size` is the original payload size. `truncated` is `true` when the payload was cut to
  `max_payload_bytes`. `evicted` is `true` and `payload` is `nil` after budget step 2.
  `received_at` is `System.system_time(:millisecond)`.
  """

  defstruct [
    :topic,
    :payload,
    :size,
    :truncated,
    :evicted,
    :retain,
    :qos,
    :seq,
    :received_at
  ]

  @type t :: %__MODULE__{
          topic: binary(),
          payload: binary() | nil,
          size: non_neg_integer(),
          truncated: boolean(),
          evicted: boolean(),
          retain: boolean(),
          qos: 0..2,
          seq: pos_integer(),
          received_at: integer()
        }
end
