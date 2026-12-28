# frozen_string_literal: true

module Branching
  # Read-only inventory for operators. An old claim may still have a live
  # worker; an old notification boundary does not prove delivery or failure.
  module CompletionRecoveryReport
    DEFAULT_AGE_SECONDS = 120
    MAX_SAMPLE = 100

    module_function

    def call(now: Time.current, age_seconds: DEFAULT_AGE_SECONDS, sample_size: MAX_SAMPLE)
      unless age_seconds.is_a?(Integer) && age_seconds.positive?
        raise ArgumentError,
              'Age must be a positive number of seconds'
      end
      raise ArgumentError, 'Sample size is out of range' unless sample_size.is_a?(Integer) && sample_size.between?(1,
                                                                                                                   MAX_SAMPLE)

      unfinished = BranchCompletionWork.where(finished_at: nil)
      cutoff = now - age_seconds
      unstarted = unfinished.where(processing_token: nil, processing_started_at: nil, side_effects_started_at: nil)
                            .where('created_at <= ?', cutoff)
      preparing = unfinished.where(side_effects_started_at: nil)
                            .where('processing_token IS NOT NULL OR processing_started_at IS NOT NULL')
                            .where('COALESCE(processing_started_at, created_at) <= ?', cutoff)
      notifying = unfinished.where.not(side_effects_started_at: nil).where('side_effects_started_at <= ?', cutoff)

      {
        observed_at: now.utc.iso8601,
        age_seconds:,
        unstarted: summarize(unstarted, 'created_at', sample_size),
        preparing: summarize(preparing, 'COALESCE(processing_started_at, created_at)', sample_size),
        notification_started: summarize(notifying, 'side_effects_started_at', sample_size)
      }
    end

    def summarize(scope, timestamp, sample_size)
      count = scope.count
      ids = scope.order(Arel.sql("#{timestamp} ASC"), :id).limit(sample_size).pluck(:id)
      { count:, sample_work_ids: ids, sample_truncated: count > ids.length }
    end
    private_class_method :summarize
  end
end
