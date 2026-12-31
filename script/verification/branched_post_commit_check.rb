# frozen_string_literal: true

# Run with `rails runner` in test mode against an empty, disposable PostgreSQL
# database named docuseal_signer_check. Jobs and external delivery are mocked.
require 'stringio'

raise 'Use an empty disposable docuseal_signer_check test database' unless
  Rails.env.test? &&
  ActiveRecord::Base.connection.select_value('SELECT current_database()') == 'docuseal_signer_check' &&
  !Account.exists?

queued = []
WebhookUrls.define_singleton_method(:enqueue_events) { |_record, _event| nil }
SearchEntries.define_singleton_method(:enqueue_reindex) { |_record| nil }
ProcessSubmitterCompletionJob.define_singleton_method(:perform_async) do |args|
  queued << args
  'fictional-job-id'
end

account = Account.create!(name: 'Fictional post-commit check')
user = account.users.create!(email: 'post-commit@example.invalid', password: SecureRandom.hex(24))
template = Template.create!(account:, author: user, name: 'Fictional post-commit check')
document = HexaPDF::Document.new
3.times { |index| document.pages.add.canvas.font('Helvetica', size: 12).text("Fictional page #{index}", at: [30, 700]) }
bytes = StringIO.new
document.write(bytes)
blob = ActiveStorage::Blob.create_and_upload!(io: bytes.tap(&:rewind), filename: 'fictional.pdf',
                                              content_type: 'application/pdf',
                                              metadata: { pdf: { number_of_pages: 3 } })
attachment = template.documents_attachments.create!(blob:)
customer_role, reviewer_role, anchor, detail = Array.new(4) { SecureRandom.uuid }
area = lambda do |page|
  { 'attachment_uuid' => attachment.uuid, 'page' => page, 'x' => 0.1, 'y' => 0.1, 'w' => 0.1, 'h' => 0.1 }
end
fields = [
  { 'uuid' => anchor, 'submitter_uuid' => customer_role, 'type' => 'radio', 'name' => 'Type', 'required' => true,
    'options' => [{ 'uuid' => 'individual', 'value' => 'Individual' }, { 'uuid' => 'entity', 'value' => 'Entity' }],
    'areas' => [area.call(0)] },
  { 'uuid' => detail, 'submitter_uuid' => customer_role, 'type' => 'text', 'name' => 'Entity detail',
    'required' => true, 'areas' => [area.call(2)] }
]
graph = { 'entry' => 'common', 'nodes' => {
  'common' => { 'type' => 'page', 'page' => { 'attachment_uuid' => attachment.uuid, 'page' => 0 }, 'next' => 'choice' },
  'choice' => { 'type' => 'choice', 'field_uuid' => anchor,
                'choices' => { 'individual' => 'individual', 'entity' => 'entity' } },
  'individual' => { 'type' => 'page', 'page' => { 'attachment_uuid' => attachment.uuid, 'page' => 1 }, 'next' => nil },
  'entity' => { 'type' => 'page', 'page' => { 'attachment_uuid' => attachment.uuid, 'page' => 2 }, 'next' => nil }
} }
template.update!(fields:, schema: [{ 'attachment_uuid' => attachment.uuid }], page_branching: graph,
                 submitters: [{ 'uuid' => customer_role, 'name' => 'Customer' },
                              { 'uuid' => reviewer_role, 'name' => 'Reviewer' }])
request = Struct.new(:remote_ip, :user_agent, :params, :session, :env).new(
  '127.0.0.1', 'fictional test', {}, Struct.new(:id).new('fictional'),
  { 'warden' => Object.new.tap { |warden| def warden.user(*) = nil } }
)
params = lambda do |values, completed: false|
  ActionController::Parameters.new(values:, **(completed ? { completed: 'true' } : {}))
