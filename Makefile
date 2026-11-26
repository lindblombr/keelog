PROJECT := Keelog.xcodeproj
DESTINATION := 'platform=macOS'
DERIVED := DerivedData

.PHONY: generate build test test-packages probe clean

generate:
	xcodegen generate

build:
	xcodebuild -project $(PROJECT) -scheme Keelog -configuration Debug -derivedDataPath $(DERIVED) build

test:
	xcodebuild test -project $(PROJECT) -scheme Keelog -configuration Debug -destination $(DESTINATION) -derivedDataPath $(DERIVED)

# Package-level unit tests (no app deps) — CONTEXT rule 8
test-packages:
	@for p in KeelogDomain KeelogPersistence KeelogAI KeelogKeychain KeelogPipelines; do \
		echo "== swift test --package-path Packages/$$p =="; \
		swift test --package-path Packages/$$p || exit 1; \
	done

# Sandbox container probe (WI-001 acceptance): launches the app binary headless;
# it writes+reads a probe file under Application Support and prints the resolved path.
probe: build
	KEELOG_SANDBOX_PROBE=1 ./$(DERIVED)/Build/Products/Debug/Keelog.app/Contents/MacOS/Keelog

clean:
	xcodebuild -project $(PROJECT) -scheme Keelog -derivedDataPath $(DERIVED) clean

# WI-015 eval harness (docs/04 §5/§9). Default = replay/CI mode: StubProvider
# recordings through the real pipeline, ZERO network, non-zero exit on any
# §5.4 gate violation. Live matrix stays explicitly opt-in, e.g.
#   make eval EVAL_ARGS="--live --base-url http://host:8000/v1 --model NAME --repeats 3"
.PHONY: eval
eval:
	@swift run --package-path Packages/KeelogEvalKit keelog-eval $(EVAL_ARGS)
