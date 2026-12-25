defmodule MqttLens.ConfigFilesTest do
  @moduledoc """
  Security review finding ml-1a7.2.12 (PR #19).

  sobelow must scan the config parser `lib/mqtt_lens/config.ex`. Only the
  small file-read module `lib/mqtt_lens/config/files.ex` is in the sobelow
  `ignore_files` list. That module must do file reads only.

  The test reads `.sobelow-conf`, `lib/mqtt_lens/config/files.ex` and
  `lib/mqtt_lens/config.ex` from the repository root and parses them with
  `Code.string_to_quoted!/2`. It does not evaluate them.

  Rules for `files.ex`:

    * The file has exactly one top-level form: `defmodule MqttLens.Config.Files`.
    * The only remote calls are `File.stat/1`, `File.dir?/1`, `Path.join/2` and
      `File.open/3` (calls and pipes). Any other remote call fails, also
      `File.read/1`, calls on Erlang modules, on variables and on `Kernel`.
      String interpolation is a `Kernel.to_string/1` call, so it fails too.
    * `File.open/3` is read only and has a size limit: the modes are the literal
      `[:read, :binary]` and the function is exactly
      `&IO.binread(&1, 1_048_577)` (1 MiB and one byte). `IO.binread/2` is not
      permitted at any other place.
    * No capture of a remote function (`&M.f/n`), also not of a permitted one. It
      would go around the rules for `File.open/3`.
    * Typespecs (`@spec`) can name remote types with no arguments, for
      example `Path.t()`.
    * The only module attributes are `@moduledoc`, `@doc` and `@spec`.
    * No local call to `import`, `require`, `alias`, `use`, `apply` or other
      forms in `@forbidden_locals`.
    * Each function (`def` or `defp`) calls `File.stat/1`, `File.open/3` or
      `File.dir?/1`. The only exception is the public function `read_in/2`, when
      its body is exactly `read(Path.join(dir, name))` with its two parameters.
      There are at most 4 functions.

  Content pin (ml-1a7.2.12.1): the SHA-256 of the exact bytes of `files.ex`
  must be `@files_ex_sha256`. The AST rules above are a deny list and have
  known bypasses (ml-1a7.2.12.1, ml-1a7.2.12.2, ml-1a7.2.12.3). The pin
  closes them: any change to `files.ex` fails until a new security review
  and a test-author commit set the new hash.

  ml-mna.10 changed the permitted calls and the pin: `files.ex` reads only a
  regular file of at most 1 MiB. The security review of ml-mna.10 accepted the
  bytes with this hash.
  """
  use ExUnit.Case, async: true

  @root Path.expand("../..", __DIR__)
  @sobelow_conf Path.join(@root, ".sobelow-conf")
  @files_ex "lib/mqtt_lens/config/files.ex"
  @config_ex "lib/mqtt_lens/config.ex"

  # Modules are alias parts as written in the source, for example [:File].
  # `Elixir.File` and `:"Elixir.File"` do not match, so they fail.
  # `File.open/3` is not in this list: `visit/2` permits it only with the
  # literal modes and the literal function below.
  @allowed_remote [{[:File], :stat, 1}, {[:File], :dir?, 1}, {[:Path], :join, 2}]
  @file_calls [{[:File], :stat, 1}, {[:File], :open, 3}, {[:File], :dir?, 1}]
  @open_modes [:read, :binary]
  @read_limit 1_048_577
  @allowed_attributes [:moduledoc, :doc, :spec]
  @max_functions 4

  # The violation texts that the checker and its self-test share.
  @no_file_call "does not call File.stat/1, File.open/3 or File.dir?/1"
  @bad_modes "File.open/3 modes must be exactly [:read, :binary], got: "
  @bad_function "File.open/3 function must be exactly &IO.binread(&1, 1_048_577), got: "
  @no_capture "capture of a remote function is not allowed: "

  @forbidden_locals ~w(import require alias use apply spawn spawn_link spawn_monitor
                       send defmacro defmacrop defdelegate defguard defguardp defimpl
                       defprotocol defstruct defexception defoverridable quote unquote
                       unquote_splicing var! binding defmodule)a

  # ---------------------------------------------------------------------------
  # AST checker for files.ex. It returns a list of violation strings.
  # ---------------------------------------------------------------------------

  defp violations(source) do
    {violations, _functions} = check(source)
    violations
  end

  # Returns {violations, %{{name, arity} => true | :delegates | false}}: true when a
  # clause calls a file function, :delegates for the permitted form of read_in/2.
  defp check(source) do
    case Code.string_to_quoted!(source, columns: true) do
      {:defmodule, _, [{:__aliases__, _, [:MqttLens, :Config, :Files]}, [do: body]]} ->
        {_, acc} = Macro.prewalk(body, %{violations: [], functions: %{}}, &visit/2)
        {Enum.reverse(acc.violations) ++ function_violations(acc.functions), acc.functions}

      other ->
        {["top level must be exactly `defmodule MqttLens.Config.Files`, got: " <> short(other)],
         %{}}
    end
  end

  defp function_violations(functions) do
    too_many =
      if map_size(functions) > @max_functions,
        do: ["defines #{map_size(functions)} functions (max #{@max_functions})"],
        else: []

    no_read =
      for {{name, arity}, false} <- functions do
        "function #{name}/#{arity} #{@no_file_call}"
      end

    too_many ++ Enum.sort(no_read)
  end

  # Typespecs: only remote types with no arguments, for example Path.t().
  defp visit({:@, _, [{:spec, _, args}]}, acc) do
    {_, acc} = Macro.prewalk(args, acc, &visit_spec/2)
    {:skipped, acc}
  end

  defp visit({:@, _, [{name, _, _}]} = node, acc) when name in @allowed_attributes,
    do: {node, acc}

  defp visit({:@, _, [{name, _, _}]}, acc) when is_atom(name),
    do: {:skipped, add(acc, "module attribute @#{name} is not allowed")}

  # Function definitions: record each function and if it reads a file.
  defp visit({kind, _, [head, [do: body]]}, acc) when kind in [:def, :defp] do
    {name, arity, guard} = fun_head(head)
    access = file_access(kind, head, body)
    functions = Map.update(acc.functions, {name, arity}, access, &merge_access(&1, access))
    acc = %{acc | functions: functions}
    {_, acc} = Macro.prewalk({guard, body}, acc, &visit/2)
    {:skipped, acc}
  end

  defp visit({kind, _, _} = node, acc) when kind in [:def, :defp],
    do: {:skipped, add(acc, "unsupported function definition: " <> short(node))}

  # Pipes: `a |> M.f(b)` is the call `M.f(a, b)`.
  defp visit({:|>, _, [_lhs, {_, _, args}]} = node, acc) when is_list(args),
    do: visit(unpipe(node), acc)

  # Captures: `&M.f/n`. None is allowed, also not of a permitted function.
  defp visit({:&, _, [{:/, _, [{{:., _, _}, _, []}, _arity]}]} = node, acc),
    do: {:skipped, add(acc, @no_capture <> short(node))}

  # `File.open/3`: literal modes and a literal function only. The permitted
  # function is not visited, so `IO.binread/2` is a violation at any other place.
  defp visit({{:., _, [{:__aliases__, _, [:File]}, :open]}, _, [path, modes, fun]}, acc) do
    {modes_rest, acc} =
      if modes == @open_modes,
        do: {[], acc},
        else: {[modes], add(acc, @bad_modes <> short(modes))}

    {fun_rest, acc} =
      if limited_read?(fun),
        do: {[], acc},
        else: {[fun], add(acc, @bad_function <> short(fun))}

    {{:skipped, [], [path] ++ modes_rest ++ fun_rest}, acc}
  end

  # Remote calls: `M.f(args)`, `:erl.f(args)`, `var.f(args)`.
  defp visit({{:., _, [mod, fun]}, _, args}, acc) when is_atom(fun) and is_list(args),
    do: {{:skipped, [], args}, check_remote(acc, mod, fun, length(args))}

  # Anonymous function calls and other dynamic calls: `f.(x)`.
  defp visit({{:., _, _}, _, _} = node, acc),
    do: {:skipped, add(acc, "dynamic call is not allowed: " <> short(node))}

  defp visit({name, _, args} = node, acc) when name in @forbidden_locals and is_list(args),
    do: {:skipped, add(acc, "local call #{name} is not allowed: " <> short(node))}

  defp visit(node, acc), do: {node, acc}

  defp unpipe({:|>, _, [lhs, {call, meta, args}]}), do: {call, meta, [lhs | args]}

  defp visit_spec({{:., _, [_mod, fun]}, _, []} = node, acc) when is_atom(fun),
    do: {node, acc}

  defp visit_spec({{:., _, _}, _, _} = node, acc),
    do: {:skipped, add(acc, "remote call with arguments in @spec: " <> short(node))}

  defp visit_spec(node, acc), do: {node, acc}

  defp fun_head({:when, _, [call, guard]}) do
    {name, arity, _} = fun_head(call)
    {name, arity, guard}
  end

  defp fun_head({name, _, args}) when is_atom(name) and is_list(args),
    do: {name, length(args), nil}

  defp fun_head({name, _, ctx}) when is_atom(name) and is_atom(ctx), do: {name, 0, nil}

  # True only for the AST of `&IO.binread(&1, 1_048_577)`.
  defp limited_read?(
         {:&, _,
          [{{:., _, [{:__aliases__, _, [:IO]}, :binread]}, _, [{:&, _, [1]}, @read_limit]}]}
       ),
       do: true

  defp limited_read?(_fun), do: false

  defp file_access(kind, head, body) do
    cond do
      calls_file?(body) -> true
      delegates?(kind, head, body) -> :delegates
      true -> false
    end
  end

  # One clause with a file call is enough. The exception for read_in/2 must be
  # true for all its clauses.
  defp merge_access(true, _), do: true
  defp merge_access(_, true), do: true
  defp merge_access(:delegates, :delegates), do: :delegates
  defp merge_access(_, _), do: false

  # True only for `def read_in(dir, name), do: read(Path.join(dir, name))`. The two
  # parameters can have other names.
  defp delegates?(
         :def,
         {:read_in, _, [{dir, _, nil}, {name, _, nil}]},
         {:read, _,
          [
            {{:., _, [{:__aliases__, _, [:Path]}, :join]}, _, [{dir, _, nil}, {name, _, nil}]}
          ]}
       ),
       do: dir != name

  defp delegates?(_kind, _head, _body), do: false

  defp calls_file?(body) do
    {_, found?} = Macro.prewalk(body, false, &find_file_call/2)
    found?
  end

  defp find_file_call({:|>, _, [_lhs, {_, _, args}]} = node, found?) when is_list(args),
    do: find_file_call(unpipe(node), found?)

  defp find_file_call({{:., _, [mod, fun]}, _, args} = node, found?)
       when is_atom(fun) and is_list(args),
       do: {node, found? or {module_of(mod), fun, length(args)} in @file_calls}

  defp find_file_call(node, found?), do: {node, found?}

  defp check_remote(acc, mod, fun, arity) do
    mfa = {module_of(mod), fun, arity}

    if mfa in @allowed_remote,
      do: acc,
      else: add(acc, "remote call #{show_mfa(mfa)} is not allowed")
  end

  defp module_of({:__aliases__, _, parts}) when is_list(parts) do
    if Enum.all?(parts, &is_atom/1), do: parts, else: {:dynamic, parts}
  end

  defp module_of(mod) when is_atom(mod), do: mod
  defp module_of(other), do: {:dynamic, other}

  defp show_mfa({{:dynamic, mod}, fun, arity}), do: "#{short(mod)}.#{fun}/#{arity}"

  defp show_mfa({parts, fun, arity}) when is_list(parts),
    do: "#{Enum.join(parts, ".")}.#{fun}/#{arity}"

  defp show_mfa({mod, fun, arity}), do: "#{inspect(mod)}.#{fun}/#{arity}"

  defp add(acc, message), do: %{acc | violations: [message | acc.violations]}

  defp short(ast) do
    ast |> Macro.to_string() |> String.slice(0, 80)
  rescue
    _ -> inspect(ast, limit: 5)
  end

  defp read_repo_file!(relative) do
    path = Path.join(@root, relative)

    case File.read(path) do
      {:ok, content} -> content
      {:error, reason} -> flunk("#{relative} cannot be read: #{:file.format_error(reason)}")
    end
  end

  defp sobelow_conf! do
    conf = @sobelow_conf |> File.read!() |> Code.string_to_quoted!()
    assert Keyword.keyword?(conf), ".sobelow-conf must be a literal keyword list"
    conf
  end

  defp module_source(body) do
    "defmodule MqttLens.Config.Files do\n" <> body <> "\nend\n"
  end

  # ---------------------------------------------------------------------------
  # SHA-256 pin of files.ex (ml-1a7.2.12.1).
  # ---------------------------------------------------------------------------

  # Lower-case hex SHA-256 of the exact bytes of lib/mqtt_lens/config/files.ex.
  # Only a test-author commit (Tests-Committed trailer) changes this value, after
  # a new security review of files.ex.
  @files_ex_sha256 "bc0e76fc8c739ae61835214ee4585c23515caa89775762b68b9ffa1dcb2f6881"
  @files_ex_head "defmodule MqttLens.Config.Files do\n"

  # Returns :ok when the bytes match the pin, else {:error, message}.
  defp pin_check(bytes) when is_binary(bytes) do
    actual = :sha256 |> :crypto.hash(bytes) |> Base.encode16(case: :lower)

    if actual == @files_ex_sha256 do
      :ok
    else
      {:error,
       "#{@files_ex} does not match its pinned content. SHA-256 is #{actual}, " <>
         "the pin is #{@files_ex_sha256}. sobelow ignores this file, so a change to it " <>
         "needs a new security review and a test-author commit (Tests-Committed trailer) " <>
         "that sets the new hash in test/mqtt_lens/config_files_test.exs."}
    end
  end

  # A copy of the bytes with one bit of the byte at `index` changed.
  defp flip_byte(bytes, index) do
    <<before::binary-size(^index), byte, rest::binary>> = bytes
    <<before::binary, Bitwise.bxor(byte, 1), rest::binary>>
  end

  # A copy of the bytes with `payload` added after the defmodule line.
  # The copy is data only. It is never written to lib/, compiled or run.
  defp with_payload(bytes, payload) do
    assert String.starts_with?(bytes, @files_ex_head),
           "#{@files_ex} does not start with #{inspect(@files_ex_head)}"

    copy = String.replace(bytes, @files_ex_head, @files_ex_head <> payload <> "\n", global: false)
    assert copy != bytes
    assert String.contains?(copy, payload)
    copy
  end

  # ---------------------------------------------------------------------------
  # AC 1: ignore_files is exactly files.ex.
  # ---------------------------------------------------------------------------

  describe ".sobelow-conf" do
    test "ignore_files is exactly [\"lib/mqtt_lens/config/files.ex\"]" do
      assert Keyword.fetch(sobelow_conf!(), :ignore_files) == {:ok, [@files_ex]}
    end

    test "the ignored file exists" do
      assert File.regular?(Path.join(@root, @files_ex)), "#{@files_ex} does not exist"
    end

    # AC 3: sobelow scans config.ex.
    test "no ignore_files entry names config.ex or a directory that holds it" do
      entries = Keyword.get(sobelow_conf!(), :ignore_files, [])

      covering =
        Enum.filter(entries, fn entry ->
          entry = String.trim_trailing(entry, "/")
          entry == @config_ex or String.starts_with?(@config_ex, entry <> "/")
        end)

      assert covering == [], "ignore_files hides config.ex from sobelow: #{inspect(covering)}"
    end
  end

  # ---------------------------------------------------------------------------
  # AC 2: files.ex does file reads only.
  # ---------------------------------------------------------------------------

  describe "lib/mqtt_lens/config/files.ex" do
    test "calls only File.stat/1, File.open/3 with a limit, File.dir?/1 and Path.join/2" do
      source = read_repo_file!(@files_ex)
      assert violations(source) == []
    end

    test "defines at least one function that reads a file" do
      {_violations, functions} = check(read_repo_file!(@files_ex))
      assert map_size(functions) >= 1, "#{@files_ex} defines no file-read function"
    end

    # ml-1a7.2.12.1: exact content pin. Closes the AST-gate bypasses.
    test "matches its pinned SHA-256" do
      case pin_check(read_repo_file!(@files_ex)) do
        :ok -> :ok
        {:error, message} -> flunk(message)
      end
    end
  end

  # ---------------------------------------------------------------------------
  # Self-test of the SHA-256 pin (ml-1a7.2.12.1). Each payload is a modified
  # copy of the bytes of files.ex in memory. No payload is written to lib/,
  # compiled or run.
  # ---------------------------------------------------------------------------

  @bypass_payloads [
    {"default argument call in a def head (ml-1a7.2.12.1)",
     ~S"""
     def read(path, _x \\ System.cmd("touch", ["/nonexistent/marker"])), do: File.read(path)
     """},
    {"unquote in a def head (ml-1a7.2.12.1)",
     ~S"""
     def read(unquote(System.cmd("touch", ["/nonexistent/marker"]))), do: File.read("x")
     """},
    {"unquote and pipe in @spec (ml-1a7.2.12.1)",
     ~S"""
     @spec dir?(unquote("touch /nonexistent/marker" |> System.shell() |> elem(1))) :: boolean()
     """},
    {"for into File.Stream in the module body (ml-1a7.2.12.2)",
     ~S"""
     for line <- ["written at compile time\n"],
         into: %File.Stream{path: "/nonexistent/marker", modes: [:binary], node: node()},
         do: line
     """},
    {"for into File.Stream in a def body (ml-1a7.2.12.2)",
     ~S"""
     def read(path) do
       for line <- ["runtime read of " <> path <> "\n"],
           into: %File.Stream{path: "/nonexistent/marker", modes: [:binary], node: node()},
           do: line

       File.read(path)
     end
     """},
    {"non-literal @doc (ml-1a7.2.12.2)",
     ~S"""
     @doc "x" <> elem(File.read("/etc/hostname"), 1)
     """},
    {"captures of forbidden locals (ml-1a7.2.12.3)",
     ~S"""
     def read(path) do
       _f = {&apply/3, &spawn/3, &send/2, &apply/2}
       File.read(path)
     end
     """}
  ]

  describe "SHA-256 pin" do
    test "the current bytes of files.ex pass" do
      assert pin_check(read_repo_file!(@files_ex)) == :ok
    end

    test "the current bytes plus one appended line fail" do
      bytes = read_repo_file!(@files_ex) <> "# one more line\n"
      assert {:error, _message} = pin_check(bytes)
    end

    test "a one-byte change fails at the first, a middle and the last byte" do
      bytes = read_repo_file!(@files_ex)

      for index <- [0, div(byte_size(bytes), 2), byte_size(bytes) - 1] do
        copy = flip_byte(bytes, index)
        assert byte_size(copy) == byte_size(bytes)
        assert {:error, _message} = pin_check(copy), "a change of byte #{index} passes the pin"
      end
    end

    test "one removed byte fails" do
      bytes = read_repo_file!(@files_ex)
      copy = binary_part(bytes, 0, byte_size(bytes) - 1)
      assert {:error, _message} = pin_check(copy)
    end

    test "an empty file fails" do
      assert {:error, _message} = pin_check("")
    end

    test "the failure message asks for a new review and a test-author commit with the new hash" do
      bytes = read_repo_file!(@files_ex) <> "\n"
      actual = :sha256 |> :crypto.hash(bytes) |> Base.encode16(case: :lower)
      assert {:error, message} = pin_check(bytes)
      assert message =~ @files_ex
      assert message =~ actual
      assert message =~ @files_ex_sha256
      assert message =~ "new security review"
      assert message =~ "test-author commit"
      assert message =~ "new hash"
    end

    for {label, payload} <- @bypass_payloads do
      test "fails for the bypass: #{label}" do
        copy = with_payload(read_repo_file!(@files_ex), unquote(payload))
        assert {:error, _message} = pin_check(copy)
      end
    end
  end

  # AC 3 (the goal of the fix): config.ex has no direct file reads, so there is
  # nothing in it that needs an ignore.
  describe "lib/mqtt_lens/config.ex" do
    test "does not call File.read/1 or File.dir?/1 directly" do
      source = read_repo_file!(@config_ex)

      {_, direct} =
        source
        |> Code.string_to_quoted!()
        |> Macro.prewalk([], fn
          {{:., _, [{:__aliases__, _, [:File]}, fun]}, _, _} = node, found ->
            {node, [fun | found]}

          node, found ->
            {node, found}
        end)

      assert direct == [], "config.ex calls File.#{inspect(Enum.uniq(direct))} directly"
    end
  end

  # ---------------------------------------------------------------------------
  # Self-test of the checker, so the files.ex test cannot pass by accident.
  # ---------------------------------------------------------------------------

  # The permitted module that the "flags ..." sources start from. Each source has
  # one change, and its test asserts the full list of violations. So a source
  # cannot pass for a different reason.
  @base "def read(p), do: File.stat(p)"
  @open_base "def read(p), do: File.open(p, [:read, :binary], &IO.binread(&1, 1_048_577))"
  @read_in_base @base <> "\ndef read_in(dir, name), do: read(Path.join(dir, name))"

  describe "checker" do
    test "accepts a minimal file-read module" do
      source =
        module_source("""
          @moduledoc "File reads for MqttLens.Config."

          @doc "Read a file."
          @spec read(Path.t()) :: {:ok, binary()} | {:error, File.posix()}
          def read(path) do
            case File.stat(path) do
              {:ok, %{type: :regular}} -> read_limited(path)
              {:error, reason} -> {:error, reason}
            end
          end

          @spec read_in(Path.t(), String.t()) :: {:ok, binary()} | {:error, File.posix()}
          def read_in(dir, name), do: read(Path.join(dir, name))

          @spec dir?(Path.t()) :: boolean()
          def dir?(path), do: File.dir?(path)

          defp read_limited(path),
            do: path |> File.open([:read, :binary], &IO.binread(&1, 1_048_577))
        """)

      assert violations(source) == []
    end

    for {label, code} <- [
          {"File.stat/1", @base},
          {"File.open/3", @open_base},
          {"read_in/2", @read_in_base}
        ] do
      test "accepts the base source of the flags tests: #{label}" do
        assert violations(module_source(unquote(code))) == []
      end
    end

    for {label, code, expected} <- [
          {"System.cmd", "def read(p), do: {System.cmd(\"sh\", [p]), File.stat(p)}",
           ["remote call System.cmd/2 is not allowed"]},
          {"Code.eval_string", "def read(p), do: {Code.eval_string(p), File.stat(p)}",
           ["remote call Code.eval_string/1 is not allowed"]},
          {"erlang module", "def read(p), do: {:os.cmd(~c\"id\"), File.stat(p)}",
           ["remote call :os.cmd/1 is not allowed"]},
          {"File.write", "def read(p), do: {File.write(p, \"x\"), File.stat(p)}",
           ["remote call File.write/2 is not allowed"]},
          {"File.read", "def read(p), do: {File.read(p), File.stat(p)}",
           ["remote call File.read/1 is not allowed"]},
          {"File.read in a pipe", "def read(p), do: {p |> File.read(), File.stat(p)}",
           ["remote call File.read/1 is not allowed"]},
          {"File.read as the only file call", "def read(p), do: File.read(p)",
           ["remote call File.read/1 is not allowed", "function read/1 " <> @no_file_call]},
          {"File.read!", "def read(p), do: {File.read!(p), File.stat(p)}",
           ["remote call File.read!/1 is not allowed"]},
          {"File.stat/2", "def read(p), do: {File.stat(p, []), File.stat(p)}",
           ["remote call File.stat/2 is not allowed"]},
          {"Elixir.File alias", "def read(p), do: {Elixir.File.stat(p), File.stat(p)}",
           ["remote call Elixir.File.stat/1 is not allowed"]},
          {"Kernel remote", "def read(p), do: {Kernel.apply(System, :cmd, []), File.stat(p)}",
           ["remote call Kernel.apply/3 is not allowed"]},
          {"local apply", "def read(p), do: {apply(System, :cmd, [p]), File.stat(p)}",
           ["local call apply is not allowed: apply(System, :cmd, [p])"]},
          {"import", "import System\n" <> @base,
           ["local call import is not allowed: import System"]},
          {"alias", "alias System, as: S\n" <> @base,
           ["local call alias is not allowed: alias System, as: S"]},
          {"capture", "def read(p), do: {&System.cmd/2, File.stat(p)}",
           [@no_capture <> "&System.cmd/2"]},
          {"capture on a variable", "def read(m, p), do: {&m.cmd/2, File.stat(p)}",
           [@no_capture <> "&m.cmd/2"]},
          {"capture of File.stat/1", "def read(p), do: {&File.stat/1, File.stat(p)}",
           [@no_capture <> "&File.stat/1"]},
          {"capture of File.open/3", "def read(p), do: {&File.open/3, File.stat(p)}",
           [@no_capture <> "&File.open/3"]},
          {"capture of IO.binread/2", "def read(p), do: {&IO.binread/2, File.stat(p)}",
           [@no_capture <> "&IO.binread/2"]},
          {"pipe", "def read(p), do: {p |> System.cmd([]), File.stat(p)}",
           ["remote call System.cmd/2 is not allowed"]},
          {"variable module", "def read(m, p), do: {m.cmd(p), File.stat(p)}",
           ["remote call m.cmd/1 is not allowed"]},
          {"anonymous call", "def read(f, p), do: {f.(p), File.stat(p)}",
           ["dynamic call is not allowed: f.(p)"]},
          {"interpolation", "def read(p), do: File.stat(\"\#{p}\")",
           ["remote call Kernel.to_string/1 is not allowed"]},
          {"attribute eval", "@x System.cmd(\"id\", [])\n" <> @base,
           ["module attribute @x is not allowed"]},
          {"on_load", "@on_load :read\ndef read, do: File.stat(\"x\")",
           ["module attribute @on_load is not allowed"]},
          {"spec call", "@spec read(System.cmd(1)) :: term()\n" <> @base,
           ["remote call with arguments in @spec: System.cmd(1)"]},
          {"guard call", "def read(p) when :erlang.halt() == p, do: File.stat(p)",
           ["remote call :erlang.halt/0 is not allowed"]},
          {"defmacro", "defmacro m(x), do: x\n" <> @base,
           ["local call defmacro is not allowed: defmacro m(x) do\n  x\nend"]},
          {"nested module", "defmodule X do\nend\n" <> @base,
           ["local call defmodule is not allowed: defmodule X do\nend"]},
          {"extra function", @base <> "\ndef parse(x), do: x",
           ["function parse/1 " <> @no_file_call]},
          {"extra private function", @base <> "\ndefp helper(x), do: x",
           ["function helper/1 " <> @no_file_call]},
          {"too many functions",
           "def a(p), do: File.stat(p)\ndef b(p), do: File.stat(p)\n" <>
             "def c(p), do: File.stat(p)\ndef d(p), do: File.dir?(p)\n" <>
             "defp e(p), do: File.stat(p)", ["defines 5 functions (max 4)"]}
        ] do
      test "flags #{label}" do
        assert violations(module_source(unquote(code))) == unquote(expected)
      end
    end

    # File.open/3 is read only: any other mode list is a violation.
    for {label, modes} <- [
          {"write", "[:write]"},
          {"read and write", "[:read, :binary, :write]"},
          {"append", "[:read, :binary, :append]"},
          {"exclusive", "[:read, :binary, :exclusive]"},
          {"raw", "[:read, :binary, :raw]"},
          {"no", "[]"}
        ] do
      test "flags File.open/3 with #{label} modes" do
        code = String.replace(@open_base, "[:read, :binary]", unquote(modes))
        assert code != @open_base
        assert violations(module_source(code)) == [@bad_modes <> unquote(modes)]
      end
    end

    test "flags File.open/3 with a mode list from a variable" do
      code = "def read(p, modes), do: File.open(p, modes, &IO.binread(&1, 1_048_577))"
      assert violations(module_source(code)) == [@bad_modes <> "modes"]
    end

    test "flags File.open/3 in a pipe with write modes" do
      code = "def read(p), do: p |> File.open([:write], &IO.binread(&1, 1_048_577))"
      assert violations(module_source(code)) == [@bad_modes <> "[:write]"]
    end

    test "flags a remote call in the mode list of File.open/3" do
      code = "def read(p), do: File.open(p, System.argv(), &IO.binread(&1, 1_048_577))"

      assert violations(module_source(code)) ==
               [@bad_modes <> "System.argv()", "remote call System.argv/0 is not allowed"]
    end

    # File.open/3 reads at most 1 MiB and one byte: any other function is a
    # violation, and also each remote call in it.
    for {label, fun, shown, calls} <- [
          {"a larger limit", "&IO.binread(&1, 1_048_578)", "&IO.binread(&1, 1_048_578)",
           ["IO.binread/2"]},
          {"a smaller limit", "&IO.binread(&1, 1_048_576)", "&IO.binread(&1, 1_048_576)",
           ["IO.binread/2"]},
          {"no limit", "&IO.binread(&1, :eof)", "&IO.binread(&1, :eof)", ["IO.binread/2"]},
          {"a different function", "&IO.binwrite(&1, \"x\")", "&IO.binwrite(&1, \"x\")",
           ["IO.binwrite/2"]},
          {"an anonymous function", "fn f -> IO.binread(f, 1_048_577) end",
           "fn f -> IO.binread(f, 1_048_577) end", ["IO.binread/2"]},
          {"a local capture", "&read/1", "&read/1", []}
        ] do
      test "flags File.open/3 with #{label}" do
        code = String.replace(@open_base, "&IO.binread(&1, 1_048_577)", unquote(fun))
        assert code != @open_base

        assert violations(module_source(code)) ==
                 [
                   @bad_function <> unquote(shown)
                   | Enum.map(unquote(calls), &"remote call #{&1} is not allowed")
                 ]
      end
    end

    test "flags File.open/3 with a function from a variable" do
      code = "def read(p, fun), do: File.open(p, [:read, :binary], fun)"
      assert violations(module_source(code)) == [@bad_function <> "fun"]
    end

    for {label, call, mfa} <- [
          {"File.open/1", "File.open(p)", "File.open/1"},
          {"File.open/2", "File.open(p, [:read, :binary])", "File.open/2"},
          {"File.open/2 with a function", "File.open(p, & &1)", "File.open/2"},
          {"IO.binread/2 outside of File.open/3", "IO.binread(p, 1_048_577)", "IO.binread/2"},
          {"IO.binread/1", "IO.binread(p)", "IO.binread/1"}
        ] do
      test "flags #{label}" do
        code = "def read(p), do: {#{unquote(call)}, File.stat(p)}"
        assert violations(module_source(code)) == ["remote call #{unquote(mfa)} is not allowed"]
      end
    end

    test "flags the limited read as a function that is not in File.open/3" do
      code = "def read(p), do: {&IO.binread(&1, 1_048_577), File.stat(p)}"
      assert violations(module_source(code)) == ["remote call IO.binread/2 is not allowed"]
    end

    # The exception for read_in/2 is for one exact form only.
    for {label, function, name} <- [
          {"read_in/2 that does not call read/1",
           "def read_in(dir, name), do: Path.join(dir, name)", "read_in/2"},
          {"read_in/2 with no Path.join/2", "def read_in(_dir, name), do: read(name)",
           "read_in/2"},
          {"read_in/2 with a different path",
           "def read_in(dir, _name), do: read(Path.join(dir, \"x\"))", "read_in/2"},
          {"read_in/2 with one more expression",
           "def read_in(dir, name) do\n  parse(name)\n  read(Path.join(dir, name))\nend",
           "read_in/2"},
          {"read_in/2 with a second clause",
           "def read_in(dir, name), do: read(Path.join(dir, name))\n" <>
             "def read_in(dir, name), do: {dir, name}", "read_in/2"},
          {"read_in/2 with a guard",
           "def read_in(dir, name) when dir != name, do: read(Path.join(dir, name))",
           "read_in/2"},
          {"a private read_in/2", "defp read_in(dir, name), do: read(Path.join(dir, name))",
           "read_in/2"},
          {"a different function with the body of read_in/2",
           "def read_all(dir, name), do: read(Path.join(dir, name))", "read_all/2"}
        ] do
      test "flags #{label}" do
        code = @base <> "\n" <> unquote(function)
        assert violations(module_source(code)) == ["function #{unquote(name)} " <> @no_file_call]
      end
    end

    test "flags a wrong module name" do
      source = "defmodule MqttLens.Config.Other do\n#{@base}\nend\n"

      assert [
               "top level must be exactly `defmodule MqttLens.Config.Files`, " <>
                 "got: defmodule MqttLens.Config.Other do" <> _
             ] = violations(source)
    end

    test "flags top-level code outside the module" do
      source = module_source(@base) <> "System.cmd(\"id\", [])\n"

      assert ["top level must be exactly `defmodule MqttLens.Config.Files`, got: " <> _] =
               violations(source)
    end
  end
end
