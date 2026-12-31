# frozen_string_literal: true

module Branching
  # Requeue only completion work that has never been claimed by a worker.
  # This is not a scheduler, a stale-claim reaper, or a failover mechanism.
  module RecoverUnstartedCompletions
    RETRY_AFTER = 1.minute
    BATCH_SIZE = 100

    module_function

    def call(now: Time.current, after_id: nil)
      if !after_id.nil? && (!after_id.is_a?(Integer) || after_id.negative?)
        raise ArgumentError, 'Invalid recovery cursor'
      end

      due = eligible(now)
      due = due.where('branch_completion_works.id > ?', after_id) unless after_id.nil?
      ids = due.order(:id).limit(BATCH_SIZE).pluck(:id)
      queued = 0
      failed = 0

      ids.each do |id|
        # Two scans may see the same work. Only one may reserve this attempt.
        next unless eligible(now).where(id:).update_all(recovery_enqueued_at: now, updated_at: now) == 1

        work = BranchCompletionWork.find_by(id:)
        next unless work

        begin
          job_id = ProcessSubmitterCompletionJob.perform_async('submitter_id' => work.submitter_id,
                                                               'is_last' => work.is_last,
                                                               'branch_completion_work_id' => work.id)
          raise 'Completion job was not queued' if job_id.blank?

          queued += 1
        rescue StandardError => e
          failed += 1
          Rails.logger.error("Could not queue branch completion work #{work.id}: #{e.class}")
        end
      end
      result = { queued:, failed: }
      result[:next_after_id] = ids.size == BATCH_SIZE ? ids.last : 0 unless after_id.nil?
      result
    end

    def eligible(now)
      BranchCompletionWork.joins(submitter: :submission)
                          .where(processing_token: nil, processing_started_at: nil,
                                 side_effects_started_at: nil, finished_at: nil)
                          .where.not(submitters: { completed_at: nil })
                          .where.not(submissions: { template_page_branching: nil })
                          .where(branch_completion_works: { created_at: ..(now - RETRY_AFTER) })
                          .where('branch_completion_works.recovery_enqueued_at IS NULL OR ' \
                                 'branch_completion_works.recovery_enqueued_at <= ?', now - RETRY_AFTER)
    end
    private_class_method :eligible
  end
end
