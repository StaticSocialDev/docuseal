# frozen_string_literal: true

RSpec.describe Templates::FindPdfiumAcroFields do
  describe '.build_field_properties' do
    it 'preserves descriptive PDF field names containing underscores' do
      field = double(
        name: 'purchaser_name', alternate_name: nil, type: :text,
        quadding: 0, comb?: false, format_js: nil, keystroke_js: nil, value: nil
      )
      widget = double(field:)

      expect(described_class.build_field_properties([widget])).to include(
        name: 'purchaser_name', type: 'text'
      )
    end
  end
end
