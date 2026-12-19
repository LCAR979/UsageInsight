.PHONY: test live-check cache-check context-check announcement-check build run clean

test:
	swift run UsageInsight --self-test

live-check:
	swift run UsageInsight --print-usage

cache-check:
	swift run UsageInsight --print-cache-rate

context-check:
	swift run UsageInsight --print-context

announcement-check:
	swift run UsageInsight --check-announcements

build:
	./scripts/build-app.sh

run: build
	open "build/UsageInsight.app"

clean:
	swift package clean
	rm -rf build
