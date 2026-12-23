defmodule MqttLens.HelmChartTest do
  # Contract of the Helm chart deploy/helm/mqtt-lens, scripts/ci/chart.sh, `make chart` and
  # .github/workflows/chart.yml (ml-627.2).
  # Specs: architecture/deployment.md, architecture/threat-model.md (T14, T15, T16, T17).
  #
  # The tests run `helm template` (helm 3 or 4). It needs no cluster, and KUBECONFIG names a
  # file that does not exist. The rendered objects are compared, not the template text.
  #
  # Values that the tests use (the task fixes the first five, this file fixes the others):
  #   image.repository, image.tag, image.digest
  #   existingSecret                     required, name of the Secret of the user
  #   config                             required, text of mqtt-lens.toml
  #   resources                          a Kubernetes resources object, with defaults
  #   nodeSelector, tolerations          as in a pod spec, empty by default
  #   imagePullSecrets                   as in a pod spec ([{name: x}]), empty by default
  #   networkPolicy.enabled              boolean, default true
  #   networkPolicy.proxyNamespace       required when enabled, a namespace name
  #   networkPolicy.monitoringNamespace  required when enabled, a namespace name
  #   networkPolicy.egress.broker        required when enabled, a list of {to, ports}
  #   networkPolicy.egress.oidc          required when enabled, a list of {to, ports}: the
  #                                      issuer origin and each other back-channel origin
  #   httpRoute.enabled, .host, .parentRefs
  #   ingress.enabled, .host, .className
  # In {to, ports}, `to` is a list of NetworkPolicyPeer objects and `ports` is a list of TCP
  # port numbers. Neither has a default: an empty list means "all" in a NetworkPolicy.
  # Example values: deploy/helm/mqtt-lens/ci/{default,httproute,ingress}-values.yaml. The
  # default file has only the required values. scripts/ci/publish-chart.sh also uses it.
  use ExUnit.Case, async: true

  alias MqttLens.Config

  @root Path.expand("../..", __DIR__)
  @chart Path.join(@root, "deploy/helm/mqtt-lens")
  @script Path.join(@root, "scripts/ci/chart.sh")
  @workflow Path.join(@root, ".github/workflows/chart.yml")
  @image_secrets Path.join(@root, "test/support/image/secrets")

  @repository "ghcr.io/billygrande/mqtt-lens"
  @digest "sha256:" <> String.duplicate("ab", 32)
  @config_marker "config-marker-7f3a"
  @examples ["default", "httproute", "ingress"]
  @namespace_label "kubernetes.io/metadata.name"

  # A text with characters that a template or a YAML writer can break.
  @config """
  # #{@config_marker} {{ .Release.Name }} $HOME 'single' "double" : | >
  public_host = "mqtt-lens.example.com"
  check_origin = ["https://mqtt-lens.example.com"]

  [broker]
  host = "broker.example.com"
  username = "mqtt-lens"
  """

  @clean_env [
    {"GIT_CONFIG_GLOBAL", "/dev/null"},
    {"GIT_CONFIG_NOSYSTEM", "1"},
    {"GIT_DIR", nil},
    {"GIT_WORK_TREE", nil},
    {"GIT_INDEX_FILE", nil},
    {"MAKEFLAGS", nil},
    {"MFLAGS", nil},
    {"MAKELEVEL", nil}
  ]

  setup_all do
    # yaml_elixir comes with mix_audit, which has runtime: false.
    {:ok, _} = Application.ensure_all_started(:yaml_elixir)
    :ok
  end

  setup do
    dir = Path.join(System.tmp_dir!(), "helm-chart-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf!(dir) end)
    {:ok, dir: dir}
  end

  # --- values ----------------------------------------------------------------------

  defp values do
    %{
      "existingSecret" => "demo-secrets",
      "config" => @config,
      "networkPolicy" => %{
        "proxyNamespace" => "proxy-ns",
        "monitoringNamespace" => "monitoring-ns",
        "egress" => %{
          "broker" => [%{"to" => [ip_block("192.0.2.10/32")], "ports" => [8883]}],
          "oidc" => [
            %{"to" => [ip_block("198.51.100.0/24")], "ports" => [443]},
            %{"to" => [namespace_peer("idp-ns")], "ports" => [8443]}
          ]
        }
      }
    }
  end

  defp with_http_route(values, extra \\ %{}) do
    route = %{
      "enabled" => true,
      "host" => "mqtt-lens.example.com",
      "parentRefs" => [parent_ref()]
    }

    Map.put(values, "httpRoute", Map.merge(route, extra))
  end

  # A Gateway in another namespace, and one listener of it (criterion 12).
  defp parent_ref,
    do: %{"name" => "public-gateway", "namespace" => "proxy-ns", "sectionName" => "https"}

  defp with_ingress(values) do
    ingress = %{
      "enabled" => true,
      "host" => "mqtt-lens.example.com",
      "className" => "example-class"
    }

    Map.put(values, "ingress", ingress)
  end

  defp ip_block(cidr), do: %{"ipBlock" => %{"cidr" => cidr}}

  defp namespace_peer(name),
    do: %{"namespaceSelector" => %{"matchLabels" => %{@namespace_label => name}}}

  defp pod_peer(namespace, app),
    do:
      Map.put(namespace_peer(namespace), "podSelector", %{
        "matchLabels" => %{"app.kubernetes.io/name" => app}
      })

  # put_in/3 that also makes the maps on the path.
  defp put_path(map, [key], value), do: Map.put(map, key, value)

  defp put_path(map, [key | rest], value),
    do: Map.put(map, key, put_path(Map.get(map, key) || %{}, rest, value))

  # --- helm --------------------------------------------------------------------------

  defp helm_env(dir) do
    homes =
      for name <- ["CACHE", "CONFIG", "DATA"] do
        {"HELM_#{name}_HOME", Path.join(dir, "helm-#{String.downcase(name)}")}
      end

    unset = for name <- ["HELM_KUBECONTEXT", "HELM_NAMESPACE", "HELM_PLUGINS"], do: {name, nil}
    [{"KUBECONFIG", Path.join(dir, "no-kubeconfig")}] ++ homes ++ unset
  end

  # Returns {stdout, stderr, exit code}.
  defp template(dir, values_file, chart) do
    assert File.regular?(Path.join(chart, "Chart.yaml")),
           "deploy/helm/mqtt-lens/Chart.yaml does not exist"

    assert System.find_executable("helm"), "helm is not installed (helm 3 or 4 is necessary)"

    err = Path.join(dir, "stderr-#{System.unique_integer([:positive])}")
    args = ["template", "demo", chart, "--namespace", "demo-ns", "--values", values_file]
    sh = ["-c", ~S(err="$1"; shift; exec helm "$@" 2>"$err"), "sh", err | args]
    {out, code} = System.cmd("sh", sh, env: helm_env(dir))
    {out, File.read!(err), code}
  end

  defp render_file(dir, file, chart \\ @chart) do
    {out, err, code} = template(dir, file, chart)
    assert code == 0, "helm template failed: #{err}"

    out
    |> YamlElixir.read_all_from_string!()
    |> Enum.filter(&(is_map(&1) and is_binary(&1["kind"])))
  end

  # JSON is YAML, so it is a correct values file.
  defp write_values(dir, values) do
    file = Path.join(dir, "values-#{System.unique_integer([:positive])}.yaml")
    File.write!(file, JSON.encode!(values))
    file
  end

  defp render(dir, values), do: render_file(dir, write_values(dir, values))

  # The render fails, the message names the value, and the same values without the fault
  # render. So the failure comes from the fault.
  defp refused(dir, bad, name, good \\ values()) do
    render(dir, good)
    {_out, err, code} = template(dir, write_values(dir, bad), @chart)
    assert code != 0, "helm template accepted the bad value of #{name}"
    assert err =~ name, "the message does not name #{name}: #{err}"
    err
  end

  # --- readers of the rendered objects ------------------------------------------------

  defp kind(docs, kind), do: Enum.filter(docs, &(&1["kind"] == kind))

  defp one(docs, kind) do
    found = kind(docs, kind)
    assert length(found) == 1, "#{length(found)} objects of kind #{kind}, not 1"
    hd(found)
  end

  defp deployment(docs), do: one(docs, "Deployment")
  defp pod(docs), do: deployment(docs)["spec"]["template"]["spec"]
  defp pod_labels(docs), do: deployment(docs)["spec"]["template"]["metadata"]["labels"]

  defp containers(docs), do: pod(docs)["containers"] ++ (pod(docs)["initContainers"] || [])

  defp app(docs) do
    assert [container] = pod(docs)["containers"]
    container
  end

  defp env(docs), do: Map.new(app(docs)["env"] || [], &{&1["name"], &1["value"]})

  # A port of the pod: a number, or the name of a container port.
  defp pod_port(_docs, port) when is_integer(port), do: port

  defp pod_port(docs, name) when is_binary(name) do
    ports = Map.new(app(docs)["ports"] || [], &{&1["name"], &1["containerPort"]})
    assert Map.has_key?(ports, name), "the container has no port with the name #{name}"
    ports[name]
  end

  defp selects_pod?(docs, labels) do
    is_map(labels) and labels != %{} and
      Enum.all?(labels, fn {key, value} -> pod_labels(docs)[key] == value end)
  end

  # The pod ports behind a Service.
  defp service_targets(docs, service) do
    for port <- service["spec"]["ports"] do
      pod_port(docs, port["targetPort"] || port["port"])
    end
  end

  # The pod port behind a backend of a route: the name and the port of a Service.
  defp backend_target(docs, name, port) do
    service = Enum.find(kind(docs, "Service"), &(&1["metadata"]["name"] == name))
    assert service, "the route goes to a Service that is not in the chart: #{name}"
    found = Enum.find(service["spec"]["ports"], &(port in [&1["port"], &1["name"]]))
    assert found, "the Service #{name} has no port #{inspect(port)}"
    pod_port(docs, found["targetPort"] || found["port"])
  end

  defp mount(docs, path) do
    mount = Enum.find(app(docs)["volumeMounts"] || [], &(&1["mountPath"] == path))
    assert mount, "the container has no mount at #{path}"
    {mount, Enum.find(pod(docs)["volumes"], &(&1["name"] == mount["name"]))}
  end

  defp policies(docs) do
    policies = kind(docs, "NetworkPolicy")
    assert policies != [], "the chart renders no NetworkPolicy"

    for policy <- policies do
      assert selects_pod?(docs, policy["spec"]["podSelector"]["matchLabels"]),
             "the NetworkPolicy does not select the pod"
    end

    policies
  end

  # Each {peer, port, protocol} that the policies allow. An empty peer list or an empty port
  # list means "all" in Kubernetes, so it is refused.
  defp allowed(docs, direction, peer_key) do
    for policy <- policies(docs), rule <- policy["spec"][direction] || [] do
      peers = rule[peer_key] || []
      ports = rule["ports"] || []
      assert peers != [], "a rule with no #{peer_key} allows each address: #{inspect(rule)}"
      assert ports != [], "a rule with no ports allows each port: #{inspect(rule)}"
      for peer <- peers, port <- ports, do: way(docs, peer_key, peer, port)
    end
    |> List.flatten()
  end

  defp way(docs, peer_key, peer, port) do
    assert peer != %{}, "an empty peer allows each address"
    refute Map.has_key?(port, "endPort"), "a range of ports: #{inspect(port)}"
    assert port["port"], "a port with no number allows each port"
    # A named port in an ingress rule is a port of this pod.
    number = if peer_key == "from", do: pod_port(docs, port["port"]), else: port["port"]
    {peer, number, port["protocol"] || "TCP"}
  end

  # The egress ways without DNS.
  defp egress(docs) do
    docs
    |> allowed("egress", "to")
    |> Enum.reject(fn {_peer, port, _protocol} -> port == 53 end)
    |> Enum.sort()
  end

  # --- Chart.yaml and the image ----------------------------------------------------------

  describe "Chart.yaml and the image" do
    test "the name is mqtt-lens, and version = appVersion = the version of the app" do
      file = Path.join(@chart, "Chart.yaml")
      assert File.regular?(file), "deploy/helm/mqtt-lens/Chart.yaml does not exist"
      chart = YamlElixir.read_from_file!(file)
      version = Mix.Project.config()[:version]

      assert chart["name"] == "mqtt-lens"
      assert chart["apiVersion"] == "v2"
      assert chart["version"] == version
      assert chart["appVersion"] == version
    end

    test "the default image has the version of the app as tag", %{dir: dir} do
      image = app(render(dir, values()))["image"]
      assert image == "#{@repository}:#{Mix.Project.config()[:version]}"
    end

    test "image.repository and image.tag set the image", %{dir: dir} do
      image = %{"repository" => "registry.example.com/mqtt-lens", "tag" => "9.8.7"}
      docs = render(dir, Map.put(values(), "image", image))
      assert app(docs)["image"] == "registry.example.com/mqtt-lens:9.8.7"
    end

    test "image.digest wins over the tag", %{dir: dir} do
      for image <- [%{"digest" => @digest}, %{"digest" => @digest, "tag" => "9.8.7"}] do
        docs = render(dir, Map.put(values(), "image", image))
        assert app(docs)["image"] == "#{@repository}@#{@digest}"
      end
    end
  end

  # --- criterion 1 ---------------------------------------------------------------------------

  describe "Pod Security restricted (criterion 1)" do
    test "each container runs as 65532 with no privilege", %{dir: dir} do
      docs = render(dir, values())

      for container <- containers(docs) do
        own = container["securityContext"] || %{}
        # The value of the container wins over the value of the pod.
        context = Map.merge(pod(docs)["securityContext"] || %{}, own)

        assert context["runAsNonRoot"] == true
        assert context["runAsUser"] == 65_532
        assert context["runAsGroup"] == 65_532
        assert context["seccompProfile"] == %{"type" => "RuntimeDefault"}
        assert own["readOnlyRootFilesystem"] == true
        assert own["allowPrivilegeEscalation"] == false
        assert own["capabilities"] == %{"drop" => ["ALL"]}
        assert own["privileged"] in [nil, false]
      end
    end

    test "the pod has no service account token and no part of the host", %{dir: dir} do
      docs = render(dir, values())
      pod = pod(docs)

      assert pod["automountServiceAccountToken"] == false
      for key <- ["hostNetwork", "hostPID", "hostIPC"], do: assert(pod[key] in [nil, false])

      for container <- containers(docs), port <- container["ports"] || [] do
        refute Map.has_key?(port, "hostPort")
      end

      for volume <- pod["volumes"] do
        assert Map.keys(volume) -- ["name", "configMap", "secret", "emptyDir"] == [],
               "a volume of a different type: #{inspect(volume)}"
      end
    end

    # The start script of the release writes a copy of sys.config to RELEASE_TMP, because
    # the release has a config/runtime.exs. The default is /app/tmp (WORKDIR /app).
    test "the only writable path is the temporary folder of the release", %{dir: dir} do
      docs = render(dir, values())
      empty_dirs = for %{"emptyDir" => _, "name" => name} <- pod(docs)["volumes"], do: name

      writable =
        for mount <- app(docs)["volumeMounts"], mount["name"] in empty_dirs do
          mount["mountPath"]
        end

      release_tmp = env(docs)["RELEASE_TMP"] || "/app/tmp"
      inside? = &(release_tmp == &1 or String.starts_with?(release_tmp, &1 <> "/"))

      assert Enum.any?(writable, inside?),
             "RELEASE_TMP (#{release_tmp}) is not in an emptyDir: #{inspect(writable)}"

      assert writable -- ["/tmp", "/app/tmp"] == []
    end

    test "requests and limits are set", %{dir: dir} do
      for container <- containers(render(dir, values())) do
        resources = container["resources"] || %{}
        assert resources["requests"]["cpu"]
        assert resources["requests"]["memory"]
        assert resources["limits"]["memory"]
      end
    end
  end

  # --- criterion 2 ---------------------------------------------------------------------------

  describe "one replica (criterion 2)" do
    test "the Deployment has one replica and the strategy Recreate", %{dir: dir} do
      docs = render(dir, values())
      spec = deployment(docs)["spec"]

      assert spec["replicas"] == 1
      assert spec["strategy"] == %{"type" => "Recreate"}
      assert selects_pod?(docs, spec["selector"]["matchLabels"])

      for kind <- ["StatefulSet", "DaemonSet", "ReplicaSet", "HorizontalPodAutoscaler"] do
        assert kind(docs, kind) == []
      end
    end

    for key <- ["replicas", "replicaCount", "autoscaling"] do
      test "there is no value #{key}", %{dir: dir} do
        refused(dir, Map.put(values(), unquote(key), 2), unquote(key))
      end
    end
  end

  # --- criterion 3 ---------------------------------------------------------------------------

  describe "server, probes and Services (criterion 3)" do
    test "PHX_SERVER is true", %{dir: dir} do
      assert env(render(dir, values()))["PHX_SERVER"] == "true"
    end

    test "liveness uses /healthz and readiness uses /readyz on port 9090", %{dir: dir} do
      docs = render(dir, values())
      app = app(docs)

      for {probe, path} <- [{"livenessProbe", "/healthz"}, {"readinessProbe", "/readyz"}] do
        assert %{"httpGet" => get} = app[probe]
        assert get["path"] == path
        assert pod_port(docs, get["port"]) == 9090
      end

      # A startup probe on /readyz restarts the pod while the OIDC provider is down.
      if startup = app["startupProbe"], do: assert(startup["httpGet"]["path"] == "/healthz")
    end

    # /readyz calls only Oidc.ready?/0 (ml-40j.8, criterion 6).
    test "the comment about /readyz says that it checks only OIDC, not the broker" do
      comments =
        [@chart, "templates/deployment.yaml"]
        |> Path.join()
        |> File.read!()
        |> String.split("\n")
        |> Enum.chunk_by(&(&1 =~ ~r/^\s*#/))
        |> Enum.map(fn lines ->
          Enum.map_join(lines, " ", &String.replace(&1, ~r/^\s*#\s*/, ""))
        end)
        |> Enum.filter(&(&1 =~ "/readyz"))

      assert comments != [], "deployment.yaml has no comment about /readyz"

      for comment <- comments do
        assert comment =~ ~r/\bonly\b[^.]*\bOIDC\b/,
               "the comment does not say only OIDC: #{comment}"

        assert comment =~ ~r/\bnot\b[^.]*\bbroker\b/, "the comment is wrong: #{comment}"
      end
    end

    test "the ports 4000 and 9090 have a Service each, and no Service has both", %{dir: dir} do
      docs = render(dir, values())
      services = kind(docs, "Service")

      for service <- services do
        assert selects_pod?(docs, service["spec"]["selector"])
        assert (service["spec"]["type"] || "ClusterIP") == "ClusterIP"
      end

      targets = services |> Enum.map(&Enum.uniq(service_targets(docs, &1))) |> Enum.sort()
      assert targets == [[4000], [9090]]
    end
  end

  # --- criteria 4 and 11 ------------------------------------------------------------------------

  describe "NetworkPolicy (criteria 4 and 11)" do
    test "it is on by default, for ingress and for egress", %{dir: dir} do
      types =
        dir
        |> render(values())
        |> policies()
        |> Enum.flat_map(&(&1["spec"]["policyTypes"] || []))

      assert "Ingress" in types
      assert "Egress" in types
    end

    test "ingress: 4000 from the proxy, 9090 from monitoring, nothing else", %{dir: dir} do
      found = dir |> render(values()) |> allowed("ingress", "from")

      # A podSelector in the peer is permitted: it makes the rule smaller.
      ways =
        for {peer, port, protocol} <- found, do: {Map.delete(peer, "podSelector"), port, protocol}

      assert Enum.sort(ways) ==
               Enum.sort([
                 {namespace_peer("proxy-ns"), 4000, "TCP"},
                 {namespace_peer("monitoring-ns"), 9090, "TCP"}
               ])
    end

    test "egress: DNS goes only to kube-system, with TCP and UDP", %{dir: dir} do
      ways = dir |> render(values()) |> allowed("egress", "to")
      dns = for {peer, 53, protocol} <- ways, do: {peer, protocol}

      assert dns |> Enum.map(&elem(&1, 1)) |> Enum.uniq() |> Enum.sort() == ["TCP", "UDP"]

      # Port 53 to each address is a way out of the cluster (T16).
      for {peer, _protocol} <- dns do
        assert Map.delete(peer, "podSelector") == namespace_peer("kube-system")
      end
    end

    test "egress: the broker and the OIDC origins, nothing else", %{dir: dir} do
      assert egress(render(dir, values())) ==
               Enum.sort([
                 {ip_block("192.0.2.10/32"), 8883, "TCP"},
                 {ip_block("198.51.100.0/24"), 443, "TCP"},
                 {namespace_peer("idp-ns"), 8443, "TCP"}
               ])
    end

    test "egress: a selector and an ipBlock are peers, each with its ports", %{dir: dir} do
      broker = pod_peer("broker-ns", "broker")
      proxy = pod_peer("proxy-ns", "proxy")
      except = %{"ipBlock" => %{"cidr" => "192.0.2.0/24", "except" => ["192.0.2.128/25"]}}

      egress = %{
        "broker" => [
          %{"to" => [broker], "ports" => [1883, 8883]},
          %{"to" => [except], "ports" => [8884]}
        ],
        "oidc" => [
          %{"to" => [proxy], "ports" => [8443]},
          %{"to" => [ip_block("203.0.113.7/32")], "ports" => [443]}
        ]
      }

      assert egress(render(dir, put_in(values(), ["networkPolicy", "egress"], egress))) ==
               Enum.sort([
                 {broker, 1883, "TCP"},
                 {broker, 8883, "TCP"},
                 {except, 8884, "TCP"},
                 {proxy, 8443, "TCP"},
                 {ip_block("203.0.113.7/32"), 443, "TCP"}
               ])
    end

    for {path, name} <- [
          {~w(networkPolicy proxyNamespace), "proxyNamespace"},
          {~w(networkPolicy monitoringNamespace), "monitoringNamespace"},
          {~w(networkPolicy egress broker), "broker"},
          {~w(networkPolicy egress oidc), "oidc"}
        ] do
      test "the render fails with no #{Enum.join(path, ".")}", %{dir: dir} do
        {_, bad} = pop_in(values(), unquote(path))
        refused(dir, bad, unquote(name))
      end
    end

    # An empty or missing list means "all" in a NetworkPolicy.
    for name <- ["broker", "oidc"], key <- ["to", "ports"] do
      test "the render fails when a rule of #{name} has no #{key}", %{dir: dir} do
        rule = %{"to" => [ip_block("192.0.2.10/32")], "ports" => [8883]}

        for bad <- [Map.delete(rule, unquote(key)), Map.put(rule, unquote(key), [])] do
          bad = put_in(values(), ["networkPolicy", "egress", unquote(name)], [rule, bad])
          refused(dir, bad, unquote(name))
        end
      end
    end

    test "networkPolicy.enabled: false needs no other network value", %{dir: dir} do
      docs = render(dir, Map.put(values(), "networkPolicy", %{"enabled" => false}))
      assert kind(docs, "NetworkPolicy") == []
      assert deployment(docs)
    end
  end

  # --- criteria 5 and 12 ------------------------------------------------------------------------

  describe "HTTPRoute and Ingress (criteria 5 and 12)" do
    test "there is no public route by default", %{dir: dir} do
      kinds = dir |> render(values()) |> Enum.map(& &1["kind"])

      for kind <- ["HTTPRoute", "Ingress", "Gateway", "IngressRoute"] do
        refute kind in kinds, "the default render has a #{kind}"
      end
    end

    test "the HTTPRoute has the host and only a path to port 4000", %{dir: dir} do
      docs = render(dir, with_http_route(values()))
      spec = one(docs, "HTTPRoute")["spec"]
      assert kind(docs, "Ingress") == []

      assert spec["hostnames"] == ["mqtt-lens.example.com"]
      assert [_ | _] = spec["rules"]

      for rule <- spec["rules"] do
        assert [_ | _] = rule["backendRefs"]

        for backend <- rule["backendRefs"] do
          assert backend_target(docs, backend["name"], backend["port"]) == 4000
        end
      end
    end

    test "parentRefs accepts name, namespace and sectionName", %{dir: dir} do
      for refs <- [[%{"name" => "gateway"}], [parent_ref(), %{"name" => "gateway"}]] do
        docs = render(dir, with_http_route(values(), %{"parentRefs" => refs}))
        found = one(docs, "HTTPRoute")["spec"]["parentRefs"]
        # The group and the kind are the defaults of the Gateway API.
        assert Enum.map(found, &Map.drop(&1, ["group", "kind"])) == refs
      end
    end

    # P5 of the reverse proxy contract. "0s" turns the timeout off in the Gateway API.
    test "the request timeout of each HTTPRoute rule is 90 s or more", %{dir: dir} do
      for rule <- one(render(dir, with_http_route(values())), "HTTPRoute")["spec"]["rules"] do
        timeouts = rule["timeouts"] || %{}
        assert timeouts["request"], "the rule has no request timeout"

        for {name, duration} <- timeouts do
          ms = duration_ms(duration)
          assert ms == 0 or ms >= 90_000, "#{name} is #{duration}"
        end
      end
    end

    test "the Ingress has the host, the class and only a path to port 4000", %{dir: dir} do
      docs = render(dir, with_ingress(values()))
      ingress = one(docs, "Ingress")
      spec = ingress["spec"]
      assert kind(docs, "HTTPRoute") == []

      assert spec["ingressClassName"] == "example-class"
      refute Map.has_key?(spec, "defaultBackend")
      assert Enum.map(spec["rules"], & &1["host"]) == ["mqtt-lens.example.com"]

      for rule <- spec["rules"], path <- rule["http"]["paths"] do
        service = path["backend"]["service"]
        port = service["port"]["number"] || service["port"]["name"]
        assert backend_target(docs, service["name"], port) == 4000
      end

      # An Ingress has no timeout field. If the chart sets a timeout annotation, it obeys P5.
      for {name, value} <- ingress["metadata"]["annotations"] || %{}, name =~ "timeout" do
        assert {seconds, _unit} = Integer.parse(to_string(value))
        assert seconds >= 90, "#{name} is #{value}"
      end
    end

    for key <- ["httpRoute", "ingress"] do
      test "the render fails when #{key} is on with no host", %{dir: dir} do
        key = unquote(key)
        good = if key == "ingress", do: with_ingress(values()), else: with_http_route(values())
        {_, no_host} = pop_in(good, [key, "host"])

        assert refused(dir, no_host, "host", good) =~ key
        assert refused(dir, put_in(good, [key, "host"], ""), "host", good) =~ key
      end
    end
  end

  # "1h30m", "90s", "500ms" (Duration of the Gateway API).
  defp duration_ms(duration) do
    assert duration =~ ~r/\A([0-9]{1,5}(h|ms|m|s)){1,4}\z/, "not a duration: #{duration}"
    units = %{"h" => 3_600_000, "m" => 60_000, "s" => 1_000, "ms" => 1}

    ~r/([0-9]+)(h|ms|m|s)/
    |> Regex.scan(duration, capture: :all_but_first)
    |> Enum.map(fn [number, unit] -> String.to_integer(number) * units[unit] end)
    |> Enum.sum()
  end

  # --- criteria 6 and 13 ------------------------------------------------------------------------

  describe "config and existingSecret (criteria 6 and 13)" do
    for key <- ["existingSecret", "config"] do
      test "the render fails with no #{key}", %{dir: dir} do
        refused(dir, Map.delete(values(), unquote(key)), unquote(key))
        refused(dir, Map.put(values(), unquote(key), ""), unquote(key))
      end
    end

    test "config is the file /etc/mqtt-lens/mqtt-lens.toml, with no change", %{dir: dir} do
      docs = render(dir, values())
      {mount, volume} = mount(docs, "/etc/mqtt-lens")
      config_map = one(docs, "ConfigMap")

      assert mount["readOnly"] == true
      assert volume["configMap"]["name"] == config_map["metadata"]["name"]
      assert Map.keys(config_map["data"]) == ["mqtt-lens.toml"]
      assert String.trim(config_map["data"]["mqtt-lens.toml"]) == String.trim(@config)
    end

    test "the Secret of the user is the folder /run/secrets/mqtt-lens", %{dir: dir} do
      docs = render(dir, values())
      {mount, volume} = mount(docs, "/run/secrets/mqtt-lens")

      assert mount["readOnly"] == true
      assert volume["secret"]["secretName"] == "demo-secrets"
      # With optional: true, Kubernetes starts the pod with no Secret.
      assert volume["secret"]["optional"] in [nil, false]
    end

    # A key in `items` or `subPath` that is not in the Secret stops the pod. An anonymous
    # broker has no mqtt_password key.
    test "the chart names no key of the Secret", %{dir: dir} do
      docs = render(dir, values())
      {mount, volume} = mount(docs, "/run/secrets/mqtt-lens")

      refute Map.has_key?(volume["secret"], "items")
      refute Map.has_key?(mount, "subPath")
      refute inspect(docs, limit: :infinity, printable_limit: :infinity) =~ "mqtt_password"
    end

    test "the chart makes no Secret, and no secret goes into the environment", %{dir: dir} do
      docs = render(dir, values() |> with_http_route() |> with_ingress())
      assert kind(docs, "Secret") == []

      for container <- containers(docs) do
        refute inspect(container["env"], limit: :infinity) =~ "secretKeyRef"
        refute inspect(container["envFrom"], limit: :infinity) =~ "secretRef"
      end
    end

    test "the files of the chart have no secret value" do
      files =
        for pattern <- ["values.yaml", "templates/**/*", "ci/*.yaml"],
            file <- Path.wildcard(Path.join(@chart, pattern)),
            File.regular?(file),
            do: file

      assert files != [], "deploy/helm/mqtt-lens has no files"

      for file <- files do
        code = file |> File.read!() |> String.replace(~r/^\s*#.*$/m, "")
        name = Path.relative_to(file, @chart)

        refute code =~ ~r/^\s*kind:\s*["']?Secret\b/m, "#{name} makes a Secret"

        refute code =~ ~r/(password|secret_key_base|_salt|client_secret)["']?\s*[:=]\s*["']?\w/i,
               "#{name} has a secret value"

        refute code =~ "PRIVATE KEY", "#{name} has a private key"
      end
    end

    # helm template does not show NOTES.txt. A copy of the chart renders it in a ConfigMap.
    test "NOTES.txt does not show the config", %{dir: dir} do
      assert File.dir?(@chart), "deploy/helm/mqtt-lens does not exist"
      copy = Path.join(dir, "chart")
      File.cp_r!(@chart, copy)
      notes = Path.join(copy, "templates/NOTES.txt")
      text = if File.regular?(notes), do: File.read!(notes), else: ""
      File.write!(Path.join(copy, "notes-copy.txt"), text)

      File.write!(Path.join(copy, "templates/notes-copy.yaml"), """
      apiVersion: v1
      kind: ConfigMap
      metadata:
        name: notes-copy
      data:
        notes: {{ tpl (.Files.Get "notes-copy.txt") . | toJson }}
      """)

      file = write_values(dir, values() |> with_http_route() |> with_ingress())
      docs = render_file(dir, file, copy)
      rendered = Enum.find(docs, &(&1["metadata"]["name"] == "notes-copy"))

      refute rendered["data"]["notes"] =~ @config_marker
      # The text must not read a Secret from the cluster.
      refute text =~ ~r/\blookup\b/
    end

    test "the pod restarts when config changes, and only then", %{dir: dir} do
      template = fn values -> deployment(render(dir, values))["spec"]["template"] end
      changed = Map.update!(values(), "config", &(&1 <> "# changed\n"))

      assert template.(values()) == template.(values())
      assert template.(values()) != template.(changed)
    end
  end

  # --- criteria 14 and 15 -----------------------------------------------------------------------

  describe "nodes and pull secrets (criteria 14 and 15)" do
    test "by default the pod can run on each node and has no pull secret", %{dir: dir} do
      pod = pod(render(dir, values()))
      assert pod["nodeSelector"] in [nil, %{}]
      assert pod["tolerations"] in [nil, []]
      assert pod["imagePullSecrets"] in [nil, []]
      # An affinity or a node name can also select an architecture.
      assert pod["affinity"] in [nil, %{}]
      assert pod["nodeName"] == nil
    end

    for {key, value} <- [
          {"nodeSelector", %{"kubernetes.io/arch" => "arm64"}},
          {"tolerations",
           [
             %{
               "key" => "example.com/pool",
               "operator" => "Equal",
               "value" => "apps",
               "effect" => "NoSchedule"
             }
           ]},
          {"imagePullSecrets", [%{"name" => "registry-example"}]}
        ] do
      test "the value #{key} goes to the pod", %{dir: dir} do
        value = unquote(Macro.escape(value))
        assert pod(render(dir, Map.put(values(), unquote(key), value)))[unquote(key)] == value
      end
    end
  end

  # --- criterion 7 ---------------------------------------------------------------------------

  describe "values.schema.json (criterion 7)" do
    for path <- [
          ["unknownKey"],
          ["image", "unknownKey"],
          ["networkPolicy", "unknownKey"],
          ["networkPolicy", "egress", "unknownKey"],
          ["httpRoute", "unknownKey"],
          ["ingress", "unknownKey"]
        ] do
      test "it refuses the unknown key #{Enum.join(path, ".")}", %{dir: dir} do
        err = refused(dir, put_path(values(), unquote(path), "x"), "unknownKey")
        assert err =~ ~r/schema/i, "the schema did not refuse the key: #{err}"
      end
    end

    for name <- ["broker", "oidc"] do
      test "it refuses an unknown key in a rule of networkPolicy.egress.#{name}", %{dir: dir} do
        rule = %{"to" => [ip_block("192.0.2.10/32")], "ports" => [443], "unknownKey" => "x"}
        bad = put_in(values(), ["networkPolicy", "egress", unquote(name)], [rule])
        err = refused(dir, bad, "unknownKey")
        assert err =~ ~r/schema/i, "the schema did not refuse the key: #{err}"
      end
    end

    # The string "false" is true in a template, so a boolean must be a boolean.
    for {path, value} <- [
          {["existingSecret"], 1},
          {["existingSecret"], ["demo-secrets"]},
          {["config"], 1},
          {["config"], %{"public_host" => "mqtt-lens.example.com"}},
          {["image", "repository"], 1},
          {["image", "tag"], 1.5},
          {["image", "digest"], true},
          {["networkPolicy", "enabled"], "false"},
          {["networkPolicy", "proxyNamespace"], ["proxy-ns"]},
          {["networkPolicy", "monitoringNamespace"], 1},
          {["networkPolicy", "egress", "broker"], "192.0.2.10/32"},
          {["networkPolicy", "egress", "oidc"], "idp.example.com"},
          {["httpRoute", "enabled"], "false"},
          {["httpRoute", "host"], ["mqtt-lens.example.com"]},
          {["httpRoute", "parentRefs"], "public-gateway"},
          {["ingress", "enabled"], "false"},
          {["ingress", "host"], 1},
          {["ingress", "className"], 1},
          {["resources"], "small"},
          {["nodeSelector"], "arm64"},
          {["tolerations"], "all"},
          {["imagePullSecrets"], "registry-example"}
        ] do
      test "it refuses #{Enum.join(path, ".")} = #{inspect(value)}", %{dir: dir} do
        path = unquote(path)
        bad = put_path(values(), path, unquote(Macro.escape(value)))
        err = refused(dir, bad, List.last(path))
        assert err =~ ~r/schema/i, "the schema did not refuse the type: #{err}"
      end
    end

    for {key, value} <- [{"to", "192.0.2.10/32"}, {"ports", ["8883"]}, {"ports", 8883}] do
      test "it refuses #{key} = #{inspect(value)} in an egress rule", %{dir: dir} do
        rule = %{"to" => [ip_block("192.0.2.10/32")], "ports" => [8883]}
        rule = Map.put(rule, unquote(key), unquote(value))
        bad = put_in(values(), ["networkPolicy", "egress", "broker"], [rule])
        err = refused(dir, bad, unquote(key))
        assert err =~ ~r/schema/i, "the schema did not refuse the type: #{err}"
      end
    end
  end

  # --- criteria 8 and 16: the example values ---------------------------------------------------------------

  describe "the example values (criteria 8 and 16)" do
    for {name, kinds} <- [
          {"default", []},
          {"httproute", ["HTTPRoute"]},
          {"ingress", ["Ingress"]}
        ] do
      test "ci/#{name}-values.yaml renders with the routes #{inspect(kinds)}", %{dir: dir} do
        docs = render_file(dir, example(unquote(name)))
        assert policies(docs) != []

        routes = for doc <- docs, doc["kind"] in ["HTTPRoute", "Ingress"], do: doc
        assert Enum.map(routes, & &1["kind"]) == unquote(kinds)

        for route <- routes do
          hosts = route["spec"]["hostnames"] || Enum.map(route["spec"]["rules"], & &1["host"])
          for host <- hosts, do: assert(host =~ ~r/(\A|\.)example\.com\z/)
        end
      end

      test "the app accepts the config of ci/#{name}-values.yaml", %{dir: dir} do
        toml =
          dir
          |> render_file(example(unquote(name)))
          |> one("ConfigMap")
          |> get_in(["data", "mqtt-lens.toml"])

        refute toml =~ "insecure_http_issuer"

        file = Path.join(dir, "mqtt-lens.toml")
        File.write!(file, String.replace(toml, "/run/secrets/mqtt-lens", @image_secrets))

        # The same calls as config/runtime.exs. Each call raises on a bad config.
        settings = Config.read_settings!(file)
        app_config = Config.load!(settings, @image_secrets)
        url = [host: app_config.public_host, port: 443, scheme: "https"]
        Config.Oidc.load!(settings, url)
        broker = Config.Broker.load!(settings, @image_secrets)
        Config.Limits.load!(settings)

        for host <- [app_config.public_host, broker.host, URI.parse(app_config.issuer).host] do
          assert host =~ ~r/(\A|\.)example\.com\z/, "not an example host: #{host}"
        end
      end
    end
  end

  describe "ci/default-values.yaml and the package (criterion 16)" do
    test "the file has only the required values" do
      values = YamlElixir.read_from_file!(example("default"))
      network = values["networkPolicy"]

      assert Enum.sort(Map.keys(values)) == ["config", "existingSecret", "networkPolicy"]
      assert Enum.sort(Map.keys(network)) == ["egress", "monitoringNamespace", "proxyNamespace"]
      assert Enum.sort(Map.keys(network["egress"])) == ["broker", "oidc"]
    end

    test "helm lint --strict passes with the file", %{dir: dir} do
      args = ["lint", @chart, "--strict", "--values", example("default")]
      {out, code} = System.cmd("helm", args, env: helm_env(dir), stderr_to_stdout: true)
      assert code == 0, out
    end

    test "the package has the templates and the schema, and no ci/", %{dir: dir} do
      # The folder exists, so .helmignore is the reason that it is not in the package.
      example("default")
      args = ["package", @chart, "--destination", dir]
      {out, code} = System.cmd("helm", args, env: helm_env(dir), stderr_to_stdout: true)
      assert code == 0, out

      assert [archive] = Path.wildcard(Path.join(dir, "mqtt-lens-*.tgz"))
      {:ok, names} = :erl_tar.table(String.to_charlist(archive), [:compressed])
      names = Enum.map(names, &to_string/1)

      assert "mqtt-lens/values.schema.json" in names
      assert Enum.any?(names, &String.starts_with?(&1, "mqtt-lens/templates/"))
      assert Enum.filter(names, &String.starts_with?(&1, "mqtt-lens/ci/")) == []
    end
  end

  defp example(name) do
    file = Path.join(@chart, "ci/#{name}-values.yaml")
    assert File.regular?(file), "deploy/helm/mqtt-lens/ci/#{name}-values.yaml does not exist"
    file
  end

  # --- criterion 8: chart.sh ---------------------------------------------------------------------

  # The code of the script: no comment lines, and continuation lines joined.
  defp script_code do
    assert File.regular?(@script), "scripts/ci/chart.sh does not exist"

    @script
    |> File.read!()
    |> String.replace(~r/\\\n\s*/, " ")
    |> String.replace(~r/^[ \t]*#.*$/m, "")
  end

  describe "scripts/ci/chart.sh (criterion 8)" do
    test "it is executable and stops on the first error" do
      code = script_code()
      assert Bitwise.band(File.stat!(@script).mode, 0o111) != 0
      assert code =~ ~r/^set -euo pipefail$/m
    end

    test "it runs helm lint, helm template and kubeconform on the three examples" do
      code = script_code()
      assert code =~ ~r/\bhelm lint\b/
      assert code =~ ~r/\bhelm template\b/
      assert code =~ "kubeconform"
      assert code =~ ~r/\s-strict\b/

      named? = Enum.all?(@examples, &(code =~ ~r/\b#{&1}\b/))

      assert named? or code =~ ~r{\bci["']?/["']?\*(-values)?\.yaml},
             "chart.sh does not use each file in ci/ of the chart"
    end

    test "it pins the version and the SHA-256 of kubeconform" do
      code = script_code()
      assert code =~ ~r/\bv?\d+\.\d+\.\d+\b/
      assert code =~ ~r/\b[0-9a-f]{64}\b/
      refute code =~ ~r{releases/latest|@latest}
    end

    # A skipped kind is a check that does not run. The HTTPRoute needs a schema of its own.
    test "kubeconform skips no kind, and no schema comes from a branch" do
      code = script_code()
      refute code =~ ~r/-ignore-missing-schemas|\s-skip\b/
      refute code =~ ~r{raw\.githubusercontent\.com/[^/\s]+/[^/\s]+/(main|master|HEAD|refs)/}
    end

    test "it uses no cluster and no registry" do
      code = script_code()

      refute code =~
               ~r/\bhelm\s+(install|upgrade|list|ls|rollback|uninstall|status|get|test|push)\b/

      refute code =~ ~r/\bkubectl\b/
      refute code =~ ~r/^\s*kind\s/m
    end

    # The fake download has a kubeconform that accepts each file. A script with no SHA-256
    # check runs it and ends with 0.
    test "it does not run a kubeconform with a wrong SHA-256", %{dir: dir} do
      assert File.regular?(@script), "scripts/ci/chart.sh does not exist"
      assert File.dir?(@chart), "deploy/helm/mqtt-lens does not exist"

      {out, code, calls} = run_with_fake_download(dir)

      assert calls =~ "download", "chart.sh downloaded nothing: #{out}"
      refute calls =~ "kubeconform ran", "chart.sh ran a kubeconform with a wrong SHA-256"
      assert code != 0, "chart.sh accepted a wrong SHA-256: #{out}"
      assert out =~ ~r/sha-?256|checksum/i, "the message does not name the SHA-256: #{out}"
    end
  end

  # Run a copy of chart.sh in a temporary repository. The home and cache folders are empty, so
  # the script finds no kubeconform of an earlier run.
  defp run_with_fake_download(dir) do
    repo = Path.join(dir, "repo")
    home = Path.join(dir, "home")
    for path <- ["scripts/ci", "deploy/helm"], do: File.mkdir_p!(Path.join(repo, path))
    File.mkdir_p!(home)
    File.cp!(@script, Path.join(repo, "scripts/ci/chart.sh"))
    File.cp_r!(@chart, Path.join(repo, "deploy/helm/mqtt-lens"))
    {_, 0} = System.cmd("git", ["init", "-q", repo], env: @clean_env, stderr_to_stdout: true)

    {bin, log} = fake_download(dir)
    homes = ["HOME", "TMPDIR", "RUNNER_TEMP", "RUNNER_TOOL_CACHE", "XDG_CACHE_HOME"]
    path = {"PATH", bin <> ":" <> System.get_env("PATH", "")}
    env = [path | Enum.map(homes, &{&1, home})] ++ helm_env(dir) ++ @clean_env

    {out, code} =
      System.cmd("timeout", ["60", "bash", "scripts/ci/chart.sh"],
        cd: repo,
        env: env,
        stderr_to_stdout: true
      )

    {out, code, File.read!(log)}
  end

  # Fake curl and wget that give a tar.gz with a fake kubeconform. The same fake is in PATH.
  defp fake_download(dir) do
    bin = Path.join(dir, "bin")
    log = Path.join(dir, "calls.log")
    File.mkdir_p!(bin)
    File.write!(log, "")

    write_exec(Path.join(bin, "kubeconform"), """
    #!/bin/sh
    echo "kubeconform ran" >> '#{log}'
    cat > /dev/null
    """)

    archive = Path.join(dir, "kubeconform.tar.gz")
    {_, 0} = System.cmd("tar", ["-czf", archive, "-C", bin, "kubeconform"])

    # curl: -o FILE, -fsSLo FILE, -O. wget: -O FILE, -qO FILE. With no file: stdout.
    for {name, file_flag} <- [{"curl", "-*o"}, {"wget", "-*O"}] do
      write_exec(Path.join(bin, name), """
      #!/bin/sh
      echo "download #{name} $*" >> '#{log}'
      out="" url=""
      while [ "$#" -gt 0 ]; do
        case "$1" in
          --output | --output-document) out="$2"; shift ;;
          --output=* | --output-document=*) out="${1#*=}" ;;
          --*) ;;
          #{file_flag}) out="$2"; shift ;;
          -*O) out=remote ;;
          http*) url="$1" ;;
        esac
        shift
      done
      [ "$out" != remote ] || out="$(basename "$url")"
      if [ -z "$out" ] || [ "$out" = - ]; then cat '#{archive}'; else cp '#{archive}' "$out"; fi
      """)
    end

    {bin, log}
  end

  defp write_exec(path, content) do
    File.write!(path, content)
    File.chmod!(path, 0o755)
  end

  describe "make chart and chart.yml (criterion 8)" do
    test "make chart runs scripts/ci/chart.sh" do
      {out, code} =
        System.cmd("make", ["-n", "chart"], cd: @root, env: @clean_env, stderr_to_stdout: true)

      assert code == 0, out
      assert out =~ ~r{^(bash )?scripts/ci/chart\.sh\s*$}m
    end

    test "the workflow runs make chart on each pull request" do
      workflow = workflow()

      # "pull_request:" with no filter (branches, paths, types).
      assert Map.fetch(workflow["on"], "pull_request") == {:ok, nil}
      assert Map.keys(workflow["on"]) -- ["pull_request", "push"] == []

      steps = steps(workflow)
      assert Enum.any?(steps, &((&1["run"] || "") =~ ~r/^\s*make chart\s*$/m))
      for item <- steps ++ jobs(workflow), do: refute(item["continue-on-error"])
      for job <- jobs(workflow), do: assert(job["runs-on"] == "ubuntu-24.04")
    end

    test "the workflow can only read the contents, and uses no secrets" do
      workflow = workflow()
      assert workflow["permissions"] == %{"contents" => "read"}
      for job <- jobs(workflow), do: refute(Map.has_key?(job, "permissions"))

      refute File.read!(@workflow) =~ ~r/\$\{\{[^}]*\b(secrets|github\.token)\b/

      for %{"uses" => "actions/checkout@" <> _} = step <- steps(workflow) do
        assert step["with"]["persist-credentials"] == false
      end
    end

    test "the workflow pins each action by commit SHA" do
      actions = for %{"uses" => action} <- steps(workflow()), do: action
      assert actions != []

      for action <- actions do
        assert action =~ ~r/\A[\w.-]+\/[\w.\/-]+@[0-9a-f]{40}\z/, "no commit SHA: #{action}"
      end
    end
  end

  defp workflow do
    assert File.regular?(@workflow), ".github/workflows/chart.yml does not exist"
    YamlElixir.read_from_file!(@workflow)
  end

  defp jobs(workflow), do: Map.values(workflow["jobs"])
  defp steps(workflow), do: Enum.flat_map(jobs(workflow), & &1["steps"])

  # --- criteria 9, 11 and 13: the README ------------------------------------------------------------

  # Continuation lines joined, so that a command is one line.
  defp readme do
    file = Path.join(@chart, "README.md")
    assert File.regular?(file), "deploy/helm/mqtt-lens/README.md does not exist"
    file |> File.read!() |> String.replace(~r/\\\n\s*/, " ")
  end

  defp secret_commands do
    commands = ~r/kubectl .*create secret generic.*/ |> Regex.scan(readme()) |> List.flatten()
    assert commands != [], "the README has no kubectl create secret generic command"
    commands
  end

  describe "README.md of the chart (criteria 9, 11 and 13)" do
    test "it tells how to make the Secret, with each file that the app reads" do
      names = File.ls!(@image_secrets)
      assert "mqtt_password" in names

      assert Enum.any?(secret_commands(), fn command -> Enum.all?(names, &(command =~ &1)) end),
             "no command makes a Secret with the keys #{inspect(names)}"
    end

    test "it shows an anonymous broker, with a Secret that has no mqtt_password" do
      names = File.ls!(@image_secrets) -- ["mqtt_password"]
      assert readme() =~ ~r/^\s*anonymous = true\b/m

      assert Enum.any?(secret_commands(), fn command ->
               command =~ "mqtt_password" == false and Enum.all?(names, &(command =~ &1))
             end),
             "no command makes a Secret without mqtt_password"
    end

    test "it tells how to write config and existingSecret" do
      readme = readme()
      for word <- ["mqtt-lens.toml", "config:", "existingSecret"], do: assert(readme =~ word)
    end

    # Changed in ml-40j.8: an install from OCI is a second download that nobody verified.
    test "it tells how to pull from OCI, and to install and to upgrade the pulled file" do
      commands = readme() |> parse() |> commands()

      assert Enum.any?(commands, &pull?/1),
             "no helm pull command with the OCI chart and --version"

      for name <- ["install", "upgrade"] do
        found = Enum.filter(commands, &(helm(&1) == name))
        assert found != [], "no helm #{name} command"
        for command <- found, do: assert(chart_file(command), "no local .tgz: #{command}")
      end
    end

    test "it tells how to verify the signature, with the identity of the signer" do
      commands = ~r/cosign verify .*/ |> Regex.scan(readme()) |> List.flatten()
      assert commands != [], "the README has no cosign verify command"

      for command <- commands do
        assert command =~ ~r/--certificate-identity(-regexp)?[= ]/
        assert command =~ "--certificate-oidc-issuer"
        assert command =~ "https://token.actions.githubusercontent.com"
      end
    end

    test "it tells how to roll back by digest" do
      assert readme() =~ ~r/^#+ .*roll(ing)? ?back/im
      assert readme() =~ ~r/image\.digest=["']?sha256:/
    end

    # With some CNIs an ipBlock rule for a load balancer IP of the same cluster does not match.
    test "it tells when an ipBlock rule does not match" do
      readme = readme()

      for word <- ["Cilium", "ipBlock", "podSelector", "namespaceSelector", "load balancer"] do
        assert readme =~ ~r/#{word}/i, "the README does not name #{word}"
      end
    end
  end

  # --- ml-40j.8: verify and install in the README ---------------------------------------------------
  #
  # The checks read the commands in the code blocks (not yaml and toml), and each inline code
  # that is a full command, not only a name such as `helm pull`. Contract:
  #   - Before the first install, in this sequence: helm pull (OCI, --version), cosign verify of
  #     the chart digest, helm show values of the pulled .tgz, cosign verify of the image digest.
  #     Then the install of the same .tgz. No install and no upgrade reads the chart from OCI.
  #   - Also before the first install: git merge-base --is-ancestor <commit>
  #     refs/remotes/origin/main, with the commit of --certificate-github-workflow-sha. The full
  #     ref name is necessary: a tag with the name origin/main can hide the branch.
  #   - The section with image.digest=sha256: has a cosign verify of that digest before it.
  #   - The risk text is next to the block with anonymous = true, or in it.

  @oci_chart "ghcr.io/billygrande/charts/mqtt-lens"
  @signer "https://github.com/BillyGrande/mqtt-lens/.github/workflows/publish.yml@refs/tags/v"
  @helm_local ["pull", "show", "template", "lint", "package", "version"]
  @helm_cluster [
    "install",
    "upgrade",
    "rollback",
    "history",
    "status",
    "get",
    "list",
    "uninstall"
  ]

  # The README as a list of {:heading, text}, {:prose, text} and {:code, language, lines}.
  # Continuation lines are joined, and a placeholder has no space: <chart digest>.
  defp parse(text) do
    text
    |> String.replace(~r/\\\n\s*/, " ")
    |> String.replace(~r/<[^<>\n]+>/, &String.replace(&1, " ", "-"))
    |> String.split("\n")
    |> Enum.reduce({[], false}, &parse_line/2)
    |> elem(0)
    |> Enum.reverse()
  end

  defp parse_line(line, {items, code?}) do
    fence = Regex.run(~r/^\s*```\s*(\w*)/, line)

    case {fence, code?, items} do
      {[_, language], false, _} ->
        {[{:code, language, []} | items], true}

      {[_, _], true, _} ->
        {items, false}

      {nil, true, [{:code, lang, lines} | rest]} ->
        {[{:code, lang, lines ++ [line]} | rest], true}

      {nil, false, _} ->
        {parse_text(line, items), false}
    end
  end

  defp parse_text("#" <> _ = line, items), do: [{:heading, line} | items]
  defp parse_text(line, [{:prose, text} | rest]), do: [{:prose, text <> "\n" <> line} | rest]
  defp parse_text(line, items), do: [{:prose, line} | items]

  # All commands of the code blocks, in sequence.
  defp commands(items) do
    for {:code, language, lines} <- items,
        language not in ["yaml", "toml"],
        line <- lines,
        command <- split_commands(String.replace(line, ~r/(^|\s)#.*$/, "")),
        do: command
  end

  defp split_commands(line) do
    ~r/(?:^|[\s;&|(`])((?:kubectl|helm|cosign|git)\s[^;&|)`]*)/
    |> Regex.scan(line, capture: :all_but_first)
    |> List.flatten()
  end

  # Inline code with an argument. The port-forward sentence belongs to ml-627.3.
  defp inline_commands(items) do
    for {:prose, text} <- items,
        [span] <- Regex.scan(~r/`([^`]+)`/, text, capture: :all_but_first),
        command <- split_commands(span),
        words = command |> String.split() |> Enum.reject(&String.starts_with?(&1, "-")),
        length(words) > 2 and "port-forward" not in words,
        do: command
  end

  defp words(command),
    do: command |> String.split() |> Enum.map(&String.replace(&1, ~r/["']/, ""))

  defp helm(command) do
    case words(command) do
      ["helm" | rest] -> Enum.find(rest, "unknown", &(&1 in (@helm_local ++ @helm_cluster)))
      _ -> nil
    end
  end

  # The name of the local chart package in a command.
  defp chart_file(command) do
    Enum.find_value(words(command), fn word ->
      name = Path.basename(word)
      if name =~ ~r/\Amqtt-lens-.+\.tgz\z/ and not (word =~ "://"), do: name
    end)
  end

  defp pull?(command) do
    helm(command) == "pull" and Enum.any?(words(command), &(&1 == "oci://" <> @oci_chart)) and
      command =~ ~r/--version[= ]\S/
  end

  # The digest that a cosign verify command checks.
  defp verified(command, name) do
    case words(command) do
      ["cosign", "verify" | words] ->
        Enum.find_value(words, &(&1 |> String.split("@", parts: 2) |> digest_of(name)))

      _ ->
        nil
    end
  end

  defp digest_of([name, digest], name) when digest != "", do: digest
  defp digest_of(_word, _name), do: nil

  # The value of an option, "--name value" or "--name=value".
  defp option(command, name) do
    case Regex.run(~r/\s#{name}(?:=|\s+)([^-\s]\S*)/, Enum.join(words(command), " ")) do
      [_, value] -> value
      nil -> nil
    end
  end

  defp install_problems(items) do
    {before, rest} =
      items |> commands() |> Enum.split_while(&(helm(&1) not in ["install", "upgrade"]))

    installed = rest |> List.first("") |> chart_file()

    steps = [
      {"helm pull", &pull?/1},
      {"cosign verify of the chart digest", &verified(&1, @oci_chart)},
      {"helm show values of the installed file",
       &(helm(&1) == "show" and &1 =~ ~r/\bvalues\b/ and installed != nil and
           chart_file(&1) == installed)},
      {"cosign verify of the image digest", &verified(&1, @repository)}
    ]

    {missing, _} =
      Enum.flat_map_reduce(steps, before, fn {name, step?}, left ->
        case Enum.drop_while(left, &(!step?.(&1))) do
          [_ | left] -> {[], left}
          [] -> {["no #{name}, or not in the correct sequence, before the install"], left}
        end
      end)

    downloads =
      for command <- commands(items) ++ inline_commands(items),
          helm(command) in ["install", "upgrade"],
          command =~ "oci://" or chart_file(command) == nil,
          do: "this command does not install a local .tgz: #{command}"

    missing ++ downloads
  end

  defp commit_problems(items) do
    verifies = for command <- commands(items), command =~ ~r/\Acosign\s+verify\s/, do: command

    options =
      for command <- verifies,
          {ok?, text} <- [
            {option(command, "--certificate-github-workflow-sha"), "no workflow sha"},
            {String.starts_with?(option(command, "--certificate-identity") || "", @signer),
             "not the identity of publish.yml"}
          ],
          !ok?,
          do: "#{text}: #{command}"

    before = items |> commands() |> Enum.take_while(&(helm(&1) not in ["install", "upgrade"]))
    main = ~r{\Agit\s.*\bmerge-base --is-ancestor (\S+) refs/remotes/origin/main\s*\z}

    on_main =
      for command <- before,
          [_, commit] <- [Regex.run(main, Enum.join(words(command), " "))],
          do: commit

    signed =
      for command <- before,
          command in verifies,
          commit = option(command, "--certificate-github-workflow-sha"),
          do: commit

    unchecked =
      for commit <- signed, commit not in on_main, do: "#{commit} is not checked on main"

    if(verifies == [], do: ["no cosign verify"], else: []) ++
      if(on_main == [], do: ["no check that the commit is on main"], else: []) ++
      options ++ unchecked
  end

  defp rollback_problems(items) do
    sections = Enum.chunk_while(items, [], &section/2, &{:cont, Enum.reverse(&1), []})

    rollbacks =
      for section <- sections,
          commands = commands(section),
          {command, index} <- Enum.with_index(commands),
          [_, digest] <- [
            Regex.run(~r/image\.digest=(sha256:\S+)/, Enum.join(words(command), " "))
          ],
          do: {digest, Enum.take(commands, index)}

    if(rollbacks == [], do: ["no rollback by digest"], else: []) ++
      for {digest, before} <- rollbacks,
          not Enum.any?(before, &(verified(&1, @repository) == digest)),
          do: "no cosign verify of #{digest} before the rollback"
  end

  defp section({:heading, _} = item, acc), do: {:cont, Enum.reverse(acc), [item]}
  defp section(item, acc), do: {:cont, [item | acc]}

  defp kubeconfig_problems(items) do
    for command <- commands(items) ++ inline_commands(items),
        hd(words(command)) == "kubectl" or helm(command) not in [nil | @helm_local],
        option(command, "--kubeconfig") == nil,
        do: "no --kubeconfig: #{command}"
  end

  defp anonymous_problems(items) do
    texts =
      for {{:code, _, lines}, index} <- Enum.with_index(items),
          code = Enum.join(lines, "\n"),
          code =~ ~r/^\s*anonymous = true\b/m do
        near =
          for {:prose, text} <- [Enum.at(items, max(index - 1, 0)), Enum.at(items, index + 1)],
              do: text

        Enum.join([code | near], "\n")
      end

    if(texts == [], do: ["no anonymous broker example"], else: []) ++
      for text <- texts,
          {word, pattern} <- [
            {"subscribe-only", ~r/\bsubscribe-only\b/i},
            {"only on a trusted network", ~r/\bonly\b[^.]*\btrusted[\s>#]+network\b/i}
          ],
          not (text =~ pattern),
          do: "the anonymous broker example has no risk text: #{word}"
  end

  describe "README.md: verify, then install (ml-40j.8)" do
    test "it verifies the pulled chart and its image, then installs the same file" do
      assert readme() |> parse() |> install_problems() == []
      # The digests come from the output of these two commands.
      assert readme() =~ ~r/helm pull`?[^.]*\bdigest\b|\bdigest\b[^.]*helm pull/i
      assert readme() =~ "image.digest"
    end

    test "each cosign verify has the commit of the workflow, and that commit is on main" do
      assert readme() |> parse() |> commit_problems() == []
    end

    test "the rollback by digest verifies the digest before it" do
      assert readme() |> parse() |> rollback_problems() == []
    end

    test "each command to the cluster names the kubeconfig file" do
      assert readme() |> parse() |> kubeconfig_problems() == []
    end

    test "the anonymous broker example has a risk text" do
      assert readme() |> parse() |> anonymous_problems() == []
    end
  end

  # --- ml-40j.13: a broker that refuses the wide filters ----------------------------------------
  #
  # The checks read the meaning, not one text. Contract, all in one section (between two headings):
  #   - One sentence says that the standard (or default) rules of EMQX refuse `#`, `+/#` and
  #     `$SYS/#`. The filters are inline code. They can be a list after a colon.
  #   - One sentence says that subscribe_roots names the top-level topics.
  #   - An example sets subscribe_roots to site/# and lab/#, in the table [broker]. Each code
  #     block of the section that sets subscribe_roots has these two roots.
  #   - The text tells what the user sees: the log event broker_subscribe_denied, a ready pod
  #     and no topics.

  @refused_filters ["#", "+/#", "$SYS/#"]
  @example_roots ["lab/#", "site/#"]

  # The problems of the section that is nearest to the contract.
  defp roots_problems(items) do
    items
    |> Enum.chunk_while([], &section/2, &{:cont, Enum.reverse(&1), []})
    |> Enum.map(&section_roots_problems/1)
    |> Enum.min_by(&length/1)
  end

  defp section_roots_problems(items) do
    sentences = sentences(items)

    checks = [
      {"no sentence says that the standard rules of EMQX refuse #, +/# and $SYS/#",
       Enum.any?(sentences, &refusal?/1)},
      {"no sentence says that subscribe_roots names the top-level topics",
       Enum.any?(sentences, &(&1 =~ "subscribe_roots" and &1 =~ ~r/\btop[- ]level topics?\b/i))},
      {"no correct example with site/# and lab/# in [broker]", good_example?(items)},
      {"no log event broker_subscribe_denied",
       Enum.any?(
         sentences,
         &(&1 =~ ~r/\bbroker_subscribe_denied\b/ and &1 =~ ~r/\blog(s|ged)?\b/i)
       )},
      {"it does not say that the pod is ready", Enum.any?(sentences, &ready_pod?/1)},
      {"it does not say that the user sees no topics", Enum.any?(sentences, &no_topics?/1)}
    ]

    for {problem, false} <- checks, do: problem
  end

  # A list after a colon is a part of the sentence.
  defp sentences(items) do
    for {:prose, text} <- items,
        sentence <- String.split(text, ~r/(?<=[.!?])[*_)"]*\s+|(?<!:)\n\s*\n/),
        do: sentence |> String.replace(~r/\s+/, " ") |> String.trim()
  end

  defp refusal?(sentence) do
    filters =
      for [span] <- Regex.scan(~r/`([^`]+)`/, sentence, capture: :all_but_first),
          filter <- String.split(span, ~r/[\s,"'\[\]]+/),
          do: filter

    sentence =~ "EMQX" and sentence =~ ~r/\b(standard|default)\b|\bacl\.conf\b/i and
      sentence =~
        ~r/\b(refus|den(y|ie)|reject|block|forbid)|\bnot (allow|accept|permit)/i and
      not (sentence =~ ~r/\b(not|never) (refuse|deny|reject|block|forbid)/i) and
      @refused_filters -- filters == []
  end

  defp ready_pod?(sentence) do
    sentence =~ ~r/\bpods?\b/i and sentence =~ ~r/\bready\b/i and
      not (sentence =~ ~r/\b(not|never)( \w+){0,2} ready\b/i)
  end

  defp no_topics?(sentence) do
    sentence =~ ~r/\b(no|without|zero) (\w+ )?topics?\b/i or
      sentence =~ ~r/\bnot (show|see|have|get|find)\b[^.]*\btopics?\b/i or
      sentence =~ ~r/\bempty\b[^.]*\b(page|tree|list)\b|\b(page|tree|list)\b[^.]*\bempty\b/i
  end

  defp good_example?(items) do
    prose = for {:prose, text} <- items, into: "", do: text <> "\n"
    broker? = prose =~ "[broker]"

    blocks =
      for {:code, _, lines} <- items,
          example = example_roots(Enum.join(lines, "\n"), broker?),
          do: example

    inline =
      for [span] <- Regex.scan(~r/`([^`]+)`/, prose, capture: :all_but_first),
          example = example_roots(span, broker?),
          do: example

    good = {:broker, @example_roots}
    Enum.all?(blocks, &(&1 == good)) and good in (blocks ++ inline)
  end

  # The table and the roots of a text that sets subscribe_roots, or nil. A text with no table
  # header is correct only if the prose names [broker].
  defp example_roots(text, broker?) do
    case Regex.run(~r/\A(.*?)^\s*subscribe_roots\s*=\s*\[([^\]]*)\]/ms, text) do
      [_, before, roots] ->
        entries = Regex.scan(~r/["']([^"']*)["']/, roots, capture: :all_but_first)
        {table_of(before, broker?), entries |> List.flatten() |> Enum.sort()}

      nil ->
        nil
    end
  end

  # The table of the last header in the text.
  defp table_of(text, broker?) do
    case ~r/^\s*\[+([\w.]+)\]+\s*(?:#.*)?$/m |> Regex.scan(text) |> List.last() do
      [_, "broker"] -> :broker
      [_, _] -> :other
      nil -> if broker?, do: :broker, else: :unknown
    end
  end

  describe "README.md: a broker that refuses the wide filters (ml-40j.13)" do
    test "it names the filters that EMQX refuses, the fix, and what the user sees" do
      assert readme() |> parse() |> roots_problems() == []
    end
  end

  describe "the checks of the README" do
    # A short good text. Each change below makes one error in it.
    @good_text """
    # Example

    Risk: the broker has no subscribe-only control for the app. Use this only on a
    trusted network.

    ```toml
    [broker]
    anonymous = true
    ```

    ## Install

    `helm pull` shows the digest.

    ```sh
    kubectl --kubeconfig <file> create namespace mqtt-lens
    git merge-base --is-ancestor <commit> refs/remotes/origin/main && echo "on main"
    helm pull oci://#{@oci_chart} --version 0.1.0
    cosign verify --certificate-identity "#{@signer}0.1.0" \\
      --certificate-github-workflow-sha <commit> #{@oci_chart}@sha256:<chart digest>
    helm show values ./mqtt-lens-0.1.0.tgz
    cosign verify --certificate-identity "#{@signer}0.1.0" \\
      --certificate-github-workflow-sha <commit> #{@repository}@sha256:<image digest>
    helm install mqtt-lens ./mqtt-lens-0.1.0.tgz --kubeconfig <file>
    ```

    ## Roll back

    ```sh
    cosign verify --certificate-identity "#{@signer}0.0.9" \\
      --certificate-github-workflow-sha <old commit> #{@repository}@sha256:<old digest>
    helm upgrade mqtt-lens ./mqtt-lens-0.1.0.tgz --kubeconfig <file> \\
      --set image.digest=sha256:<old digest>
    ```

    Or use `helm --kubeconfig <file> rollback mqtt-lens`.

    ## Topics

    The standard access rules of EMQX refuse the filters `#`, `+/#` and `$SYS/#`. For such a
    broker, `subscribe_roots` must name the top-level topics:

    ```toml
    [broker]
    subscribe_roots = ["site/#", "lab/#"]
    ```

    The log then has the event `broker_subscribe_denied`. The pod is ready, but the page
    shows no topics.
    """

    # The same meaning in other words, with lists and an inline example.
    @other_roots_text """
    ### EMQX

    By default, EMQX denies these subscriptions:

    - `"#"`
    - `"+/#"`
    - `"$SYS/#"`

    The default `subscribe_roots = ["#"]` does not work there. List each top-level topic in
    `subscribe_roots` of `[broker]`, for example `subscribe_roots = ["lab/#", "site/#"]`.

    If you do not do this, you see:

    - `broker_subscribe_denied` in the logs
    - a pod that stays ready
    - an empty topic tree
    """

    defp all_problems(text) do
      items = parse(text)

      %{
        install: install_problems(items),
        commit: commit_problems(items),
        rollback: rollback_problems(items),
        kubeconfig: kubeconfig_problems(items),
        anonymous: anonymous_problems(items),
        roots: roots_problems(items)
      }
    end

    test "accept a good text" do
      assert Enum.all?(all_problems(@good_text), fn {_, problems} -> problems == [] end),
             inspect(all_problems(@good_text))
    end

    test "accept other words for the refused filters" do
      assert @other_roots_text |> parse() |> roots_problems() == []
    end

    for {name, check, from, to} <- [
          {"an install from OCI", :install, "helm install mqtt-lens ./mqtt-lens-0.1.0.tgz",
           "helm install mqtt-lens oci://#{@oci_chart} --version 0.1.0"},
          {"an upgrade from OCI", :install, "helm upgrade mqtt-lens ./mqtt-lens-0.1.0.tgz",
           "helm upgrade mqtt-lens oci://#{@oci_chart} --version 0.1.0"},
          {"no pull", :install, "helm pull oci:", "echo oci:"},
          {"a chart that is verified by tag", :install, "@sha256:<chart digest>", ":0.1.0"},
          {"no verify of the image", :install, "#{@repository}@sha256:<image digest>", "x"},
          {"the values of another file", :install, "values ./mqtt-lens-0.1.0",
           "values ./mqtt-lens-9"},
          {"an install before the verify", :install, "helm pull oci:",
           "helm install x ./mqtt-lens-0.1.0.tgz --kubeconfig <file>\nhelm pull oci:"},
          {"no commit in a verify", :commit, "--certificate-github-workflow-sha <old commit>",
           ""},
          {"another workflow", :commit, "publish.yml@refs/tags/v0.0.9",
           "image.yml@refs/tags/v0.0.9"},
          {"no check of main", :commit, "git merge-base", "echo"},
          {"a short name of main", :commit, "refs/remotes/origin/main", "origin/main"},
          {"a check of another commit", :commit, "--is-ancestor <commit>", "--is-ancestor HEAD"},
          {"no verify of the old image", :rollback, "@sha256:<old digest>\n", ":0.0.9\n"},
          {"a verify of another old image", :rollback, "@sha256:<old digest>\n", "@sha256:<x>\n"},
          {"kubectl with no kubeconfig", :kubeconfig, "kubectl --kubeconfig <file>", "kubectl"},
          {"helm with no kubeconfig", :kubeconfig, "0.1.0.tgz --kubeconfig <file>\n",
           "0.1.0.tgz\n"},
          {"an inline command with no kubeconfig", :kubeconfig, "`helm --kubeconfig <file>",
           "`helm"},
          {"no subscribe-only risk", :anonymous, "no subscribe-only control", "an error"},
          {"no trusted network", :anonymous, "trusted network", "network"},
          {"no name of the broker", :roots, "rules of EMQX", "rules of a broker"},
          {"no refused filter #", :roots, "`#`, `+/#`", "`+/#`"},
          {"no refused filter +/#", :roots, "`#`, `+/#`", "`#`"},
          {"no refused filter $SYS/#", :roots, "`+/#` and `$SYS/#`", "`+/#`"},
          {"a refused filter as the fix", :roots, "`#`, `+/#` and `$SYS/#`.",
           "`#` and `$SYS/#`. Use `+/#`."},
          {"filters that are not refused", :roots, "EMQX refuse", "EMQX do not refuse"},
          {"no top-level topics", :roots, "the top-level topics", "the topics"},
          {"no example", :roots, "subscribe_roots = [", "roots = ["},
          {"an example with a refused filter", :roots, ~s("lab/#"]), ~s("lab/#", "#"])},
          {"an example with other topics", :roots, ~s("lab/#"]), ~s("other/#"])},
          {"an example in another table", :roots, "[broker]\nsubscribe_roots",
           "[oidc]\nsubscribe_roots"},
          {"an example with no table", :roots, "[broker]\nsubscribe_roots", "subscribe_roots"},
          {"no log event", :roots, "`broker_subscribe_denied`", "`broker_disconnected`"},
          {"no ready pod", :roots, "The pod is ready", "The pod starts"},
          {"a pod that is not ready", :roots, "The pod is ready", "The pod is not ready"},
          {"no text about the empty page", :roots, "shows no topics", "shows an error"},
          {"the symptoms in another section", :roots, "The log then", "## Other\n\nThe log then"}
        ] do
      test "refuse #{name}" do
        text = String.replace(@good_text, unquote(from), unquote(to), global: false)
        assert text != @good_text
        assert all_problems(text)[unquote(check)] != []
      end
    end
  end
end
