# frozen_string_literal: true

class TemplateDocumentsModifyController < ApplicationController
  load_and_authorize_resource :template

  def create
    authorize!(:update, @template)

    documents_layout =
      params.require(:documents).map do |item|
        item.permit(:attachment_uuid,
                    pages: [:attachment_uuid, :page, :rotate,
                            { redact: [%i[x y w h color]], replaced_page: %i[attachment_uuid page] }]).to_h
      end

    conflict = false
    Template.transaction do
      @template.lock!
      if !@template.page_branching.nil? &&
         request.headers['X-Branching-Revision'] != Branching::ConvertCheckboxGroup.revision(@template)
        conflict = true
        next
      end

      Templates::ModifyDocuments.call(@template, documents_layout)
    end
    return render json: { error: 'The template changed; reload before editing pages' }, status: :conflict if conflict

    render json: {
      schema: @template.schema,
      fields: @template.fields,
      submitters: @template.submitters,
      page_branching: @template.page_branching,
      branching_revision: Branching::ConvertCheckboxGroup.revision(@template),
      documents: @template.schema_documents.reload.preload(:blob, preview_images_attachments: :blob).as_json(
        methods: %i[metadata signed_key],
        include: {
          preview_images: { methods: %i[url metadata filename] }
        }
      )
    }
  rescue Templates::ModifyDocuments::InvalidLayout
    render json: { error: I18n.t(:unable_to_save) }, status: :unprocessable_content
  end
end
