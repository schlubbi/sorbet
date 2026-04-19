# frozen_string_literal: true
# ar_metrics.rb — reusable measurement harness for autoresearch Ruby benches

require 'json'

module AR
  module_function

  STATE = {
    setup_us:   nil,
    iter_us:    nil,
    reps:       [],
    metrics:    {},
    checks:     {},
    fixtures:   {},
  }

  def fixture(name, &block)
    STATE[:fixtures][name.to_s] = block.call
  end

  def input
    ENV.fetch('AR_INPUT', 'default')
  end

  def setup(&block)
    t = monotonic_us
    block.call
    STATE[:setup_us] = monotonic_us - t
  end

  def bench(n_iter:, reps: Integer(ENV.fetch('AR_REPS', 5)),
            warmup: Integer(ENV.fetch('AR_WARMUP', 200)),
            &block)
    # Warmup
    warmup.times { block.call }

    reps.times do
      GC.start unless ENV['AR_NO_GC_RESET']
      gc_before    = GC.stat
      objs_before  = GC.stat(:total_allocated_objects)
      t = monotonic_us
      n_iter.times { block.call }
      elapsed = monotonic_us - t
      gc_after     = GC.stat
      objs_after   = GC.stat(:total_allocated_objects)

      STATE[:reps] << {
        wall_us:          elapsed,
        total_objects:    objs_after - objs_before,
        gc_time_us:       (((gc_after[:time] || 0) - (gc_before[:time] || 0)) * 1_000),
        major_gc_count:   gc_after[:major_gc_count]    - gc_before[:major_gc_count],
        minor_gc_count:   gc_after[:minor_gc_count]    - gc_before[:minor_gc_count],
        heap_live_slots:  gc_after[:heap_live_slots],
      }
    end

    # Best rep for primary (min wall), plus noise band
    walls = STATE[:reps].map { _1[:wall_us] }
    STATE[:iter_us]  = walls.min
    STATE[:metrics][:wall_time_us]       = walls.min
    STATE[:metrics][:wall_time_us_band_pct] = band_pct(walls)

    # Guardrails — median across reps
    %i[total_objects gc_time_us major_gc_count minor_gc_count].each do |k|
      vals = STATE[:reps].map { _1[k] }
      STATE[:metrics][k] = median(vals)
      STATE[:metrics][:"#{k}_band_pct"] = band_pct(vals)
    end

    # Heap / RSS
    STATE[:metrics][:heap_live_slots] = GC.stat(:heap_live_slots)
    STATE[:metrics][:rss_bytes]       = rss_bytes

    GC.start
    STATE[:metrics][:retained_memsize] = GC.stat(:heap_live_slots) * 40

    # YJIT stats
    if defined?(RubyVM::YJIT) && RubyVM::YJIT.enabled?
      stats = RubyVM::YJIT.runtime_stats
      STATE[:metrics][:yjit_deopts]             = stats[:deopts] || stats[:count_exits] || 0
      STATE[:metrics][:yjit_invalidation_count] = stats[:invalidation_count] || 0
    end

    # Profile on last rep if requested
    if ENV['VERNIER_PROFILE']
      require 'vernier'
      Vernier.profile(mode: :wall, out: 'profile.json') { n_iter.times { block.call } }
      $stderr.puts "Wrote profile.json"
    end
  end

  def check(name, ok)
    STATE[:checks][name.to_s] = ok ? 'pass' : 'fail'
  end

  def correctness(&block)
    check(:correctness, !!block.call)
  rescue StandardError => e
    STATE[:checks]['correctness'] = 'fail'
    $stderr.puts "correctness raised: #{e.class}: #{e.message}"
  end

  def emit
    STATE[:metrics][:setup_us]    = STATE[:setup_us]    if STATE[:setup_us]
    STATE[:metrics][:iter_us]     = STATE[:iter_us]     if STATE[:iter_us]
    STATE[:metrics].each do |k, v|
      next if v.nil?
      puts "METRIC #{k}=#{v}"
    end
    STATE[:checks].each do |k, v|
      puts "CHECK #{k}=#{v}"
    end
  end

  # --- helpers ---

  def monotonic_us
    Process.clock_gettime(Process::CLOCK_MONOTONIC, :microsecond)
  end

  def median(a)
    sorted = a.sort
    n = sorted.length
    return 0 if n.zero?
    n.odd? ? sorted[n / 2] : (sorted[n/2 - 1] + sorted[n/2]) / 2.0
  end

  def band_pct(vals)
    return 0.0 if vals.length < 2
    mean = vals.sum.to_f / vals.length
    return 0.0 if mean.zero?
    variance = vals.sum { |v| (v - mean)**2 } / vals.length
    stddev = Math.sqrt(variance)
    (stddev / mean * 100).round(3)
  end

  def rss_bytes
    case RUBY_PLATFORM
    when /darwin/
      `ps -o rss= -p #{Process.pid}`.to_i * 1024
    when /linux/
      File.read("/proc/#{Process.pid}/status")[/VmRSS:\s+(\d+)/, 1].to_i * 1024
    else
      0
    end
  rescue
    0
  end
end
