.PHONY: lint cores test test-latest
lint:
	bash -n sbx.sh
	shellcheck -S warning sbx.sh tests/*.sh compat/*.sh
cores:
	bash tests/fetch-cores.sh
test: cores
	bash tests/run-all.sh
test-latest:
	SING_BOX_VERSION=latest XRAY_VERSION=latest bash tests/fetch-cores.sh
	bash tests/run-all.sh
