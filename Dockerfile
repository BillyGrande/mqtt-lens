# Release image of mqtt-lens. Both base images are pinned by digest (index digest, so the
# same file builds for linux/amd64 and linux/arm64).
# Builder: hexpm/elixir 1.20.5, Erlang 28.5.0.8, Debian trixie slim.
FROM hexpm/elixir:1.20.5-erlang-28.5.0.8-debian-trixie-20261123-slim@sha256:97d13d10348c041257c7dc4453b1b2d693dabd37e117ad83f3241d70b3351036 AS builder

ENV MIX_ENV=prod
WORKDIR /build

# git is for the heroicons dependency (a git dep, pinned by commit in mix.lock).
# patch is for scripts/ci/patch-deps.sh.
# Debian packages have no fixed version (accepted): base images pinned by digest, security updates must come in.
RUN apt-get update \
    && apt-get install -y --no-install-recommends git ca-certificates patch \
    && rm -rf /var/lib/apt/lists/*

# Hex and Rebar3 have a fixed version and a SHA-512. A file with a different sum stops the
# build. Hex is a Mix archive, so archive.install checks it ("mix local.hex X.Y.Z" takes the
# sum from the download server). One file is correct for amd64 and arm64.
# The sums are the lines of builds.hex.pm/installs/hex.csv and rebar.csv for these URLs.
# To update: check the versions again when Elixir or OTP of the builder changes, set the new
# URL and sum, and compare the sum of the downloaded file with the CSV line.
RUN mix archive.install https://builds.hex.pm/installs/1.20.0/hex-2.8.0-otp-28.ez \
      --sha512 344997029c6ddba0965afb317b0d079e4446a6ab94c9bf21cdbc1d6505c02875ef012fc0bb4e840f3e53c9de7c9ea7ec93408148dbb6dadaba68e7e94e996e3b --force \
    && mix local.rebar rebar3 https://builds.hex.pm/installs/1.18.4/rebar3-3.28.0-otp-28 \
      --sha512 518c2956c6a73a3522fd13b5c2a031c7524ee753c956161d37a38803be568ed1d7d7fae62ab31989d197271f12198ba9f2616fbc94bc042b6775b1be619eeedc --force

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
