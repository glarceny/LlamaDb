GOOSE ?= goose
CC ?= cc
CFLAGS ?= -O2 -Wall -Wextra -Wno-unused-function
BUILD_DIR := build

.PHONY: test check clean

$(BUILD_DIR):
	@mkdir -p $(BUILD_DIR)

check:
	$(GOOSE) check tests/unit/test_storage.goose

test: $(BUILD_DIR)
	$(GOOSE) --include pal/io/pal_io.h -o $(BUILD_DIR)/test_storage.c tests/unit/test_storage.goose
	$(GOOSE) --emit-runtime $(BUILD_DIR)/goose_runtime.c
	$(CC) $(CFLAGS) $(BUILD_DIR)/test_storage.c $(BUILD_DIR)/goose_runtime.c -o $(BUILD_DIR)/test_storage -lm -pthread
	./$(BUILD_DIR)/test_storage

clean:
	rm -rf $(BUILD_DIR)
