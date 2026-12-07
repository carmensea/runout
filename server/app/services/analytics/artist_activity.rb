module Analytics
  module ArtistActivity
    ROTATION_MIN_PLAYS = 5
    ROTATION_MAX_GAP = 1

    module_function

    # Input is a dense, chronological array of local months. Count the months and plays
    # inside the entire span, including a bridged month.
    def rotations(monthly)
      qualifying = monthly.each_index.select { |index| monthly[index].fetch(:plays) >= ROTATION_MIN_PLAYS }
      qualifying.slice_when { |left, right| right - left > ROTATION_MAX_GAP + 1 }.map do |run|
        span = monthly[run.first..run.last]
        peak = span.max_by { |month| month.fetch(:plays) }
        { startMonth: span.first.fetch(:month), endMonth: span.last.fetch(:month), months: span.size,
          plays: span.sum { |month| month.fetch(:plays) }, peakMonth: peak.fetch(:month), peakPlays: peak.fetch(:plays) }
      end
    end

    def monthly(counts)
      tally = counts.each_with_object(Hash.new(0)) { |(day, plays), sum| sum[day.beginning_of_month] += plays }
      month, last = tally.keys.minmax
      result = []
      while month <= last
        result << { month: month.strftime("%Y-%m"), plays: tally[month] }
        month = month.next_month
      end
      result
    end

    def days(counts, matrix = nil)
      top = counts.sort_by { |day, plays| [ -plays, day ] }.first(10).map { |day, plays| { date: day.iso8601, plays: plays } }
      best = counts.keys.sort.slice_when { |left, right| right - left > 1 }.max_by(&:length)
      result = { topDays: top, busiestDay: top.first,
                 longestStreak: { days: best.size, from: best.first.iso8601, to: best.last.iso8601 } }
      result[:weekdayHour] = matrix if matrix
      result
    end
  end
end
