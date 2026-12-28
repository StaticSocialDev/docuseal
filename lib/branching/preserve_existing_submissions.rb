# frozen_string_literal: true

module Branching
  # Called within the template update transaction when branching is enabled.
  # Lock the template first, matching the order used when requests are created.
  module PreserveExistingSubmissions
    TEMPLATE_ATTRIBUTES = %w[fields schema submitters preferences variables_schema page_branching].freeze

    module_function

    def call(template)
      previous = Template.lock.find(template.id)
      unless TEMPLATE_ATTRIBUTES.all? { |name| previous.public_send(name) == template.attribute_in_database(name) }
        template.errors.add(:base, 'The template changed; reload before enabling branching')
        throw :abort
      end

      Submission.where(template_id: template.id).find_each do |submission|
        next if submission.template_fields.present? && !submission.template_schema.nil?

        submission.with_lock do
          attributes = {}
          if submission.template_fields.blank?
            if previous.fields.blank?
              template.errors.add(:base, 'An existing request has no fields to preserve')
              throw :abort
            end

            attributes[:template_fields] = previous.fields.deep_dup
            attributes[:variables_schema] = previous.variables_schema&.deep_dup if submission.variables_schema.nil?
            attributes[:template_submitters] = previous.submitters.deep_dup if submission.template_submitters.blank?
          end
          attributes[:template_schema] = previous.schema.deep_dup if submission.template_schema.nil?
          submission.update_columns(attributes) if attributes.any?
        end
      end
    end
  end
end
