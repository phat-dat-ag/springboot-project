import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { randomUUID } from 'node:crypto';
import { writeFileSync } from 'node:fs';
import { fileURLToPath } from 'node:url';
import { chromium } from 'playwright-core';

const here = name => fileURLToPath(new URL(name, import.meta.url));
function db(...args) {
  const output = execFileSync('python', [here('db.py'), ...args], {
    windowsHide: true, encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'],
  });
  return output.trim() && JSON.parse(output);
}
const fixtures = db('setup');
const origin = process.env.STAGING_WEB_ORIGIN ?? 'http://127.0.0.1:13737';
const gateway = 'http://127.0.0.1:19680';
const control = 'http://127.0.0.1:13738/__fe7';
const hospital = '/api/v1/hospital';
const managed = hospital + '/outpatient';
const visitPath = visit => managed + '/visits/' + visit.id;
const portal = '/workspaces/patient';
const browser = await chromium.launch({ channel: process.env.PLAYWRIGHT_CHANNEL, headless: true });
const tokens = {};
const pages = [];
const actionRequests = [];
const report = { origin, versions: db('versions'), scenarios: {}, apiOnly: {}, ledger: {} };
const ids = /[a-f0-9]{8}(?:-[a-f0-9]{4}){3}-[a-f0-9]{12}/gi;
const sanitize = value => value.replace(ids,'{id}').replaceAll(fixtures.run,'{run}')
  .replace(/Synthetic FE7 [a-f0-9]{8}|fe7-adm-[a-f0-9]{8}/g,'[fixture]')
  .replace(/\x1b\[[0-9;]*m/g,'')
  .replace(/browser-fixtures|Bearer [^\s]+/g,'[redacted]');
function save() { writeFileSync(process.env.STAGING_BROWSER_REPORT ?? 'data/fe7-results.json', JSON.stringify(report, null, 2)); }
async function scenario(name, work) {
  console.log('Running ' + name);
  try {
    const observed = await work();
    report.scenarios[name] = { status: 'PASS', ...observed };
  } catch (error) {
    const diagnostic = String(error).split('\n').slice(0, 7).join('\n');
    report.scenarios[name] = { status: 'FAIL', observed: sanitize(diagnostic) };
  }
  save();
  return report.scenarios[name].status === 'PASS';
}
function mark(name, status, observed) { report.scenarios[name] = { status, observed }; save(); }
async function api(actor, method, route, body, status = 200) {
  if (actor && !tokens[actor]) {
    tokens[actor] = (await api(null, 'POST', '/auth/login', fixtures.accounts[actor])).accessToken;
  }
  const correlation = randomUUID();
  const response = await fetch(gateway + route, { method, headers: {
    'X-Correlation-ID': correlation,
    ...(actor ? { Authorization: 'Bearer ' + tokens[actor] } : {}),
    ...(body ? { 'Content-Type': 'application/json' } : {}),
  }, ...(body ? { body: JSON.stringify(body) } : {}) });
  const data = await response.json().catch(() => ({}));
  assert.equal(response.status, status, method + ' ' + sanitize(route) + ' ' + (data.code ?? ''));
  assert.equal(response.headers.get('x-correlation-id'), correlation);
  return data.data ?? data;
}
async function fault(path, arm = false) {
  const response = await fetch(control, { method: 'POST', body: JSON.stringify({ path, arm }) });
  assert(response.ok);
  return response.json();
}
const rolePaths = {
  reception: 'reception', room: 'reception', cashier: 'cashier', pharmacy: 'pharmacy',
  doctor_a: 'doctor', doctor_b: 'doctor', performer: 'ancillary', verifier: 'ancillary',
  admin: 'admin', patient_a: 'patient', patient_b: 'patient',
};
const loginActor = actor => login(actor, rolePaths[actor]);
function recordLedger(label, visit) {
  const ledger = db('ledger', visit.id, fixtures.lot);
  report.ledger[label] = ledger;
  save();
  return ledger;
}
const button = (target, name) => target.getByRole('button', { name, exact: true });
const roomArticle = (target) => target.getByRole('article', { name: 'Hồ sơ phòng khám' });
const section = (target, title) => target.getByRole('heading', { name: title, exact: true }).locator('..');
const b = (target, name) => button(target, name).click();
const t = (target, name) => target.getByText(name).first().waitFor();
const action = (request) => request.method() === 'POST' && !!request.headers()['next-action'];

async function login(actor, workspace, width = 1280) {
  const context = await browser.newContext({ viewport: { width, height: 930 } });
  const page = await context.newPage();
  pages.push(page);
  page.on('request', (request) => {
    if (action(request)) actionRequests.push(request);
  });
  page.setDefaultTimeout(16000);
  await page.goto(origin + '/login');
  await page.locator('[name=usernameOrEmail]').fill(fixtures.accounts[actor].usernameOrEmail);
  await page.locator('[name=password]').fill(fixtures.accounts[actor].password);
  const request = page.waitForRequest((request) => request.method() === 'POST');
  await b(page, 'Đăng nhập');
  assert.equal(await (await request).headerValue('origin'), origin);
  await page.waitForURL(origin + (workspace ? '/workspaces/' + workspace : '/account'));
  return page;
}

async function replay(page, request, message) {
  const headers = await request.allHeaders();
  const response = await page.request.post(request.url(), {
    headers: { origin, accept: 'text/x-component', 'next-action': headers['next-action'], 'content-type': headers['content-type'] },
    data: request.postDataBuffer(),
    maxRedirects: 0,
  });
  assert.equal(response.status(), 200);
  assert.match(await response.text(), message);
}

async function openDoctor(page, visit, letter) {
  const row = page.locator('#assignments li').filter({ hasText: 'Acceptance Room ' + letter })
    .filter({ hasText: visit.name }).filter({ has: button(page, 'Mở hồ sơ') });
  await b(row, 'Mở hồ sơ');
  await roomArticle(page).waitFor();
  return roomArticle(page);
}

async function chart(room, label, load = true) {
  const target = section(room, 'Hồ sơ lâm sàng tại phòng');
  if (load) await b(target, 'Tải hồ sơ tại phòng');
  await target.getByLabel('Đánh giá lâm sàng', { exact: true }).fill('Synthetic assessment ' + label);
  await b(target, 'Lưu đánh giá lâm sàng');
  await b(target, 'Ký đánh giá đã lưu');
  await t(target, 'Đã ký');
  await target.getByLabel('Mã hoặc tên chẩn đoán').fill('OA-' + fixtures.run + '-DX');
  await b(target, 'Tìm mã chẩn đoán');
  await target.getByLabel('Chọn mã chẩn đoán').selectOption(fixtures.diagnosis);
  await target.getByLabel('Đặt làm chẩn đoán chính').check();
  await b(target, 'Ghi chẩn đoán');
  await t(target, 'Chẩn đoán chính · OA-' + fixtures.run + '-DX');
  await target.getByLabel('Nội dung kết luận phòng').fill('Synthetic room ' + label);
  await b(target, 'Lưu kết luận phòng');
  await t(target, 'Synthetic room ' + label);
}

async function order(room, request) {
  const target = section(room, 'Chỉ định cận lâm sàng');
  await b(target, 'Tải danh mục dịch vụ');
  await target.getByLabel('Dịch vụ cận lâm sàng').selectOption(fixtures.service);
  await target.getByLabel('Yêu cầu lâm sàng').fill(request);
  await b(target, 'Tạo chỉ định');
  const card = target.locator('article').filter({ hasText: request });
  await t(card, 'Chờ thu ngân duyệt');
  const orderId = (await card.innerText()).match(/Mã chỉ định ([a-f0-9-]{36})/)[1];
  return { orderId, target };
}

async function cashierApprove(page, mrn, orderId, received, explanation = '') {
  await page.getByLabel('Mã người bệnh (MRN)').fill(mrn);
  await b(page, 'Tìm lượt khám');
  await page.getByText('Xem tài chính cận lâm sàng', { exact: true }).click();
  const finance = section(page, 'Tài chính cận lâm sàng');
  await b(finance, 'Tải thông tin tài chính cận lâm sàng');
  await t(finance, 'Phần người bệnh trả dự kiến');
  await finance.getByRole('checkbox', { name: new RegExp(orderId.slice(0, 8)) }).check();
  await finance.getByLabel('Thực thu khi duyệt (₫)').fill(String(received));
  if (received < 60000) await finance.locator('[name=deferToSettlement]').check();
  if (explanation) await finance.getByLabel('Giải thích khoản thu hoặc thỏa thuận').fill(explanation);
  await b(finance, 'Ghi nhận duyệt chỉ định');
  const receipt = finance.getByText(/Thực thu giao dịch vừa ghi nhận/);
  await receipt.waitFor();
  assert.equal(Number((await receipt.innerText()).replace(/[^0-9]/g, '')), received);
  return finance;
}

async function openService(page, orderId) {
  await page.getByRole('button', { name: new RegExp('OA-' + fixtures.run + '-LAB') }).click();
  await b(page, 'Tải danh sách chỉ định dịch vụ');
  const work = page.locator('#services li').filter({ hasText: orderId });
  await b(work, 'Mở chỉ định');
  return page.locator('#services article').filter({ hasText: orderId });
}

async function draftResult(card) {
  await b(card, 'Tải bản nháp và kết quả');
  await card.getByLabel('Giá trị đo').fill('13.4');
  await card.getByLabel('Đơn vị đo').fill('g/dL');
  await b(card, 'Lưu bản nháp kết quả');
  await t(card, 'Bản nháp chờ xác minh');
}

const click = (page, name) => page.getByRole('button', { name, exact: typeof name === 'string' }).click();
const find = (page, name) => page.getByText(name).first().waitFor();
const postedSettlement = page =>
  page.getByRole('heading', {name:'Đã quyết toán', exact:true}).waitFor();
async function intake(reception, cashier, letters) {
  const form = reception.locator('#intake');
  await reception.reload();
  await form.getByLabel('Luồng tiếp đón').selectOption('PRIORITY');
  await click(form, 'Cấp số');
  const issued = form.getByText(/^Số tiếp đón vừa cấp/);
  await issued.waitFor();
  const number = await issued.locator('strong').innerText();
  await click(form, 'Gọi số tiếp theo');
  const claimed = form.getByText(/^Số tiếp đón đang xử lý/);
  await claimed.waitFor();
  assert.equal(await claimed.locator('strong').innerText(), number);
  await form.getByText('Tạo hồ sơ khi người bệnh chưa có CCCD và BHYT').click();
  const name = 'Synthetic FE7 ' + randomUUID().slice(0, 8);
  await form.locator('[name=givenName]').fill(name);
  await click(form, 'Tạo hồ sơ');
  const mrn = await form.getByText(/^MRN-[0-9a-f-]{36}$/).first().innerText();
  await form.locator('[name=identifierType]').selectOption('MRN');
  await form.locator('[name=identifierValue]').fill(mrn);
  await click(form, 'Tìm người bệnh');
  await form.getByLabel('Diện thanh toán').selectOption('SERVICE');
  for (const letter of letters) {
    await form.getByRole('checkbox', { name: new RegExp('OA-' + fixtures.run + '-' + letter) }).check();
  }
  await click(form, 'Đăng ký lượt khám');
  await find(form, /Chờ thanh toán\. Hướng dẫn/);
  const id = await form.getByText(/^Mã lượt khám/).locator('strong').innerText();
  await cashier.reload();
  await cashier.locator('[name=mrn]').fill(mrn);
  await click(cashier, 'Tìm lượt khám');
  await click(cashier, 'Xem báo giá khám');
  const price = Number((await cashier.getByText(/Tổng phải thu/).locator('strong').innerText()).replace(/\D/g,''));
  assert.equal(price, 44000 * letters.length);
  await click(cashier, 'Xác nhận thanh toán');
  await cashier.getByRole('heading', { name: 'Thanh toán đã xác nhận' }).waitFor();
  const tickets = {};
  for (const letter of letters) {
    const line = cashier.getByRole('listitem').filter({ hasText: 'OA-' + fixtures.run + '-' + letter });
    tickets[letter] = Number(await line.locator('strong').innerText());
  }
  await click(form, 'Kiểm tra trạng thái thanh toán');
  await find(form, /Đã thanh toán\. Hướng dẫn/);
  assert.equal(await form.getByText(/Số phòng/).count(), letters.length);
  return { id, mrn, name, tickets };
}
async function queue(page, letter) {
  await page.reload();
  const controls = page.locator('#rooms');
  await click(controls, 'Tải phòng được phân công');
  await controls.getByLabel('Phòng được phân công').selectOption(fixtures.rooms[letter]);
  await controls.getByRole('heading', { name: 'Hàng đợi thường' }).waitFor();
  return controls;
}
async function arriveUI(page, visit, letter) {
  const room = await queue(page, letter);
  const [callRequest] = await Promise.all([
    page.waitForRequest(action),
    click(room, 'Gọi người bệnh tiếp theo'),
  ]);
  await find(room, 'Đã gọi số ' + visit.tickets[letter] + '.');
  await click(room, 'Tải bác sĩ đủ điều kiện');
  await room.getByRole('combobox', { name: 'Bác sĩ đủ điều kiện' }).selectOption(fixtures.doctors[letter]);
  await click(room, 'Phân bác sĩ');
  await find(room, 'Đã phân bác sĩ.');
  await click(room, 'Ghi nhận có mặt');
  await find(room, 'Đã ghi nhận người bệnh có mặt.');
  const data = await api('room', 'GET', visitPath(visit) + '/progress');
  const selected = data.rooms.find(item => item.room.id === fixtures.rooms[letter]);
  return { encounter: selected.encounterId, ticket: selected.ticket.id, callRequest };
}
async function rx(room, lines) {
  const target = section(room, 'Đơn thuốc của phòng');
  await target.getByLabel('Mã hoặc tên hoạt chất').fill('OA-' + fixtures.run + '-');
  await click(target, 'Tìm thuốc');
  await find(target, 'Có 2 thuốc để chọn');
  const signedBefore = await target.getByText(/Đã ký · Phiên bản/).count();
  for (const [index, label] of lines.entries()) {
    await click(target, 'Thêm dòng thuốc');
    await target.locator('select[name$="-medicationId"]').nth(index).selectOption(fixtures.medications[label]);
    for (const [field,value] of Object.entries({
      'Liều dùng':'Synthetic dose', 'Đường dùng':'Synthetic route', 'Tần suất':'Synthetic frequency',
      'Số lượng':'2', 'Đơn vị cấp':'tablet',
    })) {
      await target.getByLabel(field, { exact:true }).nth(index).fill(value);
    }
  }
  await click(target, 'Tạo bản nháp đơn thuốc');
  await find(target, 'Bản nháp · Phiên bản 0');
  await click(target, 'Ký đơn thuốc đã lưu');
  await target.getByText(/Đã ký · Phiên bản/).nth(signedBefore).waitFor();
}
async function verifyResult(worker, verifier, orderId, existing) {
  const work = existing ?? await openService(worker, orderId);
  if (!existing) {
    await click(work, 'Nhận chỉ định');
    await click(work, 'Ghi nhận bắt đầu thực hiện');
    await find(work, 'Đã bắt đầu thực hiện');
  }
  await click(work, 'Xác nhận đã thực hiện dịch vụ');
  await draftResult(work);
  assert.equal(await button(work, 'Xác minh kết quả đã xem').count(), 0);
  const verify = await openService(verifier, orderId);
  await click(verify, 'Tải bản nháp và kết quả');
  await find(verify, 'Bản nháp chờ xác minh');
  const request = verifier.waitForRequest(action);
  await click(verify, 'Xác minh kết quả đã xem');
  await find(verify, 'Đã xác minh · Phiên bản 1');
  return await request;
}
async function startRoom(page, visit, letter) {
  await page.reload();
  const room = await openDoctor(page, visit, letter);
  await click(room, 'Bắt đầu khám');
  await find(room, 'Đang khám');
  return room;
}
async function completeRoom(room) {
  await click(room, 'Hoàn tất khám tại phòng');
  await find(room, /Đã phục vụ · Đã khám/);
}
async function sign(room, actor, visit, summary, expected, encounter) {
  const final = section(room, 'Kết luận chung của lượt khám');
  await click(final, 'Rà soát trước khi ký');
  await find(final, 'Bạn là bác sĩ được phân công.');
  await final.getByLabel('Nội dung kết luận chung').fill(summary);
  await click(final, 'Ký kết luận chung');
  await find(final, 'Đã ký kết luận chung');
  const signed = await api(actor, 'GET', visitPath(visit) + '/finalization');
  assert.equal(signed.clinicalOutcome, expected);
  assert.equal(signed.responsibleEncounterId, encounter);
  return signed;
}
async function findCashier(page, visit) {
  await page.locator('[name=mrn]').fill(visit.mrn);
  await click(page, 'Tìm lượt khám');
}
async function settlement(page, visit) {
  await page.reload();
  await findCashier(page, visit);
  await click(page, 'Rà soát quyết toán');
  await page.getByRole('heading', { name: /^Quyết toán lượt/ }).waitFor();
  return api('cashier', 'GET', visitPath(visit) + '/settlement-review');
}
async function reviewPharmacy(page, visit) {
  await page.locator('[name=mrn]').fill(visit.mrn);
  await click(page, 'Tìm lượt đã quyết toán');
  await click(page, /^Xem đơn lượt/);
  await page.getByRole('heading', { name: /^Đơn thuốc lượt/ }).waitFor();
}
const card = (page, item) => page.locator('li').filter({
  has: page.getByRole('heading', { name: 'Đơn ' + item.prescriptionNumber, exact: true }),
});
const pharmacyPath = visit => managed + '/pharmacy/visits/' + visit.id + '/prescriptions';
async function skipInBrowser(page, visit, letter) {
  const controls = await queue(page, letter);
  const label = 'Bỏ phòng cho số ' + visit.tickets[letter];
  const trigger = controls.getByText(label, { exact: true });
  await trigger.click();
  const form = trigger.locator('..');
  await form.getByLabel('Lý do bỏ phòng').fill('Synthetic unvisited room');
  const [request] = await Promise.all([
    page.waitForRequest(action),
    click(form, 'Xác nhận bỏ phòng'),
  ]);
  await find(controls, 'Đã bỏ phòng cho số ' + visit.tickets[letter] + '.');
  assert.equal(await trigger.count(), 0);
  return request;
}

let reception, cashier, room, doctorA, doctorB, worker, verifier, pharmacy, main;
let mainA, mainB, mainConclusion, protectedSettlement, protectedSale, departureVisit;
try {
  assert.deepEqual(report.versions, { hospital:'29', user:'2' });
  for (const url of [origin+'/health', 'http://127.0.0.1:19681/actuator/health/readiness',
    'http://127.0.0.1:19682/actuator/health/readiness', 'http://127.0.0.1:19683/actuator/health/readiness']) {
    assert((await fetch(url)).ok);
  }
  [reception,cashier,room,doctorA,doctorB,worker,verifier,pharmacy] = await Promise.all(
    ['reception','cashier','room','doctor_a','doctor_b','performer','verifier','pharmacy'].map(loginActor),
  );
  await scenario('mainIntake', async () => {
    main = await intake(reception,cashier,['A','B']);
    assert.equal(Object.keys(main.tickets).length, 2);
    return { observed:'Reception issued, called, created and found the same MRN. Cashier independently found the visit, confirmed 88,000 VND and read both tickets.' };
  });
  if (main) await scenario('mainCare', async () => {
    mainA = await arriveUI(room,main,'A');
    await replay(reception,mainA.callRequest,/Bạn không có quyền/);
    const first = await startRoom(doctorA,main,'A');
    await t(first,mainA.encounter);
    await t(first,mainA.ticket);
    await click(section(first,'Hồ sơ lâm sàng tại phòng'),'Tải hồ sơ tại phòng');
    const retained = 'Synthetic recorded history for main journey';
    await first.getByLabel('Bệnh sử do người bệnh trình bày',{exact:true}).fill(retained);
    await click(first,'Lưu bệnh sử do người bệnh trình bày');
    await t(first,retained);
    const ordered = await order(first,'Synthetic main ancillary order');
    await cashierApprove(cashier,main.mrn,ordered.orderId,75000,'Synthetic agreed advance');
    await ordered.target.getByRole('checkbox',{name:new RegExp(ordered.orderId.slice(0,8))}).check();
    await click(ordered.target,'Tạm dừng để chờ kết quả đã chọn');
    await t(first,'Đang chờ 1 kết quả.');
    report.scenarios.mainPause = {status:'PASS',observed:'Room A started and paused in the UI after the cashier approved the agreed deposit.'};
    save();
    mainB = await arriveUI(room,main,'B');
    const second = await startRoom(doctorB,main,'B');
    const verifyAction = await verifyResult(worker,verifier,ordered.orderId);
    await replay(worker,verifyAction,/Bạn không có quyền/);
    report.scenarios.mainVerification = {status:'PASS',observed:'Room B started. Distinct performer and verifier completed and signed the result. Performer action replay denied.'};
    save();
    await chart(second,'B');
    await rx(second,['IN']);
    await rx(second,['IN','OUT']);
    await completeRoom(second);
    await click(ordered.target,'Tải chỉ định và trạng thái');
    await t(ordered.target,'Có thể tiếp tục khám');
    await click(ordered.target,'Tiếp tục khám tại phòng này');
    await t(first,'Đang khám');
    await t(first,mainA.encounter);
    await t(first,mainA.ticket);
    await t(first,retained);
    await click(ordered.target,'Đọc kết quả đã xác minh');
    await t(ordered.target,'Phiên bản 1 · 13.4 g/dL');
    await chart(first,'A',false);
    await rx(first,['IN']);
    await completeRoom(first);
    mainConclusion = 'Synthetic FE7 signed overall summary';
    const signed = await sign(first,'doctor_a',main,mainConclusion,'completed_care',mainA.encounter);
    assert.equal(signed.evidence.rooms.length,2);
    assert.equal(signed.evidence.clinical.flatMap(item=>item.prescriptions).length,3);
    assert.equal(await doctorA.evaluate(() => document.documentElement.scrollWidth <= innerWidth),true);
    return { observed:'UI A → B → A preserved encounter, ticket and history. Cashier collected a 75,000 VND deposit. Separate performer and verifier completed the result. Three prescriptions across the two rooms and the overall conclusion were signed.' };
  });
  if (!mainConclusion) mark('mainSettlement','BLOCKED','Main clinical journey did not produce a signed visit.');
  else await scenario('mainSettlement', async () => {
    const review = await settlement(cashier,main);
    const endpoint = visitPath(main) + '/settlement';
    assert.equal(review.breakdown.examinationPaidVnd,88000);
    assert.equal(review.breakdown.ancillaryPatientChargesVnd,60000);
    assert.equal(review.breakdown.ancillaryDepositsVnd,75000);
    assert.equal(review.breakdown.balanceVnd,-15000);
    const movement = cashier.getByRole('checkbox',{ name:/Đã thực hoàn/ });
    assert.equal(await movement.count(), Number(review.movementConfirmationRequired));
    db('stale',main.id);
    if (review.movementConfirmationRequired) await movement.check();
    await click(cashier,'Xác nhận quyết toán');
    await find(cashier,/Số liệu quyết toán đã thay đổi/);
    if (review.movementConfirmationRequired) assert(!(await movement.isChecked()));
    assert.equal(recordLedger('mainAfterStale',main).settlements,0);
    await fault(endpoint,true);
    if (review.movementConfirmationRequired) await movement.check();
    const request = cashier.waitForRequest(action);
    await click(cashier,'Xác nhận quyết toán');
    protectedSettlement = await request;
    await find(cashier,/Chưa rõ kết quả/);
    const retry = cashier.waitForRequest(action);
    await click(cashier,'Gửi lại yêu cầu quyết toán');
    assert((await retry).postData() === protectedSettlement.postData());
    await postedSettlement(cashier);
    assert.deepEqual((await fault(endpoint)).map(x=>x.status),[409,201,200]);
    const attempts = await fault(endpoint);
    assert(attempts[1].dropped);
    const ledger = recordLedger('mainSettlement',main);
    assert.equal(ledger.settlements,1);
    assert.equal(ledger.examinationAllocations,2);
    assert.deepEqual(ledger.money.settlement_refund,[1,15000]);
    assert.equal(ledger.details.balance,-15000);
    return { observed:'Browser rejected stale review, accepted a fresh review, survived a dropped committed response and retried in the open tab. Ledger contains exactly one refund of 15,000 VND.' };
  });
  if (report.scenarios.mainSettlement.status !== 'PASS') mark('mainDispensing','BLOCKED','Main settlement unavailable.');
  else await scenario('mainDispensing', async () => {
    await reviewPharmacy(pharmacy,main);
    const path = pharmacyPath(main);
    const list = await api('pharmacy','GET',path);
    assert.equal(list.items.length,3);
    const selected = list.items.find(row=>row.items.length===1);
    const remaining = list.items.find(row=>row.items.length===1 && row!==selected);
    const shortage = list.items.find(row=>row.items.length===2);
    await click(card(pharmacy,shortage),'Rà soát mua trọn đơn');
    await find(card(pharmacy,shortage),/Không đủ tồn kho/);
    assert.equal(await button(card(pharmacy,shortage),'Xác nhận đã thu tiền và cấp thuốc').count(),0);
    const before = recordLedger('beforeSale',main);
    const shortageReview = await api('pharmacy','GET',path+'/'+shortage.prescriptionId+'/review');
    const denial = await api('pharmacy','POST',path+'/'+shortage.prescriptionId+'/sale',
      {requestId:randomUUID(),reviewToken:shortageReview.reviewToken},409);
    assert.equal(denial.code,'PHARMACY_ITEMS_UNAVAILABLE');
    assert.deepEqual(recordLedger('afterBlockedSale',main),before);
    mark('pharmacyShortage','PASS','Browser named the unavailable item and hid confirmation. Direct Gateway rejected purchase. Ledger and stock stayed identical.');
    await click(card(pharmacy,selected),'Rà soát mua trọn đơn');
    await find(card(pharmacy,selected),/Tổng tiền thuốc.*3.000/);
    await api('admin','PUT',managed+'/pharmacy/catalog/'+fixtures.medications.IN,{stockUnit:'tablet',unitPriceVnd:1700});
    const endpoint = path+'/'+selected.prescriptionId+'/sale';
    await click(card(pharmacy,selected),'Xác nhận đã thu tiền và cấp thuốc');
    await find(pharmacy,/Báo giá đã thay đổi/);
    await find(card(pharmacy,selected),/Tổng tiền thuốc.*3.400/);
    await fault(endpoint,true);
    const request = pharmacy.waitForRequest(action);
    await click(card(pharmacy,selected),'Xác nhận đã thu tiền và cấp thuốc');
    protectedSale = await request;
    await find(pharmacy,/Chưa rõ kết quả/);
    const retry = pharmacy.waitForRequest(action);
    await click(pharmacy,'Gửi lại yêu cầu mua đơn');
    assert((await retry).postData() === protectedSale.postData());
    await find(card(pharmacy,selected),/Đã cấp thuốc · Biên nhận/);
    const attempts = await fault(endpoint);
    assert.deepEqual(attempts.map(x=>x.status),[409,201,200]);
    assert(attempts[1].dropped);
    await pharmacy.reload();
    await reviewPharmacy(pharmacy,main);
    await click(card(pharmacy,selected),'Xem biên nhận');
    await find(card(pharmacy,selected),/Đã cấp thuốc · Biên nhận/);
    await find(card(pharmacy,remaining),/Có thể rà soát để mua/);
    assert.equal((await api('pharmacy','GET',path+'/'+remaining.prescriptionId+'/review')).canPurchase,true);
    await click(pharmacy,'Kết thúc tại nhà thuốc');
    assert.equal(await pharmacy.locator('#pharmacy-visit').count(),0);
    const after = recordLedger('mainPharmacy',main);
    assert.equal(after.sales,1);
    assert.equal(after.pharmacyMovements,1);
    assert.equal(after.stock,before.stock-2);
    assert.deepEqual(after.money,before.money);
    assert.equal(after.settlements,before.settlements);
    return { observed:'Browser rejected a stale price, retried once after response loss, found the receipt after reload by MRN and exited with another prescription available for review. Stock fell by two units once and settlement stayed unchanged.' };
  });

  await scenario('departureAfterCare', async () => {
    const visit = await intake(reception,cashier,['A']);
    departureVisit = visit;
    const assigned = await arriveUI(room,visit,'A');
    const departed = await startRoom(doctorA,visit,'A');
    const activeQueue = await queue(room, 'A');
    await find(activeQueue, 'Đang khám');
    assert.equal(await activeQueue.getByText('Bỏ phòng cho số ' + visit.tickets.A,
      { exact: true }).count(), 0);
    const startedDenial = await api('room', 'POST',
      managed + '/room-encounters/' + assigned.encounter + '/skip',
      { reason: 'Synthetic negative control' }, 409);
    assert.equal(startedDenial.code, 'OUTPATIENT_ROOM_STATE');
    report.apiOnly.startedRoomSkip = '409 OUTPATIENT_ROOM_STATE';
    mark('startedRoomSkipDenied', 'PASS', 'Room Coordination hid pre-care skip after the assigned doctor started care.');
    const ancillary = await order(departed,'Synthetic departure order');
    await cashierApprove(cashier,visit.mrn,ancillary.orderId,16000,'Synthetic agreed deposit');
    const ongoing = await openService(worker,ancillary.orderId);
    await click(ongoing,'Nhận chỉ định');
    await click(ongoing,'Ghi nhận bắt đầu thực hiện');
    await find(ongoing,'Đã bắt đầu thực hiện');
    await departed.getByText('Người bệnh rời đi sau khi bắt đầu khám',{exact:true}).click();
    await departed.getByLabel('Lý do người bệnh rời đi').fill('Synthetic departure');
    await departed.getByLabel('Nội dung đã khám, việc còn lại và hướng dẫn').fill('Synthetic private follow-up');
    await click(departed,'Ghi nhận người bệnh đã rời đi');
    await find(departed,/Đã hủy · Rời đi sau khi bắt đầu khám/);
    await verifyResult(worker,verifier,ancillary.orderId,ongoing);
    await sign(departed,'doctor_a',visit,'Synthetic incomplete summary','incomplete_care',assigned.encounter);
    const pending = await settlement(cashier,visit);
    assert.equal(pending.breakdown.examinationRefundVnd,0);
    assert.equal(pending.breakdown.ancillaryPatientChargesVnd,60000);
    assert.equal(pending.breakdown.balanceVnd,44000);
    assert(await button(cashier,'Xác nhận quyết toán').isDisabled());
    assert.equal(recordLedger('departurePending',visit).settlements,0);
    await fault(visitPath(visit)+'/settlement',true);
    await cashier.getByRole('checkbox',{name:/Đã thực thu/}).check();
    await click(cashier,'Xác nhận quyết toán');
    await find(cashier,/Chưa rõ kết quả/);
    const writes = await fault(visitPath(visit)+'/settlement');
    assert.deepEqual(writes.map(({status,dropped}) => ({status,dropped})),
      [{status:201,dropped:true}]);
    const ledger = recordLedger('departureSettled',visit);
    assert.equal(ledger.charges,1);
    assert.equal(ledger.balancing,1);
    assert.equal(ledger.settlements,1);
    assert.deepEqual(ledger.money.settlement_collection,[1,44000]);

    await scenario('settlementReopen', async () => {
      await cashier.reload();
      await findCashier(cashier,visit);
      await find(cashier,/Không có lượt khám đang mở/);
      await cashier.getByLabel('Phạm vi tra cứu').selectOption('settled');
      const [lookupRequest] = await Promise.all([
        cashier.waitForRequest(action),
        click(cashier,'Tìm lượt khám'),
      ]);
      const list = cashier.getByRole('list', {name:'Lượt khám tìm thấy'});
      await find(list,/Đã quyết toán lúc/);
      await click(list,'Xem quyết toán đã ghi nhận');
      await postedSettlement(cashier);
      await find(cashier,/Đã thực thu 44.000/);
      assert.equal(await button(cashier,'Xác nhận quyết toán').count(),0);
      assert.equal(await button(cashier,'Gửi lại yêu cầu quyết toán').count(),0);
      await replay(reception,lookupRequest,/Bạn không có quyền/);
      const lookup = managed + '/cashier/visits/lookup?settled=true';
      await api('reception','POST',lookup,{medicalRecordNumber:visit.mrn},403);
      const saved = await api('cashier','POST',lookup,{medicalRecordNumber:visit.mrn});
      assert.equal(saved.items.length,1);
      assert.equal(saved.items[0].visitId,visit.id);
      assert.deepEqual(saved.items[0].actions,['READ_RECORDED_SETTLEMENT']);
      assert.equal((await api('cashier','POST',managed+'/cashier/visits/lookup',
        {medicalRecordNumber:visit.mrn})).items.length,0);
      const direct = await api('cashier','GET',visitPath(visit)+'/settlement-review');
      assert.equal(direct.status,'settled');
      assert.deepEqual(recordLedger('afterSettlementReadback',visit),ledger);
      report.apiOnly.settledLookup = 'Active cashier: exact MRN settled match with read-only action; default open returns none. Reception: 403.';
      return { observed:'After the committed response was dropped, the cashier reopened and selected settled visits, found the exact MRN, and read the posted amount without any confirmation. Reception replay was denied.' };
    });
    return { observed:'Started ancillary work finished and charged exactly once. Doctor signed incomplete_care. Started room allocation was retained. 44,000 VND remained pending until cashier confirmed collection.' };
  });

  await scenario('skipLastRoom', async () => {
    const visit = await intake(reception,cashier,['A','B']);
    const assigned = await arriveUI(room,visit,'A');
    const first = await startRoom(doctorA,visit,'A');
    await chart(first,'A');
    await completeRoom(first);
    const skipRequest = await skipInBrowser(room,visit,'B');
    await replay(reception,skipRequest,/Bạn không có quyền/);
    const progress = await api('room','GET',visitPath(visit)+'/progress');
    const skipped = progress.rooms.find(row => row.room.id === fixtures.rooms.B);
    assert.equal(skipped.status,'skipped');
    assert.equal(skipped.ticket.status,'cancelled');
    await api('reception','POST',managed+'/room-encounters/'+skipped.encounterId+'/skip',
      {reason:'Synthetic negative control'},403);
    report.apiOnly.unassignedRoomSkip = '403 for reception without a room grant';
    await sign(first,'doctor_a',visit,'Synthetic skip-last conclusion','completed_care',assigned.encounter);
    const review = await settlement(cashier,visit);
    assert.equal(review.breakdown.examinationRefundVnd,44000);
    assert.equal(review.breakdown.balanceVnd,-44000);
    if (review.movementConfirmationRequired) {
      await cashier.getByRole('checkbox',{name:/Đã thực hoàn/}).check();
    }
    await click(cashier,'Xác nhận quyết toán');
    await postedSettlement(cashier);
    assert.deepEqual(recordLedger('skipLast',visit).money.settlement_refund,[1,44000]);
    return { observed:'Room Coordination skipped waiting room B with a reason. Browser preserved signer A and settled 44,000 VND refund on the original allocation. Reception replay was denied.' };
  });
  await scenario('skipAllRooms', async () => {
    const visit = await intake(reception,cashier,['A','B']);
    await skipInBrowser(room,visit,'A');
    await skipInBrowser(room,visit,'B');
    const review = await settlement(cashier,visit);
    assert.equal(review.breakdown.examinationRefundVnd,88000);
    await cashier.getByLabel('Lý do đóng lượt').fill('Synthetic administrative closure');
    const confirmation = cashier.getByRole('checkbox',{name:/Đã thực hoàn/});
    if (await confirmation.count()) await confirmation.check();
    await click(cashier,'Xác nhận quyết toán');
    await postedSettlement(cashier);
    const ledger = recordLedger('skipAll',visit);
    assert.equal(ledger.finalizations,0);
    assert.equal(ledger.details.closure,1);
    assert.deepEqual(ledger.money.settlement_refund,[1,88000]);
    return { observed:'Room Coordination skipped both rooms before care using the browser, then the cashier supplied the administrative closure reason and recorded a full 88,000 VND refund.' };
  });

  await scenario('pharmacyReopenAfterLostResponse', async () => {
    const visit = await intake(reception,cashier,['A']);
    const assigned = await arriveUI(room,visit,'A');
    const first = await startRoom(doctorA,visit,'A');
    await chart(first,'A');
    await rx(first,['IN']);
    await completeRoom(first);
    await sign(first,'doctor_a',visit,'Synthetic separate receipt recovery','completed_care',assigned.encounter);
    await settlement(cashier,visit);
    await click(cashier,'Xác nhận quyết toán');
    await postedSettlement(cashier);
    await pharmacy.reload();
    await reviewPharmacy(pharmacy,visit);
    const path = pharmacyPath(visit);
    const [selected] = (await api('pharmacy','GET',path)).items;
    const endpoint = path+'/'+selected.prescriptionId+'/sale';
    const before = recordLedger('beforeLostSale',visit);
    await click(card(pharmacy,selected),'Rà soát mua trọn đơn');
    await fault(endpoint,true);
    await click(card(pharmacy,selected),'Xác nhận đã thu tiền và cấp thuốc');
    await find(pharmacy,/Chưa rõ kết quả/);
    await pharmacy.reload();
    await reviewPharmacy(pharmacy,visit);
    await click(card(pharmacy,selected),'Xem biên nhận');
    await find(card(pharmacy,selected),/Đã cấp thuốc · Biên nhận/);
    const after = recordLedger('afterLostSale',visit);
    assert.deepEqual((await fault(endpoint)).map(x=>x.status),[201]);
    assert.equal(after.sales,1);
    assert.equal(after.pharmacyMovements,1);
    assert.equal(after.stock,before.stock-2);
    assert.deepEqual(after.money,before.money);
    return { observed:'Response discarded after committed purchase. Reopened by MRN and read the receipt before taking any further action. One sale and one stock movement only.' };
  });

  await scenario('passedRoomRecall', async () => {
    const missed = await intake(reception,cashier,['A']);
    const queueA = await queue(room,'A');
    await click(queueA,'Gọi người bệnh tiếp theo');
    await find(queueA,'Đã gọi số '+missed.tickets.A+'.');
    await click(queueA,'Ghi nhận vắng mặt');
    await queueA.getByRole('button',{name:'Gọi lại số '+missed.tickets.A,exact:true}).waitFor();
    const waiting1 = await intake(reception,cashier,['A']);
    const waiting2 = await intake(reception,cashier,['A']);
    const refreshed = await queue(room,'A');
    const waiting = refreshed.getByRole('list',{name:'Các số đang chờ'});
    const before = (await waiting.locator('strong').allTextContents()).map(Number);
    assert.deepEqual(before,[waiting1.tickets.A,waiting2.tickets.A]);
    await click(refreshed,'Gọi lại số '+missed.tickets.A);
    await find(refreshed,'Đã gọi lại số '+missed.tickets.A+'.');
    const after = (await waiting.locator('strong').allTextContents()).map(Number);
    assert.deepEqual(after,before);
    return { observed:'Browser marked a called number absent, recalled it after two other tickets queued, and confirmed their regular order stayed identical.' };
  });

  await scenario('authorization', async () => {
    const basic = await loginActor('ordinary');
    for (const [actor,page,workspace] of [['ordinary',basic,'doctor'],['ordinary',basic,'admin'],
      ['reception',reception,'cashier'],['reception',reception,'pharmacy']]) {
      await page.goto(origin+'/workspaces/'+workspace);
      await page.waitForURL(origin+'/access-denied');
    }
    if (protectedSettlement) await replay(reception,protectedSettlement,/Bạn không có quyền/);
    if (protectedSale) await replay(reception,protectedSale,/Bạn không có quyền/);
    await api('ordinary','GET',managed+'/rooms',undefined,403);
    await api(null,'GET',managed+'/workspace-grants',undefined,401);
    await api('reception','GET',managed+'/ancillary/service-grants',undefined,200);
    if (main) {
      await api('reception','GET',visitPath(main)+'/settlement-review',undefined,403);
      await api('reception','GET',pharmacyPath(main),undefined,403);
    }
    return { observed:'Browser denied representative direct workspaces and captured action replays when present. Gateway preserved 401 and 403 on protected routes.' };
  });

  await scenario('adminOnboarding', async () => {
    const admin = await loginActor('admin');
    const employee = await browser.newPage();
    const credentials = {
      usernameOrEmail:'fe7-adm-'+randomUUID().slice(0,8), password:'Synthetic!'+randomUUID(),
    };
    async function signIn(page, account, destination) {
      await page.goto(origin+'/login');
      await page.locator('[name=usernameOrEmail]').fill(account.usernameOrEmail);
      await page.locator('[name=password]').fill(account.password);
      await click(page,'Đăng nhập');
      if (destination) await page.waitForURL(origin+destination);
    }
    async function confirm(owner) {
      const summary = admin.locator('#confirm-account-heading').locator('..').locator('p');
      const description = await summary.innerText();
      await click(admin,'Xác nhận thay đổi');
      await find(admin,owner+' · Đã ghi nhận · '+description);
      await admin.getByRole('heading',{name:'Quyền nghiệp vụ và hồ sơ bệnh viện'}).waitFor();
    }
    await employee.goto(origin+'/register');
    await employee.locator('[name=username]').fill(credentials.usernameOrEmail);
    await employee.locator('[name=email]').fill(credentials.usernameOrEmail+'@example.invalid');
    await employee.locator('[name=password]').fill(credentials.password);
    await employee.locator('[name=staffApplication]').check();
    await click(employee,'Đăng ký');
    await find(employee,'Tài khoản đã được tạo, đang chờ kích hoạt.');
    await signIn(employee,credentials);
    await find(employee,/Tài khoản chưa kích hoạt/);
    await admin.getByLabel('Trạng thái',{exact:true}).selectOption('inactive');
    await admin.getByLabel('Từ khóa',{exact:true}).fill(credentials.usernameOrEmail);
    await click(admin,'Tìm tài khoản');
    await click(admin,'Rà soát tài khoản '+credentials.usernameOrEmail);
    await find(admin,/Chưa kích hoạt · Người dùng/);
    await click(admin,'Kích hoạt tài khoản');
    await confirm('User');
    await admin.getByLabel('Vai trò mới').selectOption('3');
    await click(admin,'Đổi vai trò');
    await confirm('User');
    await signIn(employee,credentials,'/workspaces/reception');
    assert.equal(await employee.locator('#rooms').count(),0);
    await admin.getByLabel('Quyền hoặc hồ sơ cần cấp').selectOption('ROOM');
    await admin.getByLabel('Phạm vi',{exact:true}).selectOption(fixtures.rooms.A);
    await click(admin,'Rà soát quyền đã chọn');
    await confirm('Hospital');
    const controls = await queue(employee,'A');
    assert.equal(await controls.locator('option[value="'+fixtures.rooms.B+'"]').count(),0);
    const capture = employee.waitForRequest(action);
    await click(controls,'Tải lại hàng đợi');
    const protectedAction = await capture;
    const staff = await api(null,'POST','/auth/login',credentials);
    tokens.onboarded = staff.accessToken;
    const roomPath = managed+'/rooms/'+fixtures.rooms.A+'/tickets';
    await api('onboarded','GET',roomPath);
    await click(admin,'Thu hồi quyền');
    await confirm('Hospital');
    await replay(employee,protectedAction,/Bạn không có quyền/);
    await api('onboarded','GET',roomPath,undefined,403);
    await employee.reload();
    await employee.getByRole('heading',{name:'Tiếp đón',level:1}).waitFor();
    assert.equal(await employee.locator('#rooms').count(),0);
    await click(admin,'Ngừng kích hoạt');
    await confirm('User');
    await employee.reload();
    await employee.getByRole('heading',{name:'Tiếp đón',level:1}).waitFor();
    await api('onboarded','GET',managed+'/rooms');
    await api(null,'POST','/auth/refresh',{refreshToken:staff.refreshToken},403);
    const fresh = await browser.newPage();
    await signIn(fresh,credentials);
    await find(fresh,/Tài khoản chưa kích hoạt/);
    return { observed:'UI registered, activated, changed role, granted and revoked room A. The revoked action was denied with the existing session. Deactivation left the issued staff JWT usable for reception while fresh login and refresh were denied, matching documented policy.' };
  });

  if (!main || !departureVisit) mark('patientIsolation','BLOCKED','Could not link both patient accounts to browser-created visits.');
  else await scenario('patientIsolation', async () => {
    db('link',main.id,fixtures.users.patient_a);
    db('link',departureVisit.id,fixtures.users.patient_b);
    const page = await loginActor('patient_a');
    await find(page,main.name);
    const href = portal+'/visits/'+main.id;
    const other = portal+'/visits/'+departureVisit.id;
    await page.locator('a[href="'+href+'"]').click();
    await page.waitForURL(origin+href);
    await page.getByRole('heading',{name:'Tóm tắt lượt khám',level:1}).waitFor();
    if (mainConclusion) await find(page,mainConclusion);
    await click(page,'Đăng xuất');
    await page.waitForURL(origin+'/login');
    await page.locator('[name=usernameOrEmail]').fill(fixtures.accounts.patient_b.usernameOrEmail);
    await page.locator('[name=password]').fill(fixtures.accounts.patient_b.password);
    await click(page,'Đăng nhập');
    await page.waitForURL(origin+portal);
    await find(page,departureVisit.name);
    assert.equal(await page.locator('a[href="'+href+'"]').count(),0);
    await page.locator('a[href="'+other+'"]').waitFor();
    const seenA = async () => {
      const body = await page.locator('body').innerText();
      return body.includes(main.name) || (mainConclusion && body.includes(mainConclusion));
    };
    for (let n=0;n<3;n++) {
      await page.goBack();
      assert(!await seenA(),'Old patient data reappeared during Back');
    }
    await page.goto(origin+href);
    await page.getByRole('heading',{name:'Không tìm thấy lượt khám',level:1}).waitFor();
    assert(!await seenA());
    const unlinked = await loginActor('unlinked');
    await find(unlinked,/Tài khoản chưa được liên kết với hồ sơ người bệnh/);
    const apiPath = hospital+'/patient-portal/visits/';
    const forbidden = await api('patient_b','GET',apiPath+main.id,undefined,404);
    const missing = await api('patient_b','GET',apiPath+randomUUID(),undefined,404);
    const comparable = ({meta,...rest})=>rest;
    assert.equal(forbidden.code,'RESOURCE_NOT_FOUND');
    assert.deepEqual(comparable(forbidden),comparable(missing));
    return { observed:'A opened own visit. B logged in in the same context after A logged out, navigated Back and directly reopened A URL without seeing A data. Unlinked went to Account. Direct Gateway 404 bodies matched except request metadata.' };
  });
} finally {
  for (const name of ['mainIntake','mainCare','mainSettlement','mainDispensing','pharmacyShortage',
    'settlementReopen','pharmacyReopenAfterLostResponse','departureAfterCare','passedRoomRecall',
    'skipLastRoom','skipAllRooms','startedRoomSkipDenied','adminOnboarding','patientIsolation','authorization']) {
    if (!report.scenarios[name]) mark(name,'NOT RUN','No accepted result recorded.');
  }
  save();
  await browser.close();
}
for (const [name,result] of Object.entries(report.scenarios)) console.log(name+': '+result.status);
if (Object.values(report.scenarios).some(result=>result.status!=='PASS')) process.exitCode=1;
