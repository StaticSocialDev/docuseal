// Exercises the actual form methods with fictional values and controlled replies.
const fs = require('fs')
const path = require('path')
const source = fs.readFileSync(path.join(__dirname, '../../app/javascript/submission_form/form.vue'), 'utf8')
function between (start, end) {
  const from = source.indexOf(start)
  const to = source.indexOf(end, from + start.length)
  if (from < 0 || to < 0) throw new Error(`Missing component methods: ${start}`)
  return source.slice(from, to).trim().replace(/,$/, '')
}
const snippets = [between('    async savePendingAreaValues (currentFieldUuids) {', '    scrollIntoField (field) {'),
  between('    async submitStep (e) {', '    minimizeForm () {')]
const alerts = []
class FakeFormData {
  constructor () { this.entries = [] }
  append (key, value) { this.entries.push([key, String(value)]) }
  get (key) { return this.entries.find(([name]) => name === key)?.[1] || null }
  getAll (key) { return this.entries.filter(([name]) => name === key).map(([, value]) => value) }
  forEach (callback) { this.entries.forEach(([name, value]) => callback(value, name)) }
}
const actual = new Function('isEmpty', 'FormData', 'alert', `return ({ ${snippets.join(',')} })`)(
  (value) => value == null || value === '', FakeFormData, (message) => alerts.push(message)
)
const tick = () => new Promise((resolve) => setImmediate(resolve))
const response = (status, json = {}) => ({ status, headers: { get: () => null }, json: async () => json })
async function run (reply, last = false) {
  alerts.length = 0
  global.fetch = () => reply instanceof Error ? Promise.reject(reply) : Promise.resolve(reply)
  const field = { uuid: 'fictional', type: 'text', required: false }
  const next = [{ uuid: 'next', type: 'text' }]
  const vm = { ...actual, currentField: field, currentStepFields: [field], stepFields: [[field], next], pendingAreaFieldIds: [],
    currentStep: last ? 1 : 0, values: { fictional: 'fictional answer' }, submittedValues: {}, phoneVerifiedValues: {},
    fieldsUuidIndex: { fictional: field }, $refs: { form: { checkValidity: () => true, querySelector: () => ({ focus () {} }) } },
    $nextTick: (callback) => callback(), allowToSkip: true, onlyRequiredFields: false,
    inviteSubmitters: [], optionalInviteSubmitters: [], fetchOptions: {}, baseUrl: '', submitPath: '/fictional',
    findNextStep: () => last ? null : next, t: (key) => key,
    goToStep (step) {
      if (this.isSubmitting) throw new Error('Navigation started while controls were inactive')
      this.wentTo = step
      this.currentStep = step
    },
    performComplete () { this.completed = true } }
  await vm.submitStep()
  for (let i = 0; i < 5; i++) await tick()
  return { vm, alerts: [...alerts] }
}
async function main () {
  for (const last of [false, true]) {
    for (const reply of [response(503), response(403, { error: 'No access' }), new Error('network disconnected')]) {
      const result = await run(reply, last)
      if (result.vm.completed || result.vm.wentTo != null || result.vm.submittedValues.fictional || result.alerts.length !== 1) {
        throw new Error('Failed save was treated as success or not reported')
      }
    }
  }
  const html = await run({ status: 502, headers: { get: () => null }, json: async () => { throw new Error('not JSON') } }, true)
  if (html.vm.completed || html.alerts[0] !== 'save_not_confirmed') throw new Error('HTML gateway error was not handled')
  for (const last of [false, true]) {
    const redirected = { ...response(200), redirected: true }
    const result = await run(redirected, last)
    if (result.vm.completed || result.vm.wentTo != null || result.vm.submittedValues.fictional ||
        result.vm.values.fictional !== 'fictional answer' || result.alerts[0] !== 'save_not_confirmed') {
      throw new Error('A redirected save was treated as successful or its answer was lost')
    }
  }
  let reloads = 0
  const previousWindow = global.window
  global.window = { location: { reload: () => { reloads++ } } }
  const branchRefresh = { status: 200, redirected: false, headers: { get: (name) => name === 'X-Branch-Refresh' ? '1' : null } }
  const refreshResult = await run(branchRefresh, false)
  if (reloads !== 1 || refreshResult.vm.completed || refreshResult.vm.wentTo != null || refreshResult.alerts.length) {
    throw new Error('A successful branch refresh changed')
  }
  const redirectedRefresh = await run({ ...branchRefresh, redirected: true }, false)
  if (reloads !== 1 || redirectedRefresh.vm.completed || redirectedRefresh.vm.wentTo != null ||
      redirectedRefresh.alerts[0] !== 'save_not_confirmed') {
    throw new Error('A redirected branch refresh was treated as a confirmed save')
  }
  global.window = previousWindow
  const server = await run(response(500, { error: 'Signature saved; processing delayed' }), true)
  if (server.vm.completed || server.alerts[0] !== 'Signature saved; processing delayed') throw new Error('Completion warning was lost')
  const required = await run(response(422, { field_uuid: 'fictional' }), true)
  if (required.vm.completed || required.vm.wentTo !== 0 || !required.vm.showFillAllRequiredFields || required.alerts.length) throw new Error('Required-field validation changed')
  const good = await run(response(200), true)
  if (!good.vm.completed || good.alerts.length || good.vm.submittedValues.fictional !== 'fictional answer') throw new Error('Successful completion changed')
  const next = await run(response(200), false)
  if (next.vm.wentTo !== 1 || next.alerts.length) throw new Error('Successful navigation changed')
  for (const reply of [response(503), new Error('network disconnected')]) {
    const { vm } = await run(response(200), false)
    vm.wentTo = null
    alerts.length = 0
    global.fetch = () => reply instanceof Error ? Promise.reject(reply) : Promise.resolve(reply)
    await vm.saveAndGoToStep(1, true)
    if (vm.wentTo != null || alerts.length !== 1 || vm.isSubmitting) throw new Error('Field navigation ignored a failed save')
  }
  const redirectedNavigation = await run(response(200), false)
  redirectedNavigation.vm.wentTo = null
  redirectedNavigation.vm.values.fictional = 'changed answer'
  alerts.length = 0
  global.fetch = () => Promise.resolve({ ...response(200), redirected: true })
  await redirectedNavigation.vm.saveAndGoToStep(1, true)
  if (redirectedNavigation.vm.wentTo != null || redirectedNavigation.vm.isSubmitting ||
      redirectedNavigation.vm.submittedValues.fictional !== 'fictional answer' ||
      redirectedNavigation.vm.values.fictional !== 'changed answer' || alerts[0] !== 'save_not_confirmed') {
    throw new Error('Field navigation lost or acknowledged an answer after a redirected save')
  }
  const navigation = await run(response(200), false)
  navigation.vm.wentTo = null
  await navigation.vm.saveAndGoToStep(1, true)
  if (navigation.vm.wentTo !== 1 || navigation.vm.isSubmitting) throw new Error('Saved field navigation did not continue')

  // A click on a different PDF checkbox changes that checkbox before the
  // previous step saves. If the connection fails, the visible choice must be
  // retried before a later navigation or completion can discard it.
  const pending = await run(response(200), false)
  const checkbox = { uuid: 'pending-checkbox', type: 'checkbox', required: false }
  pending.vm.stepFields = [[pending.vm.currentField], [checkbox], [{ uuid: 'signature', type: 'signature' }]]
  pending.vm.values[checkbox.uuid] = true
  pending.vm.submittedValues[checkbox.uuid] = false
  pending.vm.wentTo = null
  alerts.length = 0
  global.fetch = () => Promise.reject(new Error('network disconnected'))
  await pending.vm.saveAndGoToStep(1, false, true, true)
  if (pending.vm.values[checkbox.uuid] !== true || pending.vm.submittedValues[checkbox.uuid] !== false ||
      pending.vm.wentTo != null || alerts.length !== 1 || !pending.vm.pendingAreaFieldIds.includes(checkbox.uuid)) {
    throw new Error('Offline checkbox was not retained for retry')
  }

  const requests = []
  global.fetch = (url, options) => { requests.push(options.body); return Promise.resolve(response(200)) }
  await pending.vm.saveAndGoToStep(2, false, true, true)
  if (pending.vm.wentTo !== 2 || pending.vm.submittedValues[checkbox.uuid] !== true || requests.length !== 2 ||
      requests[1].get('cast_boolean') !== 'true' || requests[1].get('values[pending-checkbox]') !== 'true') {
    throw new Error('Reconnected navigation did not save the pending checkbox')
  }

  const finishing = await run(response(200), false)
  finishing.vm.stepFields = [[finishing.vm.currentField], [checkbox]]
  finishing.vm.values[checkbox.uuid] = true
  finishing.vm.submittedValues[checkbox.uuid] = false
  finishing.vm.pendingAreaFieldIds = [checkbox.uuid]
  const completionData = new FakeFormData()
  completionData.append('completed', 'true')
  const completionRequests = []
  global.fetch = (url, options) => { completionRequests.push(options.body); return Promise.resolve(response(200)) }
  await finishing.vm.saveStep(completionData)
  if (completionRequests.length !== 2 || completionRequests[0].get('values[pending-checkbox]') !== 'true' ||
      completionRequests[1].get('completed') !== 'true') throw new Error('Completion ran before the pending checkbox was saved')

  finishing.vm.submittedValues[checkbox.uuid] = false
  finishing.vm.pendingAreaFieldIds = [checkbox.uuid]
  let attemptedCompletion = false
  global.fetch = (url, options) => {
    if (options.body.get('completed') === 'true') attemptedCompletion = true
    return Promise.resolve(response(503))
  }
  const pendingFailure = await finishing.vm.saveStep(completionData)
  if (pendingFailure.status !== 503 || attemptedCompletion || finishing.vm.submittedValues[checkbox.uuid] !== false ||
      finishing.vm.values[checkbox.uuid] !== true) throw new Error('A failed pending save did not stop completion')

  const changedDuringRetry = await run(response(200), false)
  changedDuringRetry.vm.stepFields = [[changedDuringRetry.vm.currentField], [checkbox]]
  changedDuringRetry.vm.pendingAreaFieldIds = [checkbox.uuid]
  changedDuringRetry.vm.values[checkbox.uuid] = true
  changedDuringRetry.vm.submittedValues[checkbox.uuid] = false
  let finishPending
  let sentCompletion = false
  global.fetch = (url, options) => {
    if (options.body.get('completed') === 'true') sentCompletion = true
    return new Promise((resolve) => { finishPending = resolve })
  }
  const retryInFlight = changedDuringRetry.vm.saveStep(completionData)
  changedDuringRetry.vm.values[checkbox.uuid] = false
  finishPending(response(200))
  try {
    await retryInFlight
    throw new Error('Completion ignored an edit made during the retry')
  } catch (error) {
    if (!error.message.includes('choice changed while it was being saved')) throw error
  }
  if (sentCompletion || changedDuringRetry.vm.submittedValues[checkbox.uuid] !== true ||
      changedDuringRetry.vm.values[checkbox.uuid] !== false || !changedDuringRetry.vm.pendingAreaFieldIds.includes(checkbox.uuid)) {
    throw new Error('A later edit was incorrectly acknowledged or completion was sent')
  }

  const ordinary = await run(response(200), false)
  ordinary.vm.stepFields = [[ordinary.vm.currentField], [checkbox]]
  ordinary.vm.values[checkbox.uuid] = true
  ordinary.vm.submittedValues[checkbox.uuid] = false
  let ordinaryRequests = 0
  global.fetch = () => { ordinaryRequests++; return Promise.resolve(response(200)) }
  await ordinary.vm.saveAndGoToStep(1, false, true, true)
  if (ordinaryRequests !== 1 || ordinary.vm.pendingAreaFieldIds.length) {
    throw new Error('Ordinary field navigation changed without a failed save')
  }

  const revisited = await run(response(200), false)
  revisited.vm.currentField = checkbox
  revisited.vm.currentStepFields = [checkbox]
  revisited.vm.stepFields = [[checkbox]]
  revisited.vm.pendingAreaFieldIds = [checkbox.uuid]
  revisited.vm.values[checkbox.uuid] = true
  revisited.vm.submittedValues[checkbox.uuid] = false
  let revisitedRequests = 0
  global.fetch = () => { revisitedRequests++; return Promise.resolve(response(200)) }
  await revisited.vm.saveStep(new FakeFormData())
  if (revisitedRequests !== 1 || revisited.vm.pendingAreaFieldIds.length || revisited.vm.submittedValues[checkbox.uuid] !== true) {
    throw new Error('Revisiting a pending checkbox did not save it as the current step')
  }

  // A PDF-area click changes the target checkbox before the current anchor
  // is saved. A successful anchor save can refresh the document immediately.
  const clickingFromAnchor = await run(response(200), false)
  const currentAnchor = { uuid: 'current-anchor', type: 'radio', required: true }
  clickingFromAnchor.vm.currentField = currentAnchor
  clickingFromAnchor.vm.currentStepFields = [currentAnchor]
  clickingFromAnchor.vm.stepFields = [[currentAnchor], [checkbox]]
  clickingFromAnchor.vm.branchAnchorIds = [currentAnchor.uuid]
  clickingFromAnchor.vm.values[currentAnchor.uuid] = 'Entity'
  clickingFromAnchor.vm.submittedValues[currentAnchor.uuid] = 'Individual'
  clickingFromAnchor.vm.values[checkbox.uuid] = true
  clickingFromAnchor.vm.submittedValues[checkbox.uuid] = false
  const anchorClickRequests = []
  let anchorClickReloads = 0
  global.window = { location: { reload: () => { anchorClickReloads++ } } }
  global.fetch = (url, options) => {
    anchorClickRequests.push(options.body)
    return Promise.resolve(options.body.get('values[pending-checkbox]') ? response(200) : branchRefresh)
  }
  await clickingFromAnchor.vm.saveAndGoToStep(1, false, true, true)
  if (anchorClickRequests.length !== 2 || anchorClickRequests[0].get('values[pending-checkbox]') !== 'true' ||
      clickingFromAnchor.vm.submittedValues[checkbox.uuid] !== true || anchorClickReloads !== 1) {
    throw new Error('A successful branch refresh discarded the clicked checkbox')
  }

  clickingFromAnchor.vm.submittedValues[currentAnchor.uuid] = 'Individual'
  clickingFromAnchor.vm.submittedValues[checkbox.uuid] = false
  clickingFromAnchor.vm.pendingAreaFieldIds = []
  anchorClickRequests.length = 0
  anchorClickReloads = 0
  alerts.length = 0
  global.fetch = (url, options) => { anchorClickRequests.push(options.body); return Promise.resolve(response(503)) }
  await clickingFromAnchor.vm.saveAndGoToStep(1, false, true, true)
  if (anchorClickRequests.length !== 1 || anchorClickRequests[0].get('values[pending-checkbox]') !== 'true' ||
      clickingFromAnchor.vm.submittedValues[checkbox.uuid] !== false || clickingFromAnchor.vm.values[checkbox.uuid] !== true ||
      !clickingFromAnchor.vm.pendingAreaFieldIds.includes(checkbox.uuid) || anchorClickReloads || alerts.length !== 1) {
    throw new Error('A failed checkbox save did not stop the branch refresh')
  }

  const clickingWithPendingAnchor = await run(response(200), false)
  clickingWithPendingAnchor.vm.stepFields = [[clickingWithPendingAnchor.vm.currentField], [currentAnchor], [checkbox]]
  clickingWithPendingAnchor.vm.branchAnchorIds = [currentAnchor.uuid]
  clickingWithPendingAnchor.vm.pendingAreaFieldIds = [currentAnchor.uuid]
  clickingWithPendingAnchor.vm.values[currentAnchor.uuid] = 'Entity'
  clickingWithPendingAnchor.vm.submittedValues[currentAnchor.uuid] = 'Individual'
  clickingWithPendingAnchor.vm.values[checkbox.uuid] = true
  clickingWithPendingAnchor.vm.submittedValues[checkbox.uuid] = false
  anchorClickRequests.length = 0
  anchorClickReloads = 0
  global.fetch = (url, options) => {
    anchorClickRequests.push(options.body)
    return Promise.resolve(options.body.get('values[current-anchor]') ? branchRefresh : response(200))
  }
  await clickingWithPendingAnchor.vm.saveAndGoToStep(2, false, true, true)
  if (anchorClickRequests.length !== 3 || anchorClickRequests[1].get('values[pending-checkbox]') !== 'true' ||
      anchorClickRequests[2].get('values[current-anchor]') !== 'Entity' || anchorClickReloads !== 1) {
    throw new Error('A pending anchor refresh discarded the clicked checkbox')
  }
  global.window = previousWindow

  const multiple = { uuid: 'pending-multiple', type: 'multiple' }
  const choices = await run(response(200), false)
  choices.vm.stepFields = [[choices.vm.currentField], [multiple]]
  choices.vm.pendingAreaFieldIds = [multiple.uuid]
  choices.vm.values[multiple.uuid] = ['One', 'Two']
  choices.vm.submittedValues[multiple.uuid] = []
  const multipleRequests = []
  global.fetch = (url, options) => { multipleRequests.push(options.body); return Promise.resolve(response(200)) }
  await choices.vm.saveStep(completionData)
  if (multipleRequests[0].getAll('values[pending-multiple][]').join('|') !== '|One|Two' ||
      choices.vm.pendingAreaFieldIds.length || choices.vm.submittedValues[multiple.uuid].join('|') !== 'One|Two') {
    throw new Error('Pending multi-select was not serialized or saved correctly')
  }

  const anchor = { uuid: 'pending-anchor', type: 'radio', required: true }
  const ordered = await run(response(200), false)
  ordered.vm.stepFields = [[ordered.vm.currentField], [anchor], [checkbox]]
  ordered.vm.branchAnchorIds = [anchor.uuid]
  ordered.vm.pendingAreaFieldIds = [anchor.uuid, checkbox.uuid]
  ordered.vm.values[anchor.uuid] = 'Entity'
  ordered.vm.submittedValues[anchor.uuid] = 'Individual'
  ordered.vm.values[checkbox.uuid] = true
  ordered.vm.submittedValues[checkbox.uuid] = false
  const orderedRequests = []
  global.fetch = (url, options) => { orderedRequests.push(options.body); return Promise.resolve(response(200)) }
  await ordered.vm.saveStep(completionData)
  if (orderedRequests.length !== 3 || orderedRequests[0].get('values[pending-checkbox]') !== 'true' ||
      orderedRequests[1].get('values[pending-anchor]') !== 'Entity' || orderedRequests[2].get('completed') !== 'true') {
    throw new Error('Pending choices were not saved before the branch anchor and completion')
  }

  ordered.vm.pendingAreaFieldIds = [anchor.uuid, checkbox.uuid]
  ordered.vm.submittedValues[anchor.uuid] = 'Individual'
  ordered.vm.submittedValues[checkbox.uuid] = false
  let refreshCount = 0
  global.window = { location: { reload: () => { refreshCount++ } } }
  const refreshRequests = []
  global.fetch = (url, options) => {
    refreshRequests.push(options.body)
    return Promise.resolve(options.body.get('values[pending-anchor]') ? branchRefresh : response(200))
  }
  const refresh = await ordered.vm.saveStep(completionData)
  if (refresh !== branchRefresh || refreshCount !== 1 || refreshRequests.length !== 2 ||
      refreshRequests[0].get('values[pending-checkbox]') !== 'true' ||
      refreshRequests.some((request) => request.get('completed') === 'true')) {
    throw new Error('A branch refresh lost a pending choice or allowed completion')
  }
  global.window = previousWindow

  // Two changed route choices can both be pending after interrupted saves.
  // A route refresh must not discard the second one from browser memory.
  const secondAnchor = { uuid: 'second-anchor', type: 'radio', required: true }
  const twoAnchors = await run(response(200), false)
  twoAnchors.vm.stepFields = [[twoAnchors.vm.currentField], [anchor], [secondAnchor]]
  twoAnchors.vm.branchAnchorIds = [anchor.uuid, secondAnchor.uuid]
  twoAnchors.vm.pendingAreaFieldIds = [anchor.uuid, secondAnchor.uuid]
  twoAnchors.vm.values[anchor.uuid] = 'Entity'
  twoAnchors.vm.values[secondAnchor.uuid] = 'Trust'
  twoAnchors.vm.submittedValues[anchor.uuid] = 'Individual'
  twoAnchors.vm.submittedValues[secondAnchor.uuid] = 'Company'
  const twoAnchorRequests = []
  let twoAnchorReloads = 0
  global.window = { location: { reload: () => { twoAnchorReloads++ } } }
  global.fetch = (url, options) => { twoAnchorRequests.push(options.body); return Promise.resolve(branchRefresh) }
  await twoAnchors.vm.saveStep(completionData)
  if (twoAnchorRequests.length !== 1 || twoAnchorRequests[0].get('values[pending-anchor]') !== 'Entity' ||
      twoAnchorRequests[0].get('values[second-anchor]') !== 'Trust' || twoAnchorReloads !== 1 ||
      twoAnchors.vm.pendingAreaFieldIds.length) {
    throw new Error('A branch refresh discarded another pending anchor')
  }

  // The currently edited anchor must travel with previously pending anchors;
  // otherwise retrying the older one reloads before the current one saves.
  twoAnchors.vm.currentField = secondAnchor
  twoAnchors.vm.currentStepFields = [secondAnchor]
  twoAnchors.vm.pendingAreaFieldIds = [anchor.uuid]
  twoAnchors.vm.submittedValues[anchor.uuid] = 'Individual'
  twoAnchors.vm.submittedValues[secondAnchor.uuid] = 'Company'
  twoAnchorRequests.length = 0
  twoAnchorReloads = 0
  await twoAnchors.vm.saveStep(new FakeFormData())
  if (twoAnchorRequests.length !== 1 || twoAnchorRequests[0].get('values[pending-anchor]') !== 'Entity' ||
      twoAnchorRequests[0].get('values[second-anchor]') !== 'Trust' || twoAnchorReloads !== 1 ||
      twoAnchors.vm.pendingAreaFieldIds.length) {
    throw new Error('A branch refresh discarded the currently edited anchor')
  }

  twoAnchors.vm.currentField = { uuid: 'signature', type: 'signature' }
  twoAnchors.vm.currentStepFields = [twoAnchors.vm.currentField]
  twoAnchors.vm.pendingAreaFieldIds = [anchor.uuid, secondAnchor.uuid]
  twoAnchors.vm.submittedValues[anchor.uuid] = 'Individual'
  twoAnchors.vm.submittedValues[secondAnchor.uuid] = 'Company'
  twoAnchorReloads = 0
  global.fetch = () => Promise.resolve(response(422, { error: 'A field is outside the selected document path' }))
  const rejectedAnchors = await twoAnchors.vm.saveStep(completionData)
  if (rejectedAnchors.status !== 422 || twoAnchorReloads || twoAnchors.vm.pendingAreaFieldIds.length !== 2 ||
      twoAnchors.vm.submittedValues[anchor.uuid] !== 'Individual' ||
      twoAnchors.vm.submittedValues[secondAnchor.uuid] !== 'Company') {
    throw new Error('Rejected anchor changes were incorrectly acknowledged')
  }

  let finishAnchorSave
  global.fetch = () => new Promise((resolve) => { finishAnchorSave = resolve })
  const changingAnchors = twoAnchors.vm.saveStep(completionData)
  twoAnchors.vm.values[secondAnchor.uuid] = 'Company'
  finishAnchorSave(branchRefresh)
  try {
    await changingAnchors
    throw new Error('A changed anchor did not stop the refresh')
  } catch (error) {
    if (!error.message.includes('choice changed while it was being saved')) throw error
  }
  if (twoAnchorReloads || !twoAnchors.vm.pendingAreaFieldIds.includes(secondAnchor.uuid) ||
      twoAnchors.vm.submittedValues[secondAnchor.uuid] !== 'Trust') {
    throw new Error('A newer anchor answer was lost or incorrectly acknowledged')
  }

  const finishingOnSignature = await run(response(200), false)
  const signature = { uuid: 'signature', type: 'signature' }
  finishingOnSignature.vm.currentField = signature
  finishingOnSignature.vm.currentStepFields = [signature]
  finishingOnSignature.vm.stepFields = [[anchor], [signature]]
  finishingOnSignature.vm.branchAnchorIds = [anchor.uuid]
  finishingOnSignature.vm.pendingAreaFieldIds = [anchor.uuid]
  finishingOnSignature.vm.values[anchor.uuid] = 'Entity'
  finishingOnSignature.vm.submittedValues[anchor.uuid] = 'Individual'
  finishingOnSignature.vm.values.signature = 'fictional-signature-id'
  const signedData = new FakeFormData()
  signedData.append('values[signature]', 'fictional-signature-id')
  signedData.append('completed', 'true')
  const signedRequests = []
  global.fetch = (url, options) => {
    signedRequests.push(options.body)
    return Promise.resolve(options.body.get('values[pending-anchor]') ? branchRefresh : response(200))
  }
  await finishingOnSignature.vm.saveStep(signedData)
  if (signedRequests.length !== 2 || signedRequests[0].get('values[signature]') !== 'fictional-signature-id' ||
      signedRequests[0].get('completed') || signedRequests[1].get('values[pending-anchor]') !== 'Entity') {
    throw new Error('A branch refresh discarded the unfinished signature')
  }

  finishingOnSignature.vm.pendingAreaFieldIds = [anchor.uuid]
  finishingOnSignature.vm.submittedValues[anchor.uuid] = 'Individual'
  delete finishingOnSignature.vm.submittedValues.signature
  let draftRequests = 0
  global.fetch = () => { draftRequests++; return Promise.resolve(response(503)) }
  const failedDraft = await finishingOnSignature.vm.saveStep(signedData)
  if (failedDraft.status !== 503 || draftRequests !== 1 ||
      finishingOnSignature.vm.submittedValues.signature || !finishingOnSignature.vm.pendingAreaFieldIds.includes(anchor.uuid)) {
    throw new Error('A failed draft save did not stop the branch retry')
  }

  let finishDraft
  global.fetch = () => new Promise((resolve) => { finishDraft = resolve })
  const draftInFlight = finishingOnSignature.vm.saveStep(signedData)
  finishingOnSignature.vm.values.signature = 'new-fictional-signature-id'
  finishDraft(response(200))
  try {
    await draftInFlight
    throw new Error('A changed signature did not stop the branch retry')
  } catch (error) {
    if (!error.message.includes('choice changed while it was being saved')) throw error
  }
  if (finishingOnSignature.vm.submittedValues.signature !== 'fictional-signature-id' ||
      finishingOnSignature.vm.values.signature !== 'new-fictional-signature-id' ||
      !finishingOnSignature.vm.pendingAreaFieldIds.includes(anchor.uuid)) {
    throw new Error('A later signature edit was lost or incorrectly acknowledged')
  }
  global.window = previousWindow

  const removed = await run(response(200), false)
  removed.vm.pendingAreaFieldIds = ['no-longer-visible']
  global.fetch = () => { throw new Error('Completion was sent despite an unavailable pending choice') }
  try {
    await removed.vm.saveStep(completionData)
    throw new Error('An unavailable pending choice was ignored')
  } catch (error) {
    if (!error.message.includes('unsaved choice is no longer available')) throw error
  }

  const race = await run(response(200), false)
  let finish
  global.fetch = () => new Promise((resolve) => { finish = resolve })
  race.vm.values.fictional = 'older answer'
  const saving = race.vm.saveStep(new FakeFormData())
  race.vm.values.fictional = 'newer answer'
  finish(response(200))
  await saving
  if (race.vm.submittedValues.fictional !== 'older answer') throw new Error('A later edit was incorrectly marked as saved')
  const grouped = await run(response(200), false)
  grouped.vm.values.fictional = ['old']
  global.fetch = () => new Promise((resolve) => { finish = resolve })
  const groupSave = grouped.vm.saveStep(new FakeFormData())
  grouped.vm.values.fictional.push('new')
  finish(response(200))
  await groupSave
  if (grouped.vm.submittedValues.fictional.join() !== 'old') throw new Error('An in-place selection change was marked as saved')
  const duplicate = await run(response(200), false)
  let calls = 0
  global.fetch = () => { calls++; return new Promise((resolve) => { finish = resolve }) }
  duplicate.vm.submitStep()
  duplicate.vm.submitStep()
  await tick()
  if (calls !== 1) throw new Error('Overlapping submit calls sent multiple requests')
  finish(response(200))
  for (let i = 0; i < 5; i++) await tick()
  if (duplicate.vm.isSubmitting) throw new Error('Submitting state stayed locked')
  console.log('Actual form methods rejected failed saves, retained and retried an offline checkbox, and saved it before completion.')
}
const originalConsoleError = console.error
console.error = () => {} // The component logs each deliberately failed request.
main().catch((error) => { originalConsoleError(error); process.exitCode = 1 })
  .finally(() => { console.error = originalConsoleError })
