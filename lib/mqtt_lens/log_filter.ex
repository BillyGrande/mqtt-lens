defmodule MqttLens.LogFilter do
  @moduledoc """
  The global primary logger filter for crash reports and emqtt log events (T17).

  The application adds the filter with `install/0`. `:logger.add_primary_filter/2` puts it
  first in the list, so it runs before the Elixir `:logger_translator` and sees the unformatted
  `{:report, map}` messages.

    * A log event whose `mfa` module name starts with `emqtt` keeps the `msg` text (and other
      atom or number values). The values of `data`, `reason`, `stacktrace` and all other keys
      become `:redacted`.
    * OTP crash reports of all processes (`{:gen_server, :terminate}`,
      `{:gen_statem, :terminate}`, `{:proc_lib, :crash}`, and supervisor reports): each stack
      frame has the arity in place of the args; the reason stays only if it is an atom; an
      exception becomes its module; any other reason becomes `:redacted`. The last message,
      the state, the queue and the process dictionary are removed. The module names in the
      stack frames stay, so the crash stays visible.
    * The location of a stack frame keeps only known values: a printable `:file`, an integer
      `:line` and the atom `:module` of `:error_info`. All other keys are removed, also the
      `cause` of a failed binary construction, which holds the bad value. A frame of an
      unknown shape becomes `:redacted`.
    * All other log events are not changed (`:ignore`).

  The filter never raises: an event of an unknown shape is not changed, or it is dropped when
  the rewrite fails. An unknown shape of a stack frame or of its location does not drop the
  crash report: only the unknown value is removed.

  Spec: architecture/observability.md ("Crash reports and library log events (T17)"), owner
  decision ml-mna.3.6.
  """

  @filter_id :mqtt_lens_log_filter

  @doc """
  Add the filter as a primary logger filter. It is added only one time: a second call (for
  example after a restart of the application) changes nothing.
  """
  @spec install() :: :ok
  def install do
    case :logger.add_primary_filter(@filter_id, {&__MODULE__.filter/2, []}) do
      :ok -> :ok
      {:error, {:already_exist, @filter_id}} -> :ok
    end
  end

  @doc "The logger filter function. See the moduledoc."
  @spec filter(:logger.log_event(), term()) :: :logger.filter_return()
  def filter(event, _arg) do
    rewrite(event)
  rescue
    _ -> :stop
  catch
    _, _ -> :stop
  end

  # --- dispatch -------------------------------------------------------------

  defp rewrite(%{msg: {:report, %{label: label} = report}} = event) do
    case rewrite_labeled(label, report) do
      :ignore -> rewrite_emqtt(event)
      new -> %{event | msg: {:report, new}}
    end
  end

  defp rewrite(event), do: rewrite_emqtt(event)

  # --- OTP crash reports ----------------------------------------------------

  defp rewrite_labeled({:gen_server, :terminate}, report) do
    report
    |> Map.update(:reason, :redacted, &exit_reason/1)
    |> put_if_key(:last_message, :redacted)
    |> put_if_key(:state, :redacted)
    |> put_if_key(:log, [])
    |> Map.update(:client_info, :undefined, &client_info/1)
  end

  defp rewrite_labeled({:gen_statem, :terminate}, report) do
    report
    |> Map.update(:reason, :redacted, &statem_reason/1)
    |> put_if_key(:queue, [])
    |> put_if_key(:postponed, [])
    |> put_if_key(:state, :redacted)
    |> put_if_key(:timeouts, {0, []})
    |> put_if_key(:log, [])
    |> Map.update(:client_info, :undefined, &client_info/1)
  end

  defp rewrite_labeled({:gen_event, :terminate}, report) do
    report
    |> Map.update(:reason, :redacted, &exit_reason/1)
    |> put_if_key(:last_message, :redacted)
    |> put_if_key(:state, :redacted)
  end

  defp rewrite_labeled({:proc_lib, :crash}, %{report: [own, linked]} = report)
       when is_list(own) and is_list(linked) do
    %{report | report: [process_info(own), Enum.map(linked, &neighbour/1)]}
  end

  defp rewrite_labeled({:proc_lib, :crash}, _report),
    do: %{label: {:proc_lib, :crash}, report: []}

  defp rewrite_labeled({:supervisor, _}, %{report: [_ | _] = info} = report) do
    info =
      Enum.map(info, fn
        {:reason, why} -> {:reason, exit_reason(why)}
        other -> other
      end)

    %{report | report: info}
  end

  defp rewrite_labeled({:supervisor, _}, _report), do: :ignore

  defp rewrite_labeled(_label, _report), do: :ignore

  defp put_if_key(map, key, value) do
    if Map.has_key?(map, key), do: Map.put(map, key, value), else: map
  end

  defp process_info(info) do
    Enum.map(info, fn
      {:initial_call, mfa} ->
        {:initial_call, frame_mfa(mfa)}

      {:error_info, {class, why, stack}} when class in [:error, :exit, :throw] ->
        {:error_info, {class, reason(why), stack(stack)}}

      {:error_info, _} ->
        {:error_info, {:error, :redacted, []}}

      {:dictionary, dict} ->
        {:dictionary, dictionary(dict)}

      {:messages, _} ->
        {:messages, []}

      {:current_stacktrace, stack} ->
        {:current_stacktrace, stack(stack)}

      {:process_label, _} ->
        {:process_label, :redacted}

      {key, value} ->
        {key, value}

      _other ->
        :redacted
    end)
  end

  # Keep only the logger and process keys of the process dictionary.
  @dictionary_keys [:logger_enabled, :"$callers", :"$ancestors", :"$initial_call"]

  defp dictionary(dict) when is_list(dict) do
    for {key, _value} = item <- dict, key in @dictionary_keys, do: item
  end

  defp dictionary(_dict), do: []

  defp neighbour({:neighbour, info}) when is_list(info), do: {:neighbour, process_info(info)}
  defp neighbour(_other), do: {:neighbour, []}

  defp client_info({from, {name, stack}}), do: {from, {name, stack(stack)}}
  defp client_info({_from, atom} = info) when is_atom(atom), do: info
  defp client_info(_other), do: :undefined

  # gen_server: {reason, stacktrace} or a plain exit reason.
  defp exit_reason({why, [_ | _] = stack}) when is_list(stack) do
    if stacktrace?(stack), do: {reason(why), stack(stack)}, else: reason({why, stack})
  end

  defp exit_reason(why), do: reason(why)

  # gen_statem: {class, reason, stacktrace}; the test shape {reason, stacktrace} too.
  defp statem_reason({class, why, stack}) when class in [:error, :exit, :throw],
    do: {class, reason(why), stack(stack)}

  defp statem_reason(other), do: exit_reason(other)

  defp reason(why) when is_atom(why), do: why
  defp reason(%{__exception__: true, __struct__: module}) when is_atom(module), do: module
  defp reason({:shutdown, why}) when is_atom(why), do: {:shutdown, why}
  defp reason(_why), do: :redacted

  defp stacktrace?(stack), do: proper_list?(stack) and Enum.all?(stack, &frame?/1)

  defp frame?({_m, _f, _a, _loc}), do: true
  defp frame?({_fun, _a, _loc}), do: true
  defp frame?(_other), do: false

  defp stack(stack) when is_list(stack) do
    if proper_list?(stack), do: Enum.map(stack, &frame/1), else: []
  end

  defp stack(_other), do: []

  defp proper_list?([]), do: true
  defp proper_list?([_ | tail]), do: proper_list?(tail)
  defp proper_list?(_other), do: false

  # Allow-list: only the known parts of a frame and of its location go into the report.
  defp frame({m, f, args, loc}) when is_atom(m) and is_atom(f) do
    case arity(args) do
      :unknown -> :redacted
      arity -> {m, f, arity, location(loc)}
    end
  end

  defp frame({fun, args, loc}) when is_function(fun) do
    case arity(args) do
      :unknown -> :redacted
      arity -> {fun, arity, location(loc)}
    end
  end

  defp frame(_other), do: :redacted

  defp frame_mfa({m, f, args}) when is_atom(m) and is_atom(f) do
    case arity(args) do
      :unknown -> :redacted
      arity -> {m, f, arity}
    end
  end

  defp frame_mfa(_other), do: :redacted

  # The args of a frame, or their number.
  defp arity(arity) when is_integer(arity) and arity >= 0, do: arity

  defp arity(args) do
    if proper_list?(args), do: length(args), else: :unknown
  end

  defp location(location) do
    if proper_list?(location), do: Enum.flat_map(location, &location_entry/1), else: []
  end

  defp location_entry({:file, file}) do
    if :io_lib.printable_unicode_list(file), do: [file: file], else: []
  end

  defp location_entry({:line, line}) when is_integer(line), do: [line: line]

  # The Elixir translator needs the module. The cause holds the bad value.
  defp location_entry({:error_info, %{module: module}}) when is_atom(module),
    do: [error_info: %{module: module}]

  defp location_entry(_other), do: []

  # --- emqtt log events -----------------------------------------------------

  defp rewrite_emqtt(%{meta: %{mfa: {module, _f, _a}}} = event) when is_atom(module) do
    if emqtt?(module), do: emqtt_event(event), else: :ignore
  end

  defp rewrite_emqtt(_event), do: :ignore

  defp emqtt?(module), do: module |> Atom.to_string() |> String.starts_with?("emqtt")

  defp emqtt_event(%{msg: {:report, report}} = event) when is_map(report) do
    %{event | msg: {:report, Map.new(report, &emqtt_field/1)}}
  end

  defp emqtt_event(%{msg: {:report, report}} = event) when is_list(report) do
    %{event | msg: {:report, Enum.map(report, &emqtt_field/1)}}
  end

  defp emqtt_event(%{msg: {:string, _}} = event), do: event

  # A format with args: the args may hold any value. Keep only the format text.
  defp emqtt_event(%{msg: {format, args}} = event) when is_list(args) do
    %{event | msg: {:string, "emqtt event (values removed): " <> format_text(format)}}
  end

  defp emqtt_event(_event), do: :stop

  defp format_text(format) when is_binary(format), do: format
  defp format_text(format) when is_list(format), do: List.to_string(format)
  defp format_text(_format), do: ""

  defp emqtt_field({:msg, value}) when is_binary(value) or is_atom(value), do: {:msg, value}

  # emqtt is Erlang code: its msg text is a charlist.
  defp emqtt_field({:msg, value}) when is_list(value) do
    if List.ascii_printable?(value), do: {:msg, List.to_string(value)}, else: {:msg, :redacted}
  end

  defp emqtt_field({:clientid, value}) when is_binary(value), do: {:clientid, value}
  defp emqtt_field({key, value}) when is_atom(value) or is_number(value), do: {key, value}
  defp emqtt_field({key, _value}), do: {key, :redacted}
  defp emqtt_field(_other), do: {:redacted, :redacted}
end
