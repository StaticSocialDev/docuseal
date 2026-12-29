// Exercises the actual field component, signer methods, and both parent
// bindings in Chromium. The server responses and all field values are fictional.
const fs = require('fs')
const os = require('os')
const path = require('path')
const { pathToFileURL } = require('url')
const { execFileSync } = require('child_process')
const { compile } = require('@vue/compiler-dom')

const root = path.resolve(__dirname, '../..')
const read = (file) => fs.readFileSync(path.join(root, file), 'utf8')
const area = read('app/javascript/submission_form/area.vue')
const form = read('app/javascript/submission_form/form.vue')
const parentFiles = ['app/javascript/submission_form/areas.vue', 'app/javascript/submission_form/accessibility_areas.vue']

function between (source, start, end) {
  const first = source.indexOf(start)
  const last = source.indexOf(end, first + start.length)
  if (first < 0 || last < 0) throw new Error(`Missing source section: ${start}`)
  return source.slice(first + start.length, last)
}
function eventBindings (source) {
  const start = source.indexOf('<FieldArea\n')
  const end = source.indexOf('/>', start)
  if (start < 0 || end < 0) throw new Error('Missing FieldArea binding')
  const block = source.slice(start, end)
  const click = block.match(/@click="([^"]+)"/)
  const change = block.match(/@change="([^"]+)"/)
  if (!click) throw new Error('Missing field click binding')
  return `@click="${click[1]}"${change ? ` @change="${change[1]}"` : ''}`
}

const areaRender = compile(between(area, '<template>', '</template>\n\n<script>'), { mode: 'function' }).code
const areaScript = between(area, '<script>', '</script>').replace(/^import .*$/gm, '').replace('export default', 'return')
const formMethods = ('async savePendingAreaValues (currentFieldUuids) {' +
  between(form, '    async savePendingAreaValues (currentFieldUuids) {', '    scrollIntoField (field) {'))
  .trim().replace(/,$/, '').replaceAll('window.location.reload()', 'window.__reloads++')
const icons = 'IconTextSize IconWritingSign IconCalendarEvent IconPhoto IconCheckbox IconPaperclip IconSelect IconCircleDot IconChecks IconCheck IconColumns3 IconPhoneCheck IconLetterCaseUpper IconCreditCard IconRubberStamp IconSquareNumber1 IconId IconUserScan'.split(' ')
const settings = parentFiles.flatMap((file, index) => [false, true].map((selected) => {
  const template = '<FieldArea :field="field" :area="area" :values="values" :model-value="values.multi" :submittable="true" :attachments-index="{}" @update:model-value="values.multi = $event" ' + eventBindings(read(file)) + ' />'
  return { name: index ? 'accessibility' : 'standard', selected, render: compile(template, { mode: 'function' }).code }
}))
const vue = fs.readFileSync(require.resolve('vue/dist/vue.global.js'), 'utf8')

