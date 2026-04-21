#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/gems/sorbet-runtime"
RBENV_VERSION=4.0.1 bundle exec ruby bench/bench_sig_validation.rb
