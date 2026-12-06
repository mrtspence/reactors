AWS_PROFILE ?= mrtspence-dev-process
TAG ?= git-$(shell git rev-parse --short HEAD)

.PHONY: push

ifneq ($(shell git status --porcelain),)
$(error Working directory is dirty. Commit or stash changes before building)
endif

push:
	AWS_PROFILE=$(AWS_PROFILE) TAG=$(TAG) docker buildx bake --push
