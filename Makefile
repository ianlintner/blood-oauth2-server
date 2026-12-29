.PHONY: acquire check test-seed

acquire:
	bash ci/acquire.sh

check:
	bash ci/check.sh

test-seed:
	bash ci/check.sh seed
