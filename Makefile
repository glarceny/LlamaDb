GOOSE ?= goose
CC ?= cc
CFLAGS ?= -O2 -Wall -Wextra -Wno-unused-function -Wno-attributes -Wno-unused-variable -Wno-unused-const-variable
BUILD_DIR := build

.PHONY: all check test test-storage test-v0010 build-cli clean

all: build-cli test

check:
	$(GOOSE) check tests/unit/test_storage.goose
	$(GOOSE) check tests/unit/test_v0010.goose
	$(GOOSE) check src/cli/llamasql.goose

build-cli:
	@mkdir -p $(BUILD_DIR)
	$(GOOSE) --emit-runtime $(BUILD_DIR)/goose_runtime.c
	$(GOOSE) --include pal/io/pal_io.h -o $(BUILD_DIR)/llamasql.c src/cli/llamasql.goose
	$(CC) $(CFLAGS) $(BUILD_DIR)/llamasql.c $(BUILD_DIR)/goose_runtime.c -o $(BUILD_DIR)/llamasql -lm -pthread

test-storage:
	@mkdir -p $(BUILD_DIR)
	$(GOOSE) --emit-runtime $(BUILD_DIR)/goose_runtime.c
	$(GOOSE) --include pal/io/pal_io.h -o $(BUILD_DIR)/test_storage.c tests/unit/test_storage.goose
	$(CC) $(CFLAGS) $(BUILD_DIR)/test_storage.c $(BUILD_DIR)/goose_runtime.c -o $(BUILD_DIR)/test_storage -lm -pthread
	./$(BUILD_DIR)/test_storage

test-v0010:
	@mkdir -p $(BUILD_DIR)
	$(GOOSE) --emit-runtime $(BUILD_DIR)/goose_runtime.c
	$(GOOSE) --include pal/io/pal_io.h -o $(BUILD_DIR)/test_v0010.c tests/unit/test_v0010.goose
	$(CC) $(CFLAGS) $(BUILD_DIR)/test_v0010.c $(BUILD_DIR)/goose_runtime.c -o $(BUILD_DIR)/test_v0010 -lm -pthread
	./$(BUILD_DIR)/test_v0010

test: test-storage test-v0010

clean:
	rm -rf $(BUILD_DIR)
