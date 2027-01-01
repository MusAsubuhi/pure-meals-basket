// Team checklists: my lists, checking, and the owner's editor. Every rule is enforced by the database (pmb.ck_*).
(function () {
  const { esc, rpc, toast, route, setPage, state, fieldVal } = PMB;
  // Redraw without losing what is ticked or typed, or which cards are open, elsewhere on the page.
  async function render() {
    const app = document.getElementById('app');
    const ticked = [...app.querySelectorAll('[data-entry] input:checked')].map((i) => [i.name, i.value]);
    const typed = [...app.querySelectorAll('[data-entry] input[name^=note]')].map((i) => [i.name, i.value]);
    const open = [...app.querySelectorAll('details')].map((d) => d.open);
    const y = window.scrollY;
    await PMB.render();
    ticked.forEach(([n, v]) => { const i = app.querySelector(`input[name="${n}"][value="${v}"]`); if (i) i.checked = true; });
    typed.forEach(([n, v]) => { const i = app.querySelector(`input[name="${n}"]`); if (i) i.value = v; });
    app.querySelectorAll('details').forEach((d, k) => { if (k < open.length) d.open = open[k]; });
    window.scrollTo(0, y);
  }
  const CYCLE = { daily: 'Daily', weekly: 'Weekly', monthly: 'Monthly', quarterly: 'Quarterly', half_yearly: 'Half-yearly', yearly: 'Yearly' };
  const MARK = { done: 'Done', partly: 'Partly', not_done: 'Not done' };
  const ROLE = { owner: 'Owner', manager: 'Manager', staff: 'Front desk', cashier: 'Cashier', cook: 'Cook', driver: 'Driver' };
  const day = (d) => new Date(d + 'T00:00:00Z').toLocaleDateString('en-GB', { weekday: 'short', day: 'numeric', month: 'short', timeZone: 'UTC' }).replace(',', '');
  const editable = (l) => l.state === 'open' || l.state === 'sent_back';
  const done = (l) => l.entries.filter((e) => e.mark).length;
  const status = (l) => (l.state === 'submitted' ? 'Waiting to be signed' : l.state === 'signed' ? 'Signed' : l.state === 'reviewed' ? 'Reviewed'
    : l.state === 'sent_back' ? 'Sent back' : l.overdue ? 'Late' : done(l) + ' of ' + l.entries.length + ' marked');
  const opts = (map) => Object.keys(map).map((k) => `<option value="${k}">${map[k]}</option>`).join('');
  const addForm = (roles, button) => `<form data-submit="ckadd">
    <label>Role<select name="role">${roles.map((r) => `<option value="${r}">${ROLE[r]}</option>`).join('')}</select></label>
    <label>How often<select name="cycle">${opts(CYCLE)}</select></label>
    <label>Item<input name="label" required maxlength="160"></label>
    <label><input type="checkbox" name="proof"> Ask for proof</label>
    <div class="row"><button class="btn small" type="submit">${button}</button></div></form>`;
  function wireAdd(said) {
    state.submits.ckadd = async (f, fd) => {
      await rpc('ck_suggest', { p_role: fd.get('role'), p_cycle: fd.get('cycle'), p_label: fieldVal(fd, 'label'), p_needs_proof: !!fd.get('proof') });
      toast(said); render();
    };
  }

  function entry(l, e) {
    const shown = `${e.reason ? `<div>${esc(e.reason)}</div>` : ''}${e.proof ? `<div class="muted">Proof: ${esc(e.proof)}</div>` : ''}${e.late ? '<div class="muted">Marked late</div>' : ''}`;
    if (!editable(l)) return `<div class="ck-item"><strong>${esc(e.label)}</strong><div>${MARK[e.mark] || 'Not marked'}</div>${shown}</div>`;
    return `<div class="ck-item" data-entry="${e.id}"><strong>${esc(e.label)}</strong>${e.needs_proof ? ' <span class="muted">needs proof</span>' : ''}${e.link && e.link.startsWith('#/') ? ` <a href="${esc(e.link)}">Open</a>` : ''}
      <div class="ck-marks">${Object.keys(MARK).map((m) => `<label><input type="radio" name="mark-${e.id}" value="${m}"${e.mark === m ? ' checked' : ''}><span>${MARK[m]}</span></label>`).join('')}</div>
      <input data-mark="${e.mark || ''}" name="note-${e.id}" maxlength="300" aria-label="Reason or proof for ${esc(e.label)}" placeholder="${e.needs_proof ? 'Proof (figure or reference), or why not done' : 'Why, if partly or not done'}" value="${esc((e.mark === 'done' ? e.proof : e.reason) || '')}">
      ${e.late ? '<div class="muted">Marked late</div>' : ''}</div>`;
  }

  route(/^\/staff\/lists$/, () => PMB.staffGuard('lists', async (nav) => {
    const d = await rpc('ck_today');
    const cards = d.on ? d.lists.map((l) => `<details class="card ck"${editable(l) && (l.cycle === 'daily' || l.cycle === 'weekly' || l.state === 'sent_back') ? ' open' : ''}>
      <summary><strong>${CYCLE[l.cycle]}</strong> <span class="muted">due ${day(l.due_on)}</span> <span class="badge ${l.state === 'signed' || l.state === 'reviewed' ? 'green' : l.state === 'sent_back' || l.overdue ? 'red' : 'grey'}">${status(l)}</span></summary>
      ${l.state === 'sent_back' && l.note ? `<p class="ck-note">Sent back: ${esc(l.note)}</p>` : ''}
      <form data-submit="ck-${l.id}">${l.entries.map((e) => entry(l, e)).join('')}
      ${editable(l) ? `<div class="row"><button class="btn ghost" type="submit">Save</button><button class="btn" type="button" data-act="cksend" data-id="${l.id}">Send for checking</button></div>` : ''}</form></details>`).join('') : '';
    setPage(`<h1>Checklists</h1><p class="muted">${day(d.today)}</p>
      ${!d.on ? '<section class="card"><p>Checklists have not started yet.</p></section>' : cards || '<section class="card"><p>Nothing to mark right now.</p></section>'}
      ${d.role ? `<details class="card ck"><summary><strong>Suggest an item</strong></summary>${addForm([d.role], 'Send')}</details>` : ''}`, nav());
    wireAdd(d.owner ? 'Added' : 'Sent to the owner to approve');

    // Saves each marked item on its own, so one refusal never loses the others or what was typed.
    async function save(form) {
      let refused = '';
      for (const box of form.querySelectorAll('[data-entry]')) {
        const id = box.dataset.entry;
        const picked = box.querySelector('input[type=radio]:checked');
        const field = box.querySelector(`[name="note-${id}"]`);
        let note = field.value.trim();
        // A saved reason left in the box must not turn into proof when the answer changes to Done.
        if (picked && picked.value === 'done' && field.dataset.mark && field.dataset.mark !== 'done' && note === field.defaultValue.trim()) note = '';
        if (!picked) { if (note) refused = refused || 'Choose Done, Partly or Not done where you wrote a note'; continue; }
        const mark = picked.value;
        try { await rpc('ck_mark', { p_entry: id, p_mark: mark, p_reason: mark === 'done' ? null : note, p_proof: mark === 'done' ? note || null : null }); }
        catch (err) { refused = refused || err.message; }
      }
      if (refused) throw new Error(refused);
    }
    d.lists.forEach((l) => { state.submits['ck-' + l.id] = async (f) => { await save(f); toast('Saved'); render(); }; });
    state.actions.cksend = async (b) => {
      await save(b.closest('form'));
      await rpc('ck_submit', { p_list: b.dataset.id });
      toast('Sent for checking'); render();
    };
  }));

  function checkCard(l, kind) {
    return `<section class="card"><h2>${esc(l.name)}, ${CYCLE[l.cycle].toLowerCase()}</h2><p class="muted">due ${day(l.due_on)}</p>
      ${kind === 'waiting_fix' && l.note ? `<p class="ck-note">You asked: ${esc(l.note)}</p>` : ''}
      ${l.entries.map((e) => `<div class="ck-item"><strong>${esc(e.label)}</strong>: ${MARK[e.mark] || 'Not marked'}${e.late ? ', late' : ''}${e.reason ? `<div>${esc(e.reason)}</div>` : ''}${e.proof ? `<div class="muted">Proof: ${esc(e.proof)}</div>` : ''}</div>`).join('')}
      ${kind === 'to_sign' || kind === 'friday' ? `<div class="row"><button class="btn" data-act="cksign" data-id="${l.id}">${kind === 'friday' ? 'Mark reviewed' : 'Sign'}</button></div>
        <form data-submit="ckback-${l.id}"><label>To send it back, say what needs fixing<input name="note" required maxlength="300"></label><div class="row"><button class="btn ghost" type="submit">Send back</button></div></form>` : ''}</section>`;
  }
  route(/^\/staff\/check$/, () => PMB.staffGuard('check', async (nav) => {
    const x = await rpc('ck_queue');
    const parts = [['to_sign', 'Waiting for your signature'], ['friday', 'Your own, for Friday review'], ['waiting_fix', 'Sent back, waiting for a correction'], ['missed', 'Not sent']]
      .filter(([k]) => x[k].length).map(([k, t]) => `<h2>${t} (${x[k].length})</h2>${x[k].map((l) => checkCard(l, k)).join('')}`).join('');
    setPage(`<h1>Check</h1>${parts || '<section class="card"><p>Nothing is waiting for you.</p></section>'}`, nav());
    state.actions.cksign = async (b) => { await rpc('ck_decide', { p_list: b.dataset.id, p_ok: true, p_note: null }); toast('Signed'); render(); };
    x.to_sign.concat(x.friday).forEach((l) => { state.submits['ckback-' + l.id] = async (f, fd) => { await rpc('ck_decide', { p_list: l.id, p_ok: false, p_note: fieldVal(fd, 'note') }); toast('Sent back'); render(); }; });
  }));

  route(/^\/staff\/list-setup$/, () => PMB.staffGuard('listsetup', async (nav) => {
    const x = await rpc('ck_setup');
    setPage(`<h1>Edit lists</h1>
      <section class="card"><h2>Start date</h2><p class="muted">${x.starts_on ? 'Checklists run from ' + day(x.starts_on) + '.' : 'Nothing reaches the team until you give a date.'} Save it empty to switch off.</p>
        <form data-submit="ckstart"><input type="date" name="day" aria-label="Start date" value="${esc(x.starts_on || '')}"><div class="row"><button class="btn" type="submit">Save start date</button></div></form></section>
      ${x.proposed.length ? `<section class="card"><h2>Suggestions to decide</h2>${x.proposed.map((i) => `<div class="ck-item"><strong>${esc(i.label)}</strong> <span class="muted">${ROLE[i.role]}, ${CYCLE[i.cycle].toLowerCase()}, from ${esc(i.by)}</span>
        <div class="row"><button class="btn small" data-act="ckyes" data-id="${i.id}">Approve</button><button class="btn small ghost" data-act="ckno" data-id="${i.id}">Not this one</button></div></div>`).join('')}</section>` : ''}
      <details class="card ck"><summary><strong>Add an item</strong></summary>${addForm(Object.keys(ROLE), 'Add')}</details>
      ${Object.keys(ROLE).map((r) => { const items = x.items.filter((i) => i.role === r); return `<details class="card ck"><summary><strong>${ROLE[r]}</strong> <span class="muted">${items.length} items</span></summary>${items.map((i) => `<div class="ck-item">${esc(i.label)} <span class="muted">${CYCLE[i.cycle]}${i.needs_proof ? ', needs proof' : ''}</span>
        <div class="row"><button class="btn small ghost" data-act="ckgone" data-id="${i.id}">Remove</button></div></div>`).join('') || '<p class="muted">Nothing yet.</p>'}</details>`; }).join('')}
      <details class="card ck"><summary><strong>Public holidays</strong></summary><p class="muted">No lists open on these days. Add Idd when it is announced.</p>
        ${x.holidays.map((h) => `<div class="ck-item">${esc(h.name)} <span class="muted">${day(h.day)} ${h.day.slice(0, 4)}</span><div class="row"><button class="btn small ghost" data-act="ckholoff" data-day="${h.day}">Remove</button></div></div>`).join('')}
        <form data-submit="ckhol"><label>Date<input type="date" name="day" required></label><label>Name<input name="name" required maxlength="80"></label><div class="row"><button class="btn small" type="submit">Add holiday</button></div></form></details>`, nav());
    wireAdd('Added');
    state.submits.ckstart = async (f, fd) => { await rpc('ck_set_start', { p_day: fieldVal(fd, 'day') || null }); toast('Start date saved'); render(); };
    state.submits.ckhol = async (f, fd) => { await rpc('ck_set_holiday', { p_day: fieldVal(fd, 'day'), p_name: fieldVal(fd, 'name'), p_on: true }); toast('Saved'); render(); };
    state.actions.ckholoff = async (b) => { await rpc('ck_set_holiday', { p_day: b.dataset.day, p_name: '', p_on: false }); render(); };
    state.actions.ckyes = async (b) => { await rpc('ck_item_decide', { p_item: b.dataset.id, p_approve: true }); render(); };
    state.actions.ckno = async (b) => { await rpc('ck_item_decide', { p_item: b.dataset.id, p_approve: false }); render(); };
    state.actions.ckgone = async (b) => {
      const why = window.prompt('Why remove this item?');
      if (why === null) return;
      await rpc('ck_item_retire', { p_item: b.dataset.id, p_reason: why }); toast('Removed'); render();
    };
  }));

  // The panel at the top of the Today, Kitchen and Deliveries screens. A fault here never disturbs the screen below it.
  PMB.checklistPanel = async function () {
    try {
      const d = await rpc('ck_today');
      if (!d.on) return;
      const now = d.lists.filter((l) => editable(l) && (l.due_on <= d.today || l.state === 'sent_back'));
      const left = now.reduce((n, l) => n + l.entries.filter((e) => !e.mark).length, 0);
      // Marked but never sent still counts as not done.
      const unsent = now.filter((l) => done(l) === l.entries.length).length;
      const q = d.checker ? await rpc('ck_queue') : null;
      const sign = q ? q.to_sign.length + q.friday.length : 0;
      const app = document.getElementById('app');
      if (!/^#\/staff\/?(kitchen|deliveries)?$/.test(location.hash) || app.querySelector('#ck-home')) return;
      app.insertAdjacentHTML('afterbegin', `<section class="card" id="ck-home"><strong>Your checklists</strong> &middot; <a href="#/staff/lists">Open</a>
        <div>${[left ? left + (left === 1 ? ' item' : ' items') + ' to mark by today' : '', unsent ? unsent + (unsent === 1 ? ' list' : ' lists') + ' ready to send' : ''].filter(Boolean).join(', ') || 'Nothing left to mark today'}${sign ? ` &middot; <a href="#/staff/check">${sign} ${sign === 1 ? 'list' : 'lists'} to sign or review</a>` : ''}</div></section>`);
    } catch (e) { /* the screen below still works */ }
  };
})();
