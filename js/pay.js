// "Pay by M-Pesa, report the code, we confirm": the pieces the customer pages share.
(function () {
  const { esc, money, fmtDate, rpc, toast, fieldVal, numOrNull } = PMB;
  const day = (offset) => new Date(Date.now() + 3 * 3600e3 + offset * 864e5).toISOString().slice(0, 10); // Nairobi date
  const TEXT = { WAITING: ['Waiting to be checked', 'orange'], CONFIRMED: ['Confirmed', 'green'], DECLINED: ['Declined', 'red'], REVERSED: ['Reversed', 'red'] };

  // Solid = confirmed, striped = reported but not yet checked, line = the part payment that confirms the order.
  function bar(total, paid, waiting, required) {
    total = Number(total); if (!total) return '';
    const pc = (n) => Math.max(0, Math.min(100, (n / total) * 100));
    const a = pc(Number(paid)), b = Math.min(100 - a, pc(Number(waiting))), m = pc(Number(required));
    return `<div class="paybar" role="img" aria-label="${esc(money(paid))} of ${esc(money(total))} confirmed${Number(waiting) ? ', ' + esc(money(waiting)) + ' waiting to be checked' : ''}">
      <i class="got" style="width:${a}%"></i><i class="wait" style="width:${b}%"></i>${m && m < 100 ? `<b style="left:${m}%"></b>` : ''}</div>
      <div class="paykey"><span>Confirmed ${money(paid)}</span>${Number(waiting) ? `<span>Waiting ${money(waiting)}</span>` : ''}<span>${a >= 100 ? '<strong>Fully paid</strong>' : 'Total ' + money(total)}</span></div>
      ${m && m < 100 && a < m ? `<p class="muted">Your order is confirmed once ${money(required)} is paid (the line on the bar).</p>` : ''}`;
  }
  const waitingSum = (reports) => (reports || []).filter((r) => r.status === 'WAITING').reduce((s, r) => s + Number(r.amount), 0);

  function reports(list) {
    if (!list || !list.length) return '';
    return `<h3>Payments you reported</h3><ul class="lines">${list.map((r) => {
      const [t, tone] = TEXT[r.status] || [r.status, 'grey'];
      const changed = r.status === 'CONFIRMED' && Number(r.confirmed_amount) !== Number(r.amount);
      return `<li><div><strong>${esc(r.code)}</strong><div class="muted">${fmtDate(r.paid_on)} &middot; ${esc((r.orders || []).join(', '))}</div>
        ${r.status === 'DECLINED' ? `<div>${esc(r.reason || '')}</div>` : ''}
        ${changed ? `<div>You entered ${money(r.amount)}, but the M-Pesa message shows ${money(r.confirmed_amount)}. We used the figure in the message.</div>` : ''}
        ${Number(r.unclaimed) > 0 ? `<div>${money(r.unclaimed)} was more than you owed. Please message us about it.</div>` : ''}</div>
        <div class="r">${money(changed ? r.confirmed_amount : r.amount)}<div><span class="badge ${tone}">${t}</span></div></div></li>`;
    }).join('')}</ul>`;
  }

  // orders: [{ id, reference, balance }]. One order needs no choosing; several show tick boxes.
  function box(instructions, orders) {
    const one = orders.length === 1;
    return `<div class="note"><h3>Pay by M-Pesa</h3><p class="pre paynum">${esc(instructions)}</p>
      <details class="paid"><summary class="btn">I have paid</summary>
      <form data-submit="report">
        <label>Transaction code from your M-Pesa message<input name="code" required minlength="8" maxlength="20" autocomplete="off" autocapitalize="characters"></label>
        <div class="two"><label>Amount paid (KES)<input name="amount" type="number" inputmode="decimal" step="0.01" min="1" required></label>
        <label>Date paid<input name="date" type="date" required value="${day(0)}" min="${day(-90)}" max="${day(0)}"></label></div>
        ${one ? '' : `<fieldset class="optset"><legend>What did you pay for?</legend>${orders.map((o) => `<label class="radio"><input type="checkbox" name="order" value="${esc(o.id)}" checked> ${esc(o.reference)}: ${money(o.balance)} still to pay</label>`).join('')}</fieldset>
        <p class="muted">We apply the money to the earliest event first.</p>`}
        <button class="btn" type="submit">Send for checking</button></form></details>
      <p class="muted">We check every code against our phone, so it can take a little while to show as confirmed.</p></div>`;
  }

  // Sends the form. With a tracking-link token it is for that order only; otherwise for the orders ticked.
  async function send(fd, token, orders) {
    const args = { p_code: fieldVal(fd, 'code'), p_paid_on: fieldVal(fd, 'date'), p_amount: numOrNull(fieldVal(fd, 'amount')) };
    if (token) await rpc('report_payment_by_link', Object.assign({ p_token: token }, args));
    else {
      const ids = orders.length === 1 ? [orders[0].id] : fd.getAll('order');
      if (!ids.length) throw new Error('Tick the order you paid for.');
      await rpc('report_payment', Object.assign({ p_orders: ids }, args));
    }
    toast('Thank you. We will check it against our phone.');
    PMB.render();
  }

  PMB.pay = { bar, box, reports, send, waitingSum };
})();
