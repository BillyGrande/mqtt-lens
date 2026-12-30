defmodule MqttLens.Authz.PublishScopeAnyTest do
  @moduledoc """
  `MqttLens.Authz.PublishScope.permits_any?/1` (ml-orl.8, for P4.14).

  Contract: `permits_any?(term) :: boolean`. It is `true` only when `permits?/2` is `true` for
  one topic name or more. Thus a `publish` filter that `deny` filters cover fully gives `false`.
  A hand-made value and a value of a different type give `false`. It gives no filter back, and
  `inspect/1` still shows only the role names.

  Spec: features/publish.md, P1.3 to P1.6 and P4.14.
  """
  use ExUnit.Case, async: true
  use ExUnitProperties

  alias MqttLens.Authz
  alias MqttLens.Authz.PublishScope
  alias MqttLens.Authz.Role

  @group "/testers"

  defp role(publish, deny, allow \\ []) do
    {:ok, role} =
      Role.new(%{
        "name" => "r#{System.unique_integer([:positive])}",
        "groups" => [@group],
        "allow" => allow,
        "deny" => deny,
        "publish" => publish
      })

    role
  end

  defp any?(roles), do: roles |> PublishScope.compile([@group]) |> PublishScope.permits_any?()

  test "a publish filter gives true, also when a deny filter covers a part of it" do
    for deny <- [
          [],
          ["other/#"],
          ["lab/test/a/set"],
          ["lab/test/a/set", "lab/test/b/set"],
          ["lab/test/+/get"],
          ["lab/test/+"],
          ["lab/test/+/set/+"]
        ] do
      assert any?([role(["lab/test/+/set"], deny)]) === true, inspect(deny)
    end
  end

  test "no publish filter gives false (P1.4: allow gives no permission)" do
    assert any?([]) === false
    assert any?([role([], [], ["#"])]) === false
    assert PublishScope.permits_any?(PublishScope.compile([role(["a/b"], [])], [])) === false
  end

  test "deny filters that cover each publish filter give false (P1.3)" do
    for {publish, deny} <- [
          {["lab/test/+/set"], ["lab/test/+/set"]},
          {["lab/test/+/set"], ["#"]},
          {["lab/test/+/set"], ["lab/#"]},
          {["lab/test/+/set"], ["+/test/#"]},
          {["lab/test/+/set"], ["lab/+/+/set"]},
          {["lab/test/+/set"], ["lab/test/+/set/#"]},
          {["lab/test/a/set"], ["lab/test/+/set"]},
          {["lab/a", "lab/+/b"], ["lab/a", "lab/+/b"]}
        ] do
      assert any?([role(publish, deny)]) === false, "#{inspect(publish)} #{inspect(deny)}"
      # The deny filter of a different role of the user has the same effect.
      assert any?([role(publish, []), role([], deny)]) === false, "two roles #{inspect(deny)}"
    end
  end

  test "one filter that is not covered is sufficient" do
    assert any?([role(["lab/a", "lab/+/b"], ["lab/a"])]) === true
    assert any?([role(["lab/a", "lab/+/b"], ["lab/+/b"])]) === true
  end

  test "an invalid role in the list gives false (P1.6)" do
    invalid = %{role(["lab/b"], []) | publish: ["#"]}
    scope = PublishScope.compile([role(["lab/a"], []), invalid], [@group])
    refute PublishScope.permits?(scope, "lab/a")
    assert PublishScope.permits_any?(scope) === false
  end

  test "SECURITY: a hand-made value gives false (P1.5)" do
    scope = PublishScope.compile([role(["lab/a"], [])], [@group])
    read = Authz.compile([role([], [], ["#"])], [@group])
    assert PublishScope.permits_any?(scope) === true

    for checked <- [
          nil,
          true,
          ["lab/a"],
          fn -> true end,
          fn _ -> true end,
          fn _, _ -> true end,
          &Function.identity/1,
          &PublishScope.permits_any?/1,
          read.checked
        ] do
      assert PublishScope.permits_any?(%{scope | checked: checked}) === false, inspect(checked)
      assert PublishScope.permits_any?(struct(PublishScope, checked: checked)) === false
    end

    for value <- [nil, true, "a", [], %{}, read, %{checked: scope.checked}, scope.checked] do
      assert PublishScope.permits_any?(value) === false, inspect(value)
    end
  end

  test "inspect/1 shows no filter" do
    scope = PublishScope.compile([role(["marker-topic/a"], ["marker-topic/b"])], [@group])
    refute inspect(scope, limit: :infinity, structs: true) =~ "marker-topic"
  end

  # With two names in the filters, a third name stands for all other names.
  property "it is true exactly when permits?/2 is true for one topic" do
    level = member_of(["a", "b", "+"])

    publish =
      gen all(first <- member_of(["a", "b"]), rest <- list_of(level, max_length: 2)) do
        Enum.join([first | rest], "/")
      end

    deny =
      gen all(levels <- list_of(level, min_length: 1, max_length: 3), hash <- boolean()) do
        Enum.join(if(hash, do: levels ++ ["#"], else: levels), "/")
      end

    names = ["a", "b", "other"]

    topics =
      for(a <- names, do: a) ++
        for(a <- names, b <- names, do: "#{a}/#{b}") ++
        for(a <- names, b <- names, c <- names, do: "#{a}/#{b}/#{c}")

    check all(
            publish <- list_of(publish, max_length: 3),
            deny <- list_of(deny, max_length: 4)
          ) do
      scope = PublishScope.compile([role(Enum.uniq(publish), Enum.uniq(deny))], [@group])
      expected = Enum.any?(topics, &PublishScope.permits?(scope, &1))

      assert PublishScope.permits_any?(scope) === expected,
             "publish #{inspect(publish)}, deny #{inspect(deny)}"
    end
  end
end
