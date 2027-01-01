.PHONY: check go swift lander linux plant app worker test-worker

# Every check. The lander runs this on exactly what main would become.
check: go swift lander

go:
	cd services && test -z "$$(gofmt -l . | tee /dev/stderr)" && go vet ./... && GOOS=linux GOARCH=amd64 go vet ./...
	cd services && go test -race ./...
	cd services && go test -count=1 ./internal/rules # looks at files that Go's cache doesn't know of

# The app's core, also against the real server.
swift:
	cd services && go build -o ../build/doomspeed ./cmd/doomspeed
	cd packages/DoomCore && DOOMSPEED_SERVER="$(CURDIR)/build/doomspeed" swift test

lander:
	python3 -B scripts/test_land.py

# The same on Linux, in a machine of its own at hostile. Needs "hostile login".
linux:
	hostile run --title "Checks on Linux" --with . --cpu 4 --memory 8 --timeout 30m \
		'useradd -m tester && chown -R tester . && runuser -u tester -- env HOME=/home/tester PATH="$$PATH" make go lander'

# Puts bugs into a copy of the code and says which ones the checks miss.
plant:
	scripts/plant

app:
	cd apps/ios && xcodegen generate --quiet
	xcodebuild -project apps/ios/Doomspeed.xcodeproj -scheme Doomspeed -configuration Debug -destination 'generic/platform=iOS Simulator' -derivedDataPath build -quiet build

# What a worker's machine needs, in build/worker. README.md says what to do with it.
GOARCH ?= amd64
worker:
	cd services && CGO_ENABLED=0 GOOS=linux GOARCH=$(GOARCH) go build -trimpath -ldflags=-s -o ../build/worker/doomspeed ./cmd/doomspeed
	cp deploy/worker.sh deploy/worker.service build/worker/

# Sets one up in a throwaway sandbox of hostile and checks what an agent can reach there. Needs "hostile login".
test-worker:
	scripts/test-worker
