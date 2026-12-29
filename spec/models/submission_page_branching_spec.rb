# frozen_string_literal: true

RSpec.describe Submission do
  let(:author) { create(:user) }
  let(:template) { create(:template, account: author.account, author:, attachment_count: 0) }
  let(:graph) { { 'entry' => 'common', 'nodes' => { 'common' => { 'type' => 'page' } } } }

  before do
    template.update!(fields: [{ 'uuid' => 'field', 'name' => 'Original' }],
                     schema: [{ 'attachment_uuid' => 'document', 'name' => 'Original PDF' }])
  end

  context 'when the release setting is enabled' do
    around do |example|
      keys = %w[DOCUSEAL_BRANCHING_ENABLED DOCUSEAL_BRANCHING_TEST_MODE
                DOCUSEAL_BRANCHING_ISOLATED_PRODUCTION_TEST DOCUSEAL_MATCHED_OUTPUTS_TEST_MODE]
      previous = keys.to_h { |key| [key, ENV.fetch(key, nil)] }
      keys.each { |key| ENV.delete(key) }
      ENV['DOCUSEAL_BRANCHING_ENABLED'] = 'true'
      example.run
    ensure
      previous.each { |key, value| value.nil? ? ENV.delete(key) : ENV[key] = value }
    end

    it 'accepts new branched requests without the isolated test switches' do
      template.update!(page_branching: graph)
      submission = described_class.new(template: template, account: template.account)
      allow(Branching::SnapshotDocuments).to receive(:call)

      expect(submission.branching_test_mode?).to be(false)
      expect(submission.branching_enabled?).to be(true)
      expect(Branching::MatchedOutputs.enabled_for_creation?(submission)).to be(true)
      expect(submission.save).to be(true)
      expect(submission.reload.template_page_branching).to eq(graph)
    end

    it 'rejects a route if its template changed after validation' do
      template.update!(page_branching: graph)
      submission = described_class.new(template: template, account: template.account)
      expect(submission).to be_valid
      template.update!(fields: [{ 'uuid' => 'changed' }])

      expect { submission.save! }.to raise_error(Branching::InvalidRoute, /template changed/i)
      expect(submission).to be_new_record
    end

    it 'keeps existing requests readable when new branched requests are disabled' do
      template.update!(page_branching: graph)
      submission = described_class.new(template: template, account: template.account)
      allow(Branching::SnapshotDocuments).to receive(:call)
      submission.save!
      ENV.delete('DOCUSEAL_BRANCHING_ENABLED')

      expect(Branching::MatchedOutputs.enabled?(submission.reload)).to be(true)
      expect(Branching::MatchedOutputs.enabled_for_creation?(submission)).to be(false)
      expect(described_class.new(template: template, account: template.account)).not_to be_valid
    end
  end

  it 'preserves native behavior for a request created before branching was added to its template' do
    submission = described_class.create!(template: template, account: template.account)
    expect(submission.template_page_branching).to be_nil

    template.update!(page_branching: graph)
    submission.reload.save!
    expect(submission.reload.template_page_branching).to be_nil
  end

  it 'freezes existing request fields and schema before enabling branching and changing the template' do
    submission = described_class.create!(template: template, account: template.account)
    stale_submission = described_class.find(submission.id)

    template.update!(page_branching: graph, fields: [{ 'uuid' => 'new', 'name' => 'Changed' }],
                     schema: [{ 'attachment_uuid' => 'new-document' }])
    expect(submission.reload.template_fields).to eq([{ 'uuid' => 'field', 'name' => 'Original' }])
    expect(submission.template_schema).to eq([{ 'attachment_uuid' => 'document', 'name' => 'Original PDF' }])
    expect(submission.template_page_branching).to be_nil

    Submissions.update_template_fields!(stale_submission)
    expect(stale_submission.template_fields).to eq([{ 'uuid' => 'field', 'name' => 'Original' }])
    expect(submission.reload.template_fields).to eq(stale_submission.template_fields)
  end

  it 'preserves customized request snapshots and existing roles' do
    submission = described_class.create!(template: template, account: template.account,
                                         template_fields: [{ 'uuid' => 'custom' }],
                                         template_schema: [{ 'attachment_uuid' => 'custom-document' }],
                                         template_submitters: [{ 'uuid' => 'custom-role' }])
    template.update!(page_branching: graph, fields: [{ 'uuid' => 'new' }], schema: [])

    expect(submission.reload.template_fields).to eq([{ 'uuid' => 'custom' }])
    expect(submission.template_schema).to eq([{ 'attachment_uuid' => 'custom-document' }])
    expect(submission.template_submitters).to eq([{ 'uuid' => 'custom-role' }])
  end

  it 'keeps a customized field snapshot while protecting its missing schema' do
    submission = described_class.create!(template: template, account: template.account,
                                         template_fields: [{ 'uuid' => 'custom' }])
    stale_submission = described_class.find(submission.id)
    template.update!(page_branching: graph, schema: [{ 'attachment_uuid' => 'new-document' }])

    Submissions.update_template_fields!(stale_submission)
    expect(stale_submission.template_fields).to eq([{ 'uuid' => 'custom' }])
    expect(stale_submission.template_schema).to eq([{ 'attachment_uuid' => 'document', 'name' => 'Original PDF' }])
  end

  it 'rejects an outdated edit before freezing requests or enabling branching' do
    submission = described_class.create!(template: template, account: template.account)
    stale_template = Template.find(template.id)
    template.update!(fields: [{ 'uuid' => 'later' }])

    expect { stale_template.update!(page_branching: graph) }.to raise_error(ActiveRecord::RecordNotSaved)
    expect(template.reload.page_branching).to be_nil
    expect(submission.reload.template_fields).to be_nil
  end

  it 'does not enable branching when an empty original field list cannot be preserved' do
    template.update!(fields: [])
    partial = described_class.create!(template: template, account: template.account,
                                      template_fields: [{ 'uuid' => 'custom' }])
    submission = described_class.create!(template: template, account: template.account)
    expect { template.update!(page_branching: graph, fields: [{ 'uuid' => 'new' }]) }
      .to raise_error(ActiveRecord::RecordNotSaved)
    expect(template.reload.page_branching).to be_nil
    expect(submission.reload.template_fields).to be_nil
    expect(partial.reload.template_schema).to be_nil
  end

  it 'copies the graph, fields, and schema but prevents unfinished branching from being sent' do
    template.update!(page_branching: graph)
    submission = described_class.new(template: template, account: template.account)

    expect(submission).not_to be_valid
    expect(submission.errors.full_messages).to include('Page branching is not available for signing yet')
    expect(submission.template_page_branching).to eq(graph)
    expect(submission.template_fields).to eq(template.fields)
    expect(submission.template_schema).to eq(template.schema)

    template.page_branching['entry'] = 'changed'
    template.fields[0]['name'] = 'Changed'
    template.schema[0]['name'] = 'Changed PDF'
    expect(submission.template_page_branching['entry']).to eq('common')
    expect(submission.template_fields[0]['name']).to eq('Original')
    expect(submission.template_schema[0]['name']).to eq('Original PDF')
  end

  it 'does not treat an empty branching configuration as an unbranched request' do
    template.update!(page_branching: {})
    submission = described_class.new(template: template, account: template.account)

    expect(submission).not_to be_valid
    expect(submission.template_page_branching).to eq({})
    expect(submission.errors.full_messages).to include('Page branching is not available for signing yet')
  end

  it 'keeps fields already customized for the request while capturing the route' do
    template.update!(page_branching: graph)
    customized_fields = [{ 'uuid' => 'field', 'default_value' => 'Fictional prefill' }]
    submission = described_class.new(template: template, account: template.account,
                                     template_fields: customized_fields)

    submission.valid?
    expect(submission.template_fields).to eq(customized_fields)
    expect(submission.template_page_branching).to eq(graph)
    expect(submission.template_schema).to eq(template.schema)
  end

  it 'keeps the serialized snapshot after template changes when the temporary guard is bypassed for this test' do
    template.update!(page_branching: graph)
    submission = described_class.new(template: template, account: template.account)
    allow(submission).to receive(:page_branching_not_ready)
    allow(submission).to receive(:recheck_page_branching_before_create)
    allow(Branching::SnapshotDocuments).to receive(:call)
    submission.save!

    template.update!(page_branching: { 'entry' => 'later' }, fields: [{ 'uuid' => 'later' }], schema: [])
    expect(submission.reload.template_page_branching).to eq(graph)
    expect(submission.template_fields[0]['name']).to eq('Original')
    expect(submission.template_schema[0]['name']).to eq('Original PDF')
  end

  it 'preserves an old unbranched snapshot when a completed request is resubmitted' do
    template.update!(page_branching: graph)
    submission = described_class.new(template: template, account: template.account,
                                     preserve_page_branching_snapshot: true,
                                     template_fields: [{ 'uuid' => 'original' }], template_schema: [])

    expect(submission.save).to be true
    expect(submission.template_page_branching).to be_nil
  end

  it 'rejects an old resubmission without a complete snapshot after branching is enabled' do
    template.update!(page_branching: graph)
    submission = described_class.new(template: template, account: template.account,
                                     preserve_page_branching_snapshot: true)

    expect(submission.save).to be false
    expect(submission.errors.full_messages).to include('The original request has no complete template snapshot')
  end

  it 'rechecks an outdated template before inserting a request' do
    stale_template = Template.find(template.id)
    template.update!(page_branching: graph)
    submission = described_class.new(template: stale_template, account: template.account)

    expect(submission).to be_valid
    expect(submission.save).to be false
    expect(submission.errors.full_messages).to include('Page branching is not available for signing yet')
    expect(submission).to be_new_record
  end

  it 'rechecks the source even when the request is detached from its template' do
    stale_template = Template.find(template.id)
    submission = described_class.new(template: stale_template, account: template.account)
    submission.capture_page_branching_snapshot(stale_template)
    submission.template = nil
    template.update!(page_branching: graph)

    expect(submission).to be_valid
    expect(submission.save).to be false
    expect(submission.errors.full_messages).to include('Page branching is not available for signing yet')
    expect(submission).to be_new_record
  end

  it 'retains a copy before a creation path detaches the template' do
    template.update!(page_branching: graph)
    submission = described_class.new(template: template, account: template.account)
    submission.capture_page_branching_snapshot(template)
    submission.template = nil

    expect(submission.template_page_branching).to eq(graph)
    expect(submission).not_to be_valid
    expect(submission.errors.full_messages).to include('Page branching is not available for signing yet')
  end

  it 'includes the branch configuration when collecting template revision data' do
    template.update!(page_branching: graph)

    expect(TemplateVersions.build_data(template)['page_branching']).to eq(graph)
  end

  it 'clears branching when restoring a revision saved before branching existed' do
    version = double(data: {}, template: template, as_json: {})

    expect(TemplateVersions.serialize(version)['data']).to include('page_branching' => nil)
  end
end
