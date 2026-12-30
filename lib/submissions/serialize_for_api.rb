# frozen_string_literal: true

require_relative '../branching/route_lock'
require_relative '../branching/visible_values'
require_relative '../branching/visible_pages'
require_relative '../branching/artifact_urls'

module Submissions
  module SerializeForApi
    SERIALIZE_PARAMS = {
      only: %i[id name slug source submitters_order expire_at created_at updated_at archived_at],
      include: {
        submitters: { only: %i[id] },
        template: { only: %i[id name external_id created_at updated_at],
                    methods: %i[folder_name] },
        created_by_user: { only: %i[id email first_name last_name] }
      }
    }.freeze

    module_function

    def call(submission, submitters = nil, params = {}, with_events: true, with_documents: true, with_values: true,
             expires_at: Accounts.link_expires_at(Account.new(id: submission.account_id)), branch_locked: false,
             branch_fields_unavailable: false)
      include_fields = params[:include].to_s.include?('fields')
      if !submission.template_page_branching.nil? && (with_values || include_fields) && !branch_locked
        return serialize_branch_snapshot(
          submission, submitters, params, include_fields:, with_events:, with_documents:, with_values:, expires_at:
        )
      end

      submitters ||= submission.submitters.preload(documents_attachments: :blob, attachments_attachments: :blob)
      branched = !submission.template_page_branching.nil?
      submitter_params = branched && branch_fields_unavailable ? params.merge(include: '') : params

      serialized_submitters = submitters.map do |submitter|
        Submitters::SerializeForApi.call(submitter, with_documents: with_documents,
                                                    with_events: false, with_values:, params: submitter_params,
                                                    expires_at:)
      end

      json = submission.as_json(SERIALIZE_PARAMS)

      json['variables'] = (submission.variables || {}).as_json
      json['created_by_user'] ||= nil
      json['template'] ||= nil

      if with_events
        json['submission_events'] = Submitters::SerializeForApi.serialize_events(submission.submission_events)
      end

      add_fields(json, submission, branched:, branch_fields_unavailable:) if include_fields

      if submission.completed_at?
        add_completed_details(json, submission, submitters, serialized_submitters, params,
                              with_documents:, expires_at:, branched:)
      else
        json['documents'] = [] if with_documents
        json['audit_log_url'] = nil
        json['combined_document_url'] = nil
        json['status'] = submission.completed_at? ? 'completed' : build_status(submission, submitters)
      end

      json['completed_at'] = submission.completed_at.as_json
      json['submitters'] = serialized_submitters

      json
    end

    def serialize_branch_snapshot(submission, submitters, params, include_fields:, with_events:, with_documents:,
                                  with_values:, expires_at:)
      signer_ids = submitters&.map(&:id)
      Submission.transaction do
        current = Submission.lock.find(submission.id)
        raise Branching::InvalidRoute, 'Branching is not configured' if current.template_page_branching.nil?

        signers = current.submitters
        signers = signers.where(id: signer_ids) if signer_ids
        signers = signers.preload(documents_attachments: :blob, attachments_attachments: :blob)
        # A single incompatible request should not prevent an otherwise
        # useful submission list from loading. Its fields remain unavailable.
        unavailable = false
        if include_fields && !with_values
          begin
            visible_branch_fields(current)
          rescue Branching::InvalidRoute
            unavailable = true
          end
        end
        call(current, signers, params, with_events:, with_documents:, with_values:, expires_at:, branch_locked: true,
                                       branch_fields_unavailable: unavailable)
      end
    end
    private_class_method :serialize_branch_snapshot

    def add_fields(json, submission, branched:, branch_fields_unavailable:)
      json['fields'] = if branched
                         branch_fields_unavailable ? [] : visible_branch_fields(submission)
                       else
                         submission.template_fields || submission.template&.fields
                       end
    end
    private_class_method :add_fields

    def add_completed_details(json, submission, submitters, serialized_submitters, params, with_documents:, expires_at:,
                              branched:)
      last_submitter = submitters.select(&:completed_at?).max_by(&:completed_at)
      if with_documents
        json['documents'] = serialized_submitters.find do |item|
          item['id'] == last_submitter&.id
        end&.fetch('documents', []) || []
      end

      artifact_urls = Branching::ArtifactUrls.call(submission, expires_at:) if branched
      json['audit_log_url'] = branched ? artifact_urls[:audit] : submission.audit_log_url(expires_at:)
      json['combined_document_url'] =
        branched ? artifact_urls[:combined] : submission.combined_document_url(expires_at:)
      unless branched
        json['combined_document_url'] ||= maybe_build_combined_url(submitters, submission, params, expires_at:)
      end
      json['status'] = 'completed'
    end
    private_class_method :add_completed_details

    def visible_branch_fields(submission)
      state = Branching::RouteLock.read_state(submission)
      values = Branching::VisibleValues.call(submission, state)
      Branching::VisiblePages.assert_documents_match!(submission, state, values)
      submission.template_fields.filter_map do |field|
        next field if field['areas'].blank?

        areas = state['areas_by_field'][field['uuid']]
        field.merge('areas' => areas.deep_dup) if areas
      end
    end
    private_class_method :visible_branch_fields

    def build_status(submission, submitters)
      if submitters.any?(&:declined_at?)
        'declined'
      else
        submission.expired? ? 'expired' : 'pending'
      end
    end

    def maybe_build_combined_url(submitters, submission, params, expires_at: nil)
      return unless submission.completed_at?

      attachment = submission.combined_document_attachment

      if !attachment && params[:include].to_s.include?('combined_document_url')
        submitter = submitters.select(&:completed_at?).max_by(&:completed_at)

        attachment = Submissions::EnsureCombinedGenerated.call(submitter)
      end

      ActiveStorage::Blob.proxy_url(attachment.blob, expires_at:) if attachment
    end
  end
end
