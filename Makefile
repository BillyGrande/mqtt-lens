.PHONY: setup check lint test tamper integration e2e chart kind

setup:
	mix deps.get
	mix assets.setup
	scripts/ci/tool-sums.sh
	mix assets.build

check:
	mix compile --warnings-as-errors
	mix format --check-formatted
	mix credo --strict
	scripts/ci/unsafe-grep.sh
	scripts/ci/sobelow-skips.sh
	scripts/ci/tool-sums.sh
	bash scripts/ci/test/sobelow-skips_test.sh
	mix sobelow --exit --threshold low --strict
	# Ignore GHSA-w4f7-4cxr-rv3c: mirego advisory DB data error. The gun range
	# '< 2.16.0' is the cowboy fix version. The real bug is cowlib < 2.22.0.
	# Our lock has cowlib >= 2.23.0. https://github.com/advisories/GHSA-w4f7-4cxr-rv3c
	# Remove when the DB is fixed.
	mix deps.audit --ignore-advisory-ids GHSA-w4f7-4cxr-rv3c
	mix hex.audit
	mix deps.unlock --check-unused
	mix test --warnings-as-errors
	scripts/ci/coverage.sh
	scripts/ci/test/scan_test.sh

lint:
	mix format
	mix credo --strict
	mix sobelow --exit --threshold low --strict

test:
	mix test

# Local run of the CI test-tamper gate: make tamper BASE=<sha> HEAD=<sha>
tamper:
	scripts/ci/test-tamper.sh "$(BASE)" "$(HEAD)"

integration:
	scripts/ci/integration.sh

# Browser test (Playwright, Chromium only). Needs Docker and Node. Not part of make check.
e2e:
	scripts/ci/e2e.sh

# Helm chart: helm lint, helm template, kubeconform. Needs helm and network. Needs no cluster.
chart:
	scripts/ci/chart.sh

# Install test on a throwaway kind cluster. Needs Docker, kubectl, helm and Node. Not part of make check.
kind:
	scripts/ci/kind.sh
