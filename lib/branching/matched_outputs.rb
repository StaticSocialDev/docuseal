# frozen_string_literal: true

module Branching
  # This unfinished feature is available only in the already isolated
  # branching test mode, and only with its own explicit test switch.
  module MatchedOutputs
    module_function

    def enabled?(submission)
      ENV['DOCUSEAL_MATCHED_OUTPUTS_TEST_MODE'] == 'true' && submission.branching_test_mode?
    end
  end
end
