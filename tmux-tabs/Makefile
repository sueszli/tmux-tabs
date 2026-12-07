.PHONY: precommit
precommit:
	$(MAKE) precommit-hook
	shfmt -ln bash -i 4 -ci -w *.sh tests/*.sh
	shellcheck -x *.sh tests/*.sh
	bash tests/tabs.sh
	bash tests/slurm.sh
	bash tests/shared-rules.sh
	bash tests/install-guardrails.sh

.PHONY: precommit-hook
precommit-hook:
	@! git rev-parse --git-dir >/dev/null 2>&1 || \
	test -n "$$(git config --get core.hooksPath)" || \
	test -e "$$(git rev-parse --git-path hooks/pre-push)" || \
	test -L "$$(git rev-parse --git-path hooks/pre-push)" || ( \
		cd "$$(git rev-parse --path-format=absolute --git-common-dir)" && mkdir -p hooks && \
		printf '#!/bin/sh\nmake -C tmux-tabs precommit\n' > hooks/pre-push && chmod +x hooks/pre-push \
	)
