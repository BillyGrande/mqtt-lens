defmodule MqttLens.Authz.Scope do
  @moduledoc """
  What a user may see. Build it only with `MqttLens.Authz.compile/2` and
  `MqttLens.Authz.narrow/2`.

  `roles` has the names of the roles that apply. `allow`, `deny` and `view`
  have validated topic filters. The default scope has no allow filter, so it
  sees nothing. `inspect/1` shows only the role names.
  """

  @derive {Inspect, only: [:roles]}
  defstruct roles: [], allow: [], deny: [], view: []

  @type t :: %__MODULE__{
          roles: [String.t()],
          allow: [String.t()],
          deny: [String.t()],
          view: [String.t()]
        }
end
