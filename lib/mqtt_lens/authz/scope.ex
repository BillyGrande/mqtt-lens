defmodule MqttLens.Authz.Scope do
  @moduledoc """
  What a user may see. Build it only with `MqttLens.Authz.compile/2` and
  `MqttLens.Authz.narrow/2`.

  `roles` has the names of the roles that apply. `allow`, `deny` and `view`
  have validated topic filters. The default scope has no allow filter, so it
  sees nothing. `inspect/1` shows only the role names.

  `checked` is a closure that `compile/2` and `narrow/2` make. It holds the
  filters in a checked, pre-split form. `visible?/2` uses only this closure and
  ignores `allow`, `deny` and `view`. A closure has no parts that code can
  change, so a changed `allow`, `deny` or `view` cannot make the scope wider. A
  Scope without a closure from `MqttLens.Authz` sees nothing.
  """

  @derive {Inspect, only: [:roles]}
  defstruct roles: [], allow: [], deny: [], view: [], checked: nil

  @type t :: %__MODULE__{
          roles: [String.t()],
          allow: [String.t()],
          deny: [String.t()],
          view: [String.t()],
          checked: (term() -> term()) | nil
        }
end
