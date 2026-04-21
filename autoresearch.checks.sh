#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/gems/sorbet-runtime"

echo "Running sorbet-runtime tests..."
RBENV_VERSION=4.0.1 bundle exec ruby -e "
require './test/test_helper'
Dir.glob('./test/**/*.rb')
  .reject { |p| p.match(%r{^./test/types/fixtures/}) }
  .reject { |p| p.match(%r{^./test/wholesome/}) }
  .each { |p| require p }
" 2>&1

exit_code=$?
if [ $exit_code -eq 0 ]; then
  echo "CHECK tests=pass"
else
  echo "CHECK tests=fail"
fi

# Verify correctness of the benchmark itself
echo "Running bench correctness check..."
output=$(RBENV_VERSION=4.0.1 bundle exec ruby bench/bench_sig_validation.rb 2>&1)
if echo "$output" | grep -q "CHECK correctness=pass"; then
  echo "CHECK bench_correctness=pass"
else
  echo "CHECK bench_correctness=fail"
fi
