defmodule MqttLens.PublishCodeTest do
  @moduledoc """
  The compiled code of the app: there is one way to a send (ml-orl.7, criterion 3; SECURITY).

  Spec: features/publish.md, P3.6, P5.6 and section 4 ("One function does all checks, and each
  send goes through it"); threat-model.md, "Checks before sending is on", point 3.

  The way is `MqttLens.Publish` -> `MqttLens.Publisher` -> `MqttLens.Publisher.Client.Emqtt` ->
  emqtt. `MqttLens.PublisherEmqttTest` checks that no other source file has a name of an emqtt
  module. The tests here read the imports and the atoms of each module of `lib/`. An atom of a
  module that a call gets from a variable is also in the atoms of the caller.
  """
  use ExUnit.Case, async: true

  alias MqttLens.Publish
  alias MqttLens.Publisher
  alias MqttLens.Publisher.Client.Emqtt

  # Only the modules of lib/, not those of test/support.
  defp app_modules do
    {:ok, modules} = :application.get_key(:mqtt_lens, :modules)

    for module <- modules, source = module.module_info(:compile)[:source], lib?(source) do
      beam = Application.app_dir(:mqtt_lens, "ebin/#{module}.beam")
      {:ok, {^module, chunks}} = :beam_lib.chunks(to_charlist(beam), [:imports, :atoms])
      {module, chunks[:imports], for({_index, atom} <- chunks[:atoms], do: atom)}
    end
  end

  defp lib?(source), do: Path.relative_to_cwd(to_string(source)) |> String.starts_with?("lib/")

  defp callers(target, names) do
    for {module, imports, _atoms} <- app_modules(),
        Enum.any?(imports, fn {mod, name, _arity} -> mod == target and name in names end),
        do: module
  end

  # The modules with the atom, but not the module itself and its nested modules.
  defp users(target) do
    for {module, _imports, atoms} <- app_modules(), target in atoms, module != target, do: module
  end

  test "only one module calls the send function of the MQTT library" do
    names =
      for {name, _arity} <- :emqtt.module_info(:exports),
          Atom.to_string(name) =~ ~r/publish|puback|pubrec|pubrel|pubcomp/,
          uniq: true,
          do: name

    assert :publish in names and :publish_async in names
    assert callers(:emqtt, names) == [Emqtt]
  end

  test "only the send process uses the adapter" do
    assert users(Emqtt) == [Publisher]
  end

  test "only the one send function gives the send process a message" do
    assert callers(Publisher, [:publish]) == [Publish]
  end

  test "a module that only starts the send process or reads its status does not send" do
    allowed = [Publish, MqttLens.Application]
    web = for module <- users(Publisher), web?(module), do: module
    assert users(Publisher) -- (allowed ++ web) == []

    # Publish 7 can read the status. No other function of the module is for the page.
    for {module, imports, _atoms} <- app_modules(),
        module in web,
        {Publisher, name, _} <- imports do
      assert name == :status, "#{inspect(module)} calls #{name}"
    end
  end

  test "P5.6: the limits do not use MqttLens.RateLimit" do
    users = users(MqttLens.RateLimit)
    assert users != [], "the test does not see the users"
    refute Publish in users
    refute Publish.Limits in users
  end

  # No argument or function that leaves out a check.
  test "the module of the send function has only prepare/3 and confirm/3" do
    assert Publish.__info__(:functions) == [confirm: 3, prepare: 3]
  end

  defp web?(module), do: module |> Atom.to_string() |> String.starts_with?("Elixir.MqttLensWeb")
end
