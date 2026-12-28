# frozen_string_literal: true

require 'set'
require_relative 'invalid_route'

module Branching
  # Validate placed required signatures on the selected route. A signature on
  # another route is not required for this route, just like any other field.
  module SignatureCoverage
    module_function

    def call(fields:, roles:, pages:)
      raise InvalidRoute, 'Missing signer roles' unless roles.is_a?(Array)

      selected = pages.map { |page| [page['attachment_uuid'], page['page']] }.to_set
      roles.each do |role|
        next if role['is_viewer']

        signatures = fields.select do |field|
          field['submitter_uuid'] == role['uuid'] && field['type'] == 'signature' &&
            field['required'].present? && field['readonly'].blank? && Array(field['areas']).any?
        end
        next if signatures.empty?

        active_areas = signatures.flat_map { |field| Array(field['areas']) }.select do |area|
          area.is_a?(Hash) && selected.include?([area['attachment_uuid'], area['page']])
        end
        unless active_areas.all? { |area| valid_geometry?(area) }
          raise InvalidRoute,
                "A required signature has invalid page placement for #{role['name'].presence || 'a signer'}"
        end
      end
      true
    end

    # DocuSeal stores page-relative coordinates: [0, 0] is the top left and
    # [1, 1] the bottom right. Permit tiny floating-point rounding at edges.
    def valid_geometry?(area)
      values = %w[x y w h].map { |key| area[key] }
      return false unless values.all? { |value| value.is_a?(Numeric) && value.finite? }

      x, y, width, height = values
      x >= 0 && y >= 0 && width.positive? && height.positive? &&
        x + width <= 1.0 + 1e-9 && y + height <= 1.0 + 1e-9
    end
    private_class_method :valid_geometry?
  end
end
