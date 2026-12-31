# frozen_string_literal: true

require_relative 'route_lock'
require_relative 'visible_values'
require_relative 'visible_pages'

module Branching
  # The caller holds the submission lock and has authorized staff access.
  module StaffView
    module_function

    def call(submission)
      state = RouteLock.read_state(submission)
      values = VisibleValues.call(submission, state)
      pending_owner = if state['pending_field']
                        submission.template_fields.find do |field|
                          field['uuid'] == state['pending_field']
                        end&.dig('submitter_uuid')
                      end
      VisiblePages.assert_documents_match!(submission, state, values, include_submitter_uuid: pending_owner)
      [state, values, pending_owner]
    end
  end
end
