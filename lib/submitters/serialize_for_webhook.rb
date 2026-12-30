# frozen_string_literal: true

require_relative '../branching/visible_pages'
require_relative '../branching/result_pdf'
require_relative '../branching/artifact_urls'

module Submitters
  module SerializeForWebhook
    SERIALIZE_PARAMS = {
      methods: %i[status application_key],
      only: %i[id submission_id email phone name ua ip sent_at opened_at
               completed_at declined_at created_at updated_at external_id metadata]
    }.freeze

    module_function

    def call(submitter, expires_at: Accounts.link_expires_at(Account.new(id: submitter.account_id)))
      ActiveRecord::Associations::Preloader.new(
        records: [submitter], associations: [{ documents_attachments: :blob, attachments_attachments: :blob }]
      ).call

      values = build_values_array(submitter, expires_at:)
      documents = build_documents_array(submitter, expires_at:)

      submission = submitter.submission
      branched = !submission.template_page_branching.nil?
      artifact_urls = Branching::ArtifactUrls.call(submission, expires_at:) if branched

      submitter_name = (submission.template_submitters ||
                        submission.template.submitters).find { |e| e['uuid'] == submitter.uuid }['name']

      decline_reason =
        submitter.declined_at? ? submitter.submission_events.find_by(event_type: :decline_form).data['reason'] : nil

      submitter.as_json(SERIALIZE_PARAMS)
               .merge('decline_reason' => decline_reason,
                      'role' => submitter_name,
                      'preferences' => submitter.preferences.except('default_values'),
                      'values' => values,
                      'documents' => documents,
                      'audit_log_url' =>
                        branched ? artifact_urls[:audit] : submitter.submission.audit_log_url(expires_at:),
                      'submission_url' => r.submissions_preview_url(submission.slug, **Docuseal.default_url_options),
                      'template' => submission.template.as_json(
                        only: %i[id name external_id created_at updated_at], methods: %i[folder_name]
                      ),
                      'submission' => {
                        'id' => submission.id,
                        'audit_log_url' => branched ? artifact_urls[:audit] : submission.audit_log_url(expires_at:),
                        'combined_document_url' =>
                          branched ? artifact_urls[:combined] : submission.combined_document_url(expires_at:),
                        'status' => build_submission_status(submission),
                        'url' => r.submissions_preview_url(submission.slug, **Docuseal.default_url_options),
                        'variables' => (submission.variables || {}).as_json,
                        'created_at' => submission.created_at.as_json
                      })
    end

    def build_values_array(submitter, expires_at: nil)
      build_field_arrays(submitter, expires_at:).fetch(:values)
    end

    def build_fields_array(submitter, expires_at: nil)
      build_field_arrays(submitter, expires_at:).fetch(:fields)
    end

    # Read the signer and route together under the same lock as branch writes.
    # This keeps stored answers for an unfinished route without exposing them
    # through the API or webhook's values/fields arrays.
    def build_field_arrays(submitter, expires_at: nil)
      submission = submitter.submission
      return serialize_field_arrays(submitter, nil, expires_at:) if submission.template_page_branching.nil?

      Submission.transaction do
        submission = Submission.lock.find(submission.id)
        raise Branching::InvalidRoute, 'Branching is not configured' if submission.template_page_branching.nil?

        fresh_submitter = submission.submitters.find(submitter.id)
        fresh_submitter.association(:submission).target = submission
        state = Branching::VisiblePages.call(fresh_submitter)
        serialize_field_arrays(fresh_submitter, state, expires_at:)
      end
    end

    def serialize_field_arrays(submitter, state, expires_at: nil)
      fields = submitter.submission.template_fields.presence || submitter.submission&.template&.fields || []
      attachments_index = submitter.attachments.index_by(&:uuid)
      submitter_field_counters = Hash.new { 0 }
      values = []
      serialized_fields = []

      fields.each do |field|
        submitter_field_counters[field['type']] += 1

        next if field['submitter_uuid'] != submitter.uuid
        next if field['type'] == 'heading'
        next if state && field['areas'].present? && !state['areas_by_field'].key?(field['uuid'])

        field_name =
          field['name'].presence || "#{field['type'].titleize} Field #{submitter_field_counters[field['type']]}"

        next if !submitter.values.key?(field['uuid']) && !submitter.completed_at?

        value = fetch_field_value(field, submitter.values[field['uuid']], attachments_index, expires_at:)

        values << { 'field' => field_name, 'value' => value }
        serialized_fields << { 'name' => field_name, 'uuid' => field['uuid'], 'value' => value,
                               'readonly' => field['readonly'] == true }
      end
      { values:, fields: serialized_fields }
    end

    def build_submission_status(submission)
      if submission.completed_at?
        'completed'
      elsif submission.submitters.any?(&:declined_at?)
        'declined'
      else
        submission.expired? ? 'expired' : 'pending'
      end
    end

    def build_documents_array(submitter, expires_at: nil)
      unless submitter.submission.template_page_branching.nil?
        return build_branch_documents_array(submitter,
                                            expires_at:)
      end

      submitter.documents.map do |attachment|
        {
          'name' => FilenameUtils.basename(attachment.blob[:filename]),
          'url' => rails_storage_proxy_url(attachment, expires_at:)
        }
      end
    end

    def build_branch_documents_array(submitter, expires_at:)
      Submission.transaction do
        submission = Submission.lock.find(submitter.submission_id)
        fresh = submission.submitters.find(submitter.id)
        fresh.association(:submission).target = submission
        next [] unless fresh.completed_at? && submission.branching_locked_route

        state = Branching::VisiblePages.call(fresh)
        next [] if state['pending_field']
        next [] unless LockEvent.exists?(key: "result_attachments:#{fresh.id}", event_name: :complete)

        attachments = fresh.documents_attachments.includes(:blob).to_a
        next [] unless attachments.one? &&
                       attachments.first.metadata['original_uuid'] == Branching::ResultPdf.output_uuid(submission) &&
                       attachments.first.blob&.content_type == 'application/pdf'

        attachment = attachments.first
        [{ 'name' => FilenameUtils.basename(attachment.blob[:filename]),
           'url' => rails_storage_proxy_url(attachment, expires_at:) }]
      end
    end
    private_class_method :build_branch_documents_array

    def fetch_field_value(field, value, attachments_index, expires_at: nil)
      if field['type'].in?(%w[image signature initials stamp payment kba])
        rails_storage_proxy_url(attachments_index[value], expires_at:)
      elsif field['type'] == 'file'
        Array.wrap(value).compact_blank.filter_map { |e| rails_storage_proxy_url(attachments_index[e], expires_at:) }
      else
        value
      end
    end

    def rails_storage_proxy_url(attachment, expires_at: nil)
      return if attachment.blank?

      ActiveStorage::Blob.proxy_url(attachment.blob, expires_at:)
    end

    def r
      Rails.application.routes.url_helpers
    end
  end
end
