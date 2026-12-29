defmodule MqttLens.Config.Startup do
  @moduledoc """
  Runs the five config loaders for prod `config/runtime.exs` and reports their
  errors together.

  The order is `MqttLens.Config`, `MqttLens.Config.Oidc`,
  `MqttLens.Config.Broker`, `MqttLens.Config.Publish` and
  `MqttLens.Config.Limits`. On any problem it
  raises one `MqttLens.Config.Error` with each error one time.

  Spec: architecture/deployment.md#configuration-and-secrets.
  """

  alias MqttLens.Config
  alias MqttLens.Config.Broker
  alias MqttLens.Config.Error
  alias MqttLens.Config.Limits
  alias MqttLens.Config.Oidc
  alias MqttLens.Config.Publish

  @header "invalid configuration:\n  - "
  @separator "\n  - "
  @no_host "redirect URI: the endpoint url has no host"

  @doc """
  Load all parts. Return a map with `:app`, `:endpoint_url`, `:oidc`, `:broker`,
  `:publish` and `:limits`.
  """
  @spec load!(map(), Path.t()) :: map()
  def load!(settings, secrets_dir) do
    app = attempt(fn -> Config.load!(settings, secrets_dir) end)
    endpoint_url = [host: public_host(app, settings), port: 443, scheme: "https"]

    results = [
      app: app,
      oidc: attempt(fn -> Oidc.load!(settings, endpoint_url) end),
      broker: attempt(fn -> Broker.load!(settings, secrets_dir) end),
      publish: attempt(fn -> Publish.load!(settings, secrets_dir) end),
      limits: attempt(fn -> Limits.load!(settings) end)
    ]

    case errors(results) do
      [] ->
        loaded = Map.new(results, fn {part, {:ok, value}} -> {part, value} end)
        Map.put(loaded, :endpoint_url, endpoint_url)

      errors ->
        raise Error, @header <> Enum.join(errors, @separator)
    end
  end

  # Without a result of the first loader, the redirect URI uses the setting.
  defp public_host({:ok, app_config}, _settings), do: app_config.public_host
  defp public_host({:error, _}, settings), do: settings["public_host"]

  defp attempt(loader) do
    {:ok, loader.()}
  rescue
    error in Error -> {:error, split(Exception.message(error))}
  end

  defp split(@header <> errors), do: String.split(errors, @separator)
  defp split(message), do: [message]

  defp errors(results) do
    all = for {_part, {:error, errors}} <- results, error <- errors, do: error

    # A missing host is an error of `public_host`, which `MqttLens.Config`
    # reports. It is not reported a second time for the redirect URI.
    all =
      case results[:app] do
        {:error, _} -> List.delete(all, @no_host)
        {:ok, _} -> all
      end

    Enum.uniq(all)
  end
end
