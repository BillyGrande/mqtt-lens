defmodule MqttLens.Authz.TopicReferenceRegex do
  @moduledoc """
  Second, independent reference for MQTT topic matching (test oracle for
  ml-1qx.1.2).

  `MqttLens.Authz.TopicReference` and `MqttLens.Authz.Topic` both split the
  values into level lists and walk the lists. This module uses a different
  method, so that an error in the shared level-list algorithm does not hide in
  both oracles:

    1. It compiles the filter, character by character, to one anchored regex.
       It does not split the filter or the topic into levels.
    2. It applies the `$` rule (MQTT 5.0, 4.7.2) as a separate prefix check on
       the two strings, before the regex runs.

  Compilation rules (the filter must be valid):

    * `#` alone gives `\\A.*\\z`: any topic.
    * A trailing `/#` gives `(?:/.*)?` at the end. Thus `a/#` matches `a`
      (the parent level) and `a/...`.
    * `+` gives `[^/]*`: exactly one level, which can be empty.
    * All other characters are escaped with `Regex.escape/1`.

  The regex has no `u` flag, so PCRE compares bytes (MQTT 5.0, 4.7.3: no
  Unicode normalization). A `/` byte never occurs inside a multi-byte UTF-8
  sequence, so `[^/]` cannot cut a character in a way that changes the result.
  The `s` flag lets `.` match a newline. `\\A` and `\\z` are used, because `$`
  also matches before a trailing newline.
  """

  @doc "True if `filter` matches `topic`. Both values must be valid."
  @spec matches?(String.t(), String.t()) :: boolean()
  def matches?(filter, topic) do
    if String.starts_with?(topic, "$") and String.starts_with?(filter, ["+", "#"]) do
      false
    else
      Regex.match?(compile(filter), topic)
    end
  end

  @doc "Compiles a valid filter to an anchored regex."
  @spec compile(String.t()) :: Regex.t()
  def compile(filter), do: Regex.compile!("\\A" <> body(filter) <> "\\z", "s")

  defp body("#"), do: ".*"

  defp body(filter) do
    if String.ends_with?(filter, "/#") do
      prefix = binary_part(filter, 0, byte_size(filter) - 2)
      translate(prefix, "") <> "(?:/.*)?"
    else
      translate(filter, "")
    end
  end

  defp translate(<<>>, acc), do: acc
  defp translate(<<"+", rest::binary>>, acc), do: translate(rest, acc <> "[^/]*")

  defp translate(<<byte, rest::binary>>, acc),
    do: translate(rest, acc <> Regex.escape(<<byte>>))
end
