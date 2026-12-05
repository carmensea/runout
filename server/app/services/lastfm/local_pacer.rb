module Lastfm
  # Request pacing within one process, kept in memory: for read-only tools that must write nothing to
  # the database (HistoryImport::CatchUpPreview). Same interface as Lastfm::RequestPacer, same default
  # interval. It doesn't coordinate with other processes, so a dry run during an import adds its own
  # one request per second to theirs.
  class LocalPacer
    attr_reader :interval

    def initialize(interval: RequestPacer::DEFAULT_INTERVAL, clock: -> { Process.clock_gettime(Process::CLOCK_MONOTONIC) },
                   sleeper: ->(seconds) { sleep(seconds) })
      @interval = Float(interval)
      @clock = clock
      @sleeper = sleeper
      @next_at = nil
    end

    # Blocks until this caller's slot. Returns the seconds waited.
    def reserve!
      now = @clock.call
      wait = @next_at ? [ @next_at - now, 0.0 ].max : 0.0
      @next_at = now + wait + @interval
      @sleeper.call(wait) if wait.positive?
      wait
    end

    def cool_down!(seconds)
      @next_at = [ @next_at || 0.0, @clock.call + Float(seconds) ].max
    end
  end
end
