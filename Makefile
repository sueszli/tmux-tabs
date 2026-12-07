.PHONY: precommit
precommit:
	$(MAKE) precommit-hook
	shfmt -ln bash -i 4 -ci -w tmux-tabs/*.sh discord-notifs/*.sh tests/*.sh
	shellcheck -x -P SCRIPTDIR tmux-tabs/*.sh discord-notifs/*.sh tests/*.sh
	set -e; for t in tests/*.sh; do bash "$$t"; done

.PHONY: precommit-hook
precommit-hook:
	@! git rev-parse --git-dir >/dev/null 2>&1 || \
	test -n "$$(git config --get core.hooksPath)" || \
	test -e "$$(git rev-parse --git-path hooks/pre-push)" || \
	test -L "$$(git rev-parse --git-path hooks/pre-push)" || ( \
		cd "$$(git rev-parse --path-format=absolute --git-common-dir)" && mkdir -p hooks && \
		printf '#!/bin/sh\nmake precommit\n' > hooks/pre-push && chmod +x hooks/pre-push \
	)
