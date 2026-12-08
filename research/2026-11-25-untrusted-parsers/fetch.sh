#!/bin/bash
# Puts the drafts' code this folder tests in <dir>, each at the commit it was tested at.
# usage: fetch.sh <dir>     (run inside a clone of amontlabs/silo)
set -e; D=$(mkdir -p $1; cd $1; pwd)
pin() { git fetch -q origin "$2" && mkdir -p $D/$1 && git archive "$2" "${@:3}" | tar -x -C $D/$1; }
pin 385 c0f908d9c55150e7bc9f302f71efdcb515f5aaeb research/2026-11-24-spend-budgets       # spend boundary, with #374's code
pin 386 ee76a94534a6844cc5543a824d1f154da0f5d7e3 research/2026-11-25-record-format        # record writer and verify
pin 379 bf0bbabc012ededec4884e306d949b1b790f2d8a research/2026-11-25-credential-brokering # SSH agent, metadata server
pin 381 b60afd244e3ed748bd67b4b80b624356f21270da research/2026-11-25-linux-main/proto     # ext4 reader
pin 384 4128499d1f15e465c37abd7199179700beafefee research/2026-11-25-port-previews research/2026-11-25-local-models
pin 378 f4a7e924a5263387880602b36ccc2440bb8e120b research/2026-11-25-techniques-from-two-tools/closed-network
pin 380 fc8c2985ece30cd2e72dbd74cb8ff5031368bb99 research/2026-11-25-gvproxy-component    # gvproxy-silo.patch
ls $D
