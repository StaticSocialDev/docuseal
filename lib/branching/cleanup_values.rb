# frozen_string_literal: true

require_relative 'invalid_route'

module Branching
  # Remove answers and request-specific defaults belonging exclusively to
  # unselected pages after all signers complete. The caller holds the lock.
  module CleanupValues
    ATTACHMENT_FIELD_TYPES = %w[image signature initials stamp payment kba file].freeze
    RETAINED_ATTACHMENT_NAME = 'branch_retained_attachments'

    module_function

    def call(submission, state)
      raise InvalidRoute, 'Cannot clean an unfinished route' if state['pending_field']

      fields = submission.template_fields
      areas = state['areas_by_field']
      raise InvalidRoute, 'Missing route fields' unless fields.is_a?(Array) && areas.is_a?(Hash)

      default_owners = Set.new
      inactive_attachment_fields = Hash.new { |hash, owner| hash[owner] = [] }
      attachment_candidates = Set.new
      inactive_by_owner = fields.each_with_object(Hash.new { |hash, owner| hash[owner] = [] }) do |field, result|
        next if field['areas'].blank? || areas.key?(field['uuid'])

        result[field['submitter_uuid']] << field['uuid']
        if ATTACHMENT_FIELD_TYPES.include?(field['type'])
          inactive_attachment_fields[field['submitter_uuid']] << field['uuid']
          add_candidate_values(attachment_candidates, field['default_value'])
        end
        next unless field.key?('default_value')

        submission.template_fields_will_change! if default_owners.empty?
        field.delete('default_value')
        default_owners.add(field['submitter_uuid'])
      end
      submission.save! if default_owners.any?

      signers = submission.submitters.reorder(:id).lock.to_a
      changed_signers = signers.filter_map do |signer|
        clean_signer!(signer, inactive_by_owner, inactive_attachment_fields, default_owners, attachment_candidates)
      end

      changed_signers | retain_inactive_attachments!(submission, signers, attachment_candidates)
    end

    def clean_signer!(signer, inactive_by_owner, inactive_attachment_fields, default_owners, attachment_candidates)
      raise InvalidRoute, 'Signer values must be a map' unless signer.values.is_a?(Hash)
      raise InvalidRoute, 'Signer preferences must be a map' unless signer.preferences.is_a?(Hash)

      inactive = inactive_by_owner[signer.uuid]
      defaults = signer.preferences['default_values']
      raise InvalidRoute, 'Signer defaults must be a map' if !defaults.nil? && !defaults.is_a?(Hash)

      inactive_attachment_fields[signer.uuid].each do |uuid|
        add_candidate_values(attachment_candidates, signer.values[uuid])
        add_candidate_values(attachment_candidates, defaults[uuid]) if defaults
      end

      removed_values = inactive & signer.values.keys
      removed_defaults = defaults ? inactive & defaults.keys : []
      return if removed_values.empty? && removed_defaults.empty? && default_owners.exclude?(signer.uuid)

      updates = {}
      updates[:values] = signer.values.except(*removed_values) if removed_values.any?
      if removed_defaults.any?
        preferences = signer.preferences.deep_dup
        preferences['default_values'] = defaults.except(*removed_defaults)
        updates[:preferences] = preferences
      end
      signer.update!(updates) if updates.any?
      signer.id
    end
    private_class_method :clean_signer!

    def add_candidate_values(candidates, value)
      Array.wrap(value).each { |item| candidates.add(item) if item.is_a?(String) && item.present? }
    end
    private_class_method :add_candidate_values

    # Keep attachment IDs and blobs for remembered signatures and previously
    # issued links, but remove unused-path files from the active association.
    # A file still referenced by the request, a signer, or event data stays active.
    def retain_inactive_attachments!(submission, signers, candidates)
      return [] if candidates.empty?

      strings = []
      data = [submission.attributes]
      data.concat(signers.map(&:attributes))
      data.concat(submission.submission_events.pluck(:data))
      collect_strings(data, strings)
      moved_signers = []

      signers.each do |signer|
        signer.attachments_attachments.where(uuid: candidates.to_a).find_each do |attachment|
          next if strings.any? { |string| string.include?(attachment.uuid) }

          attachment.update!(name: RETAINED_ATTACHMENT_NAME)
          moved_signers << signer.id
        end
      end
      moved_signers.uniq
    end
    private_class_method :retain_inactive_attachments!

    def collect_strings(value, strings)
      case value
      when Hash
        value.each do |key, item|
          collect_strings(key, strings)
          collect_strings(item, strings)
        end
      when Array
        value.each { |item| collect_strings(item, strings) }
      when String
        strings << value
      end
    end
    private_class_method :collect_strings
  end
end
