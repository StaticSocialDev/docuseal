# frozen_string_literal: true

require_relative 'route_lock'
require_relative 'visible_values'

module Branching
  # Caller must hold the submission row lock and recheck signer authorization.
  module VisiblePages
    module_function

    def call(submitter)
      submission = submitter.submission
      raise InvalidRoute, 'Branching is not configured' if submission.template_page_branching.nil?

      state = RouteLock.read_state(submission)
      values = VisibleValues.call(submission, state)
      assert_documents_match!(submission, state, values, include_submitter_uuid: submitter.uuid)
      state
    end

    def assert_documents_match!(submission, state, values, include_submitter_uuid: nil)
      schema = Submissions.filtered_conditions_schema(submission, values:, include_submitter_uuid:)
      allowed_documents = schema.pluck('attachment_uuid').to_set
      pages = state.fetch('pages') + state.fetch('output_pages', [])
      unless pages.all? { |page| allowed_documents.include?(page['attachment_uuid']) }
        raise InvalidRoute, 'The selected route conflicts with document conditions'
      end
    end
  end
end
