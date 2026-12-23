INSTAR ?= ../instar/instar

.PHONY: all build check test clean

all: build

bin:
	mkdir -p bin

check:
	$(INSTAR) check .

test:
	$(INSTAR) test .

build: | bin
	$(INSTAR) build . --release -o bin/graft

clean:
	rm -rf bin
