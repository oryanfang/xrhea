#!/bin/sh
# Mac 上跑低电量模式规则的单元测试：sh tests/run.sh
set -e
cd "$(dirname "$0")/.."
out="$(mktemp -d)"
trap 'rm -rf "$out"' EXIT
clang -Wall -Wextra -Werror -framework Foundation -IShared Shared/XRHLowPowerRules.m tests/test_lowpower.m -o "$out/tests"
"$out/tests"
