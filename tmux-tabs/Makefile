.PHONY: tests
tests: ## run the bash tests
	bash tests/bootstrap.sh
	.tools/bats-core/bin/bats tests
	bash tests/shared-rules.sh
	bash tests/install-guardrails.sh

.PHONY: precommit
precommit: ## format, lint and test
	$(MAKE) precommit-hook
	shfmt -ln bash -i 4 -ci -w *.sh tests/*.sh
	shfmt -ln bats -i 4 -ci -w tests/*.bats
	shellcheck -x *.sh tests/*.sh tests/*.bats
	$(MAKE) tests

.PHONY: precommit-hook
precommit-hook:
	@! git rev-parse --git-dir >/dev/null 2>&1 || \
	test -n "$$(git config --get core.hooksPath)" || \
	test -e "$$(git rev-parse --git-path hooks/pre-push)" || \
	test -L "$$(git rev-parse --git-path hooks/pre-push)" || ( \
		cd "$$(git rev-parse --path-format=absolute --git-common-dir)" && mkdir -p hooks && \
		printf '#!/bin/sh\nmake -C tmux-tabs precommit\n' > hooks/pre-push && chmod +x hooks/pre-push \
	)
