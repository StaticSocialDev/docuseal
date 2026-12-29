# frozen_string_literal: true

module Branching
  # New requests use the release setting or the isolated test switches.
  # Already-created branched requests must remain readable if the setting is
  # later turned off; their route was validated and frozen during creation.
  module MatchedOutputs
    module_function

    def enabled?(submission)
      return true if submission.persisted? && !submission.template_page_branching.nil?

      enabled_for_creation?(submission)
    end

    # after_create runs after the record is persisted, but its route has not
    # yet passed document preflight. Apply the creation gate at that point.
    def enabled_for_creation?(submission)
      return true if ENV['DOCUSEAL_BRANCHING_ENABLED'] == 'true'

      ENV['DOCUSEAL_MATCHED_OUTPUTS_TEST_MODE'] == 'true' && submission.branching_test_mode?
    end
  end
end
