APP_NAME := MacBrain
# The executable's name before the product was renamed. stop also
# looks for it so that a copy launched from an older build is not left running.
LEGACY_APP_NAME := NotchBrain
BUILD_SCRIPT := script/build_and_run.sh
TEST_ENV := CLANG_MODULE_CACHE_PATH=/tmp/macbrain-clang-cache SWIFTPM_CACHE_PATH=/tmp/macbrain-swiftpm-cache
# The NOTCHBRAIN_* names from before the rename still work when the
# MACBRAIN_* ones are not set; the tests read them the same way.
ifdef NOTCHBRAIN_EVAL_PREPARE
MACBRAIN_EVAL_PREPARE ?= $(NOTCHBRAIN_EVAL_PREPARE)
endif
ifdef NOTCHBRAIN_EVAL_PREPARED_CACHE
MACBRAIN_EVAL_PREPARED_CACHE ?= $(NOTCHBRAIN_EVAL_PREPARED_CACHE)
endif
MACBRAIN_EVAL_PREPARE ?= rechunk,embed
MACBRAIN_EVAL_PREPARED_CACHE ?= 1

.DEFAULT_GOAL := help
.PHONY: help start stop build test eval eval-prepared eval-conversations eval-mixed gate install-hooks release

help:
	@echo "  make start   Build and open MacBrain"
	@echo "  make stop    Close MacBrain"
	@echo ""
	@echo "For development:"
	@echo "  make build   Build the app without opening it"
	@echo "  make test    Run the tests"
	@echo "  make gate    Release gate: build, tests, leak and relevance checks, eval thresholds"
	@echo "  make release Signed, notarised build; DRY_RUN=1 needs no Apple account (docs/release-checklist.md)"
	@echo "  make eval, eval-prepared, eval-conversations, eval-mixed, install-hooks: see eval/README.md and docs/wiki/development.md"

start:
	bash $(BUILD_SCRIPT)

stop:
	@stopped=0; \
	for name in "$(APP_NAME)" "$(LEGACY_APP_NAME)"; do \
		if pgrep -x "$$name" >/dev/null; then \
			pkill -TERM -x "$$name"; \
			echo "$$name closed"; \
			stopped=1; \
		fi; \
	done; \
	if [ "$$stopped" = "0" ]; then \
		echo "MacBrain is not running"; \
	fi

build:
	bash $(BUILD_SCRIPT) --bundle

test:
	env $(TEST_ENV) swift test --disable-sandbox

eval:
	env $(TEST_ENV) MACBRAIN_EVAL=1 swift test --disable-sandbox --filter 'MacBrainTests.RealDataEvalTests/'

eval-prepared:
	env $(TEST_ENV) MACBRAIN_EVAL=1 MACBRAIN_EVAL_PREPARE=$(MACBRAIN_EVAL_PREPARE) MACBRAIN_EVAL_PREPARED_CACHE=$(MACBRAIN_EVAL_PREPARED_CACHE) swift test --disable-sandbox --filter 'MacBrainTests.RealDataEvalTests/'

eval-conversations:
	env $(TEST_ENV) MACBRAIN_EVAL_CONVERSATION_RUN=1 MACBRAIN_EVAL_PREPARE=$(MACBRAIN_EVAL_PREPARE) MACBRAIN_EVAL_PREPARED_CACHE=$(MACBRAIN_EVAL_PREPARED_CACHE) swift test --disable-sandbox --filter 'MacBrainTests.ConversationEvalTests/testConversationEval'

eval-mixed:
	env $(TEST_ENV) MACBRAIN_EVAL_MIXED_RUN=1 MACBRAIN_EVAL_PREPARE=$(MACBRAIN_EVAL_PREPARE) MACBRAIN_EVAL_PREPARED_CACHE=$(MACBRAIN_EVAL_PREPARED_CACHE) swift test --disable-sandbox --filter 'MacBrainTests.ConversationEvalTests/testMixedConversationEval'

gate:
	@bash script/gate.sh

install-hooks:
	@bash script/install_hooks.sh

release:
	@bash script/release.sh $(if $(filter 1,$(DRY_RUN)),--dry-run)
