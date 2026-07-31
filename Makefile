.PHONY: test live-check build run clean

test:
	swift run UsageInsight --self-test

live-check:
	swift run UsageInsight --print-usage

build:
	./scripts/build-app.sh

run: build
	open "build/UsageInsight.app"

clean:
	swift package clean
	rm -rf build
