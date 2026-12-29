# frozen_string_literal: true

RSpec.describe 'PDF area keyboard controls' do
  it 'activates native checkbox, radio and multiple-choice areas with Space' do
    account = create(:account)
    author = create(:user, account: account)
    template = create(:template, account: account, author: author, only_field_types: %w[checkbox radio multiple])
    fields = template.fields.deep_dup
    checkbox = fields.find { |field| field['type'] == 'checkbox' }
    radio = fields.find { |field| field['type'] == 'radio' }
    multiple = fields.find { |field| field['type'] == 'multiple' }
    checkbox['areas'].first.merge!('x' => 0.1, 'y' => 0.1, 'w' => 0.035, 'h' => 0.035)
    radio['areas'] = radio.fetch('options').each_with_index.map do |option, index|
      radio['areas'].first.merge('x' => 0.1 + (index * 0.06), 'y' => 0.2, 'w' => 0.035, 'h' => 0.035,
                                 'option_uuid' => option.fetch('uuid'))
    end
    multiple['areas'] = [multiple['areas'].first.merge('x' => 0.1, 'y' => 0.3, 'w' => 0.035, 'h' => 0.035,
                                                       'option_uuid' => multiple.fetch('options').first.fetch('uuid'))]
    template.update!(fields: fields)
    submission = create(:submission, template: template, created_by_user: author)
    submitter = create(:submitter, submission: submission, uuid: template.submitters.first.fetch('uuid'),
                                   email: 'fictional@example.invalid')

    visit submit_form_path(slug: submitter.slug)
    area = '.field-area input'
    agree = find("#{area}[type='checkbox'][aria-label='Do you agree?']")
    agree.send_keys(:space)
    expect(agree).to be_checked

    choice = find("#{area}[type='radio'][aria-label='Girl']")
    choice.send_keys(:space)
    expect(choice).to be_checked

    color = find("#{area}[type='checkbox'][aria-label='Red']")
    color.send_keys(:space)
    expect(color).to be_checked
    color.send_keys(:space)
    expect(color).not_to be_checked
  end
end
