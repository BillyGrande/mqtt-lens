# Release image of mqtt-lens. Both base images are pinned by digest (index digest, so the
# same file builds for linux/amd64 and linux/arm64).
# Builder: hexpm/elixir 1.20.5, Erlang 28.5.0.8, Debian trixie slim.
FROM hexpm/elixir:1.20.5-erlang-28.5.0.8-debian-trixie-20261123-slim@sha256:97d13d10348c041257c7dc4453b1b2d693dabd37e117ad83f3241d70b3351036 AS builder

ENV MIX_ENV=prod
WORKDIR /build

# git is for the heroicons dependency (a git dep, pinned by commit in mix.lock).
# patch is for scripts/ci/patch-deps.sh.
RUN apt-get update \
    && apt-get install -y --no-install-recommends git ca-certificates patch \
    && rm -rf /var/lib/apt/lists/*

RUN mix local.hex --force && mix local.rebar --force

COPY mix.exs mix.lock ./
# mix deps.get applies the patch to emqtt, before the first compile (mix.exs).
COPY patches ./patches
COPY scripts/ci/patch-deps.sh ./scripts/ci/patch-deps.sh
RUN mix deps.get --only prod
COPY config ./config
RUN mix deps.compile

COPY scripts/ci/tool-sums.sh ./scripts/ci/tool-sums.sh
COPY lib ./lib
COPY priv ./priv
COPY assets ./assets
COPY rel ./rel
# The tool binaries are checked against config/tool-sums.txt before they run.
RUN mix assets.setup && scripts/ci/tool-sums.sh && mix compile && mix assets.deploy && mix release

# Runtime: Debian trixie slim with only the libraries of the release.
FROM debian:trixie-slim@sha256:8aa5a7bf5a1955bddbe7d74fcdd0b91ab30e74362a8b73af672b0481b35b44a0

RUN apt-get update \
    && apt-get install -y --no-install-recommends libstdc++6 libncurses6 openssl ca-certificates \
    && rm -rf /var/lib/apt/lists/*

ENV RELEASE_DISTRIBUTION=none \
    LANG=C.UTF-8

WORKDIR /app
COPY --from=builder --chown=65532:65532 /build/_build/prod/rel/mqtt_lens ./

USER 65532:65532
EXPOSE 4000 9090
ENTRYPOINT ["/app/bin/mqtt_lens"]
CMD ["start"]
