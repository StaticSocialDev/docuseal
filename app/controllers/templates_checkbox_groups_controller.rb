# frozen_string_literal: true

class TemplatesCheckboxGroupsController < ApplicationController
  load_and_authorize_resource :template

  def create
    authorize!(:update, @template)
    attributes = params.require(:checkbox_group).permit(
      :expected_revision, :name, :required, :field_id, { option_ids: [], selections: %i[field_uuid value], draft: {} }
    ).to_h

    updated = Branching::ConvertCheckboxGroup.call(
      template: @template, expected_revision: attributes['expected_revision'], selections: attributes['selections'],
      name: attributes['name'], required: attributes['required'], draft: attributes['draft'],
      field_id: attributes['field_id'], option_ids: attributes['option_ids']
    )
    WebhookUrls.enqueue_events(updated, 'template.updated')

    render json: { fields: updated.fields, page_branching: updated.page_branching,
                   branching_revision: Branching::ConvertCheckboxGroup.revision(updated) }
  rescue Branching::ConvertCheckboxGroup::StaleTemplate => e
    render json: { error: e.message }, status: :conflict
  rescue Branching::InvalidRoute => e
    render json: { error: e.message }, status: :unprocessable_content
  rescue ActiveRecord::RecordNotSaved, ActiveRecord::RecordInvalid => e
    render json: { error: e.record.errors.full_messages.to_sentence }, status: :unprocessable_content
  end
end
