# Shortcuts for build.sh, which does the work: see ./build.sh help.
#   make codecs JOBS=4 HEIC=0
export JOBS HEIC IMAGE BUILD_TYPE

.PHONY: all codecs release static image test notices clean-codecs
all:
	./build.sh
codecs:
	./build.sh deps
clean-codecs:
	./build.sh clean
release static image test notices:
	./build.sh $@
