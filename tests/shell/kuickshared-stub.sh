#!/bin/sh
# Stands in for kuickshared next to corebridge_contract_test and corebridge_daemon_test: CoreBridge starts it when no core is on the bus, and the test reads what it was started with.
printf '%s\n' "$*" >> "$KUICKSHARE_STUB_LOG"
