#!/bin/zsh
# 跑全部自动测试：不联网，不碰真实微信、剪贴板和档案。几组互不相干，同时跑
#   ./test.sh          和正式版一样开优化编译
#   FAST=1 ./test.sh   不优化，编译更快，改代码时用
set -e
cd "${0:A:h}"
T=$(mktemp -d); trap 'rm -rf "${T:?}"' EXIT
OPT=-O; [ -n "$FAST" ] && OPT=-Onone
swiftc $OPT -swift-version 5 -target $(uname -m)-apple-macos14.0 -o "$T/test" Sources/{Capture,Parser,Presets,Generator,Engine,Knowledge,Brain,Model}.swift Tests/main.swift
NAMES=($(sed -n 's/^try await group("\(.*\)").*/\1/p' Tests/main.swift)); PIDS=(); BAD=0
for g in $NAMES; do TMPDIR="$T/" "$T/test" $g > "$T/$g.log" 2>&1 & PIDS+=($!); done
for i in {1..$#PIDS}; do wait $PIDS[$i] || { BAD=1; echo "—— $NAMES[$i] 没通过"; tail -3 "$T/$NAMES[$i].log"; }; done
cat "$T"/*.log | grep -E '^(通过|失败) ' | sort -r
echo "共 $(cat "$T"/*.log | grep -c '^通过 ') 项通过，$(cat "$T"/*.log | grep -c '^失败 ' || true) 项失败，$#PIDS 组"
exit $BAD
