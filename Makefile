.PHONY: setup-sign reload release watch build test logs

setup-sign:
	./scripts/setup-signing.sh

reload:
	./scripts/reload.sh --debug

release:
	./scripts/reload.sh --release

watch:
	./scripts/reload.sh --watch

build:
	./scripts/build-app.sh --release

test:
	swift test

logs:
	tail -f ~/Library/Logs/TranslateBot.log
