APP_NAME := MacBrain
# The executable's name before the product was renamed. stop and status also
# look for it so that a copy launched from an older build is not left running.
LEGACY_APP_NAME := NotchBrain
BUNDLE_ID := com.macbrain.app
BUILD_SCRIPT := script/build_and_run.sh
TEST_ENV := CLANG_MODULE_CACHE_PATH=/tmp/macbrain-clang-cache SWIFTPM_CACHE_PATH=/tmp/macbrain-swiftpm-cache
PERMISSION_RESET ?= 0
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
.PHONY: help start stop stop-permissions-reset permission-reset restart build test eval eval-prepared eval-conversations eval-mixed gate install-hooks release verify status logs telemetry

help:
	@echo "MacBrain commands:"
	@echo "  make start      Build and launch MacBrain"
	@echo "  make stop       Close MacBrain"
	@echo "  make stop PERMISSION_RESET=1  Close MacBrain and reset its macOS consent decisions"
	@echo "  make stop-permissions-reset    Alias for the permission-reset stop command"
	@echo "  make restart    Close, rebuild, and relaunch MacBrain"
	@echo "  make build      Build the .app bundle without launching"
	@echo "  make test       Run the Swift test suite"
	@echo "  make eval       Score answers to your eval/questions.local.json over a private copy of the index (quit MacBrain, run Ollama; see eval/README.md)"
	@echo "  make eval-prepared  Re-chunk and embed that copy to the current index format first, then score (see eval/README.md)"
	@echo "  make eval-conversations  Hold the multi-turn chats in eval/conversations.local.json with the app's own chat pipeline (see eval/README.md)"
	@echo "  make eval-mixed  Interleave your eval questions into random chats and look for stale topics and raw evidence"
	@echo "  make gate       Release gate: build, full suite, leak and relevance barrages, eval thresholds"
	@echo "  make install-hooks  Run the fast part of the gate before every git push (opt-in)"
	@echo "  make release    Signed, notarised, versioned build; DRY_RUN=1 needs no Apple account (docs/release-checklist.md)"
	@echo "  make verify     Build, launch, and verify the process"
	@echo "  make status     Show whether MacBrain is running"
	@echo "  make logs       Launch and stream process logs"
	@echo "  make telemetry  Launch and stream MacBrain telemetry"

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
	@if [ "$(PERMISSION_RESET)" = "1" ]; then \
		$(MAKE) --no-print-directory permission-reset; \
	fi

stop-permissions-reset:
	@$(MAKE) --no-print-directory stop PERMISSION_RESET=1

permission-reset:
	@/usr/bin/tccutil reset All "$(BUNDLE_ID)"
	@echo "MacBrain permissions reset. The next make start will request supported app permissions again."

restart: stop start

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

verify:
	bash $(BUILD_SCRIPT) --verify

status:
	@if pgrep -x "$(APP_NAME)" >/dev/null; then \
		echo "MacBrain is running"; \
	elif pgrep -x "$(LEGACY_APP_NAME)" >/dev/null; then \
		echo "MacBrain is running from an older build named $(LEGACY_APP_NAME); make stop closes it"; \
	else \
		echo "MacBrain is not running"; \
	fi

logs:
	bash $(BUILD_SCRIPT) --logs

telemetry:
	bash $(BUILD_SCRIPT) --telemetry