end
fixture = lambda do
  submission = Submission.new(template:, account:, template_submitters: template.submitters.deep_dup)
  submission.define_singleton_method(:page_branching_not_ready) { nil }
  submission.define_singleton_method(:recheck_page_branching_before_create) { Template.lock.find(template_id) }
  submission.save!
  customer = submission.submitters.create!(account:, uuid: customer_role, values: {})
  submission.submitters.create!(account:, uuid: reviewer_role, values: {})
  [submission, customer]
end
saved_message = 'Your signature was saved, but processing may be delayed. Please contact the sender.'

def check_post_commit(failure, fixture:, params:, request:, anchor:, detail:, saved_message:, queued:)
  submission, signer = fixture.call
  if failure == 'search'
    Submitters::SubmitValues.call(signer, params.call({ anchor => 'Entity' }), request)
  else
    signer.update!(values: { anchor => 'Entity' })
  end
  target = failure == 'search' ? SearchEntries : WebhookUrls
  method_name = failure == 'search' ? :enqueue_reindex : :enqueue_events
  original = target.method(method_name)
  target.define_singleton_method(method_name) { |*_args| raise "fictional #{failure} failure" }
  before = queued.length
  begin
    Submitters::SubmitValues.call(signer.reload, params.call({ detail => 'fictional answer' }, completed: true),
                                  request)
    raise 'Post-commit error was not reported'
  rescue Submitters::SubmitValues::CompletionPending => e
    unless e.message == saved_message && e.cause&.message == "fictional #{failure} failure"
      raise 'Incorrect saved-signature error'
    end
  ensure
    target.define_singleton_method(method_name, original)
  end
  work = BranchCompletionWork.find_by!(submitter: signer)
  raise 'Completed signing state was not retained' unless
    signer.reload.completed_at? && submission.reload.branching_locked_route['choice_ids'][anchor] == 'entity' &&
    !work.finished_at?
  raise 'Completion work was not enqueued once' unless queued.length == before + 1 &&
                                                       queued.last['branch_completion_work_id'] == work.id

  puts "#{failure} error: signed state retained and completion work queued once."
end

def check_completion_queue(outcome, fixture:, params:, request:, anchor:, detail:, saved_message:)
  submission, signer = fixture.call
  Submitters::SubmitValues.call(signer, params.call({ anchor => 'Entity' }), request)
  original = ProcessSubmitterCompletionJob.method(:perform_async)
  attempts = []
  ProcessSubmitterCompletionJob.define_singleton_method(:perform_async) do |args|
    attempts << args
    raise 'fictional completion queue failure' if outcome == 'raise'

    outcome == 'nil' ? nil : 'fictional-job-id'
  end
  begin
    begin
      Submitters::SubmitValues.call(signer.reload, params.call({ detail => 'fictional answer' }, completed: true),
                                    request)
      raise 'Completion queue failure was not reported' unless outcome == 'success'
    rescue Submitters::SubmitValues::CompletionPending => e
      expected = outcome == 'nil' ? 'Completion job was not queued' : 'fictional completion queue failure'
      unless outcome != 'success' && e.message == saved_message && e.cause&.message == expected
        raise 'Incorrect completion-queue error'
      end
    end
    work = BranchCompletionWork.find_by!(submitter: signer)
    unless signer.reload.completed_at? && submission.reload.branching_locked_route
      raise 'Completed signing state was not retained'
    end
    unless attempts.size == 1 && attempts.first['branch_completion_work_id'] == work.id
      raise 'Incorrect completion enqueue'
    end

    puts "Completion queue #{outcome}: signed state retained and one enqueue attempted."
  ensure
    ProcessSubmitterCompletionJob.define_singleton_method(:perform_async, original)
  end
end

%w[search webhook].each do |failure|
  check_post_commit(failure, fixture:, params:, request:, anchor:, detail:, saved_message:, queued:)
end

%w[raise nil success].each do |outcome|
  check_completion_queue(outcome, fixture:, params:, request:, anchor:, detail:, saved_message:)
end
