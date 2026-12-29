# frozen_string_literal: true

# Exercises the real signer page and database with a fictional template. The
# branching test switch is scoped to this example and never enables production.
RSpec.describe 'Branching area save' do
  # The signer owns its transaction and deliberately rejects nested ones.
  self.use_transactional_tests = false

  around do |example|
    previous = ENV.fetch('DOCUSEAL_BRANCHING_TEST_MODE', nil)
    ENV['DOCUSEAL_BRANCHING_TEST_MODE'] = 'true'
    example.run
  ensure
    ENV['DOCUSEAL_BRANCHING_TEST_MODE'] = previous
  end

  after { @fictional_account&.destroy! }

  it 'persists a clicked multi-select choice before an anchor refresh' do
    expect(ActiveRecord::Base.connection.transaction_open?).to be(false)
    account = @fictional_account = create(:account)
    author = create(:user, account: account)
    template = create(:template, account: account, author: author,
                                 attachment_count: 3, only_field_types: %w[radio multiple])
    documents = template.schema.map { |document| document.fetch('attachment_uuid') }
    fields = template.fields.select do |field|
      field.fetch('areas').first.fetch('attachment_uuid') == documents.first
    end
    anchor = fields.find { |field| field['type'] == 'radio' }
    multiple = fields.find { |field| field['type'] == 'multiple' }
    anchor.fetch('areas').first['y'] = 0.1
    multiple['required'] = false
    option_uuid = multiple.fetch('options').first.fetch('uuid')
    multiple['areas'] = [multiple.fetch('areas').first.merge('y' => 0.3, 'option_uuid' => option_uuid)]
    page_node = lambda do |document, following|
      { 'type' => 'page', 'page' => { 'attachment_uuid' => document, 'page' => 0 }, 'next' => following }
    end
    graph = { 'entry' => 'common', 'nodes' => {
      'common' => page_node.call(documents.first, 'choice'),
      'choice' => { 'type' => 'choice', 'field_uuid' => anchor.fetch('uuid'),
                    'choices' => anchor.fetch('options').each_with_index.to_h do |option, index|
                      [option.fetch('uuid'), index.zero? ? 'first' : 'second']
                    end },
      'first' => page_node.call(documents[1], nil),
      'second' => page_node.call(documents[2], nil)
    } }
    template.update!(fields: fields, page_branching: graph)
    submission = create(:submission, template: template, created_by_user: author)
    submitter = create(:submitter, submission: submission, uuid: template.submitters.first.fetch('uuid'),
                                   email: 'fictional@example.invalid')

    visit submit_form_path(slug: submitter.slug)
    page.execute_script <<~JS
      sessionStorage.removeItem('fictionalFetches');
      const originalFetch = window.fetch;
      window.fetch = async (...args) => {
        const response = await originalFetch(...args);
        const calls = JSON.parse(sessionStorage.getItem('fictionalFetches') || '[]');
        const body = response.ok ? null : await response.clone().text();
        calls.push({ status: response.status, refresh: response.headers.get('X-Branch-Refresh'), body });
        sessionStorage.setItem('fictionalFetches', JSON.stringify(calls));
        return response;
      };
    JS
    choose anchor.fetch('options').first.fetch('value')
    find('.field-area input[type="checkbox"][aria-label="Red"]').click

    # Both values must survive the real server response and browser reload.
    deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 15
    loop do
      begin
        break if page.evaluate_script("performance.getEntriesByType('navigation')[0].type") == 'reload'
      rescue StandardError => e
        # The original execution context can disappear during navigation.
        raise unless e.class.name.start_with?('Ferrum::')
      end
      if Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
        saved = submitter.reload.values.slice(anchor.fetch('uuid'), multiple.fetch('uuid'))
        calls = page.evaluate_script("sessionStorage.getItem('fictionalFetches')")
        raise "Branch refresh did not finish; fictional saved values: #{saved.inspect}; fetches: #{calls}"
      end

      sleep 0.05
    end
    expect(submitter.reload.values[anchor.fetch('uuid')]).to eq('Girl')
    expect(submitter.values[multiple.fetch('uuid')]).to eq(['Red'])
    expect(submitter.completed_at).to be_nil
  end
end
