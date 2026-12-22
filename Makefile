APP_NAME := NotchBrain
BUNDLE_ID := com.macbrain.app
BUILD_SCRIPT := script/build_and_run.sh
TEST_ENV := CLANG_MODULE_CACHE_PATH=/tmp/notchbrain-clang-cache SWIFTPM_CACHE_PATH=/tmp/notchbrain-swiftpm-cache
PERMISSION_RESET ?= 0
NOTCHBRAIN_EVAL_PREPARE ?= rechunk,embed
NOTCHBRAIN_EVAL_PREPARED_CACHE ?= 1

.DEFAULT_GOAL := help
.PHONY: help start stop stop-permissions-reset permission-reset restart build test eval eval-prepared verify status logs telemetry

help:
	@echo "NotchBrain commands:"
	@echo "  make start      Build and launch NotchBrain"
	@echo "  make stop       Close NotchBrain"
	@echo "  make stop PERMISSION_RESET=1  Close NotchBrain and reset its macOS consent decisions"
	@echo "  make stop-permissions-reset    Alias for the permission-reset stop command"
	@echo "  make restart    Close, rebuild, and relaunch NotchBrain"
	@echo "  make build      Build the .app bundle without launching"
	@echo "  make test       Run the Swift test suite"
	@echo "  make eval       Score answers to your eval/questions.local.json over a private copy of the index (quit NotchBrain, run Ollama; see eval/README.md)"
	@echo "  make eval-prepared  Re-chunk and embed that copy to the current index format first, then score (see eval/README.md)"
	@echo "  make verify     Build, launch, and verify the process"
	@echo "  make status     Show whether NotchBrain is running"
	@echo "  make logs       Launch and stream process logs"
	@echo "  make telemetry  Launch and stream NotchBrain telemetry"

start:
	bash $(BUILD_SCRIPT)

stop:
	@if pgrep -x "$(APP_NAME)" >/dev/null; then \
		pkill -TERM -x "$(APP_NAME)"; \
		echo "NotchBrain closed"; \
	else \
		echo "NotchBrain is not running"; \
	fi
	@if [ "$(PERMISSION_RESET)" = "1" ]; then \
		$(MAKE) --no-print-directory permission-reset; \
	fi

stop-permissions-reset:
	@$(MAKE) --no-print-directory stop PERMISSION_RESET=1

permission-reset:
	@/usr/bin/tccutil reset All "$(BUNDLE_ID)"
	@echo "NotchBrain permissions reset. The next make start will request supported app permissions again."

restart: stop start

build:
	bash $(BUILD_SCRIPT) --bundle

test:
	env $(TEST_ENV) swift test --disable-sandbox

eval:
	env $(TEST_ENV) NOTCHBRAIN_EVAL=1 swift test --disable-sandbox --filter 'NotchBrainTests.RealDataEvalTests/'

eval-prepared:
	env $(TEST_ENV) NOTCHBRAIN_EVAL=1 NOTCHBRAIN_EVAL_PREPARE=$(NOTCHBRAIN_EVAL_PREPARE) NOTCHBRAIN_EVAL_PREPARED_CACHE=$(NOTCHBRAIN_EVAL_PREPARED_CACHE) swift test --disable-sandbox --filter 'NotchBrainTests.RealDataEvalTests/'

verify:
	bash $(BUILD_SCRIPT) --verify

status:
	@if pgrep -x "$(APP_NAME)" >/dev/null; then \
		echo "NotchBrain is running"; \
	else \
		echo "NotchBrain is not running"; \
	fi

logs:
	bash $(BUILD_SCRIPT) --logs

telemetry:
	bash $(BUILD_SCRIPT) --telemetry