const browserScript = `
const icons = ${JSON.stringify(icons)}
const Area = new Function('MarkdownContent', ...icons, ${JSON.stringify(areaScript)})({}, ...icons.map(() => ({})))
Area.render = new Function('Vue', ${JSON.stringify(areaRender)})(Vue)
const methods = new Function('isEmpty', 'FormData', 'alert', ${JSON.stringify('return ({ ' + formMethods + ' })')})(
  (value) => value == null || value === '', FormData, () => {})
const settings = ${JSON.stringify(settings)}
const results = []
async function run(setting) {
  const target = document.createElement('div')
  const form = document.createElement('form')
  document.body.append(target, form)
  form.innerHTML = '<input name="values[anchor]" value="Entity">'
  const area = { attachment_uuid: 'doc', page: 0, option_uuid: 'one', x: 0, y: 0, w: 0.1, h: 0.1 }
  const field = { uuid: 'multi', type: 'multiple', name: 'Choices', options: [{ uuid: 'one', value: 'One' }], areas: [area] }
  const anchor = { uuid: 'anchor', type: 'radio', areas: [area] }
  const initial = setting.selected ? ['One'] : []
  const values = Vue.reactive({ anchor: 'Entity', multi: [...initial] })
  const requests = []
  window.__reloads = 0
  window.fetch = async (_url, options) => {
    const choices = options.body.getAll('values[multi][]')
    requests.push({ choices, anchor: options.body.get('values[anchor]') })
    return { status: 200, redirected: false, headers: { get: (key) => key === 'X-Branch-Refresh' && !choices.length ? '1' : null } }
  }
  const vm = { ...methods, currentField: anchor, currentStepFields: [anchor], stepFields: [[anchor], [field]],
    pendingAreaFieldIds: [], branchAnchorIds: ['anchor'], values, submittedValues: { anchor: 'Individual', multi: [...initial] },
    phoneVerifiedValues: {}, $refs: { form }, $nextTick: (fn) => fn(), fetchOptions: {}, baseUrl: '', submitPath: '/fictional',
    goToStep: () => {}, t: (key) => key }
  const Wrapper = { components: { FieldArea: Area }, emits: ['focus-step'], render: new Function('Vue', setting.render)(Vue),
    data: () => ({ field, area, values, stepIndex: 1, item: { field, area, stepIndex: 1 } }),
    methods: { maybeScrollOnClick: () => {} } }
  const app = Vue.createApp({ components: { Wrapper }, provide: { t: (key) => key }, template: '<Wrapper @focus-step="focus" />',
    methods: { focus: (index) => vm.saveAndGoToStep(index, false, true, true) } })
  app.mount(target)
  await Vue.nextTick()
  // Vue ignores events with the same timestamp as a newly attached listener.
  await new Promise((resolve) => setTimeout(resolve, 30))
  const input = target.querySelector('input[type=checkbox]')
  if (!input) throw new Error('Missing multi-select input: ' + setting.name)
  input.click()
  await new Promise((resolve) => setTimeout(resolve, 30))
  const expected = setting.selected ? [''] : ['', 'One']
  results.push({ layout: setting.name, action: setting.selected ? 'remove' : 'add',
    ok: JSON.stringify(requests[0]?.choices) === JSON.stringify(expected) && requests.length === 2 && window.__reloads === 1 })
  app.unmount()
  target.remove()
  form.remove()
}
;(async () => {
  try {
    for (const setting of settings) await run(setting)
    document.querySelector('#result').textContent = btoa(JSON.stringify({ ok: results.every((item) => item.ok), results }))
  } catch (error) { document.querySelector('#result').textContent = btoa(JSON.stringify({ ok: false, error: error.message })) }
})()
`
const encoded = (script) => `<script>(0,eval)(new TextDecoder().decode(Uint8Array.from(atob('${Buffer.from(script).toString('base64')}'), c => c.charCodeAt(0))))</script>`
const html = '<!doctype html><html><body><output id="result">PENDING</output>' + encoded(vue) + encoded(browserScript) + '</body></html>'
const browser = [process.env.CHROME_BIN, '/usr/bin/chromium-browser', '/usr/bin/chromium',
  '/Applications/Google Chrome.app/Contents/MacOS/Google Chrome'].find((file) => file && fs.existsSync(file))
if (!browser) throw new Error('Set CHROME_BIN to a Chromium or Chrome executable')
const temp = fs.mkdtempSync(path.join(os.tmpdir(), 'docuseal-multiselect-'))
try {
  const page = path.join(temp, 'fixture.html')
  fs.writeFileSync(page, html)
  const args = ['--headless', '--disable-gpu', '--disable-background-networking', '--no-first-run',
    `--user-data-dir=${path.join(temp, 'profile')}`, '--virtual-time-budget=5000', '--dump-dom', pathToFileURL(page).href]
  if (typeof process.getuid === 'function' && process.getuid() === 0) args.unshift('--no-sandbox')
  const output = execFileSync(browser, args, { encoding: 'utf8', maxBuffer: 10 * 1024 * 1024, timeout: 45000, stdio: ['ignore', 'pipe', 'ignore'] })
  const result = output.match(/<output id="result">([^<]+)<\/output>/)
  if (!result || result[1] === 'PENDING') throw new Error('Browser fixture did not complete')
  const data = JSON.parse(Buffer.from(result[1], 'base64').toString('utf8'))
  if (!data.ok) throw new Error(JSON.stringify(data))
  console.log('Multi-select add and remove saved before refresh in both signer bindings (4 browser cases).')
} finally {
  fs.rmSync(temp, { recursive: true, force: true })
}
