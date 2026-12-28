GOOSE ?= goose
CC ?= cc
CFLAGS ?= -O2 -Wall -Wextra -Wno-unused-function -Wno-attributes -Wno-unused-variable -Wno-unused-const-variable
BUILD_DIR := build

# Auto-enable native TLS 1.2/1.3 (OpenSSL) when libssl-dev headers are available.
ifneq ($(wildcard /usr/include/openssl/ssl.h),)
  TLS_CFLAGS := -DLLAMADB_ENABLE_TLS
  TLS_LIBS := -lssl -lcrypto
else
  TLS_CFLAGS :=
  TLS_LIBS :=
endif

.PHONY: all check test test-storage test-v0010 test-advanced test-v2 test-v3 test-v4 test-pgwire test-security test-real test-float test-index test-fk test-rbac test-fuzz build-cli build-server clean

all: build-cli build-server test

check:
	$(GOOSE) check tests/unit/test_storage.goose
	$(GOOSE) check tests/unit/test_v0010.goose
	$(GOOSE) check tests/unit/test_sql_advanced.goose
	$(GOOSE) check tests/unit/test_sql_v2.goose
	$(GOOSE) check tests/unit/test_sql_v3.goose
	$(GOOSE) check tests/unit/test_sql_v4.goose
	$(GOOSE) check src/cli/llamasql.goose
	$(GOOSE) check src/cli/llamad.goose

build-cli:
	@mkdir -p $(BUILD_DIR)
	$(GOOSE) --emit-runtime $(BUILD_DIR)/goose_runtime.c
	$(GOOSE) --include pal/io/pal_io.h --include pal/crypto/pal_crypto.h -o $(BUILD_DIR)/llamasql.c src/cli/llamasql.goose
	$(CC) $(CFLAGS) $(BUILD_DIR)/llamasql.c $(BUILD_DIR)/goose_runtime.c -o $(BUILD_DIR)/llamasql -lm -pthread

build-server:
	@mkdir -p $(BUILD_DIR)
	$(GOOSE) --emit-runtime $(BUILD_DIR)/goose_runtime.c
	$(GOOSE) --include pal/io/pal_io.h --include pal/net/pal_net.h --include pal/crypto/pal_crypto.h -o $(BUILD_DIR)/llamad.c src/cli/llamad.goose
	$(CC) $(CFLAGS) $(TLS_CFLAGS) $(BUILD_DIR)/llamad.c $(BUILD_DIR)/goose_runtime.c -o $(BUILD_DIR)/llamad -lm -pthread $(TLS_LIBS)

test-storage:
	@mkdir -p $(BUILD_DIR)
	$(GOOSE) --emit-runtime $(BUILD_DIR)/goose_runtime.c
	$(GOOSE) --include pal/io/pal_io.h --include pal/crypto/pal_crypto.h -o $(BUILD_DIR)/test_storage.c tests/unit/test_storage.goose
	$(CC) $(CFLAGS) $(BUILD_DIR)/test_storage.c $(BUILD_DIR)/goose_runtime.c -o $(BUILD_DIR)/test_storage -lm -pthread
	./$(BUILD_DIR)/test_storage

test-v0010:
	@mkdir -p $(BUILD_DIR)
	$(GOOSE) --emit-runtime $(BUILD_DIR)/goose_runtime.c
	$(GOOSE) --include pal/io/pal_io.h --include pal/crypto/pal_crypto.h -o $(BUILD_DIR)/test_v0010.c tests/unit/test_v0010.goose
	$(CC) $(CFLAGS) $(BUILD_DIR)/test_v0010.c $(BUILD_DIR)/goose_runtime.c -o $(BUILD_DIR)/test_v0010 -lm -pthread
	./$(BUILD_DIR)/test_v0010

test-advanced:
	@mkdir -p $(BUILD_DIR)
	$(GOOSE) --emit-runtime $(BUILD_DIR)/goose_runtime.c
	$(GOOSE) --include pal/io/pal_io.h --include pal/net/pal_net.h --include pal/crypto/pal_crypto.h -o $(BUILD_DIR)/test_sql_advanced.c tests/unit/test_sql_advanced.goose
	$(CC) $(CFLAGS) $(BUILD_DIR)/test_sql_advanced.c $(BUILD_DIR)/goose_runtime.c -o $(BUILD_DIR)/test_sql_advanced -lm -pthread
	./$(BUILD_DIR)/test_sql_advanced

test-v2:
	@mkdir -p $(BUILD_DIR)
	$(GOOSE) --emit-runtime $(BUILD_DIR)/goose_runtime.c
	$(GOOSE) --include pal/io/pal_io.h --include pal/net/pal_net.h --include pal/crypto/pal_crypto.h -o $(BUILD_DIR)/test_sql_v2.c tests/unit/test_sql_v2.goose
	$(CC) $(CFLAGS) $(BUILD_DIR)/test_sql_v2.c $(BUILD_DIR)/goose_runtime.c -o $(BUILD_DIR)/test_sql_v2 -lm -pthread
	./$(BUILD_DIR)/test_sql_v2

test-v3:
	@mkdir -p $(BUILD_DIR)
	$(GOOSE) --emit-runtime $(BUILD_DIR)/goose_runtime.c
	$(GOOSE) --include pal/io/pal_io.h --include pal/net/pal_net.h --include pal/crypto/pal_crypto.h -o $(BUILD_DIR)/test_sql_v3.c tests/unit/test_sql_v3.goose
	$(CC) $(CFLAGS) $(BUILD_DIR)/test_sql_v3.c $(BUILD_DIR)/goose_runtime.c -o $(BUILD_DIR)/test_sql_v3 -lm -pthread
	./$(BUILD_DIR)/test_sql_v3

test-v4:
	@mkdir -p $(BUILD_DIR)
	$(GOOSE) --emit-runtime $(BUILD_DIR)/goose_runtime.c
	$(GOOSE) --include pal/io/pal_io.h --include pal/net/pal_net.h --include pal/crypto/pal_crypto.h -o $(BUILD_DIR)/test_sql_v4.c tests/unit/test_sql_v4.goose
	$(CC) $(CFLAGS) $(BUILD_DIR)/test_sql_v4.c $(BUILD_DIR)/goose_runtime.c -o $(BUILD_DIR)/test_sql_v4 -lm -pthread
	./$(BUILD_DIR)/test_sql_v4

test-pgwire: build-server
	python3 tests/integration/test_pgwire.py

test-security: build-server
	python3 tests/integration/test_security_tls_mvcc.py

test-real: build-server
	python3 tests/integration/test_real_workload.py

test-float: build-server
	python3 tests/integration/test_float_and_audit.py

test-index: build-server
	python3 tests/integration/test_secondary_index_and_crash.py

test-fk: build-server
	python3 tests/integration/test_foreign_keys.py

test-rbac: build-server
	python3 tests/integration/test_rbac.py

test-fuzz: build-server
	python3 tests/integration/test_security_fuzz.py

test: test-storage test-v0010 test-advanced test-v2 test-v3 test-v4 test-pgwire test-security test-real test-float test-index test-fk test-rbac test-fuzz

clean:
	rm -rf $(BUILD_DIR)
