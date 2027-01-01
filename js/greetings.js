// Holiday greetings: drafts, approval, who receives, and the unsubscribe page. Rules live in the database (pmb.greet_*).
(function () {
  const { esc, rpc, toast, route, setPage, state, fieldVal, copyText } = PMB;
  const day = (d, year) => new Date(d + 'T00:00:00Z').toLocaleDateString('en-GB', Object.assign({ weekday: 'short', day: 'numeric', month: 'short', timeZone: 'UTC' }, year ? { year: 'numeric' } : {})).replace(',', '');
  const status = (g) => (g.status === 'sent' ? `Sent to ${g.sent}` : g.status === 'sending' ? `Going out: ${g.sent} sent so far` : g.approved ? `Approved. Will send on ${day(g.day)}` : 'Waiting for an owner to approve');

  function card(g, owner) {
    const draft = g.status === 'draft';
    const ro = draft ? '' : ' readonly';
    return `<section class="card" data-greeting="${g.id}"><h2>${esc(g.name)}</h2><p class="muted">${day(g.day)}</p><p><strong>${status(g)}</strong></p>
      <form data-submit="gsave-${g.id}">
        <label>Subject<input name="subject" maxlength="200" value="${esc(g.subject)}"${ro}></label>
        <label>Email ({name} becomes each person's name)<textarea name="body" rows="7" maxlength="6000"${ro}>${esc(g.body)}</textarea></label>
        <label>WhatsApp message<textarea name="whatsapp" rows="4" maxlength="2000"${ro}>${esc(g.whatsapp)}</textarea></label>
        ${draft ? `<div class="row"><button class="btn ghost" type="submit">Save</button>${owner && !g.approved ? `<button class="btn" type="button" data-act="gapprove" data-id="${g.id}">Approve</button>` : ''}</div>` : ''}
      </form>
      ${g.approved ? `<div class="row"><button class="btn small ghost" data-act="gcopy" data-id="${g.id}">Copy WhatsApp message</button><a class="btn small ghost" href="https://wa.me/?text=${encodeURIComponent(g.whatsapp)}" target="_blank" rel="noopener">Open WhatsApp</a>
        ${g.whatsapp_done ? '<span>WhatsApp sent</span>' : `<button class="btn small" data-act="gdone" data-id="${g.id}">I have sent it</button>`}</div>` : ''}
      ${draft && owner ? `<form data-submit="gmove-${g.id}"><label>Date moved?<input type="date" name="to" value="${g.day}"></label><div class="row"><button class="btn small ghost" type="submit">Change date</button></div></form>` : ''}</section>`;
  }

  route(/^\/staff\/greetings$/, () => PMB.staffGuard('greetings', async (nav) => {
    const d = await rpc('greet_list');
    setPage(`<h1>Holiday greetings</h1><p class="muted">A draft appears seven days ahead. It goes to the ${d.contacts.length} who agreed, once an owner approves it.</p>
      ${d.drafts.map((g) => card(g, d.owner)).join('') || '<section class="card"><p>Nothing is due in the next seven days.</p></section>'}
      <details class="card ck"><summary><strong>Who receives</strong> <span class="muted">${d.contacts.length}</span></summary>
        <p class="muted">Only add someone who has said yes.</p>
        <form data-submit="gadd"><label>Name<input name="name" required maxlength="120"></label><label>Email<input name="email" type="email" required></label><label>How and when they agreed<input name="how" required maxlength="200"></label><div class="row"><button class="btn small" type="submit">Add</button></div></form>
        ${d.contacts.map((c) => `<div class="ck-item">${esc(c.name)} <span class="muted">${esc(c.email)}. ${esc(c.how)}</span><div class="row"><button class="btn small ghost" data-act="gremove" data-id="${c.id}">Remove</button></div></div>`).join('')}</details>
      <details class="card ck"><summary><strong>Coming later</strong></summary>${d.coming.map((c) => `<div class="ck-item">${esc(c.name)} <span class="muted">${day(c.day, true)}</span></div>`).join('')}</details>`, nav());

    const again = () => PMB.render();
    d.drafts.forEach((g) => {
      const wording = (f) => { const fd = new FormData(f); return { p_id: g.id, p_subject: fieldVal(fd, 'subject'), p_body: fieldVal(fd, 'body'), p_whatsapp: fieldVal(fd, 'whatsapp') }; };
      state.submits['gsave-' + g.id] = async (f) => { await rpc('greet_save', wording(f)); toast('Saved'); again(); };
      state.submits['gmove-' + g.id] = async (f, fd) => { await rpc('greet_set_day', { p_name: g.name, p_from: g.day, p_to: fieldVal(fd, 'to') || null }); toast('Date changed'); again(); };
    });
    const find = (b) => d.drafts.find((g) => g.id === b.dataset.id);
    // Approve what is on the screen: save it first, so nobody approves words they are not looking at.
    state.actions.gapprove = async (b) => {
      const fd = new FormData(b.closest('form'));
      await rpc('greet_save', { p_id: b.dataset.id, p_subject: fieldVal(fd, 'subject'), p_body: fieldVal(fd, 'body'), p_whatsapp: fieldVal(fd, 'whatsapp') });
      await rpc('greet_approve', { p_id: b.dataset.id }); toast('Approved'); again();
    };
    state.actions.gcopy = async (b) => copyText(find(b).whatsapp);
    state.actions.gdone = async (b) => { await rpc('greet_whatsapp_done', { p_id: b.dataset.id }); toast('Marked as sent'); again(); };
    state.submits.gadd = async (f, fd) => { await rpc('greet_add_contact', { p_name: fieldVal(fd, 'name'), p_email: fieldVal(fd, 'email'), p_how: fieldVal(fd, 'how') }); toast('Added'); again(); };
    state.actions.gremove = async (b) => { await rpc('greet_remove_contact', { p_id: b.dataset.id }); again(); };
  }));

  // A button, not the link itself, does the unsubscribing: mail scanners open links on their own.
  route(/^\/unsubscribe\/([0-9a-f-]{36})$/i, async ([token]) => {
    setPage(`<section class="card narrow"><h1>Stop holiday greetings?</h1><p>You will no longer receive holiday emails from Pure Meals Basket. Messages about your own orders are not affected.</p><div class="row"><button class="btn" data-act="gstop">Yes, stop them</button></div></section>`);
    state.actions.gstop = async () => {
      const ok = await rpc('greet_unsubscribe', { p_token: token });
      setPage(`<section class="card narrow"><h1>${ok ? 'Done' : 'That link is not valid'}</h1><p>${ok ? 'You will not receive any more holiday greetings.' : 'Please write to hello@puremealsbasket.co.ke and we will remove you.'}</p></section>`);
    };
  });
})();
