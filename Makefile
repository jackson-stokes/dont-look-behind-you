# Don't Look Behind You: build, tests, sanitizers, valgrind, boundary check.
# `make asan` re-runs this Makefile with BUILD=build/asan and sanitizer flags.
# `make memcheck` runs valgrind over the plain build (never build/asan): the unit
# tests, the supervised tree and the capture binaries (tests/memcheck_e2e.sh).
# It needs valgrind installed and is not part of `make test`.
# `make soakcheck` is the 1 h miniature of the 48 h soak (tools/soakcheck.sh;
# SENSORS=real on the Pi, see docs/SOAK.md). tests/soak_e2e.sh runs a 1-minute
# one in `make test`. Both need python3 for tools/soak-check.py.

CC       ?= gcc
AR       ?= ar
CPPFLAGS := -Isrc/common -D_GNU_SOURCE
CFLAGS   := -std=c17 -Wall -Wextra -Werror -Wvla -Wpedantic -O2 -g
ASAN_FLAGS := -fsanitize=address,undefined -fno-sanitize-recover=all -fno-omit-frame-pointer

BUILD        ?= build
EXTRA_CFLAGS ?=
ALL_CFLAGS    = $(CFLAGS) $(EXTRA_CFLAGS)

COMMON_HDR := $(wildcard src/common/*.h)
COMMON_SRC := $(wildcard src/common/*.c)
COMMON_OBJ := $(COMMON_SRC:src/common/%.c=$(BUILD)/common/%.o)
LIB        := $(BUILD)/libdlby_common.a

HUB_HDR := $(wildcard src/hub/*.h)
HUB_LIB := $(BUILD)/libdlby_hub.a

STORE_HDR := $(wildcard src/store/*.h)
STORE_LIB := $(BUILD)/libdlby_store.a

SUPER_HDR := $(wildcard src/super/*.h)
SUPER_LIB := $(BUILD)/libdlby_super.a

CAP_HDR := $(wildcard src/capture/*.h)
CAP_LIB := $(BUILD)/libdlby_capture.a

ALERT_HDR := $(wildcard src/alert/*.h)
ALERT_LIB := $(BUILD)/libdlby_alert.a

APP_HDR  := $(COMMON_HDR) $(HUB_HDR) $(STORE_HDR) $(SUPER_HDR) $(CAP_HDR) $(ALERT_HDR)
APP_INC  := -Isrc/hub -Isrc/store -Isrc/super -Isrc/capture -Isrc/alert
APP_LIBS := $(HUB_LIB) $(STORE_LIB) $(SUPER_LIB) $(CAP_LIB) $(ALERT_LIB) $(LIB)

# Deployed to the Pi by `make install`.
PRODUCT := $(BUILD)/dlby-super $(BUILD)/store $(BUILD)/fuse-hub $(BUILD)/cap-radar \
	$(BUILD)/cap-sonar $(BUILD)/alert

BINS := $(PRODUCT) $(BUILD)/tools/fake-sensors $(BUILD)/tools/fake-child \
	$(BUILD)/tools/dlby-logcat $(BUILD)/tools/fake-ld2451 $(BUILD)/tools/send-alert \
	$(BUILD)/tools/dlby-stamp

TEST_SRC := $(wildcard tests/test_*.c)
TESTS    := $(TEST_SRC:tests/%.c=$(BUILD)/tests/%)

PREFIX     ?= /opt/dlby
REMOTE_DIR ?= dlby-src

# The build's git version, logged in dlby-super's start line. `make deploy` passes
# it on, since the Pi's copy has no .git.
VERSION ?= $(shell git -c safe.directory='*' describe --always --dirty 2>/dev/null || echo unknown)

.PHONY: all test asan memcheck soakcheck check-boundary run-tests clean install deploy FORCE

all: $(LIB) $(BINS) $(TESTS)

$(BUILD)/common/%.o: src/common/%.c $(COMMON_HDR)
	@mkdir -p $(@D)
	$(CC) $(CPPFLAGS) $(ALL_CFLAGS) -c -o $@ $<

$(LIB): $(COMMON_OBJ)
	$(AR) rcs $@ $^

$(BUILD)/hub/%.o: src/hub/%.c $(HUB_HDR) $(COMMON_HDR)
	@mkdir -p $(@D)
	$(CC) $(CPPFLAGS) -Isrc/hub $(ALL_CFLAGS) -c -o $@ $<

# fuse-hub's testable parts (everything but main), linked into the unit tests.
$(HUB_LIB): $(BUILD)/hub/health.o $(BUILD)/hub/fuse.o
	$(AR) rcs $@ $^

$(BUILD)/fuse-hub: $(BUILD)/hub/fuse-hub.o $(HUB_LIB) $(LIB)
	$(CC) $(ALL_CFLAGS) -o $@ $^

# Objects under obj/store/: $(BUILD)/store is the binary.
$(BUILD)/obj/store/%.o: src/store/%.c $(STORE_HDR) $(COMMON_HDR)
	@mkdir -p $(@D)
	$(CC) $(CPPFLAGS) -Isrc/store $(ALL_CFLAGS) -c -o $@ $<

# store's testable parts (everything but main), linked into the tests and tools.
$(STORE_LIB): $(BUILD)/obj/store/record.o $(BUILD)/obj/store/seglog.o
	$(AR) rcs $@ $^

$(BUILD)/store: $(BUILD)/obj/store/store.o $(STORE_LIB) $(LIB)
	$(CC) $(ALL_CFLAGS) -o $@ $^

# Rewritten only when the version changes, so it rebuilds dlby-super only then.
$(BUILD)/version.h: FORCE
	@mkdir -p $(@D)
	@echo '#define DLBY_VERSION "$(VERSION)"' > $@.tmp
	@if cmp -s $@.tmp $@; then rm -f $@.tmp; else mv $@.tmp $@; fi

$(BUILD)/obj/super/%.o: src/super/%.c $(SUPER_HDR) $(COMMON_HDR) $(BUILD)/version.h
	@mkdir -p $(@D)
	$(CC) $(CPPFLAGS) -Isrc/super -I$(BUILD) $(ALL_CFLAGS) -c -o $@ $<

# dlby-super's testable parts (everything but main), linked into the unit tests.
$(SUPER_LIB): $(BUILD)/obj/super/supervise.o $(BUILD)/obj/super/notify.o \
	$(BUILD)/obj/super/procstat.o
	$(AR) rcs $@ $^

$(BUILD)/dlby-super: $(BUILD)/obj/super/dlby-super.o $(SUPER_LIB) $(LIB)
	$(CC) $(ALL_CFLAGS) -o $@ $^

# cap-* include health.h for the shared sensor timing constants.
$(BUILD)/obj/capture/%.o: src/capture/%.c $(CAP_HDR) $(HUB_HDR) $(COMMON_HDR)
	@mkdir -p $(@D)
	$(CC) $(CPPFLAGS) -Isrc/capture -Isrc/hub $(ALL_CFLAGS) -c -o $@ $<

# The capture processes' testable parts (everything but main), linked into the unit tests.
$(CAP_LIB): $(BUILD)/obj/capture/radar_parse.o $(BUILD)/obj/capture/ld2451.o \
		$(BUILD)/obj/capture/echo.o
	$(AR) rcs $@ $^

$(BUILD)/cap-radar: $(BUILD)/obj/capture/cap-radar.o $(CAP_LIB) $(LIB)
	$(CC) $(ALL_CFLAGS) -o $@ $^

$(BUILD)/cap-sonar: $(BUILD)/obj/capture/cap-sonar.o $(CAP_LIB) $(LIB)
	$(CC) $(ALL_CFLAGS) -o $@ $^

$(BUILD)/obj/alert/%.o: src/alert/%.c $(ALERT_HDR) $(COMMON_HDR)
	@mkdir -p $(@D)
	$(CC) $(CPPFLAGS) -Isrc/alert $(ALL_CFLAGS) -c -o $@ $<

# alert's testable parts (everything but main), linked into the unit tests.
$(ALERT_LIB): $(BUILD)/obj/alert/pattern.o
	$(AR) rcs $@ $^

$(BUILD)/alert: $(BUILD)/obj/alert/alert.o $(ALERT_LIB) $(LIB)
	$(CC) $(ALL_CFLAGS) -o $@ $^

$(BUILD)/tools/%: tools/%.c $(APP_HDR) $(APP_LIBS)
	@mkdir -p $(@D)
	$(CC) $(CPPFLAGS) $(APP_INC) $(ALL_CFLAGS) -o $@ $< $(APP_LIBS)

$(BUILD)/tests/%: tests/%.c tests/check.h $(APP_HDR) $(APP_LIBS)
	@mkdir -p $(@D)
	$(CC) $(CPPFLAGS) $(APP_INC) -Itests $(ALL_CFLAGS) -o $@ $< $(APP_LIBS)

run-tests: $(TESTS) $(BINS)
	@set -e; for t in $(TESTS); do echo "== $$t"; $$t; done
	@echo "== tests/hub_e2e.sh"; sh tests/hub_e2e.sh $(BUILD)
	@echo "== tests/store_e2e.sh"; sh tests/store_e2e.sh $(BUILD)
	@echo "== tests/super_e2e.sh"; sh tests/super_e2e.sh $(BUILD)
	@echo "== tests/capture_e2e.sh"; sh tests/capture_e2e.sh $(BUILD)
	@echo "== tests/report_e2e.sh"; sh tests/report_e2e.sh $(BUILD)
	@echo "== tests/alert_e2e.sh"; sh tests/alert_e2e.sh $(BUILD)
	@echo "== tests/sched_e2e.sh"; sh tests/sched_e2e.sh $(BUILD)
	@echo "== tests/soak_e2e.sh"; sh tests/soak_e2e.sh $(BUILD)
	@echo "all tests passed ($(BUILD))"

test: check-boundary run-tests

asan:
	$(MAKE) BUILD=build/asan EXTRA_CFLAGS="$(ASAN_FLAGS)" run-tests

memcheck: $(TESTS) $(BINS)
	@sh tests/memcheck_e2e.sh $(BUILD)

soakcheck: $(BINS)
	@sh tools/soakcheck.sh $(BUILD)

# DESIGN.md §8: the product makes no network calls. Each fixture must be caught,
# so a broken checker can't pass silently.
check-boundary:
	@sh tools/check-boundary.sh src
	@for f in tests/fixtures/boundary_*.c; do \
		if sh tools/check-boundary.sh $$f >/dev/null; then \
			echo "check-boundary: checker missed $$f"; exit 1; \
		fi; \
	done
	@echo "check-boundary: ok"

install: $(PRODUCT)
	install -d $(DESTDIR)$(PREFIX)/bin $(DESTDIR)/etc/systemd/system \
		$(DESTDIR)/etc/systemd/system.conf.d $(DESTDIR)/etc/systemd/journald.conf.d
	install -m 0755 $(PRODUCT) $(DESTDIR)$(PREFIX)/bin/
	ln -sf cap-radar $(DESTDIR)$(PREFIX)/bin/cap-radar-left
	install -m 0644 deploy/dlby.service $(DESTDIR)/etc/systemd/system/dlby.service
	install -m 0644 deploy/system.conf.d/dlby-watchdog.conf $(DESTDIR)/etc/systemd/system.conf.d/
	install -m 0644 deploy/journald.conf.d/dlby.conf $(DESTDIR)/etc/systemd/journald.conf.d/

# Builds natively on the Pi (no cross toolchain), installs, and restarts the
# service. It changes a real device, so it is never run by the test targets.
deploy:
	@test -n "$(PI)" || { echo "usage: make deploy PI=pi@<host>"; exit 64; }
	rsync -a --delete --exclude build --exclude .git --exclude .idea ./ $(PI):$(REMOTE_DIR)/
	ssh $(PI) 'set -e; cd $(REMOTE_DIR); make VERSION=$(VERSION); \
		sudo make install VERSION=$(VERSION); \
		sudo systemd-analyze verify /etc/systemd/system/dlby.service; \
		sudo systemctl daemon-reexec; sudo systemctl restart systemd-journald; \
		sudo systemctl enable dlby; sudo systemctl restart dlby; \
		systemctl --no-pager status dlby'

clean:
	rm -rf build
