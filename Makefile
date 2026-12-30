SHELL := /bin/bash
.SHELLFLAGS := -euo pipefail -c
.ONESHELL:

.PHONY: acquire check test-seed test-domain

# The only networked target. ci/acquire.sh fetches its inputs first. The pinned
# OpenSSL header package is then downloaded, verified and added, and the complete
# input set is verified without any tolerance. Nothing is extracted here.
acquire:
	@TRIAL_HEADERS_PENDING=1 bash ci/acquire.sh
	unset TRIAL_HEADERS_PENDING
	root=$$(realpath -e -- "$$TRIAL_INPUTS")
	url=$$(jq -er .language.opensslHeaders ci/inputs.json)
	sum=$$(jq -er .language.headersDigest ci/inputs.json)
	[[ $$url == https://* ]] || { echo 'acquire: a source is not HTTPS' >&2; exit 1; }
	box=$$(mktemp -d)
	trap 'rm -rf -- "$$box"' EXIT
	env -i PATH="$$PATH" HOME="$$box" LC_ALL=C timeout --kill-after=10 600 \
	  curl -q --fail --silent --show-error --location --proto '=https' --proto-redir '=https' \
	  --retry 3 --output "$$box/headers.deb" "$$url" \
	  || { echo 'acquire: header download failed' >&2; exit 1; }
	printf '%s  %s\n' "$$sum" "$$box/headers.deb" | sha256sum --check --status - \
	  || { echo 'acquire: header download digest mismatch' >&2; exit 1; }
	install -m 644 -- "$$box/headers.deb" "$$root/openssl-headers.deb"
	TRIAL_INPUTS="$$root" bash ci/check.sh verify
	echo 'acquire: complete'

check:
	bash ci/check.sh

test-seed:
	bash ci/check.sh seed

test-domain:
	bash ci/check.sh domain
