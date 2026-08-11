.PHONY: test live-check announcement-check build run clean

test:
	swift run UsageInsight --self-test

live-check:
	swift run UsageInsight --print-usage

announcement-check:
	swift run UsageInsight --check-announcements

build:
	./scripts/build-app.sh

run: build
	open "build/UsageInsight.app"

clean:
	swift package clean
	rm -rf build
